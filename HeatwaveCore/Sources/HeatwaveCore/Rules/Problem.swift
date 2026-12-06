import Foundation

/// Severity of a problem and of the menu bar item.
public enum Level: Int, Comparable, CaseIterable, Codable, Sendable {
    case normal, warning, critical

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// Something wrong with the Mac that a rule found, with at most one action.
public struct Problem: Equatable, Sendable, Identifiable {
    public enum Kind: String, Codable, Sendable {
        case heat, heavy
    }

    /// Stable for one episode of the problem: `heat`, `heavy:<pid>:<start>`.
    /// The notifier posts once per key and withdraws when the key disappears.
    public var key: String
    public var kind: Kind
    public var level: Level
    /// Notification title, e.g. "Thermal state: Serious", "Heavy process: esbuild".
    public var title: String
    /// Notification body, e.g. "Top process: esbuild · 86% CPU".
    public var detail: String
    /// The process the problem is about (heavy) or the top CPU process (heat).
    public var culprit: Culprit?
    /// Nil when there is nothing the user can do (the culprit is not their process).
    public var action: Action?

    public var id: String { key }

    public init(
        key: String, kind: Kind, level: Level, title: String, detail: String,
        culprit: Culprit? = nil, action: Action? = nil
    ) {
        self.key = key
        self.kind = kind
        self.level = level
        self.title = title
        self.detail = detail
        self.culprit = culprit
        self.action = action
    }

    public struct Culprit: Equatable, Sendable {
        public var identity: ProcessIdentity
        public var name: String
        /// Percent of one core at the latest reading.
        public var cpuPercent: Double

        public init(identity: ProcessIdentity, name: String, cpuPercent: Double) {
            self.identity = identity
            self.name = name
            self.cpuPercent = cpuPercent
        }
    }

    public enum Action: Equatable, Sendable {
        /// Kill the process; the executor re-checks pid and start time first.
        case kill(ProcessIdentity, name: String)

        /// Short, for a notification button and a tooltip: "Kill esbuild".
        public var title: String {
            switch self {
            case let .kill(_, name): "Kill \(name)"
            }
        }
    }
}

extension [Problem] {
    /// The level of the worst problem; normal when there is none.
    public var level: Level { map(\.level).max() ?? .normal }
}
