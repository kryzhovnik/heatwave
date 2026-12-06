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
        return problems.sorted { ($0.level, $1.key) > ($1.level, $0.key) }
    }

    // MARK: - Rule 1: heat

    /// `fair` is a warning, `serious` and `critical` are critical. The problem names
    /// the process with the most CPU in the latest snapshot.
    static func heat(_ snapshot: Snapshot, ignored: Set<String>, userID: UInt32) -> Problem? {
        let level: Level
        switch snapshot.thermal {
        case .nominal: return nil
        case .fair: level = .warning
        case .serious, .critical: level = .critical
        }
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

    /// A process at or above `heavy.cpu_percent` for at least `heavy.minutes`.
    ///
    /// "Sustained" is the trailing run of the process's CPU readings that are all at
    /// or above the threshold; the run starts at its first reading. Ticks without a
    /// reading (a root process between two ps runs) are no data, not a dip. A process
    /// is heavy when the run is at least `heavy.minutes` long at `now` and its last
    /// reading is fresh (no older than one ps interval and two ticks).
    static func heavy(
        _ history: ProcessHistory, latest: Snapshot, config: Config, ignored: Set<String>,
        now: Double, userID: UInt32
    ) -> [Problem] {
        let threshold = config.heavy.cpuPercent
        let required = config.heavy.minutes * 60
        let freshness = config.ps.intervalSeconds + 2 * config.sample.intervalSeconds
        var problems: [Problem] = []
        for process in latest.processes where !ignored.contains(process.name) {
            guard let series = history.cpuSeries[process.identity], let last = series.last,
                  last.percent >= threshold, now - last.time <= freshness else { continue }
            var since = last.time
            for point in series.reversed() {
                guard point.percent >= threshold else { break }
                since = point.time
            }
            let duration = now - since
            guard duration >= required else { continue }
            let identity = process.identity
            problems.append(Problem(
                key: "heavy:\(identity.pid):\(identity.startMicros)", kind: .heavy, level: .warning,
                title: "Heavy process: \(process.name)",
                detail: "\(percent(last.percent)) CPU for \(minutes(duration))",
                culprit: Problem.Culprit(identity: identity, name: process.name, cpuPercent: last.percent),
                action: process.uid == userID ? .kill(identity, name: process.name) : nil
            ))
        }
        return problems
    }

    // MARK: - Formatting

    static func percent(_ value: Double) -> String { "\(Int(value.rounded()))%" }

    static func minutes(_ seconds: Double) -> String {
        seconds < 60 ? "\(Int(seconds)) s" : "\(Int(seconds / 60)) min"
    }
}
