import Foundation

/// Severity of a problem and of the menu bar item.
public enum Level: Int, Comparable, CaseIterable, Codable, Sendable {
    case normal, warning, critical

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// Something wrong with the Mac that a rule found, with at most one action.
public struct Problem: Equatable, Sendable, Identifiable {
    public enum Kind: String, Codable, Sendable {
        case heat, heavy, loop
    }

    /// Stable for one episode of the problem: `heat`, `heavy:<pid>:<start>`,
    /// `loop:<parent pid>:<parent start>:<executable>`.
    /// The notifier posts once per key and withdraws when the key disappears.
    public var key: String
    public var kind: Kind
    public var level: Level
    /// Notification title, e.g. "Mac is hot and slowed down", "Heavy process: esbuild".
    public var title: String
    /// The facts, e.g. "esbuild: 86% CPU, started 5 min ago".
    public var detail: String
    /// What the user can do about it, when the button alone does not say it.
    public var advice: String?
    /// The process the problem is about (heavy), the cause, for a
    /// session its `claude` (heat), or the
    /// newest process of a crash loop with the CPU of the whole loop (loop).
    public var culprit: Culprit?
    /// Nil when there is nothing the user can do (the culprit is not their process).
    public var action: Action?
    /// The process whose exit ends the problem at once, without the hold of
    /// `episode.clear_seconds`: the heavy process, the crash loop's respawner. Nil
    /// for heat.
    public var subject: ProcessIdentity?

    public var id: String { key }

    /// Whether `key` is `pattern` or begins with `pattern:`, so debug arguments can
    /// name a problem whose pid they cannot know: `heavy` matches `heavy:42:42000`.
    public static func key(_ key: String, matches pattern: String) -> Bool {
        key == pattern || key.hasPrefix(pattern + ":")
    }

    public init(
        key: String, kind: Kind, level: Level, title: String, detail: String,
        advice: String? = nil, culprit: Culprit? = nil, action: Action? = nil, subject: ProcessIdentity? = nil
    ) {
        self.key = key
        self.kind = kind
        self.level = level
        self.title = title
        self.detail = detail
        self.advice = advice
        self.culprit = culprit
        self.action = action
        self.subject = subject
    }

    public struct Culprit: Equatable, Sendable {
        public var identity: ProcessIdentity
        public var name: String
        /// Percent of one core: at the latest reading, for heat while it ran.
        public var cpuPercent: Double
        /// What the session `identity` runs; nil when the culprit is no session.
        public var command: ProcessIdentity?

        public init(identity: ProcessIdentity, name: String, cpuPercent: Double, command: ProcessIdentity? = nil) {
            self.command = command
            self.identity = identity
            self.name = name
            self.cpuPercent = cpuPercent
        }
    }

    public enum Action: Equatable, Codable, Sendable {
        /// Kill the process; the executor re-checks pid and start time first.
        case kill(ProcessIdentity, name: String)
        /// Stop what keeps restarting a crash loop (killing the looping child is
        /// useless: the respawner starts it again).
        case stop(Respawner)
        /// Ask an app to quit, as its Quit command does; the app may ask to save.
        case quit(ProcessIdentity, name: String)

        /// For a tooltip: "Kill esbuild", "Shut down iPhone 18 Pro".
        public var title: String {
            switch self {
            case let .kill(_, name): "Kill \(name)"
            case let .stop(.simulator(device)): "Shut down \(device.displayName)"
            case let .quit(_, name): "Quit \(name)"
            }
        }

        /// Short, for a notification button: "Kill esbuild", "Shut Down".
        public var buttonTitle: String {
            switch self {
            case .kill, .quit: title
            case .stop(.simulator): "Shut Down"
            }
        }
    }

    /// A known respawner and how to stop it. v1 knows one: a simulator's
    /// `launchd_sim`, stopped by `xcrun simctl shutdown <udid>`.
    public enum Respawner: Equatable, Codable, Sendable {
        case simulator(SimDevice)
    }
}

extension [Problem] {
    /// The level of the worst problem; normal when there is none.
    public var level: Level { map(\.level).max() ?? .normal }

    /// Worst first; by key within a level, so the order is stable between ticks.
    public func worstFirst() -> [Problem] {
        sorted { ($0.level, $1.key) > ($1.level, $0.key) }
    }
}
