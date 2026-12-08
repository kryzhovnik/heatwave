import Foundation

/// Who used the most CPU over a recent window, by group: a simulator device, an app,
/// or a process name. The popover's "Top CPU", for each of `top.windows`.
///
/// Fed one snapshot per tick. It keeps the last known cumulative CPU of each process
/// (identity = pid + start time) and, every `checkpointSeconds`, a checkpoint of all
/// of them, for `windowSeconds` (the longest window). Any window up to that length
/// is computed from the same checkpoints: the newest checkpoint at or before the
/// window start is its baseline. A
/// process's CPU in the window is its last known value minus its baseline value; one
/// that started after the baseline counts whole. A process that exited keeps its
/// last value until the baseline passes its exit. A tick without CPU for a process
/// (rusage deferred it, ps did not run) keeps its last known value.
///
/// A group's value is its CPU in the window divided by the time covered since the
/// baseline: until the window is full, the time since the first sample. With a
/// checkpoint every 10 s a window covers up to 10 s more than its length.
public struct CPUWindow: Sendable {
    /// How much history to keep: the longest window.
    public var windowSeconds: Double
    public let checkpointSeconds: Double

    /// One row of the top: the group's name and its average percent of one core.
    public struct Group: Equatable, Sendable {
        public var name: String
        public var percent: Double

        public init(name: String, percent: Double) {
            self.name = name
            self.percent = percent
        }
    }

    /// The top of one window, `minutes` long.
    public struct Top: Equatable, Sendable {
        public var minutes: Double
        public var groups: [Group]

        public init(minutes: Double, groups: [Group]) {
            self.minutes = minutes
            self.groups = groups
        }
    }

    private struct Process: Sendable {
        /// Resolved once, when first seen, so it survives a simulator shutdown.
        var group: String
        var startMicros: UInt64
        /// The first and the last known cumulative CPU, seconds.
        var first: Double?
        var last: Double?
        /// The last snapshot that had it.
        var seenAt: Double
    }

    private struct Checkpoint: Sendable {
        var time: Double
        /// Wall clock of `time`, microseconds since 1970, to compare with start times.
        var micros: UInt64
        var cpu: [ProcessIdentity: Double]
    }

    private var processes: [ProcessIdentity: Process] = [:]
    /// Oldest first; the first is the baseline.
    private var checkpoints: [Checkpoint] = []
    private var latestTime: Double?

    public init(windowSeconds: Double, checkpointSeconds: Double = 10) {
        self.windowSeconds = windowSeconds
        self.checkpointSeconds = checkpointSeconds
    }

    /// Seconds between the oldest baseline and the latest snapshot.
    public var coveredSeconds: Double { coveredSeconds(windowSeconds: windowSeconds) }

    /// Seconds between the baseline of a window `windowSeconds` long and the latest
    /// snapshot.
    public func coveredSeconds(windowSeconds: Double) -> Double {
        guard let latestTime, let baseline = baseline(windowSeconds: windowSeconds) else { return 0 }
        return latestTime - baseline.time
    }

    /// The newest checkpoint at or before the start of the window, else the oldest.
    private func baseline(windowSeconds: Double) -> Checkpoint? {
        guard let latestTime else { return nil }
        let start = latestTime - windowSeconds
        return checkpoints.last { $0.time <= start } ?? checkpoints.first
    }

    public mutating func record(_ snapshot: Snapshot) {
        let time = snapshot.time
        latestTime = time
        var devices: [Int32: SimDevice] = [:]
        for device in snapshot.simulators { devices[device.launchd.pid] = device }

        // The exited ones are simulator children at their last reading.
        // One lookup per process, the entry mutated in place.
        for process in [snapshot.processes, snapshot.exited].joined() {
            let identity = process.identity
            guard let index = processes.index(forKey: identity) else {
                processes[identity] = Process(
                    group: Self.group(of: process, simulators: devices),
                    startMicros: process.startMicros, first: process.cpuSeconds, last: process.cpuSeconds, seenAt: time
                )
                continue
            }
            processes.values[index].seenAt = time
            if let cpu = process.cpuSeconds {
                if processes.values[index].first == nil { processes.values[index].first = cpu }
                processes.values[index].last = cpu
            }
        }

        guard checkpoints.last.map({ time - $0.time >= checkpointSeconds }) ?? true else { return }
        checkpoints.append(Checkpoint(
            time: time, micros: UInt64(max(0, snapshot.date.timeIntervalSince1970) * 1e6),
            cpu: processes.compactMapValues(\.last)
        ))
        let start = time - windowSeconds
        var dropped = false
        while checkpoints.count >= 2, checkpoints[1].time <= start {
            checkpoints.removeFirst()
            dropped = true
        }
        // A process last seen before the baseline used nothing in the window.
        if dropped, let baseline = checkpoints.first?.time {
            let gone = processes.compactMap { $0.value.seenAt >= baseline ? nil : $0.key }
            for identity in gone { processes.removeValue(forKey: identity) }
        }
    }

    /// The top of each window, `minutes` long, in the given order.
    public func tops(_ count: Int, minutes: [Double]) -> [Top] {
        minutes.map { Top(minutes: $0, groups: top(count, windowSeconds: $0 * 60)) }
    }

    /// The `count` groups with the most CPU in a window `windowSeconds` long (nil:
    /// the longest kept), largest first; groups that used none are left out.
    public func top(_ count: Int, windowSeconds: Double? = nil) -> [Group] {
        let windowSeconds = windowSeconds ?? self.windowSeconds
        let covered = coveredSeconds(windowSeconds: windowSeconds)
        guard covered > 0, let baseline = baseline(windowSeconds: windowSeconds) else { return [] }
        var used: [String: Double] = [:]
        for (identity, process) in processes {
            guard let last = process.last else { continue }
            let base = baseline.cpu[identity]
                ?? (process.startMicros >= baseline.micros ? 0 : process.first ?? last)
            let delta = last - base
            if delta > 0 { used[process.group, default: 0] += delta }
        }
        return used
            .map { Group(name: $0.key, percent: $0.value / covered * 100) }
            .sorted { $0.percent != $1.percent ? $0.percent > $1.percent : $0.name < $1.name }
            .prefix(count).map { $0 }
    }

    /// The group of a process: the simulator device it runs in (a child of the
    /// device's `launchd_sim`, or that `launchd_sim`), else the outermost `.app`
    /// bundle of its executable without ".app", else its name.
    static func group(of process: ProcessSample, simulators: [Int32: SimDevice]) -> String {
        if let device = simulators[process.ppid] ?? simulators[process.pid].flatMap({
            $0.launchd == process.identity ? $0 : nil
        }) {
            return device.displayName
        }
        if let path = process.path,
           let bundle = path.split(separator: "/").first(where: { $0.hasSuffix(".app") }) {
            return String(bundle.dropLast(4))
        }
        return process.name
    }
}
