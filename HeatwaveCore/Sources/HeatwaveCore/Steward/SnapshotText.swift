import Foundation

/// What a session uses together: the menu's rows and the snapshot's session line.
public struct SessionUse: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var status: String?
    public var memoryBytes: UInt64
    /// Names of its simulators and ports of its servers.
    public var resources: [String]
    public var appWithoutTerminal: String?
    public var directory: String?

    public init(
        id: String, name: String, status: String?, memoryBytes: UInt64, resources: [String],
        appWithoutTerminal: String? = nil, directory: String? = nil
    ) {
        self.id = id
        self.name = name
        self.status = status
        self.memoryBytes = memoryBytes
        self.resources = resources
        self.appWithoutTerminal = appWithoutTerminal
        self.directory = directory
    }

    /// Largest first. A session's own `claude` counts.
    public static func all(_ input: FactInput, findings: [Finding]) -> [SessionUse] {
        let running = Set(input.processes.map(\.identity))
        var memory: [String: UInt64] = [:]
        for process in input.processes {
            guard let owner = input.owners[process.identity],
                  case let .session(session) = input.sessions.state(of: owner, running: running) else { continue }
            memory[session.id, default: 0] += process.memoryBytes ?? 0
        }
        var resources: [String: [String]] = [:]
        for finding in findings {
            guard case let .session(session) = finding.owner else { continue }
            if finding.kind == .simulator {
                memory[session.id, default: 0] += finding.memoryBytes ?? 0
                resources[session.id, default: []].append("simulator")
            } else if finding.kind == .server {
                resources[session.id, default: []].append(finding.key.replacingOccurrences(of: "server-", with: "server :"))
            }
        }
        let byPID = Dictionary(input.processes.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        return input.sessions.live.map {
            SessionUse(
                id: $0.id, name: $0.name, status: $0.status, memoryBytes: memory[$0.id] ?? 0, resources: resources[$0.id] ?? [],
                appWithoutTerminal: $0.pid.flatMap { Ancestry.appWithoutTerminal(of: $0, byPID) }, directory: $0.cwd
            )
        }.sorted { ($0.memoryBytes, $1.name) > ($1.memoryBytes, $0.name) }
    }

    func isNotable(minMemoryMB: Double) -> Bool {
        !resources.isEmpty || Double(memoryBytes) >= minMemoryMB * 1_048_576
    }
}

/// The snapshot as the steward reads it; the form of `cases/*.txt`.
public enum SnapshotText {
    static let findingLimit = 12

    public static func render(
        wake: String, input: FactInput, findings: [Finding], uses: [SessionUse], open: [String], rules: [String],
        journal: [String]?, newAgain: Set<String> = []
    ) -> String {
        var lines: [String] = []
        let swap = input.swap.map { "swap \(ByteText.size($0.usedBytes)) of \(ByteText.size($0.totalBytes))" } ?? "swap unknown"
        lines.append("wake: \(wake) \(FindingRules.clock(input.now, now: input.now)). pressure: \(input.pressure?.rawValue ?? "unknown"). "
            + "\(swap). thermal: \(input.thermal.rawValue).")
        if findings.isEmpty {
            lines.append("findings: none.")
        } else {
            lines.append("findings:")
            for finding in findings.prefix(findingLimit) {
                lines.append("- key \(finding.key): \(finding.text) owner: \(owner(finding.owner)).\(button(finding))"
                    + (newAgain.contains(finding.key) ? " You raised it before; it is new again." : ""))
            }
            if findings.count > findingLimit { lines.append("- and \(findings.count - findingLimit) smaller ones.") }
        }
        lines += input.queues.map { queue($0) }
        lines.append("sessions: " + (uses.isEmpty ? "none." : uses.map {
            "\"\(FindingRules.clean($0.name))\" \($0.status ?? "status unknown"), \(ByteText.size($0.memoryBytes))"
        }.joined(separator: "; ") + "."))
        lines.append("open: " + (open.isEmpty ? "none." : ""))
        lines += open.map { "- \($0)" }
        // Only for a new session: a running one remembers what it wrote.
        if let journal {
            lines.append("journal: " + (journal.isEmpty ? "empty." : ""))
            lines += journal.map { "- \($0)" }
        }
        lines.append("user_rules: " + (rules.isEmpty ? "none." : ""))
        lines += rules.map { "- \($0)" }
        return lines.joined(separator: "\n")
    }

    static func open(_ decision: StewardDecision, now: Date, questionMinutes: Double) -> String {
        let time = FindingRules.clock(decision.date, now: now)
        guard decision.kind == .ask else { return "\(decision.key): told the user at \(time)" }
        // Without a finding only its words say what it was about.
        let text = decision.finding == nil ? ": \"\(FindingRules.clean(decision.text))\"" : ""
        let deadline = FindingRules.clock(decision.date.addingTimeInterval(questionMinutes * 60), now: now)
        let answer = decision.replied.map { "it wrote back at \(FindingRules.clock($0, now: now))" } ?? "no answer yet, open until \(deadline)"
        return "\(decision.key): asked \"\(FindingRules.clean(decision.to ?? ""))\" at \(time), \(answer)\(text)"
    }

    /// The user reads the steward's text next to this button, so both must name one thing.
    private static func button(_ finding: Finding) -> String {
        if case .session = finding.owner { return "" }
        guard finding.kind != .problem, let action = finding.action else { return "" }
        return " button: \"\(FindingRules.clean(action.title))\"."
    }

    static func owner(_ owner: Finding.Owner) -> String {
        switch owner {
        case let .session(session): "\"\(FindingRules.clean(session.name))\" (\(session.status ?? "status unknown"))"
        case let .ended(name): "\"\(FindingRules.clean(name))\" (session ended)"
        case .none: "none (started by the user or the system)"
        case .unknown: "unknown"
        }
    }

    static func queue(_ queue: HeavyQueue) -> String {
        guard !queue.running.isEmpty || !queue.waiting.isEmpty else { return "queue \(queue.pool): free." }
        func text(_ job: HeavyQueue.Job) -> String {
            let place = job.directory.map { ($0 as NSString).lastPathComponent } ?? "directory unknown"
            let branch = job.branch.map { ", branch \($0)" } ?? ""
            return "\(owner(job.owner)), \(FindingRules.clean(place))\(branch), \"\(FindingRules.clean(job.command))\""
        }
        var line = "queue \(queue.pool): running " + queue.running.map {
            text($0) + " (\(FindingRules.span($0.seconds / 60)) of \($0.usualSeconds.map { "about " + FindingRules.span($0 / 60) } ?? "unknown"))"
        }.joined(separator: "; ") + "."
        guard !queue.waiting.isEmpty else { return line }
        line += " Waiting: " + queue.waiting.enumerated().map { "\($0 + 1)) \(text($1))" }.joined(separator: "; ") + "."
        line += " Expected wait of the last: \(queue.expectedWaitSeconds.map { FindingRules.span($0 / 60) } ?? "unknown")."
        if let pair = HeavyQueue.jointPair(queue.waiting), let merges = queue.mergesCleanly {
            line += " \(pair.0.branch!) and \(pair.1.branch!) \(merges ? "merge cleanly" : "do not merge cleanly")."
        }
        return line
    }
}
