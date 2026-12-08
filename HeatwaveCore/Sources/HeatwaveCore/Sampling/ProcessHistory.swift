import Foundation

/// Turns readings (cumulative counters) into snapshots (rates) and keeps the
/// snapshots of the last `windowSeconds`, the longest window a rule looks at.
///
/// CPU of a process is the delta of its cumulative CPU time between two samples
/// that have it, divided by the wall time between them: percent of one core. A tick
/// without CPU for a process still present (ps did not run) keeps its counter, so
/// the next ps run gives the delta over the whole gap. A process seen for the first
/// time is credited with its whole cumulative CPU spread over its lifetime. Identity
/// is (pid, start time), so a reused PID is a new process.
public struct ProcessHistory: Sendable {
    /// How far back snapshots are kept; follows the config (`SamplingParameters`).
    public var windowSeconds: Double
    /// Oldest first.
    public private(set) var snapshots: [Snapshot] = []
    /// For each of `snapshots`, its processes and exited processes that started after
    /// the earliest date of the snapshots kept when it was appended, in that order:
    /// the crash-loop rule looks only at processes started inside its period, which
    /// lies inside the kept snapshots, so it scans these short lists instead of every
    /// process of every snapshot. By age only, not by respawner: the config (and with
    /// it `loop.parents`) can change at any time.
    public private(set) var youngProcesses: [[ProcessSample]] = []
    /// The CPU readings of each process in the latest snapshot, oldest first, within
    /// the window. Ticks without CPU for the process (ps did not run) have no point.
    public private(set) var cpuSeries: [ProcessIdentity: [CPUPoint]] = [:]

    public struct CPUPoint: Sendable, Equatable {
        public var time: Double
        /// Percent of one core since the process's previous point.
        public var percent: Double

        public init(time: Double, percent: Double) {
            self.time = time
            self.percent = percent
        }
    }

    private struct Counter: Sendable {
        var cpuNanos: UInt64
        var time: Double
    }

    private var counters: [ProcessIdentity: Counter] = [:]
    private var lastHost: HostCPUTicks?

    public init(windowSeconds: Double) {
        self.windowSeconds = windowSeconds
    }

    /// A history of recorded snapshots (a fixture), as if they had been sampled.
    public init(windowSeconds: Double, snapshots: [Snapshot]) {
        self.windowSeconds = windowSeconds
        for snapshot in snapshots { append(snapshot) }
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
        thermal: ThermalState, psRan: Bool, time: Double, date: Date,
        simulators: [SimDevice] = [], exited: [ProcessSample] = []
    ) -> Snapshot {
        let processes = readings.map { reading in
            ProcessSample(
                pid: reading.pid, ppid: reading.ppid, uid: reading.uid, name: reading.name,
                path: reading.path, startMicros: reading.startMicros,
                cpuPercent: cpuPercent(of: reading, at: time), cpuSeconds: reading.cpuSeconds,
                memoryBytes: reading.memoryBytes, cpuSource: reading.cpuSource
            )
        }
        let snapshot = Snapshot(
            time: time, date: date, processes: processes,
            totalCPUPercent: totalCPUPercent(of: host),
            cpuCount: host?.cpuCount ?? lastHost?.cpuCount ?? 0,
            memory: memory, thermal: thermal, psRan: psRan, simulators: simulators, exited: exited
        )

        // Keep counters only for processes present now; one without CPU this tick
        // keeps its previous counter. A process that exits and a reused PID start over.
        var next: [ProcessIdentity: Counter] = [:]
        next.reserveCapacity(readings.count)
        for reading in readings {
            if let cpu = reading.cpuNanos {
                next[reading.identity] = Counter(cpuNanos: cpu, time: time)
            } else if let previous = counters[reading.identity] {
                next[reading.identity] = previous
            }
        }
        counters = next
        if let host { lastHost = host }

        append(snapshot)
        return snapshot
    }

    /// Appends a computed snapshot and drops what fell out of the window.
    public mutating func append(_ snapshot: Snapshot) {
        snapshots.append(snapshot)
        let cutoff = snapshot.time - windowSeconds
        if let keep = snapshots.firstIndex(where: { $0.time >= cutoff }), keep > 0 {
            snapshots.removeFirst(keep)
            youngProcesses.removeFirst(keep)
        }
        // The earliest kept date, not this snapshot's date minus the window: a sleep
        // or a clock change separates wall time from monotonic time, and a config
        // reload can grow the window. A crash-loop period starts at a kept snapshot.
        var earliest = snapshot.date
        for kept in snapshots where kept.date < earliest { earliest = kept.date }
        let since = UInt64(max(0, earliest.timeIntervalSince1970 * 1e6))
        youngProcesses.append(
            snapshot.processes.filter { $0.startMicros >= since } + snapshot.exited.filter { $0.startMicros >= since }
        )

        // Mutated in place: copying every series on every tick costs more than the rest.
        let present = Set(snapshot.processes.map(\.identity))
        let gone = cpuSeries.keys.filter { !present.contains($0) }
        for identity in gone { cpuSeries.removeValue(forKey: identity) }
        for process in snapshot.processes {
            if let percent = process.cpuPercent {
                cpuSeries[process.identity, default: []].append(CPUPoint(time: snapshot.time, percent: percent))
            }
            guard let first = cpuSeries[process.identity]?.first, first.time < cutoff else { continue }
            let keep = cpuSeries[process.identity]!.firstIndex { $0.time >= cutoff } ?? cpuSeries[process.identity]!.count
            cpuSeries[process.identity]!.removeFirst(keep)
        }
    }
}
