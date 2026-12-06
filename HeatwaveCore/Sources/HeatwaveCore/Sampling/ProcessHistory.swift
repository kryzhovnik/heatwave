import Foundation

/// Turns readings (cumulative counters) into snapshots (rates) and keeps the
/// snapshots of the last `windowSeconds`, the longest window a rule looks at.
///
/// CPU of a process is the delta of its cumulative CPU time between two samples,
/// divided by the wall time between them: percent of one core. A process seen for
/// the first time (or again after a gap) is credited with its whole cumulative CPU
/// spread over its lifetime. Identity is (pid, start time), so a reused PID is a new
/// process.
public struct ProcessHistory: Sendable {
    public let windowSeconds: Double
    /// Oldest first.
    public private(set) var snapshots: [Snapshot] = []

    private struct Counter: Sendable {
        var cpuNanos: UInt64
        var time: Double
    }

    private var counters: [ProcessIdentity: Counter] = [:]
    private var lastHost: HostCPUTicks?

    public init(windowSeconds: Double) {
        self.windowSeconds = windowSeconds
    }

    public var latest: Snapshot? { snapshots.last }

    /// CPU of one reading at `time` without recording it.
    public func cpuPercent(of reading: ProcessReading, at time: Double) -> Double? {
        guard let cpu = reading.cpuNanos else { return nil }
        if let previous = counters[reading.identity], cpu >= previous.cpuNanos, time > previous.time {
            return Double(cpu - previous.cpuNanos) / ((time - previous.time) * 1e9) * 100
        }
        guard let lifetime = reading.lifetimeNanos, lifetime > 0 else { return nil }
        return Double(cpu) / Double(lifetime) * 100
    }

    /// All cores together since the last recorded host reading, percent of one core.
    public func totalCPUPercent(of host: HostCPUTicks?) -> Double? {
        guard let host, let previous = lastHost,
              host.total > previous.total, host.busy >= previous.busy else { return nil }
        let busy = Double(host.busy - previous.busy) / Double(host.total - previous.total)
        return busy * Double(host.cpuCount) * 100
    }

    /// Computes the snapshot for these readings, appends it and drops snapshots older
    /// than the window.
    @discardableResult
    public mutating func record(
        _ readings: [ProcessReading], host: HostCPUTicks?, memory: MemoryTotals,
        thermal: ThermalState, psRan: Bool, time: Double, date: Date
    ) -> Snapshot {
        let processes = readings.map { reading in
            ProcessSample(
                pid: reading.pid, ppid: reading.ppid, uid: reading.uid, name: reading.name,
                path: reading.path, startMicros: reading.startMicros,
                cpuPercent: cpuPercent(of: reading, at: time),
                memoryBytes: reading.memoryBytes, cpuSource: reading.cpuSource
            )
        }
        let snapshot = Snapshot(
            time: time, date: date, processes: processes,
            totalCPUPercent: totalCPUPercent(of: host),
            cpuCount: host?.cpuCount ?? lastHost?.cpuCount ?? 0,
            memory: memory, thermal: thermal, psRan: psRan
        )

        // Keep counters only for processes seen now: one that drops out (exited, or
        // ps stopped running) gets the first-seen credit when it comes back.
        var next: [ProcessIdentity: Counter] = [:]
        for reading in readings {
            if let cpu = reading.cpuNanos { next[reading.identity] = Counter(cpuNanos: cpu, time: time) }
        }
        counters = next
        if let host { lastHost = host }

        snapshots.append(snapshot)
        let cutoff = time - windowSeconds
        if let keep = snapshots.firstIndex(where: { $0.time >= cutoff }), keep > 0 {
            snapshots.removeFirst(keep)
        }
        return snapshot
    }
}
