import Foundation

/// The rules that turn sampled history into problems. Pure: no clock, no I/O.
public enum Rules {
    /// Problems at time `now` (monotonic seconds, as `Snapshot.time`), worst first.
    ///
    /// - `userID`: the user's uid; only their processes get a Kill action.
    public static func evaluate(
        history: ProcessHistory, config: Config, now: Double, userID: UInt32
    ) -> [Problem] {
        guard let latest = history.latest else { return [] }
        let ignored = Set(config.ignoreProcesses)
        var problems: [Problem] = []
        if let heat = heat(latest, ignored: ignored, userID: userID) { problems.append(heat) }
        problems += heavy(history, latest: latest, config: config, ignored: ignored, now: now, userID: userID)
        problems += crashLoop(history, latest: latest, config: config, ignored: ignored)
        return problems.worstFirst()
    }

    // MARK: - Rule 1: heat

    /// `fair` is a warning, `serious` and `critical` are critical. The problem names
    /// the process with the most CPU in the latest snapshot.
    static func heat(_ snapshot: Snapshot, ignored: Set<String>, userID: UInt32) -> Problem? {
        let level = snapshot.thermal.level
        guard level > .normal else { return nil }
        let top = snapshot.processes
            .filter { $0.cpuPercent != nil && !ignored.contains($0.name) }
            .max { $0.cpuPercent! < $1.cpuPercent! }
        let culprit = top.map { Problem.Culprit(identity: $0.identity, name: $0.name, cpuPercent: $0.cpuPercent!) }
        return Problem(
            key: "heat", kind: .heat, level: level,
            title: "Thermal state: \(snapshot.thermal.rawValue.capitalized)",
            detail: culprit.map { "Top process: \($0.name) · \(percent($0.cpuPercent)) CPU" } ?? "",
            culprit: culprit,
            action: top.flatMap { $0.uid == userID ? .kill($0.identity, name: $0.name) : nil }
        )
    }

    // MARK: - Rule 2: heavy process

    /// A process whose average CPU over the last `heavy.minutes` is at or above
    /// `heavy.cpu_percent`.
    ///
    /// The window ends at the process's last reading, which must be fresh (no older
    /// than one ps interval and two ticks). The process must have a reading at or
    /// before the window's start, so its readings cover the whole window. Each reading
    /// is the CPU since the previous one (the counters carry over ticks without a
    /// reading), so the average weights each reading by its interval: a root process
    /// read every ps interval and an own process read every tick get the same rule.
    /// A single dip (CPU contention on a hot Mac) lowers the average a little instead
    /// of restarting a count; the problem clears when the average drops below. A gap
    /// between samples in the window (`hasGap`) is missing data: no problem.
    static func heavy(
        _ history: ProcessHistory, latest: Snapshot, config: Config, ignored: Set<String>,
        now: Double, userID: UInt32
    ) -> [Problem] {
        let threshold = config.heavy.cpuPercent
        let window = config.heavy.minutes * 60
        let freshness = config.ps.intervalSeconds + 2 * config.sample.intervalSeconds
        let span = history.snapshots.drop { $0.time < now - window - freshness }
        guard !hasGap(span, config: config) else { return [] }
        var problems: [Problem] = []
        for process in latest.processes where !ignored.contains(process.name) {
            guard let series = history.cpuSeries[process.identity], let last = series.last,
                  now - last.time <= freshness,
                  let average = average(series, over: window, endingAt: last.time),
                  average >= threshold else { continue }
            let identity = process.identity
            problems.append(Problem(
                key: "heavy:\(identity.pid):\(identity.startMicros)", kind: .heavy, level: .warning,
                title: "Heavy process: \(process.name)",
                detail: "\(percent(average)) CPU for \(minutes(window))",
                culprit: Problem.Culprit(identity: identity, name: process.name, cpuPercent: average),
                action: process.uid == userID ? .kill(identity, name: process.name) : nil,
                subject: identity
            ))
        }
        return problems
    }

    /// Average CPU over `(end - window, end]`, each reading weighted by the part of
    /// its interval (from the previous reading) inside the window; nil when the
    /// readings do not reach back to the window's start.
    static func average(_ series: [ProcessHistory.CPUPoint], over window: Double, endingAt end: Double) -> Double? {
        let start = end - window
        guard let first = series.first, first.time <= start else { return nil }
        var weighted = 0.0
        var previous = first.time
        for point in series.dropFirst() {
            let covered = point.time - max(previous, start)
            if covered > 0 { weighted += point.percent * covered }
            previous = point.time
        }
        return window > 0 ? weighted / window : nil
    }

    // MARK: - Rule 3: crash loop

    /// Processes with one executable under one respawner (a parent named in
    /// `loop.parents`, identified by pid + start time) that started at least
    /// `loop.min_pids` times within `loop.window_seconds` and together used at least
    /// `loop.cpu_percent` of one core over that window, on every sample of the last
    /// `loop.sustain_seconds`. Churn alone is not a problem: a healthy simulator
    /// restarts `SetStoreUpdateService` often at low CPU; and a booting simulator
    /// restarts some extensions for a minute or two, which the sustain period skips.
    ///
    /// "Started" is the start time (wall clock) inside the window, so long-running
    /// processes seen for the first time are not new. A process's CPU in the window
    /// is its cumulative CPU at its last reading (it started inside the window);
    /// `Snapshot.exited` adds the simulator children that lived between two ticks.
    /// A gap between samples (`hasGap`) is missing data: the condition does not hold
    /// across it.
    ///
    /// The action targets the respawner: a simulator's `launchd_sim` is shut down;
    /// `launchd` has no action.
    static func crashLoop(
        _ history: ProcessHistory, latest: Snapshot, config: Config, ignored: Set<String>
    ) -> [Problem] {
        let window = config.loop.windowSeconds
        let sustain = config.loop.sustainSeconds
        let respawners = Set(config.loop.parents)
        let snapshots = history.snapshots
        guard let firstIndex = snapshots.firstIndex(where: { $0.time >= latest.time - sustain - window }),
              let sustainStart = snapshots.firstIndex(where: { $0.time >= latest.time - sustain }),
              snapshots[firstIndex].time <= latest.time - sustain || sustain == 0,
              !hasGap(snapshots[sustainStart...], config: config) else { return [] }
        let earliestStart = UInt64(max(0, (latest.date.timeIntervalSince1970 - sustain - window) * 1e6))

        // Only a respawner alive now can hold now, and one alive now that started
        // before a sample was alive at that sample. So the respawners come from the
        // latest snapshot alone, and a child counts for its parent pid when the parent
        // is not younger than the child (an older process may have had the pid).
        // This keeps the scan of the history to integer compares: it runs every tick.
        var parents: [Int32: ProcessSample] = [:]
        for process in latest.processes where respawners.contains(process.name) {
            parents[process.pid] = parents[process.pid] ?? process
        }
        guard !parents.isEmpty else { return [] }

        struct Key: Hashable {
            var parent: ProcessIdentity
            var executable: String
        }
        /// One reading of a process that started recently under a respawner.
        struct Observation {
            var key: Key
            var process: ProcessSample
        }
        // The candidates once, by sample: then the condition at each sample is cheap.
        let span = snapshots[firstIndex...]
        var observations: [[Observation]] = []
        observations.reserveCapacity(span.count)
        for snapshot in span {
            var found: [Observation] = []
            func consider(_ process: ProcessSample) {
                guard process.startMicros >= earliestStart, let parent = parents[process.ppid],
                      parent.startMicros <= process.startMicros, !ignored.contains(process.name) else { return }
                found.append(Observation(
                    key: Key(parent: parent.identity, executable: process.executable), process: process
                ))
            }
            for process in snapshot.processes { consider(process) }
            for process in snapshot.exited { consider(process) }
            observations.append(found)
        }

        /// The groups whose condition holds at the sample at `index` (of `snapshots`),
        /// with their CPU percent and newest process.
        func holding(at index: Int) -> [Key: (cpu: Double, newest: ProcessSample)] {
            let snapshot = snapshots[index]
            let windowStart = UInt64(max(0, (snapshot.date.timeIntervalSince1970 - window) * 1e6))
            let sampleMicros = UInt64(max(0, snapshot.date.timeIntervalSince1970 * 1e6))
            var cpu: [Key: [ProcessIdentity: Double]] = [:]
            var newest: [Key: ProcessSample] = [:]
            var earlier = index
            while earlier >= firstIndex, snapshots[earlier].time >= snapshot.time - window {
                for observation in observations[earlier - firstIndex]
                where observation.process.startMicros >= windowStart && observation.key.parent.startMicros <= sampleMicros {
                    let process = observation.process
                    cpu[observation.key, default: [:]][process.identity] = max(
                        cpu[observation.key]?[process.identity] ?? 0, process.cpuSeconds ?? 0
                    )
                    if process.startMicros >= newest[observation.key]?.startMicros ?? 0 { newest[observation.key] = process }
                }
                earlier -= 1
            }
            var result: [Key: (cpu: Double, newest: ProcessSample)] = [:]
            for (key, processes) in cpu where processes.count >= config.loop.minPids {
                let percent = processes.values.reduce(0, +) / window * 100
                if percent >= config.loop.cpuPercent { result[key] = (percent, newest[key]!) }
            }
            return result
        }

        // Holds now, then on every earlier sample of the sustain period.
        var current = holding(at: snapshots.count - 1)
        for index in stride(from: snapshots.count - 2, through: sustainStart, by: -1) where !current.isEmpty {
            let earlier = holding(at: index)
            current = current.filter { earlier[$0.key] != nil }
        }

        let simulators = Dictionary(latest.simulators.map { ($0.launchd, $0) }) { first, _ in first }
        return current.map { key, value in
            let name = value.newest.name
            let parentName = parents[key.parent.pid]?.name ?? "launchd"
            let device = simulators[key.parent]
            return Problem(
                key: "loop:\(key.parent.pid):\(key.parent.startMicros):\(key.executable)", kind: .loop,
                level: .critical, title: "Crash loop: \(name)",
                detail: device.map { "\($0.displayName) simulator · \(percent(value.cpu)) CPU" }
                    ?? "Restarted by \(parentName) · \(percent(value.cpu)) CPU",
                culprit: Problem.Culprit(identity: value.newest.identity, name: name, cpuPercent: value.cpu),
                action: device.map { .stop(.simulator($0)) },
                subject: key.parent
            )
        }
    }

    // MARK: - Gaps

    /// Whether two consecutive samples are more than three intervals apart: the
    /// sampler was blocked (`sysctl` stalls while a simulator boots), and the rules
    /// treat the time between as missing data rather than as a quiet period.
    static func hasGap(_ snapshots: ArraySlice<Snapshot>, config: Config) -> Bool {
        let limit = 3 * config.sample.intervalSeconds
        return zip(snapshots, snapshots.dropFirst()).contains { $1.time - $0.time > limit }
    }

    // MARK: - Formatting

    /// "86%": percent of one core, rounded.
    public static func percent(_ value: Double) -> String { "\(Int(value.rounded()))%" }

    static func minutes(_ seconds: Double) -> String {
        seconds < 60 ? "\(Int(seconds)) s" : "\(Int(seconds / 60)) min"
    }
}
