import Foundation

/// Turns readings (cumulative counters) into snapshots (rates) and keeps what the
/// rules need of the last `windowSeconds`, the longest window a rule looks at: the
/// latest snapshot whole, and of every tick its time, date and young processes
/// (`Tick`), plus the CPU series of each current process.
///
/// CPU of a process is the delta of its cumulative CPU time between two samples
/// that have it, divided by the wall time between them: percent of one core. A tick
/// without CPU for a process still present (ps did not run) keeps its counter, so
/// the next ps run gives the delta over the whole gap. A process seen for the first
/// time is credited with its whole cumulative CPU spread over its lifetime. Identity
/// is (pid, start time), so a reused PID is a new process.
public struct ProcessHistory: Sendable {
    /// How far back ticks are kept; follows the config (`SamplingParameters`).
    public var windowSeconds: Double
    /// Oldest first; the last is the latest snapshot's.
    public private(set) var ticks: [Tick] = []
    public private(set) var latest: Snapshot?

    /// What the history keeps of one snapshot once a newer one exists.
    public struct Tick: Sendable, Equatable, SampleTime {
        public var time: Double
        public var date: Date
        /// The snapshot's processes and exited processes that started after the
        /// earliest date of the ticks kept when it was appended, in that order: the
        /// crash-loop rule looks only at processes started inside its period, which
        /// lies inside the kept ticks, so it scans these short lists instead of every
        /// process of every snapshot. By age only, not by respawner: the config (and
        /// with it `loop.parents`) can change at any time.
        public var young: [ProcessSample]
    }

    public struct CPUPoint: Sendable, Equatable {
        public var time: Double
        /// Percent of one core since the process's previous point.
        public var percent: Double

        public init(time: Double, percent: Double) {
            self.time = time
            self.percent = percent
        }
    }

    /// The CPU readings of a process within the window: points before `head` fell out
    /// and are dropped in batches, so a tick does not shift the array.
    private struct Series: Sendable, Equatable {
        var points: [CPUPoint]
        var head = 0
        /// The number of the last tick whose snapshot had the process.
        var seen: Int

        var window: ArraySlice<CPUPoint> { points[head...] }

        mutating func drop(before cutoff: Double) {
            while head < points.count, points[head].time < cutoff { head += 1 }
            if head >= 32, head * 2 >= points.count {
                points.removeFirst(head)
                head = 0
            }
        }
    }

    private struct Counter: Sendable {
        var cpuNanos: UInt64
        var time: Double
        var seen: Int
    }

    private var series: [ProcessIdentity: Series] = [:]
    private var counters: [ProcessIdentity: Counter] = [:]
    private var lastHost: HostCPUTicks?
    /// Numbers the snapshots, to tell which processes the latest one had.
    private var count = 0

    public init(windowSeconds: Double) {
        self.windowSeconds = windowSeconds
    }

    /// A history of recorded snapshots (a fixture), as if they had been sampled.
    public init(windowSeconds: Double, snapshots: [Snapshot]) {
        self.windowSeconds = windowSeconds
        for snapshot in snapshots { append(snapshot) }
    }

    /// The CPU readings of a process of the latest snapshot, oldest first, within the
    /// window. Ticks without CPU for the process (ps did not run) have no point.
    public func cpuSeries(_ identity: ProcessIdentity) -> ArraySlice<CPUPoint>? {
        series[identity]?.window
    }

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
        // Updated in place: rebuilding the table on every tick cost more.
        let number = count + 1
        var kept = 0
        for reading in readings {
            if let cpu = reading.cpuNanos {
                if counters.updateValue(Counter(cpuNanos: cpu, time: time, seen: number), forKey: reading.identity) == nil {
                    kept += 1
                    continue
                }
            } else if let index = counters.index(forKey: reading.identity) {
                counters.values[index].seen = number
            } else {
                continue
            }
            kept += 1
        }
        if counters.count > kept {
            let gone = counters.compactMap { $0.value.seen == number ? nil : $0.key }
            for identity in gone { counters.removeValue(forKey: identity) }
        }
        if let host { lastHost = host }

        append(snapshot)
        return snapshot
    }

    /// Appends a computed snapshot and drops what fell out of the window.
    public mutating func append(_ snapshot: Snapshot) {
        count += 1
        let cutoff = snapshot.time - windowSeconds
        if let keep = ticks.firstIndex(where: { $0.time >= cutoff }) ?? (ticks.isEmpty ? nil : ticks.count), keep > 0 {
            ticks.removeFirst(keep)
        }
        // The earliest kept date, not this snapshot's date minus the window: a sleep
        // or a clock change separates wall time from monotonic time, and a config
        // reload can grow the window. A crash-loop period starts at a kept tick.
        var earliest = snapshot.date
        for tick in ticks where tick.date < earliest { earliest = tick.date }
        let since = UInt64(max(0, earliest.timeIntervalSince1970 * 1e6))
        ticks.append(Tick(
            time: snapshot.time, date: snapshot.date,
            young: snapshot.processes.filter { $0.startMicros >= since } + snapshot.exited.filter { $0.startMicros >= since }
        ))
        latest = snapshot

        // Mutated in place, one lookup per process: copying every series on every
        // tick costs more than the rest.
        var present = 0
        for process in snapshot.processes {
            let identity = process.identity
            if let index = series.index(forKey: identity) {
                if let percent = process.cpuPercent {
                    series.values[index].points.append(CPUPoint(time: snapshot.time, percent: percent))
                }
                series.values[index].drop(before: cutoff)
                series.values[index].seen = count
                present += 1
            } else if let percent = process.cpuPercent {
                series[identity] = Series(points: [CPUPoint(time: snapshot.time, percent: percent)], seen: count)
                present += 1
            }
        }
        if series.count > present {
            let gone = series.compactMap { $0.value.seen == count ? nil : $0.key }
            for identity in gone { series.removeValue(forKey: identity) }
        }
    }
}

/// When a sample was taken: monotonic seconds and the wall clock (`Rules.Coverage`).
public protocol SampleTime {
    var time: Double { get }
    var date: Date { get }
}

extension Snapshot: SampleTime {}
