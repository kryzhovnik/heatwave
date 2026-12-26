import Foundation

/// A Claude Code session of this Mac, as `claude agents --json` lists it. Its name
/// changes while it runs, so a snapshot always reads it again.
public struct ClaudeSession: Codable, Sendable, Equatable {
    /// The session ID, which stays when the session is resumed in another process.
    public var id: String
    /// Nil for a background session that is not running.
    public var pid: Int32?
    public var name: String
    public var cwd: String?
    /// "busy", "idle", "blocked"...: as Claude Code says it.
    public var status: String?

    public init(id: String, pid: Int32?, name: String, cwd: String? = nil, status: String? = nil) {
        self.id = id
        self.pid = pid
        self.name = name
        self.cwd = cwd
        self.status = status
    }

    /// Parses `claude agents --json`; nil when it is not the expected list.
    public static func parse(_ data: Data) -> [ClaudeSession]? {
        struct Row: Decodable {
            var pid: Int32?
            var cwd: String?
            var sessionId: String?
            var name: String?
            var status: String?
            var state: String?
        }
        guard let rows = try? JSONDecoder().decode([Row].self, from: data) else { return nil }
        return rows.compactMap { row in
            guard let id = row.sessionId else { return nil }
            return ClaudeSession(
                id: id, pid: row.pid, name: row.name ?? "session \(id.prefix(8))", cwd: row.cwd,
                status: row.status ?? row.state
            )
        }
    }
}

public struct ProcessOwner: Codable, Sendable, Equatable {
    /// The session's `claude` process, above this one; nil when only the environment
    /// names the session (`CLAUDE_CODE_SESSION_ID`, which a detached process keeps).
    public var claude: ProcessIdentity?
    public var sessionID: String?

    public init(claude: ProcessIdentity?, sessionID: String?) {
        self.claude = claude
        self.sessionID = sessionID
    }
}

/// `kern.memorystatus_vm_pressure_level`: 1, 2 or 4.
public enum MemoryPressure: String, Codable, Sendable, Comparable, CaseIterable {
    case normal, warning, critical

    public init?(level: Int32) {
        switch level {
        case 1: self = .normal
        case 2: self = .warning
        case 4: self = .critical
        default: return nil
        }
    }

    private var rank: Int { Self.allCases.firstIndex(of: self)! }
    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rank < rhs.rank }
}

public struct SwapUse: Codable, Sendable, Equatable {
    public var usedBytes: UInt64
    public var totalBytes: UInt64

    public init(usedBytes: UInt64, totalBytes: UInt64) {
        self.usedBytes = usedBytes
        self.totalBytes = totalBytes
    }
}

/// One thing the steward may act on, found by a rule.
public struct Finding: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable {
        case simulator, forgotten, unused, hung, virtualMachine, server, problem, queue
    }

    public enum Owner: Codable, Sendable, Equatable {
        case session(ClaudeSession)
        /// The session ended; its last known name.
        case ended(String)
        /// Started by the user or the system.
        case none
        case unknown
    }

    /// What must disappear for the resource to be released.
    public enum Target: Codable, Sendable, Equatable {
        case process(ProcessIdentity)
        case simulator(SimDevice)
        /// Two waiting `heavy` commands that could be one run.
        case jointRun(ProcessIdentity, ProcessIdentity)
    }

    /// Names the finding in questions and in the journal; no age or number that changes.
    public var key: String
    /// The same thing after a restart (no pid): what a user rule names.
    public var subject: String
    public var kind: Kind
    /// The facts, one line, for the snapshot.
    public var text: String
    public var owner: Owner
    public var memoryBytes: UInt64?
    /// When the resource was last used; nil is unknown.
    public var lastUse: Date?
    public var target: Target?
    /// The safe action Heatwave can offer the user.
    public var action: Problem.Action?
    /// Worth a wake of its own.
    public var notable: Bool
    /// Optional, because older decisions on disk lack it.
    public var isUntold: Bool?

    var userKnows: Bool { kind == .problem && isUntold != true }

    public init(
        key: String, subject: String, kind: Kind, text: String, owner: Owner, memoryBytes: UInt64? = nil,
        lastUse: Date? = nil, target: Target? = nil, action: Problem.Action? = nil, notable: Bool,
        isUntold: Bool? = nil
    ) {
        self.key = key
        self.subject = subject
        self.kind = kind
        self.text = text
        self.owner = owner
        self.memoryBytes = memoryBytes
        self.lastUse = lastUse
        self.target = target
        self.action = action
        self.notable = notable
        self.isUntold = isUntold
    }
}
