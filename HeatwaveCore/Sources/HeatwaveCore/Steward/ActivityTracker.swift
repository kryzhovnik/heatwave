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

        public var idleSince: Date { lastActive ?? since }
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
    /// The patterns below are slow on a long word, such as inline base64.
    static let readLimit = 2_000
    static let hidden = "***"
    private static let secretWords = [
        "secret", "token", "password", "passwd", "pwd", "api-?_?key", "auth", "credential", "private", "access-?_?key",
    ].joined(separator: "|")

    private static func pattern(_ text: String) -> NSRegularExpression {
        try! NSRegularExpression(pattern: text, options: .caseInsensitive)
    }

    private static let secretName = pattern("^[^\\s]*(?:\(secretWords))[^\\s]*$")
    /// Applied to the whole line, so they also find secrets in the text of a `sh -c`.
    private static let hiding: [(NSRegularExpression, String)] = [
        // redis://user:pass@host
        (pattern("://[^/\\s@]+@"), "://\(hidden)@"),
        (pattern("(authorization[\"']?(?:=|:\\s*)[\"']?)(?:(?:bearer|basic|digest|token|negotiate)\\s+)?[^\\s\"']+"), "$1\(hidden)"),
        (pattern("\\b(bearer)\\s+[^\\s\"']+"), "$1 \(hidden)"),
        (pattern("([\\w-]{0,100}(?:\(secretWords))[\\w-]{0,100}[\"']?(?:=|:\\s*))(?:\"[^\"]*(?:\"|$)|'[^']*(?:'|$)|[^\\s\"'&;]+)"), "$1\(hidden)"),
        (pattern("((?:^|\\s)--?[\\w-]{0,100}(?:\(secretWords))[\\w-]{0,100}\\s+)[^-\\s]\\S*"), "$1\(hidden)"),
    ]

    /// Drops the word at the cut: the start of a secret may no longer look like one, such
    /// as `://user:pass` without its `@`.
    private static func cut(_ text: String) -> String {
        guard text.utf8.count > readLimit else { return text }
        let start = text.prefix(readLimit)
        return start[..<(start.lastIndex(where: \.isWhitespace) ?? start.startIndex)] + " …"
    }

    public static func text(_ arguments: [String]) -> String {
        // Values with spaces are whole only here, before the arguments are joined.
        var hideNext = false
        let words = arguments.prefix(readLimit).map { argument -> String in
            let argument = cut(argument)
            let isFlag = argument.hasPrefix("-")
            defer { hideNext = isFlag && !argument.contains("=") && matches(secretName, argument) }
            if hideNext, !isFlag { return hidden }
            if let equals = argument.firstIndex(of: "="), matches(secretName, String(argument[..<equals])) {
                return argument[...equals] + hidden
            }
            return argument
        }
        return text(words.joined(separator: " "))
    }

    /// For a command that is known only as one string, such as a line of a log.
    public static func text(_ commandLine: String) -> String {
        var line = cut(commandLine).split(separator: " ").joined(separator: " ")
        for (pattern, template) in hiding {
            line = pattern.stringByReplacingMatches(in: line, range: NSRange(line.startIndex..., in: line), withTemplate: template)
        }
        return String(line.prefix(limit))
    }

    private static func matches(_ pattern: NSRegularExpression, _ text: String) -> Bool {
        pattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }
}
