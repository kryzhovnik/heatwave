import Foundation

/// The platform readers behind protocols, so the history and the rules are tested
/// with recorded or hand-built data. `System*` types are the real ones.

public protocol LibprocReader: Sendable {
    /// Every process: pid, ppid, uid, name and start time for all; CPU time and
    /// footprint only for processes `proc_pid_rusage` may read (the user's own).
    func readProcesses() -> [ProcessReading]
    /// The same readings for the direct children of these pids only (the fast poll
    /// of a simulator's children).
    func readChildren(of parents: Set<Int32>) -> [ProcessReading]
    /// The process's argv (`KERN_PROCARGS2`); nil when unreadable.
    func arguments(pid: Int32) -> [String]?
}

public protocol PsReader: Sendable {
    /// The processes whose effective user is one of `users`.
    func read(users: Set<UInt32>) throws -> [PsRow]
}

public protocol HostCPUReader: Sendable {
    func read() -> HostCPUTicks?
}

public protocol MemoryReader: Sendable {
    func read() -> MemoryTotals
}

public protocol ThermalReader: Sendable {
    func read() -> ThermalState
}

public protocol SimulatorReader: Sendable {
    /// Device names by UDID (`xcrun simctl list -j devices`); empty on failure.
    func deviceNames() -> [String: String]
}
