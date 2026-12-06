import Foundation

/// The platform readers behind protocols, so the history and the rules are tested
/// with recorded or hand-built data. `System*` types are the real ones.

public protocol LibprocReader: Sendable {
    /// Every process: pid, ppid, uid, name and start time for all; CPU time and
    /// footprint only for processes `proc_pid_rusage` may read (the user's own).
    func readProcesses() -> [ProcessReading]
    /// The process's argv (`KERN_PROCARGS2`); nil when unreadable.
    func arguments(pid: Int32) -> [String]?
    /// Direct children (`proc_listchildpids`).
    func childPIDs(of pid: Int32) -> [Int32]
}

public protocol PsReader: Sendable {
    func read() throws -> [PsRow]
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
