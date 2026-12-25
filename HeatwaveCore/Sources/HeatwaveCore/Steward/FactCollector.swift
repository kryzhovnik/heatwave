import Foundation

/// The readers the steward's facts come from.
public struct FactReaders: Sendable {
    public var details: any ProcessDetailReader
    public var sessions: any ClaudeSessionReader
    public var memory: any MemoryPressureReader
    public var queue: any HeavyQueueReader
    public var git: any GitReader

    public init(
        details: any ProcessDetailReader = SystemProcessDetailReader(),
        sessions: any ClaudeSessionReader = SystemClaudeSessionReader(),
        memory: any MemoryPressureReader = SystemMemoryPressureReader(),
        queue: any HeavyQueueReader = SystemHeavyQueueReader(),
        git: any GitReader = SystemGitReader()
    ) {
        self.details = details
        self.sessions = sessions
        self.memory = memory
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
    private var lastSeen: Date?

    public init(readers: FactReaders = FactReaders()) { self.readers = readers }

    /// On every sample: finds the owner of each new process while it is young.
    /// `ignoring`: the `claude` processes Heatwave started.
    public mutating func observe(_ snapshot: Snapshot, ignoring: Set<Int32>, userID: UInt32) {
        owners.update(snapshot.processes, details: readers.details, ignoring: ignoring, userID: userID)
        var present: Set<ProcessIdentity> = []
        for process in snapshot.processes {
            guard owners.owners[process.identity] != nil, process.name != Ancestry.claudeName else { continue }
            present.insert(process.identity)
            // `exec` keeps the identity and changes the name.
            if details[process.identity]?.name != process.name { readDetails(process) }
        }
        for (identity, entry) in details where !present.contains(identity) {
            // Seen running until the previous sample.
            if let lastSeen, !entry.details.isSessionShell, entry.details.ownedCommand {
                commands.record(entry.details.command, seconds: max(1, lastSeen.timeIntervalSince(FindingRules.date(identity))))
            }
            details[identity] = nil
        }
        lastSeen = snapshot.date
    }

    private mutating func readDetails(_ process: ProcessSample, owned: Bool = true) {
        let arguments = readers.details.arguments(pid: process.pid) ?? [process.name]
        let command = CommandLineText.text(arguments)
        var entry = ProcessDetails(command: command, directory: readers.details.workingDirectory(pid: process.pid))
        entry.isSessionShell = command.contains("/.claude/shell-snapshots/")
        entry.ownedCommand = owned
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
        input.pressure = readers.memory.pressure()
        input.swap = readers.memory.swap()
        input.thermal = snapshot.thermal
        input.userID = userID
        input.processes = snapshot.processes
        input.simulators = snapshot.simulators
        input.owners = owners.owners
        input.sessions = sessions
        input.activity = activity.activity
        input.commands = commands
        input.problems = problems
        for device in snapshot.simulators { input.simulatorUses[device.udid] = simulators.use(of: device) }

        let byPID = Dictionary(snapshot.processes.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        let minimum = FindingLimits(config).minMemoryBytes
        for process in snapshot.processes where process.uid == userID {
            if var entry = details[process.identity]?.details {
                entry.ports = readers.details.listeningPorts(pid: process.pid)
                input.details[process.identity] = entry
            } else if process.memoryBytes ?? 0 >= minimum, owners.owners[process.identity] == nil {
                var entry = ProcessDetails(
                    command: CommandLineText.text(readers.details.arguments(pid: process.pid) ?? [process.name]),
                    directory: nil
                )
                entry.app = readers.details.responsible(pid: process.pid).flatMap { byPID[$0] }
                input.details[process.identity] = entry
            }
        }
        input.queues = ["suite", "check"].compactMap { queue(pool: $0, snapshot, input) }
        return input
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
