import Foundation

/// The readers the steward's facts come from.
public struct FactReaders: Sendable {
    public var details: any ProcessDetailReader
    public var sessions: any ClaudeSessionReader
    public var machine: any MachineReader
    public var queue: any HeavyQueueReader
    public var git: any GitReader

    public init(
        details: any ProcessDetailReader = SystemProcessDetailReader(),
        sessions: any ClaudeSessionReader = SystemClaudeSessionReader(),
        machine: any MachineReader = SystemMachineReader(),
        queue: any HeavyQueueReader = SystemHeavyQueueReader(),
        git: any GitReader = SystemGitReader()
    ) {
        self.details = details
        self.sessions = sessions
        self.machine = machine
        self.queue = queue
        self.git = git
    }
}

/// Collects the facts over time: owners on every sample, the rest when `gather` runs.
public struct FactCollector: Sendable {
    public private(set) var owners = OwnerTracker()
    public private(set) var activity = ActivityTracker()
    public private(set) var simulators = SimulatorTracker()
    public private(set) var sessions = SessionBook()
    public var commands = CommandHistory()

    private let readers: FactReaders
    private var details: [ProcessIdentity: (name: String, details: ProcessDetails)] = [:]
    private var awake = AwakeTime()
    /// By path, because reading a signature on every check is slow.
    private var machineRunners: [String: Bool] = [:]
    private var lastSeen: Date?

    public init(readers: FactReaders = FactReaders()) { self.readers = readers }

    /// On every sample: finds the owner of each new process while it is young.
    /// `ignoring`: the `claude` processes Heatwave started.
    public mutating func observe(_ snapshot: Snapshot, ignoring: Set<Int32>, userID: UInt32) {
        awake.observe(snapshot)
        owners.update(snapshot.processes, details: readers.details, ignoring: ignoring, userID: userID)
        var present: Set<ProcessIdentity> = []
        let byPID = Self.byPID(snapshot)
        // Parents first: a command learns from its parent that a shell started it.
        for process in snapshot.processes.sorted(by: { $0.startMicros < $1.startMicros }) {
            guard owners.owners[process.identity] != nil, process.name != Ancestry.claudeName else { continue }
            present.insert(process.identity)
            // `exec` keeps the identity and changes the name.
            if details[process.identity]?.name != process.name { readDetails(process, parent: byPID[process.ppid]) }
        }
        for (identity, entry) in details where !present.contains(identity) {
            // Seen running until the previous sample.
            if let lastSeen, entry.details.isSessionCommand {
                commands.record(entry.details.command, seconds: max(1, awake.seconds(from: FindingRules.date(identity), to: lastSeen)))
            }
            details[identity] = nil
        }
        lastSeen = snapshot.date
    }

    private static func byPID(_ snapshot: Snapshot) -> [Int32: ProcessSample] {
        Dictionary(snapshot.processes.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
    }

    private mutating func readDetails(_ process: ProcessSample, parent: ProcessSample?) {
        let arguments = readers.details.arguments(pid: process.pid) ?? [process.name]
        let command = CommandLineText.text(arguments)
        var entry = ProcessDetails(command: command, directory: readers.details.workingDirectory(pid: process.pid))
        entry.isSessionShell = command.contains("/.claude/shell-snapshots/")
        // The shell itself becomes the command when it ends with `exec`.
        let starters = [details[process.identity], parent.flatMap { details[$0.identity] }].compactMap { $0?.details }
        entry.isSessionCommand = !entry.isSessionShell && starters.contains { $0.isSessionShell || $0.isSessionCommand }
        details[process.identity] = (process.name, entry)
    }

    public mutating func record(_ update: SimulatorLogUpdate) {
        switch update {
        case let .history(requests, _):
            for request in requests { simulators.record(request, owner: nil) }
        case let .requests(observed):
            for entry in observed { simulators.record(entry.request, owner: entry.caller.flatMap(owners.owner(of:))) }
        }
    }

    /// A simulator's window is the front window: a person may use it.
    public mutating func recordFrontmostSimulator(_ snapshot: Snapshot) {
        simulators.recordFrontmost(udids: snapshot.simulators.map(\.udid), at: snapshot.date)
    }

    /// Reads what is not in the samples and assembles the input of the rules.
    public mutating func gather(
        _ snapshot: Snapshot, problems: [Problem], config: Config.Steward, userID: UInt32
    ) -> FactInput {
        activity.update(snapshot, idlePercent: config.idleCPUPercent)
        if let read = readers.sessions.sessions(claudePath: config.claudePath) {
            sessions.update(read) { [owners] in owners.identity(pid: $0) }
        }
        var input = FactInput(now: snapshot.date)
        input.pressure = readers.machine.pressure()
        input.swap = readers.machine.swap()
        input.bootDate = readers.machine.bootDate()
        input.thermal = snapshot.thermal
        input.userID = userID
        input.processes = snapshot.processes
        input.simulators = snapshot.simulators
        input.owners = owners.owners
        input.sessions = sessions
        input.activity = activity.activity
        input.commands = commands
        input.awake = awake
        input.problems = problems
        for device in snapshot.simulators { input.simulatorUses[device.udid] = simulators.use(of: device) }

        let byPID = Self.byPID(snapshot)
        let minimum = FindingLimits(config).minMemoryBytes
        var apps: [ProcessIdentity: RunningApp] = [:]
        for process in snapshot.processes where process.uid == userID {
            if var entry = details[process.identity]?.details {
                entry.ports = readers.details.listeningPorts(pid: process.pid)
                input.details[process.identity] = entry
            } else if process.memoryBytes ?? 0 >= minimum, owners.owners[process.identity] == nil {
                var entry = ProcessDetails(
                    command: CommandLineText.text(readers.details.arguments(pid: process.pid) ?? [process.name]),
                    directory: nil
                )
                if let main = app(of: process, snapshot, byPID) {
                    let app = apps[main.identity] ?? running(main, snapshot)
                    apps[main.identity] = app
                    entry.app = app
                }
                input.details[process.identity] = entry
            }
        }
        input.queues = ["suite", "check"].compactMap { queue(pool: $0, snapshot, input) }
        return input
    }

    /// The main process of the app whose Quit ends this process: its own, or the one it is
    /// a part of. A command in a terminal, or a tool from inside another app's bundle, has none.
    private mutating func app(of process: ProcessSample, _ snapshot: Snapshot, _ byPID: [Int32: ProcessSample]) -> ProcessSample? {
        let bundle = process.path.flatMap(Self.bundle)
        let main = bundle.flatMap { readers.details.mainExecutable(ofApp: $0) }
        if main != nil, process.path == main { return process }
        guard let app = readers.details.responsible(pid: process.pid).flatMap({ byPID[$0] }) else {
            // macOS holds a helper that launchd started responsible for itself.
            return main.flatMap { main in snapshot.processes.first { $0.path == main && $0.uid == process.uid } }
        }
        guard let appBundle = app.path.flatMap(Self.bundle), app.path == readers.details.mainExecutable(ofApp: appBundle) else { return nil }
        if bundle == appBundle { return app }
        // A machine is a process of macOS, outside every app.
        guard process.name == FindingRules.virtualMachineName else { return nil }
        return runsMachines(appBundle, snapshot.processes) ? app : nil
    }

    private mutating func running(_ main: ProcessSample, _ snapshot: Snapshot) -> RunningApp {
        let bundle = main.path.flatMap(Self.bundle)
        let tree = FindingRules.Tree(snapshot.processes)
        let roots = snapshot.processes.filter { process in
            process.identity == main.identity || (bundle != nil && process.path.flatMap(Self.bundle) == bundle)
                || readers.details.responsible(pid: process.pid) == main.pid
        }
        var parts: [ProcessIdentity: ProcessSample] = [:]
        for part in roots.flatMap(tree.descendants) { parts[part.identity] = part }
        let isWorkplace = switch bundle.map(readers.details.kind(ofApp:)) ?? .other {
        case .terminalOrEditor: true
        case .developerTool: !runsMachines(bundle!, snapshot.processes)
        case .other: false
        }
        return RunningApp(
            process: main, parts: Array(parts.keys),
            holdsWork: isWorkplace || parts.values.contains { $0.name == Ancestry.claudeName }
        )
    }

    private mutating func runsMachines(_ bundle: String, _ processes: [ProcessSample]) -> Bool {
        for path in Set(processes.compactMap(\.path)) where Self.bundle(path) == bundle {
            let canRun = machineRunners[path] ?? readers.details.canRunVirtualMachines(executable: path)
            machineRunners[path] = canRun
            if canRun { return true }
        }
        return false
    }

    /// `/Applications/Docker.app` for everything inside it.
    static func bundle(_ path: String) -> String? {
        path.range(of: ".app/Contents/").map { String(path[..<$0.lowerBound]) + ".app" }
    }

    private func queue(pool: String, _ snapshot: Snapshot, _ input: FactInput) -> HeavyQueue? {
        guard let status = readers.queue.status(pool: pool) else { return nil }
        let heavies = snapshot.processes.filter { $0.name == "heavy" }.compactMap { process in
            readers.details.arguments(pid: process.pid).map { (process: process, arguments: $0) }
        }
        let running = Set(snapshot.processes.map(\.identity))
        return HeavyQueue.assemble(
            pool: pool, status: status, log: readers.queue.log() ?? "", now: snapshot.date, heavies: heavies,
            directory: { readers.details.workingDirectory(pid: $0) },
            owner: { input.sessions.state(of: input.owners[$0.identity], running: running) }, git: readers.git
        )
    }
}
