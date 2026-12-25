import Foundation

/// Walks the parents of a process that may live for a second only.
public enum Ancestry {
    /// The nearest `claude` process above a pid, or the session its environment names.
    public struct Caller: Sendable, Equatable {
        public var claudePID: Int32?
        public var sessionID: String?

        public init(claudePID: Int32? = nil, sessionID: String? = nil) {
            self.claudePID = claudePID
            self.sessionID = sessionID
        }
    }

    public static let claudeName = "claude"

    /// Nil when neither the parents nor an environment name a session.
    public static func caller(of pid: Int32, details: any ProcessDetailReader) -> Caller? {
        var current = pid
        var sessionID: String?
        for _ in 0..<40 where current > 1 {
            if details.name(pid: current) == claudeName { return Caller(claudePID: current, sessionID: sessionID) }
            if sessionID == nil { sessionID = details.claudeSessionID(pid: current) }
            guard let parent = details.parent(pid: current), parent != current else { break }
            current = parent
        }
        return sessionID.map { Caller(sessionID: $0) }
    }
}

/// Remembers which Claude session started each process. The answer is found while the
/// process is young and kept: later its parent may exit and leave it to launchd.
public struct OwnerTracker: Sendable {
    public private(set) var owners: [ProcessIdentity: ProcessOwner] = [:]
    /// The processes of the previous update by pid: the parent of a new process may
    /// have exited since.
    private var known: [Int32: ProcessIdentity] = [:]

    public init() {}

    /// `ignoring`: the `claude` processes Heatwave started itself.
    public mutating func update(
        _ processes: [ProcessSample], details: any ProcessDetailReader, ignoring: Set<Int32> = [], userID: UInt32
    ) {
        var current: [Int32: ProcessIdentity] = [:]
        current.reserveCapacity(processes.count)
        for process in processes { current[process.pid] = process.identity }
        // Parents before children: a new parent must have its owner first.
        let new = processes.filter { known[$0.pid] != $0.identity }.sorted { $0.startMicros < $1.startMicros }
        for process in new {
            if process.name == Ancestry.claudeName {
                guard !ignoring.contains(process.pid) else { continue }
                owners[process.identity] = ProcessOwner(claude: process.identity, sessionID: nil, evidence: .ancestry)
                continue
            }
            if let parent = current[process.ppid] ?? known[process.ppid], parent.startMicros <= process.startMicros,
               let owner = owners[parent] {
                owners[process.identity] = owner
            } else if process.uid == userID, !Self.isApp(process), let id = details.claudeSessionID(pid: process.pid) {
                owners[process.identity] = ProcessOwner(claude: nil, sessionID: id, evidence: .environment)
            }
        }
        for (pid, identity) in known where current[pid] != identity { owners[identity] = nil }
        known = current
    }

    /// An app that a session opened (`open -a`) carries the session's environment, but it
    /// belongs to the user.
    static func isApp(_ process: ProcessSample) -> Bool { process.path?.contains(".app/Contents/") == true }

    public func identity(pid: Int32) -> ProcessIdentity? { known[pid] }

    /// The owner of a caller that the log follower resolved.
    public func owner(of caller: Ancestry.Caller) -> ProcessOwner? {
        if let pid = caller.claudePID, let claude = known[pid] {
            return ProcessOwner(claude: claude, sessionID: nil, evidence: .ancestry)
        }
        return caller.sessionID.map { ProcessOwner(claude: nil, sessionID: $0, evidence: .environment) }
    }
}

/// The sessions of this Mac and the last known names of the ended ones.
public struct SessionBook: Sendable, Equatable {
    public private(set) var live: [ClaudeSession] = []
    private var byProcess: [ProcessIdentity: ClaudeSession] = [:]
    private var byID: [String: ClaudeSession] = [:]

    public init() {}

    /// `identity` gives the running process of a pid.
    public mutating func update(_ sessions: [ClaudeSession], identity: (Int32) -> ProcessIdentity?) {
        live = sessions.filter { $0.pid != nil }
        for session in sessions {
            byID[session.id] = session
            if let pid = session.pid, let process = identity(pid) { byProcess[process] = session }
        }
    }

    /// `running`: the processes of the latest sample.
    public func state(of owner: ProcessOwner?, running: Set<ProcessIdentity>) -> Finding.Owner {
        guard let owner else { return .unknown }
        let known = owner.claude.flatMap { byProcess[$0] } ?? owner.sessionID.flatMap { byID[$0] }
        // A session resumed in a new process keeps its ID.
        if let id = known?.id ?? owner.sessionID, let session = live.first(where: { $0.id == id }) {
            return .session(session)
        }
        if let claude = owner.claude {
            // Runs, but Claude Code does not list it (yet).
            return running.contains(claude) ? .unknown : .ended(known?.name ?? "a session that ended")
        }
        return known.map { .ended($0.name) } ?? .ended("session \(owner.sessionID?.prefix(8) ?? "")")
    }
}
