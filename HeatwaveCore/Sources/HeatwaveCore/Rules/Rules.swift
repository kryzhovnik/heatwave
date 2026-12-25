import Foundation

/// The rules that turn sampled history into problems. Pure: no clock, no I/O.
public enum Rules {
    /// Problems at time `now` (monotonic seconds, as `Snapshot.time`), worst first.
    ///
    /// - `userID`: the user's uid; only their processes get a Kill action.
    public static func evaluate(
        history: ProcessHistory, config: Config, now: Double, userID: UInt32
    ) -> [Problem] {
        var phases = PhaseCost()
        return evaluate(history: history, config: config, now: now, userID: userID, phases: &phases)
    }

    /// The same, adding each rule's thread CPU time to `phases`.
    public static func evaluate(
        history: ProcessHistory, config: Config, now: Double, userID: UInt32, phases: inout PhaseCost
    ) -> [Problem] {
        guard let latest = history.latest else { return [] }
        let ignored = Set(config.ignoreProcesses)
        var problems: [Problem] = []
        if let heat = phases.measure(.heat, { heat(latest, config: config, ignored: ignored, userID: userID) }) { problems.append(heat) }
        problems += phases.measure(.heavy) {
            heavy(history, latest: latest, config: config, ignored: ignored, now: now, userID: userID)
        }
        problems += phases.measure(.loop) { crashLoop(history, latest: latest, config: config, ignored: ignored) }
        return problems.worstFirst()
    }

    // MARK: - Rule 1: heat

    /// `fair` is a warning, `serious` and `critical` are critical. The problem names
    /// what uses the most CPU in the latest snapshot: a process, or a simulator with
    /// everything in it, because one of its many processes tells the user nothing.
    static func heat(_ snapshot: Snapshot, config: Config, ignored: Set<String>, userID: UInt32) -> Problem? {
        let level = snapshot.thermal.level
        guard level > .normal else { return nil }
        let title = switch snapshot.thermal {
        case .nominal, .fair: "Mac is warm and may slow down"
        case .serious: "Mac is hot and slowed down"
        case .critical: "Mac is overheating"
        }
        guard let load = topLoad(snapshot, ignored: ignored, userID: userID) else {
            return Problem(key: "heat", kind: .heat, level: level, title: title, detail: "")
        }
        guard load.culprit.cpuPercent >= config.heavy.cpuPercent else {
            return Problem(
                key: "heat", kind: .heat, level: level, title: title,
                detail: "Nothing stands out: the busiest is \(load.culprit.name), \(percent(load.culprit.cpuPercent)) CPU",
                advice: "No single process to stop. The menu shows the top ones."
            )
        }
        let started = Date(timeIntervalSince1970: Double(load.culprit.identity.startMicros) / 1e6)
        let age = FindingRules.span(max(0, snapshot.date.timeIntervalSince(started)) / 60)
        let mostly = load.busiestInSimulator.map { " (mostly \($0))" } ?? ""
        let advice = switch load.action {
        case .stop: "Not needed? Shut it down. A fresh simulator calms down in a few minutes."
        case .kill, .quit: "Kill it only if you do not need it."
        case nil where load.holdsSessions: "Claude sessions run in it, so Heatwave does not offer to kill it."
        case nil: "A system process: Heatwave cannot stop it, wait until it finishes."
        }
        return Problem(
            key: "heat", kind: .heat, level: level, title: title,
            detail: "\(load.culprit.name): \(percent(load.culprit.cpuPercent)) CPU\(mostly), started \(age) ago",
            advice: advice, culprit: load.culprit, action: load.action
        )
    }

    private struct Load {
        var culprit: Problem.Culprit
        var busiestInSimulator: String?
        var holdsSessions = false
        var action: Problem.Action?
    }

    /// To kill a terminal ends every Claude session in it.
    private static func holdsSessions(_ process: ProcessSample, _ snapshot: Snapshot) -> Bool {
        FindingRules.Tree(snapshot.processes).descendants(of: process).dropFirst().contains { $0.name == Ancestry.claudeName }
    }

    private static func killAction(_ process: ProcessSample, _ snapshot: Snapshot, userID: UInt32) -> Problem.Action? {
        guard process.uid == userID, !holdsSessions(process, snapshot) else { return nil }
        return .kill(process.identity, name: process.name)
    }

    private static func topLoad(_ snapshot: Snapshot, ignored: Set<String>, userID: UInt32) -> Load? {
        func busiest(_ processes: [ProcessSample]) -> ProcessSample? {
            processes.max { $0.cpuPercent! < $1.cpuPercent! }
        }
        // Heatwave is the busiest process for a moment when it starts.
        let read = snapshot.processes.filter {
            $0.cpuPercent != nil && !ignored.contains($0.name) && $0.name != Heatwave.name
        }
        var inSimulators: Set<ProcessIdentity> = []
        var loads: [Load] = []
        if !snapshot.simulators.isEmpty {
            let tree = FindingRules.Tree(snapshot.processes)
            for device in snapshot.simulators {
                guard let root = snapshot.processes.first(where: { $0.identity == device.launchd }) else { continue }
                let members = Set(tree.descendants(of: root).map(\.identity))
                inSimulators.formUnion(members)
                let parts = read.filter { members.contains($0.identity) }
                loads.append(Load(
                    culprit: .init(
                        identity: device.launchd, name: "\(device.displayName) simulator",
                        cpuPercent: parts.reduce(0) { $0 + $1.cpuPercent! }
                    ),
                    busiestInSimulator: busiest(parts)?.name, action: .stop(.simulator(device))
                ))
            }
        }
        if let top = busiest(read.filter { !inSimulators.contains($0.identity) }) {
            loads.append(Load(
                culprit: .init(identity: top.identity, name: top.name, cpuPercent: top.cpuPercent!),
                holdsSessions: holdsSessions(top, snapshot), action: killAction(top, snapshot, userID: userID)
            ))
        }
        return loads.max { $0.culprit.cpuPercent < $1.culprit.cpuPercent }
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
    ///
    /// A gap between samples (`Coverage`) is missing data: the average is over the
    /// covered part of the window, and the rule judges only when at least
    /// `minimumCoverage` of the window is covered.
    static func heavy(
        _ history: ProcessHistory, latest: Snapshot, config: Config, ignored: Set<String>,
        now: Double, userID: UInt32
    ) -> [Problem] {
        let threshold = config.heavy.cpuPercent
        let window = config.heavy.minutes * 60
        let freshness = config.ps.intervalSeconds + 2 * config.sample.intervalSeconds
        let coverage = Coverage(history.ticks, from: now - window - freshness, config: config)
        guard coverage.seconds(from: now - window, to: now) >= minimumCoverage * window else { return [] }
        var problems: [Problem] = []
        for process in latest.processes where ignored.isEmpty || !ignored.contains(process.name) {
            // No reading at or above the threshold: the average (weights at most the
            // covered seconds) cannot reach it either; this skips most processes
            // before the per-reading coverage arithmetic.
            guard let series = history.cpuSeries(process.identity), let last = series.last,
                  now - last.time <= freshness, series.contains(where: { $0.percent >= threshold }),
                  let average = average(series, over: window, endingAt: last.time, coverage: coverage),
                  average >= threshold else { continue }
            let identity = process.identity
            problems.append(Problem(
                key: "heavy:\(identity.pid):\(identity.startMicros)", kind: .heavy, level: .warning,
                title: "Heavy process: \(process.name)",
                detail: "\(percent(average)) CPU for \(minutes(window))",
                culprit: Problem.Culprit(identity: identity, name: process.name, cpuPercent: average),
                action: killAction(process, latest, userID: userID),
                subject: identity
            ))
        }
        return problems
    }

    /// Average CPU over the covered part of `(end - window, end]`, each reading
    /// weighted by the covered part of its interval (from the previous reading) inside
    /// the window; nil when the readings do not reach back to the window's start or
    /// less than `minimumCoverage` of the window is covered.
    static func average(
        _ series: ArraySlice<ProcessHistory.CPUPoint>, over window: Double, endingAt end: Double, coverage: Coverage
    ) -> Double? {
        let start = end - window
        guard let first = series.first, first.time <= start else { return nil }
        let covered = coverage.seconds(from: start, to: end)
        guard window > 0, covered >= minimumCoverage * window else { return nil }
        var weighted = 0.0
        var previous = first.time
        for point in series.dropFirst() {
            if point.time > start {
                weighted += point.percent * coverage.seconds(from: max(previous, start), to: point.time)
            }
            previous = point.time
        }
        return weighted / covered
    }

    // MARK: - Rule 3: crash loop

    /// Processes with one executable under one respawner (a parent named in
    /// `loop.parents`, identified by pid + start time) that, on average over the last
    /// `loop.sustain_seconds` (at least one `loop.window_seconds`), started at least
    /// `loop.min_pids` times per `loop.window_seconds` and together used at least
    /// `loop.cpu_percent` of one core. Churn alone is not a problem: a healthy
    /// simulator restarts `SetStoreUpdateService` often at low CPU; and a booting
    /// simulator restarts some extensions for a minute or two, which the long average
    /// smooths away. An average, not "on every sample": PosterBoard on the broken
    /// simulator runs at 34–44% CPU, near the threshold, and one dip must not restart
    /// the count.
    ///
    /// "Started" is the start time (wall clock) inside the period, so long-running
    /// processes seen for the first time are not new. A process's CPU is its
    /// cumulative CPU at its last reading (it started inside the period);
    /// `Snapshot.exited` adds the simulator children that lived between two ticks.
    /// A gap between samples (`Coverage`) is missing data: only processes started in
    /// the covered part count, the averages divide by the covered seconds, and the
    /// rule judges only when at least `minimumCoverage` of the period is covered.
    ///
    /// The action targets the respawner: a simulator's `launchd_sim` is shut down;
    /// `launchd` has no action.
    static func crashLoop(
        _ history: ProcessHistory, latest: Snapshot, config: Config, ignored: Set<String>
    ) -> [Problem] {
        let simulators = Dictionary(latest.simulators.map { ($0.launchd, $0) }) { first, _ in first }
        return loopAverages(history, latest: latest, config: config, ignored: ignored).compactMap { group in
            guard group.startsPerWindow >= Double(config.loop.minPids),
                  group.cpuPercent >= config.loop.cpuPercent else { return nil }
            let name = group.newest.name
            let device = simulators[group.key.parent]
            return Problem(
                key: "loop:\(group.key.parent.pid):\(group.key.parent.startMicros):\(group.key.executable)",
                kind: .loop, level: .critical, title: "Crash loop: \(name)",
                detail: device.map { "\($0.displayName) simulator · \(percent(group.cpuPercent)) CPU" }
                    ?? "Restarted by \(group.parent.name) · \(percent(group.cpuPercent)) CPU",
                culprit: Problem.Culprit(identity: group.newest.identity, name: name, cpuPercent: group.cpuPercent),
                action: device.map { .stop(.simulator($0)) },
                subject: group.key.parent
            )
        }
    }

    /// The averages of every group with a process started in the covered part of the
    /// period; empty while less than `minimumCoverage` of the period is covered.
    static func loopAverages(
        _ history: ProcessHistory, latest: Snapshot, config: Config, ignored: Set<String>
    ) -> [LoopAverage] {
        let window = config.loop.windowSeconds
        let period = max(config.loop.sustainSeconds, window)
        // A few names: comparing beats hashing all 600 names into a set.
        let respawners = config.loop.parents
        let coverage = Coverage(history.ticks, from: latest.time - period, config: config)
        let covered = coverage.seconds(from: latest.time - period, to: latest.time)
        guard covered >= minimumCoverage * period, let earliest = coverage.segments.first?.startMicros else { return [] }

        // Only a respawner alive now can loop now, and one alive now that started
        // before a child was alive at its start. So the respawners come from the
        // latest snapshot alone, and a child counts for its parent pid when the parent
        // is not younger than the child (an older process may have had the pid).
        var parents: [Int32: ProcessSample] = [:]
        for process in latest.processes where respawners.contains(process.name) {
            parents[process.pid] = parents[process.pid] ?? process
        }
        guard !parents.isEmpty else { return [] }

        // First every sighting of a process started after `earliest`, one entry per
        // process, parent pid, executable and name, with its largest cumulative CPU
        // and its last sighting: a process is in the young list of every tick that
        // saw it, so this table is far smaller than the sightings, and its keys are
        // integers. Only processes started after `earliest` count, and every one of
        // them is in the young lists (`ProcessHistory.Tick.young`), processes before
        // exited; the ticks are walked newest first.
        var sightings: [Sighting.Key: [Sighting]] = [:]
        var order = 0
        for tick in history.ticks.reversed() {
            guard tick.time > latest.time - period - 3 * config.sample.intervalSeconds else { break }
            for process in tick.young where process.startMicros > earliest {
                order += 1
                let key = Sighting.Key(identity: process.identity, ppid: process.ppid)
                let cpu = process.cpuSeconds ?? 0
                if let index = sightings.index(forKey: key) {
                    if let variant = sightings.values[index].firstIndex(where: {
                        $0.last.executable == process.executable && $0.last.name == process.name
                    }) {
                        sightings.values[index][variant].cpu = max(sightings.values[index][variant].cpu, cpu)
                        sightings.values[index][variant].last = process
                        sightings.values[index][variant].order = order
                    } else {
                        sightings.values[index].append(Sighting(last: process, cpu: cpu, order: order))
                    }
                } else {
                    sightings[key] = [Sighting(last: process, cpu: cpu, order: order)]
                }
            }
        }

        // Then the rule's filters, once per entry, and the groups. Each child's
        // largest cumulative CPU, and the newest child (the latest start, and of
        // equal starts the last seen in the walk), per group.
        var cpu: [LoopKey: [ProcessIdentity: Double]] = [:]
        var newest: [LoopKey: Sighting] = [:]
        for (key, variants) in sightings {
            guard let parent = parents[key.ppid], parent.startMicros <= key.identity.startMicros,
                  coverage.contains(micros: key.identity.startMicros) else { continue }
            for sighting in variants where !ignored.contains(sighting.last.name) {
                let group = LoopKey(parent: parent.identity, executable: sighting.last.executable)
                cpu[group, default: [:]][key.identity] = max(cpu[group]?[key.identity] ?? 0, sighting.cpu)
                if let current = newest[group],
                   (current.last.startMicros, current.order) > (sighting.last.startMicros, sighting.order) { continue }
                newest[group] = sighting
            }
        }
        return cpu.compactMap { key, processes in
            newest[key].map { culprit in
                LoopAverage(
                    key: key, parent: parents[key.parent.pid]!, newest: culprit.last,
                    startsPerWindow: Double(processes.count) / covered * window,
                    cpuPercent: processes.values.reduce(0, +) / covered * 100
                )
            }
        }
    }

    /// The sightings of one process under one parent pid with one executable and
    /// name, in the crash-loop scan.
    private struct Sighting {
        struct Key: Hashable {
            var identity: ProcessIdentity
            var ppid: Int32
        }

        /// The last one seen in the walk (newest tick first: the oldest sighting).
        var last: ProcessSample
        /// The largest cumulative CPU of all of them, seconds.
        var cpu: Double
        /// When `last` was seen in the walk.
        var order: Int
    }

    /// One executable under one respawner.
    struct LoopKey: Hashable {
        var parent: ProcessIdentity
        var executable: String
    }

    /// A group's averages over the crash-loop period.
    struct LoopAverage: Equatable {
        var key: LoopKey
        var parent: ProcessSample
        /// The group's most recently started process.
        var newest: ProcessSample
        /// New processes per `loop.window_seconds`.
        var startsPerWindow: Double
        /// CPU of all of them together, percent of one core.
        var cpuPercent: Double
    }

    // MARK: - Coverage

    /// The share of a rule's period that must be covered by samples before the rule
    /// judges it.
    static let minimumCoverage = 0.8

    /// The time the sampler watched: the stretches between consecutive samples that
    /// are at most three intervals apart. A longer step means the sampler was blocked
    /// (`sysctl` stalls for up to 75 s while a simulator boots) or the Mac slept, and
    /// the rules treat the time between as missing data rather than as a quiet period.
    /// Time before the first sample is missing too.
    struct Coverage {
        struct Segment: Equatable {
            /// Monotonic seconds, as `Snapshot.time`: `(start, end]`.
            var start: Double
            var end: Double
            /// The same stretch in wall-clock microseconds, for process start times.
            var startMicros: UInt64
            var endMicros: UInt64
        }

        /// Oldest first, clipped to start at `from`.
        var segments: [Segment] = []

        init<Samples: RandomAccessCollection>(_ snapshots: Samples, from start: Double, config: Config)
        where Samples.Element: SampleTime, Samples.Index == Int {
            let limit = 3 * config.sample.intervalSeconds
            guard let first = snapshots.lastIndex(where: { $0.time <= start }) ?? snapshots.indices.first else { return }
            for (a, b) in zip(snapshots[first...], snapshots[first...].dropFirst()) {
                let wall = b.date.timeIntervalSince(a.date)
                guard b.time > start, b.time - a.time <= limit, wall <= limit else { continue }
                let from = max(a.time, start)
                let fromDate = a.date.timeIntervalSince1970 + (from - a.time)
                let segment = Segment(
                    start: from, end: b.time,
                    startMicros: Self.micros(fromDate), endMicros: Self.micros(b.date.timeIntervalSince1970)
                )
                // Adjacent stretches merge, so a steady sampler gives one segment.
                if let last = segments.last, last.end == segment.start, last.endMicros == segment.startMicros {
                    segments[segments.count - 1].end = segment.end
                    segments[segments.count - 1].endMicros = segment.endMicros
                } else {
                    segments.append(segment)
                }
            }
        }

        /// Covered seconds of `(from, to]`.
        func seconds(from: Double, to: Double) -> Double {
            segments.reduce(0) { sum, segment in sum + max(0, min(segment.end, to) - max(segment.start, from)) }
        }

        /// Whether a wall-clock moment (a process start) falls in a covered stretch.
        func contains(micros: UInt64) -> Bool {
            segments.contains { $0.startMicros < micros && micros <= $0.endMicros }
        }

        private static func micros(_ seconds: Double) -> UInt64 { UInt64(max(0, seconds * 1e6)) }
    }

    // MARK: - Formatting

    /// "86%": percent of one core, rounded.
    public static func percent(_ value: Double) -> String { "\(Int(value.rounded()))%" }

    static func minutes(_ seconds: Double) -> String {
        seconds < 60 ? "\(Int(seconds)) s" : "\(Int(seconds / 60)) min"
    }
}
