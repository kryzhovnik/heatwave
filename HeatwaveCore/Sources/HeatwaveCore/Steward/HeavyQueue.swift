import Foundation

/// The machine-wide queue of heavy commands (`heavy`): who runs, who waits and how
/// long a run usually takes.
public struct HeavyQueue: Codable, Sendable, Equatable {
    public struct Job: Codable, Sendable, Equatable {
        public var pid: Int32
        public var process: ProcessIdentity?
        public var command: String
        /// Seconds since the job started to run or to wait.
        public var seconds: Double
        public var directory: String?
        public var branch: String?
        public var repository: String?
        public var owner: Finding.Owner
        /// The median of earlier runs in the same directory's repository or command.
        public var usualSeconds: Double?

        public init(
            pid: Int32, process: ProcessIdentity? = nil, command: String, seconds: Double, directory: String? = nil, branch: String? = nil,
            repository: String? = nil, owner: Finding.Owner = .unknown, usualSeconds: Double? = nil
        ) {
            self.pid = pid
            self.process = process
            self.command = command
            self.seconds = seconds
            self.directory = directory
            self.branch = branch
            self.repository = repository
            self.owner = owner
            self.usualSeconds = usualSeconds
        }

        func expectation(lateFactor: Double) -> String? {
            guard let usualSeconds else { return nil }
            let usual = FindingRules.span(usualSeconds / 60)
            if seconds > usualSeconds * lateFactor {
                return "It usually takes \(usual): ask the session to check it."
            }
            let left = usualSeconds - seconds
            return left >= 60 ? "Usually ends in about \(FindingRules.span(left / 60)). Nothing to do." : "Usually ends within a minute or so. Nothing to do."
        }
    }

    public var pool: String
    public var running: [Job]
    /// First in line first (by start).
    public var waiting: [Job]
    /// Whether the branches of the first two waiting jobs of one repository merge.
    public var mergesCleanly: Bool?

    public init(pool: String, running: [Job], waiting: [Job], mergesCleanly: Bool? = nil) {
        self.pool = pool
        self.running = running
        self.waiting = waiting
        self.mergesCleanly = mergesCleanly
    }

    /// Seconds until the last waiting job may start; nil when a duration is not known.
    public var expectedWaitSeconds: Double? {
        guard !waiting.isEmpty else { return 0 }
        var total = 0.0
        for job in running {
            guard let usual = job.usualSeconds else { return nil }
            total += max(0, usual - job.seconds)
        }
        total /= Double(max(running.count, 1))
        for job in waiting.dropLast() {
            guard let usual = job.usualSeconds else { return nil }
            total += usual / Double(max(running.count, 1))
        }
        return total
    }

    /// `slot 0: held by pid 53052 for 2s: sleep 6`.
    static func parseStatus(_ text: String) -> [(pid: Int32, seconds: Double, command: String)] {
        text.split(separator: "\n").compactMap { line in
            guard let held = line.range(of: ": held by pid ") else { return nil }
            let fields = line[held.upperBound...].split(separator: " ", maxSplits: 2)
            guard fields.count == 3, let pid = Int32(fields[0]), fields[1] == "for",
                  let colon = fields[2].range(of: ": ") else { return nil }
            return (pid, duration(fields[2][..<colon.lowerBound]), String(fields[2][colon.upperBound...]))
        }
    }

    /// "2s", "4m", "1m 5s", "1h2m".
    static func duration(_ text: Substring) -> Double {
        var total = 0.0
        var number = ""
        for character in text {
            if character.isNumber || character == "." { number.append(character); continue }
            let scale: Double? = switch character {
            case "h": 3600
            case "m": 60
            case "s": 1
            default: nil
            }
            if let scale { total += (Double(number) ?? 0) * scale; number = "" }
        }
        return total
    }

    /// The pool of a `heavy` process, from its arguments; nil for `--status`.
    static func pool(ofArguments arguments: [String]) -> (pool: String, command: String)? {
        let options = arguments.prefix { $0 != "--" }
        guard !options.contains("--status"), options.count < arguments.count,
              let index = options.firstIndex(of: "--pool"), index + 1 < options.endIndex else { return nil }
        return (options[index + 1], CommandLineText.text(Array(arguments[(options.count + 1)...])))
    }

    /// Median run time by `pool` + `directory` + command, from `log.jsonl`.
    static func usualSeconds(log: String) -> [String: Double] {
        struct Row: Decodable {
            var pool: String
            var command: String
            var cwd: String
            var ran_ms: Double
            var exit: Int?
        }
        var runs: [String: [Double]] = [:]
        for line in log.split(separator: "\n") {
            guard let row = try? JSONDecoder().decode(Row.self, from: Data(line.utf8)) else { continue }
            runs[key(pool: row.pool, command: CommandLineText.text(row.command)), default: []].append(row.ran_ms / 1000)
        }
        return runs.mapValues { $0.sorted()[$0.count / 2] }
    }

    /// The command without the checkout it runs in: `…/bin/heavy --when-free bin/rails test`.
    static func key(pool: String, command: String) -> String {
        pool + "|" + bareCommand(command)
    }

    private static func bareCommand(_ command: String) -> String {
        command.split(separator: " ").drop { $0.hasSuffix("bin/heavy") || $0 == "--when-free" }.joined(separator: " ")
    }

    /// For a notification, where a long command would hide the lines after it.
    static func shortCommand(_ command: String) -> String {
        let text = FindingRules.clean(bareCommand(command))
        return text.count > 60 ? text.prefix(60) + "…" : text
    }

    /// Assembles a pool from what the readers saw. `heavies`: the running `heavy` processes.
    static func assemble(
        pool: String, status: String, log: String, now: Date,
        heavies: [(process: ProcessSample, arguments: [String])],
        directory: (Int32) -> String?, owner: (ProcessSample) -> Finding.Owner, git: any GitReader
    ) -> HeavyQueue {
        let usual = usualSeconds(log: log)
        let held = parseStatus(status)
        func job(pid: Int32, seconds: Double, command: String, process: ProcessSample?) -> Job {
            Job(
                pid: pid, process: process?.identity, command: command, seconds: seconds, directory: directory(pid),
                owner: process.map(owner) ?? .unknown, usualSeconds: usual[key(pool: pool, command: command)]
            )
        }
        let running = held.map { slot in
            let heavy = heavies.first { $0.process.pid == slot.pid }
            let command = heavy.flatMap { Self.pool(ofArguments: $0.arguments)?.command } ?? CommandLineText.text(slot.command)
            return job(pid: slot.pid, seconds: slot.seconds, command: command, process: heavy?.process)
        }
        let holders = Set(held.map(\.pid))
        var waiting = heavies.filter { !holders.contains($0.process.pid) }
            .sorted { $0.process.startMicros < $1.process.startMicros }
            .compactMap { entry -> Job? in
                guard let parsed = Self.pool(ofArguments: entry.arguments), parsed.pool == pool else { return nil }
                let started = Date(timeIntervalSince1970: Double(entry.process.startMicros) / 1e6)
                return job(
                    pid: entry.process.pid, seconds: max(0, now.timeIntervalSince(started)),
                    command: parsed.command, process: entry.process
                )
            }
        var merges: Bool?
        // git runs only when two wait: a joint run is possible.
        if waiting.count >= 2 {
            for index in waiting.indices {
                guard let directory = waiting[index].directory else { continue }
                waiting[index].branch = git.branch(directory: directory)
                waiting[index].repository = git.repository(directory: directory)
            }
            if let pair = jointPair(waiting), let directory = pair.0.directory, let first = pair.0.branch, let second = pair.1.branch {
                merges = git.mergesCleanly(directory: directory, first, second)
            }
        }
        return HeavyQueue(pool: pool, running: running, waiting: waiting, mergesCleanly: merges)
    }

    /// The first two waiting runs of the same command in one repository on two branches.
    static func jointPair(_ waiting: [Job]) -> (Job, Job)? {
        for (index, first) in waiting.enumerated() {
            guard let repository = first.repository, first.branch != nil else { continue }
            if let second = waiting[(index + 1)...].first(where: {
                $0.repository == repository && $0.branch != nil && $0.branch != first.branch
                    && key(pool: "", command: $0.command) == key(pool: "", command: first.command)
            }) { return (first, second) }
        }
        return nil
    }
}
