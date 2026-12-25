import Foundation

/// When each process last used CPU, as far as Heatwave watched it.
public struct ActivityTracker: Sendable {
    public struct Activity: Sendable, Equatable {
        /// Since when Heatwave watches the process.
        public var since: Date
        /// The last check with CPU above the limit; nil when there was none.
        public var lastActive: Date?

        public init(since: Date, lastActive: Date?) {
            self.since = since
            self.lastActive = lastActive
        }

        /// How long the process did nothing, at least.
        public func idleSeconds(now: Date) -> Double { now.timeIntervalSince(lastActive ?? since) }
    }

    public private(set) var activity: [ProcessIdentity: Activity] = [:]
    private var counters: [ProcessIdentity: (cpuSeconds: Double, time: Double)] = [:]

    public init() {}

    /// Call every `check_seconds`; `cpuSeconds` may be missing between two reads of a
    /// quiet process, and the next one covers the gap.
    public mutating func update(_ snapshot: Snapshot, idlePercent: Double) {
        var next: [ProcessIdentity: Activity] = [:]
        var nextCounters: [ProcessIdentity: (cpuSeconds: Double, time: Double)] = [:]
        for process in snapshot.processes {
            let identity = process.identity
            var entry = activity[identity] ?? Activity(since: snapshot.date, lastActive: nil)
            if let cpu = process.cpuSeconds {
                if let before = counters[identity], snapshot.time > before.time,
                   (cpu - before.cpuSeconds) / (snapshot.time - before.time) * 100 >= idlePercent {
                    entry.lastActive = snapshot.date
                }
                nextCounters[identity] = (cpu, snapshot.time)
            } else {
                nextCounters[identity] = counters[identity]
            }
            next[identity] = entry
        }
        activity = next
        counters = nextCounters
    }
}

/// How long commands of the sessions usually run, to tell a hung one from a slow one.
public struct CommandHistory: Codable, Sendable, Equatable {
    /// The last durations of a command line, seconds.
    private var durations: [String: [Double]] = [:]
    private var order: [String] = []

    static let commandLimit = 300
    static let durationLimit = 9

    public init() {}

    public mutating func record(_ command: String, seconds: Double) {
        if durations[command] == nil { order.append(command) }
        durations[command, default: []].append(seconds)
        if durations[command]!.count > Self.durationLimit { durations[command]!.removeFirst() }
        if order.count > Self.commandLimit { durations[order.removeFirst()] = nil }
    }

    /// The median; nil before two runs.
    public func usualSeconds(_ command: String) -> Double? {
        guard let runs = durations[command], runs.count >= 2 else { return nil }
        return runs.sorted()[runs.count / 2]
    }
}

/// A command line as text for the model and for files: without the values that look
/// like secrets, which programs often get as arguments.
public enum CommandLineText {
    static let limit = 400
    static let hidden = "***"
    private static let secretWords = ["secret", "token", "password", "passwd", "pwd", "apikey", "api-key", "api_key", "auth", "credential", "private", "access-key", "access_key"]

    public static func text(_ arguments: [String]) -> String {
        var hideNext = false
        let words = arguments.map { argument -> String in
            let isFlag = argument.hasPrefix("-")
            defer { hideNext = isFlag && !argument.contains("=") && isSecret(argument) }
            if hideNext, !isFlag { return hidden }
            if let equals = argument.firstIndex(of: "="), isSecret(String(argument[..<equals])) {
                return argument[...equals] + hidden
            }
            return withoutUserInfo(argument)
        }
        return String(words.joined(separator: " ").split(separator: " ").joined(separator: " ").prefix(limit))
    }

    private static func isSecret(_ name: String) -> Bool {
        let name = name.lowercased()
        return secretWords.contains { name.contains($0) }
    }

    /// `redis://user:pass@host` without `user:pass`; also inside a longer argument.
    private static func withoutUserInfo(_ text: String) -> String {
        text.replacing(#/:\/\/[^\/\s@]+@/#, with: "://\(hidden)@")
    }
}
