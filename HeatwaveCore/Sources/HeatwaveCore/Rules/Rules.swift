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
        problems += crashLoop(history, latest: latest, config: config, ignored: ignored, userID: userID)
        return problems.sorted { ($0.level, $1.key) > ($1.level, $0.key) }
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
    /// of restarting a count; the problem clears when the average drops below.
    static func heavy(
        _ history: ProcessHistory, latest: Snapshot, config: Config, ignored: Set<String>,
        now: Double, userID: UInt32
    ) -> [Problem] {
        let threshold = config.heavy.cpuPercent
        let window = config.heavy.minutes * 60
        let freshness = config.ps.intervalSeconds + 2 * config.sample.intervalSeconds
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
                action: process.uid == userID ? .kill(identity, name: process.name) : nil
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

    /// Processes with one executable under one parent (pid + start time) that started
    /// at least `loop.min_pids` times within the last `loop.window_seconds` and
    /// together used at least `loop.cpu_percent` of one core over the window. Churn
    /// alone is not a problem: a healthy simulator restarts `SetStoreUpdateService`
    /// often at low CPU.
    ///
    /// "Started" is the start time (wall clock) inside the window, so long-running
    /// processes seen for the first time are not new. A process's CPU in the window
    /// is its cumulative CPU at its last reading (it started inside the window);
    /// `Snapshot.exited` adds the simulator children that lived between two ticks.
    ///
    /// The action targets the parent: for a simulator's `launchd_sim`, shut the
    /// device down; for another parent, kill it if it is the user's own; else none.
    static func crashLoop(
        _ history: ProcessHistory, latest: Snapshot, config: Config, ignored: Set<String>, userID: UInt32
    ) -> [Problem] {
        let window = config.loop.windowSeconds
        let windowStart = UInt64(max(0, (latest.date.timeIntervalSince1970 - window) * 1e6))

        struct Key: Hashable {
            var parent: ProcessIdentity
            var executable: String
        }
        struct Group {
            var parent: ProcessSample
            /// Cumulative CPU seconds at the latest reading of each started process.
            var cpu: [ProcessIdentity: Double] = [:]
            var newest: ProcessSample
        }
        var groups: [Key: Group] = [:]
        for snapshot in history.snapshots where snapshot.time >= latest.time - window {
            let parents = Dictionary(snapshot.processes.map { ($0.pid, $0) }) { first, _ in first }
            for process in snapshot.processes + snapshot.exited
            where process.startMicros >= windowStart && !ignored.contains(process.name) {
                guard let parent = parents[process.ppid] else { continue }
                let key = Key(parent: parent.identity, executable: process.executable)
                var group = groups[key] ?? Group(parent: parent, newest: process)
                group.cpu[process.identity] = max(group.cpu[process.identity] ?? 0, process.cpuSeconds ?? 0)
                if process.startMicros >= group.newest.startMicros { group.newest = process }
                groups[key] = group
            }
        }

        let simulators = Dictionary(latest.simulators.map { ($0.launchd, $0) }) { first, _ in first }
        // A loop ends with its parent (a simulator shut down): no problem lingers
        // for the rest of the window with an action on a process that is gone.
        let alive = Set(latest.processes.map(\.identity))
        var problems: [Problem] = []
        for (key, group) in groups where group.cpu.count >= config.loop.minPids && alive.contains(key.parent) {
            let cpu = group.cpu.values.reduce(0, +) / window * 100
            guard cpu >= config.loop.cpuPercent else { continue }
            let name = group.newest.name
            let device = simulators[key.parent]
            let action: Problem.Action?
            let detail: String
            if let device {
                action = .stop(.simulator(device))
                detail = "\(device.displayName) simulator · \(percent(cpu)) CPU"
            } else {
                action = group.parent.uid == userID ? .kill(key.parent, name: group.parent.name) : nil
                detail = "Restarted by \(group.parent.name) · \(percent(cpu)) CPU"
            }
            problems.append(Problem(
                key: "loop:\(key.parent.pid):\(key.parent.startMicros):\(key.executable)", kind: .loop,
                level: .critical, title: "Crash loop: \(name)", detail: detail,
                culprit: Problem.Culprit(identity: group.newest.identity, name: name, cpuPercent: cpu),
                action: action
            ))
        }
        return problems
    }

    // MARK: - Formatting

    /// "86%": percent of one core, rounded.
    public static func percent(_ value: Double) -> String { "\(Int(value.rounded()))%" }

    static func minutes(_ seconds: Double) -> String {
        seconds < 60 ? "\(Int(seconds)) s" : "\(Int(seconds / 60)) min"
    }
}
