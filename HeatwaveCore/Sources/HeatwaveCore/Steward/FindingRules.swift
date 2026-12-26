import Foundation

/// Everything the finding rules look at. Pure data, gathered by the `Steward` actor.
public struct FactInput: Sendable {
    public var now: Date
    public var pressure: MemoryPressure?
    public var swap: SwapUse?
    public var thermal: ThermalState = .nominal
    public var userID: UInt32 = 0
    public var processes: [ProcessSample] = []
    public var simulators: [SimDevice] = []
    public var owners: [ProcessIdentity: ProcessOwner] = [:]
    public var sessions = SessionBook()
    public var activity: [ProcessIdentity: ActivityTracker.Activity] = [:]
    public var simulatorUses: [String: SimulatorTracker.Use] = [:]
    /// Arguments, directory and ports of the processes that a rule may name.
    public var details: [ProcessIdentity: ProcessDetails] = [:]
    public var commands = CommandHistory()
    public var awake = AwakeTime()
    public var queues: [HeavyQueue] = []
    /// Problems of Heatwave's own rules.
    public var problems: [Problem] = []
    public var untoldProblems: Set<String> = []

    public var bootDate: Date?

    public init(now: Date) { self.now = now }

    public func has(_ target: Finding.Target) -> Bool {
        switch target {
        case let .process(identity): has(identity)
        case let .simulator(device): simulators.contains { $0.launchd == device.launchd }
        case let .jointRun(first, second): has(first) && has(second)
        }
    }

    public func has(_ identity: ProcessIdentity) -> Bool { processes.contains { $0.identity == identity } }
}

public struct RunningApp: Codable, Sendable, Equatable {
    public var process: ProcessSample
    public var parts: [ProcessIdentity]
    /// A terminal, an IDE, or an app with a live `claude` in it: idle CPU does not tell
    /// that nobody needs it.
    public var holdsWork: Bool

    public init(process: ProcessSample, parts: [ProcessIdentity], holdsWork: Bool = false) {
        self.process = process
        self.parts = parts
        self.holdsWork = holdsWork
    }
}

public struct ProcessDetails: Codable, Sendable, Equatable {
    public var command: String
    public var directory: String?
    public var ports: [Int]
    /// The app that takes this process along when it quits.
    public var app: RunningApp?
    /// The shell in which a session runs a command: the command is its child.
    public var isSessionShell = false
    /// Started by such a shell. A tool server of the session is not: it waits for work and
    /// has no usual duration.
    public var isSessionCommand = false

    public init(command: String, directory: String? = nil, ports: [Int] = [], app: RunningApp? = nil) {
        self.command = command
        self.directory = directory
        self.ports = ports
        self.app = app
    }
}

/// The limits the rules use: the config, changed by learned timings.
public struct FindingLimits: Sendable, Equatable {
    public var youngMinutes: Double
    public var idleMinutes: Double
    public var unusedHours: Double
    public var hungMinutes: Double
    public var hungFactor: Double
    public var minMemoryBytes: UInt64
    public var jointRunMinutes: Double
    public var questionMinutes: Double

    public init(_ config: Config.Steward) {
        youngMinutes = config.youngMinutes
        idleMinutes = config.idleMinutes
        unusedHours = config.unusedHours
        hungMinutes = config.hungMinutes
        hungFactor = config.hungFactor
        minMemoryBytes = UInt64(config.minMemoryMB * 1_048_576)
        jointRunMinutes = config.jointRunMinutes
        questionMinutes = config.questionMinutes
    }
}

/// Turns the facts into findings. Pure.
public enum FindingRules {
    /// A shortage makes an idle resource cost something now.
    public static func shortage(_ input: FactInput) -> Bool {
        (input.pressure ?? .normal) >= .warning || input.thermal >= .serious
    }

    /// Processes by parent, for sums over a tree.
    struct Tree {
        private var children: [Int32: [ProcessSample]] = [:]

        init(_ processes: [ProcessSample]) {
            for process in processes where process.ppid > 0 { children[process.ppid, default: []].append(process) }
        }

        func descendants(of root: ProcessSample) -> [ProcessSample] {
            var all = [root]
            var index = 0
            while index < all.count {
                all += (children[all[index].pid] ?? []).filter { $0.pid != all[index].pid }
                index += 1
            }
            return all
        }
    }

    static func memory(_ processes: [ProcessSample]) -> UInt64 { processes.reduce(0) { $0 + ($1.memoryBytes ?? 0) } }

    static let virtualMachineName = "com.apple.Virtualization.VirtualMachine"

    /// Most important first: worth a wake, then by memory.
    public static func evaluate(_ input: FactInput, limits: FindingLimits) -> [Finding] {
        let tree = Tree(input.processes)
        let running = Set(input.processes.map(\.identity))
        let byPID = Dictionary(input.processes.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        var found = simulators(input, limits, tree, running)
        found += problems(input, running)
        found += queues(input, limits)
        var covered = Set(input.simulators.compactMap { byPID[$0.launchd.pid] }.flatMap { tree.descendants(of: $0) }.map(\.identity))
        for finding in found { if case let .process(identity) = finding.target { covered.insert(identity) } }

        for process in input.processes where process.uid == input.userID && !covered.contains(process.identity) {
            let owner = input.owners[process.identity]
            let parentOwner = byPID[process.ppid].flatMap { input.owners[$0.identity] }
            // The top of an owned tree; the session's own `claude` is not a finding.
            guard process.name != Ancestry.claudeName, input.details[process.identity]?.isSessionShell != true else { continue }
            let parent = byPID[process.ppid]
            let isRoot = owner == nil || parentOwner == nil || parent?.name == Ancestry.claudeName
                || parent.flatMap { input.details[$0.identity] }?.isSessionShell == true
            guard isRoot else { continue }
            let all = tree.descendants(of: process)
            let members = all.filter { $0.name != Ancestry.claudeName }
            // Such as `tmux`: to kill it ends the sessions in it, whoever started it.
            guard members.count == all.count else { continue }
            let finding: Finding? = if let owner {
                owned(process, members, input.sessions.state(of: owner, running: running), input, limits)
            } else {
                unowned(process, members, input, limits)
            }
            guard let finding else { continue }
            found.append(finding)
            covered.formUnion(members.map(\.identity))
        }
        return found.sorted {
            ($0.notable ? 1 : 0, $0.memoryBytes ?? 0, $1.key) > ($1.notable ? 1 : 0, $1.memoryBytes ?? 0, $0.key)
        }
    }

    // MARK: Simulators

    private static func simulators(
        _ input: FactInput, _ limits: FindingLimits, _ tree: Tree, _ running: Set<ProcessIdentity>
    ) -> [Finding] {
        input.simulators.map { device in
            let use = input.simulatorUses[device.udid] ?? SimulatorTracker.Use()
            let owner = input.sessions.state(of: use.owner, running: running)
            let booted = date(device.launchd)
            let members = input.processes.first { $0.identity == device.launchd }.map { tree.descendants(of: $0) } ?? []
            let bytes = memory(members)
            let cpu = members.compactMap(\.cpuPercent).reduce(0, +)
            let young = input.awake.seconds(from: booted, to: input.now) / 60 < limits.youngMinutes
            let idle = use.lastUse.map { input.awake.idleSeconds(since: $0, now: input.now) / 60 }
            var ended = false
            if case .ended = owner { ended = true }
            // Another session or the person may use what an ended session booted.
            let unneeded = idle.map { $0 >= limits.idleMinutes } ?? ended
            let notable = !young && ((shortage(input) && unneeded) || (idle ?? 0) >= limits.unusedHours * 60)
            let last = use.lastUse.map { "last command to it \(clock($0, now: input.now))" + (use.lastPeer.map { " (\($0))" } ?? "") + sleepNote($0, input) }
                ?? "last use unknown"
            return Finding(
                key: "sim-\(device.udid.prefix(4))", subject: "simulator \(device.displayName) \(device.udid)", kind: .simulator,
                text: "iOS simulator \"\(clean(device.displayName))\" \(device.udid), \(ByteText.size(bytes)), "
                    + "booted \(clock(booted, now: input.now)), \(last), its processes use \(Int(cpu.rounded()))% of one core.",
                owner: owner, memoryBytes: bytes, lastUse: use.lastUse, target: .simulator(device),
                action: .stop(.simulator(device)), notable: notable
            )
        }
    }

    // MARK: The queue of heavy commands

    /// Two sessions wait long for the same run of one repository: they may share it.
    private static func queues(_ input: FactInput, _ limits: FindingLimits) -> [Finding] {
        input.queues.compactMap { queue in
            guard let pair = HeavyQueue.jointPair(queue.waiting), queue.mergesCleanly == true,
                  let wait = queue.expectedWaitSeconds, wait / 60 >= limits.jointRunMinutes else { return nil }
            return Finding(
                key: "queue-\(queue.pool)", subject: "queue \(queue.pool)", kind: .queue,
                text: "long queue \(queue.pool): two runs of one repository wait, \(clean(pair.0.branch!)) and \(clean(pair.1.branch!)); "
                    + "see the queue line.",
                owner: pair.0.owner, target: pair.0.process.flatMap { first in pair.1.process.map { .jointRun(first, $0) } }, notable: true
            )
        }
    }

    // MARK: Heatwave's own problems

    private static func problems(_ input: FactInput, _ running: Set<ProcessIdentity>) -> [Finding] {
        input.problems.filter { $0.kind != .heat }.map { problem in
            let identity = problem.subject ?? problem.culprit?.identity
            let owner = input.sessions.state(of: identity.flatMap { input.owners[$0] }, running: running)
            let isUntold = input.untoldProblems.contains(problem.key)
            let age = identity.map { ", running \(span(input.awake.seconds(from: date($0), to: input.now) / 60))" } ?? ""
            return Finding(
                key: "\(problem.kind.rawValue)-\(identity?.pid ?? 0)", subject: problem.title, kind: .problem,
                text: "\(clean(problem.title)); \(clean(problem.detail))"
                    + (isUntold ? "\(age). Heatwave could not tell the user: its notifications are off." : ". Heatwave already told the user."),
                owner: owner, target: identity.map { .process($0) }, action: problem.action, notable: true, isUntold: isUntold
            )
        }
    }

    // MARK: Processes of a session

    private static func owned(
        _ process: ProcessSample, _ members: [ProcessSample], _ owner: Finding.Owner,
        _ input: FactInput, _ limits: FindingLimits
    ) -> Finding? {
        let started = date(process.identity)
        let age = input.awake.seconds(from: started, to: input.now) / 60
        let details = input.details[process.identity]
        let ports = Set(members.flatMap { input.details[$0.identity]?.ports ?? [] }).sorted()
        let command = details?.command ?? process.name
        let bytes = memory(members)
        let name = subject(process, details)
        let idle = idleMinutes(members.map(\.identity), input)
        let lastCPU = lastActivity(members, input)

        if case .ended = owner {
            guard age >= limits.youngMinutes else { return nil }
            return Finding(
                key: "left-\(process.pid)", subject: name, kind: .forgotten,
                text: "PID \(process.pid) \"\(clean(command))\"\(place(details)), \(ByteText.size(bytes)), running \(span(age)), "
                    + "\(lastCPU). Its owner session has ended.",
                owner: owner, memoryBytes: bytes, lastUse: lastCPUUse(members, input), target: .process(process.identity),
                action: .kill(process.identity, name: process.name),
                notable: bytes >= limits.minMemoryBytes && (shortage(input) || idle >= limits.unusedHours * 60)
            )
        }
        if !ports.isEmpty {
            let list = ports.map { ":\($0)" }.joined(separator: " ")
            return Finding(
                key: "server-\(ports[0])", subject: name, kind: .server,
                text: "server \(list), PID \(process.pid) \"\(clean(command))\"\(place(details)), \(ByteText.size(bytes)), "
                    + "running \(span(age)), \(lastCPU), last request unknown.",
                owner: owner, memoryBytes: bytes, lastUse: lastCPUUse(members, input), target: .process(process.identity),
                action: .kill(process.identity, name: process.name), notable: idle >= limits.unusedHours * 60
            )
        }
        // Its session is not known, so nobody can be asked: like a process without an owner.
        if owner == .unknown, idle >= limits.unusedHours * 60, bytes >= limits.minMemoryBytes {
            return Finding(
                key: "unused-\(process.pid)", subject: name, kind: .unused,
                text: "PID \(process.pid) \"\(clean(command))\"\(place(details)), \(ByteText.size(bytes)), running \(span(age)), \(lastCPU).",
                owner: owner, memoryBytes: bytes, lastUse: lastCPUUse(members, input), target: .process(process.identity),
                action: .kill(process.identity, name: process.name), notable: true
            )
        }
        // Hung: no CPU in the whole tree, and far longer than this command usually runs.
        guard details?.isSessionCommand == true, idle >= limits.hungMinutes, let usual = input.commands.usualSeconds(command),
              age * 60 >= usual * limits.hungFactor else { return nil }
        return Finding(
            key: "hung-\(process.pid)", subject: name, kind: .hung,
            text: "PID \(process.pid) \"\(clean(command))\"\(place(details)), \(ByteText.size(bytes)), running \(span(age)), "
                + "\(lastCPU), usual run \(span(usual / 60)).",
            owner: owner, memoryBytes: bytes, lastUse: lastCPUUse(members, input), target: .process(process.identity),
            action: .kill(process.identity, name: process.name), notable: true
        )
    }

    // MARK: Processes of nobody

    private static func unowned(
        _ process: ProcessSample, _ members: [ProcessSample], _ input: FactInput, _ limits: FindingLimits
    ) -> Finding? {
        let own = memory([process])
        let isMachine = process.name == virtualMachineName
        guard own >= limits.minMemoryBytes else { return nil }
        let idle = idleMinutes([process.identity], input)
        let unused = idle >= limits.unusedHours * 60
        guard isMachine || unused else { return nil }
        let details = input.details[process.identity]
        let started = date(process.identity)
        let app = details?.app
        let limit = idleLimit(isMachine ? .virtualMachine : .unused, input, limits)
        let canQuit = app.map { !$0.holdsWork && idleMinutes($0.parts, input) >= limit } ?? false
        guard app == nil || canQuit || isMachine else { return nil }
        let action: Problem.Action? = if let app { canQuit ? .quit(app.process.identity, name: app.process.name) : nil }
            else { .kill(process.identity, name: process.name) }
        let appName = app.map { clean($0.process.name) }
        let what = isMachine
            ? "virtual machine\(appName.map { " of \($0)" } ?? "")"
            : "\"\(clean(process.name))\"\(app?.process.identity == process.identity ? "" : appName.map { " of \($0)" } ?? "")"
        let noButton = canQuit ? "" : appName.map { " \($0) is in use, so there is no button." } ?? ""
        return Finding(
            key: isMachine ? "vm-\((app?.process.name ?? String(process.pid)).lowercased())" : "unused-\(process.pid)",
            // Without an app nothing tells two machines apart after a restart.
            subject: isMachine ? "virtual machine \(app?.process.name ?? "PID \(process.pid)")" : subject(process, details),
            kind: isMachine ? .virtualMachine : .unused,
            text: "\(what), PID \(process.pid), \(ByteText.size(own)), started \(clock(started, now: input.now)), "
                + lastActivity([process], input) + (isMachine ? ", what runs in it is unknown." : ".") + noButton,
            owner: .none, memoryBytes: own, lastUse: lastCPUUse([process], input), target: .process(process.identity), action: action,
            notable: !isMachine || idle >= limit
        )
    }

    // MARK: Use

    private static func idleLimit(_ kind: Finding.Kind, _ input: FactInput, _ limits: FindingLimits) -> Double {
        switch kind {
        case .hung: limits.hungMinutes
        case .simulator, .virtualMachine, .forgotten: shortage(input) ? min(limits.idleMinutes, limits.unusedHours * 60) : limits.unusedHours * 60
        default: limits.unusedHours * 60
        }
    }

    static func wasUsedAndIsIdleAgain(_ finding: Finding, since date: Date, _ input: FactInput, _ limits: FindingLimits) -> Bool {
        guard finding.notable, let use = finding.lastUse, use > date else { return false }
        return input.awake.idleSeconds(since: use, now: input.now) / 60 >= idleLimit(finding.kind, input, limits)
    }

    private static func lastCPUUse(_ members: [ProcessSample], _ input: FactInput) -> Date? {
        members.compactMap { input.activity[$0.identity]?.lastActive }.max()
    }

    // MARK: Text

    /// A process across restarts: what it runs and where.
    static func subject(_ process: ProcessSample, _ details: ProcessDetails?) -> String {
        (details?.command ?? process.name) + (details?.directory.map { " in \($0)" } ?? "")
    }

    private static func place(_ details: ProcessDetails?) -> String {
        details?.directory.map { ", in \(clean(($0 as NSString).lastPathComponent))" } ?? ""
    }

    private static func idleMinutes(_ members: [ProcessIdentity], _ input: FactInput) -> Double {
        members.map { member in
            input.activity[member].map { input.awake.idleSeconds(since: $0.idleSince, now: input.now) / 60 } ?? 0
        }.min() ?? 0
    }

    private static func lastActivity(_ members: [ProcessSample], _ input: FactInput) -> String {
        let all = members.compactMap { input.activity[$0.identity] }
        guard let since = all.map(\.since).min() else { return "CPU use unknown" }
        if let last = lastCPUUse(members, input) { return "last CPU use \(clock(last, now: input.now))" + sleepNote(last, input) }
        return "no CPU use since \(clock(since, now: input.now)), when Heatwave began to watch it" + sleepNote(since, input)
    }

    /// The reader of the snapshot computes with clock times, where a night looks idle.
    private static func sleepNote(_ start: Date, _ input: FactInput) -> String {
        let slept = input.awake.slept(from: start, to: input.now) / 60
        return slept >= 5 ? " (the Mac slept \(span(slept)) since then)" : ""
    }

    static func date(_ identity: ProcessIdentity) -> Date { Date(timeIntervalSince1970: Double(identity.startMicros) / 1e6) }

    /// "10 s", "42 min", "3 h 5 min", "11 days".
    static func span(_ minutes: Double) -> String {
        if minutes < 1 { return "\(Int((minutes * 60).rounded())) s" }
        if minutes < 60 { return "\(Int(minutes)) min" }
        if minutes < 48 * 60 { return "\(Int(minutes) / 60) h \(Int(minutes) % 60) min" }
        return "\(Int(minutes / 1440)) days"
    }

    /// "14:05" today, "Dec 23 14:05" before.
    static func clock(_ date: Date, now: Date, calendar: Calendar = .current) -> String {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.calendar = calendar
        format.timeZone = calendar.timeZone
        format.dateFormat = calendar.isDate(date, inSameDayAs: now) ? "HH:mm" : "MMM d HH:mm"
        return format.string(from: date)
    }

    static let textLimit = 140

    /// A name or a command line of another program as one short piece of text: it must
    /// not look like a line of the snapshot.
    static func clean(_ text: String) -> String {
        let flat = text.unicodeScalars.map { CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) ? " " : String($0) }
            .joined().replacingOccurrences(of: "\"", with: "'")
        let home = flat.replacingOccurrences(of: NSHomeDirectory(), with: "~")
        return home.count > textLimit ? home.prefix(textLimit) + "…" : home
    }
}
