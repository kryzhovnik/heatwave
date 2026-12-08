import Darwin

/// This process's own CPU and its children's (`/bin/ps`, `simctl`), percent of one
/// core: since `init` (`read`), or over the last minute or so (`recent`). Children
/// count once they have been waited for.
public struct SelfCost: Sendable {
    public let startTime: Double
    private let startOwn: Double
    private let startChildren: Double
    /// Readings of the counters for `recent`, oldest first.
    private var points: [Point]

    private struct Point: Sendable {
        var time: Double
        var own: Double
        var children: Double
    }

    public init() {
        startTime = MonotonicClock.now()
        startOwn = Self.seconds(RUSAGE_SELF)
        startChildren = Self.seconds(RUSAGE_CHILDREN)
        points = [Point(time: startTime, own: startOwn, children: startChildren)]
    }

    public struct Reading: Sendable, Equatable {
        public var ownPercent: Double
        public var childrenPercent: Double
        public var elapsedSeconds: Double
        public var totalPercent: Double { ownPercent + childrenPercent }
    }

    /// The average since `init`. Nil during the first half second, when the average
    /// means nothing.
    public func read(now: Double = MonotonicClock.now()) -> Reading? {
        Self.reading(
            from: Point(time: startTime, own: startOwn, children: startChildren),
            to: Point(time: now, own: Self.seconds(RUSAGE_SELF), children: Self.seconds(RUSAGE_CHILDREN))
        )
    }

    /// The average over the last `seconds` (since `init` while younger): call it on
    /// every tick. The window starts at the newest earlier call at least `seconds`
    /// old, so it spans `seconds` plus at most one tick.
    public mutating func recent(seconds: Double = 60, now: Double = MonotonicClock.now()) -> Reading? {
        let point = Point(time: now, own: Self.seconds(RUSAGE_SELF), children: Self.seconds(RUSAGE_CHILDREN))
        if let keep = points.lastIndex(where: { $0.time <= now - seconds }), keep > 0 {
            points.removeFirst(keep)
        }
        let reading = Self.reading(from: points[0], to: point)
        points.append(point)
        return reading
    }

    private static func reading(from start: Point, to end: Point) -> Reading? {
        let elapsed = end.time - start.time
        guard elapsed > 0.5 else { return nil }
        return Reading(
            ownPercent: (end.own - start.own) / elapsed * 100,
            childrenPercent: (end.children - start.children) / elapsed * 100,
            elapsedSeconds: elapsed
        )
    }

    static func seconds(_ who: Int32) -> Double {
        var usage = rusage()
        getrusage(who, &usage)
        return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
            + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1e6
    }
}

/// Where the sampler's own CPU goes: thread CPU time per phase of a tick, and the
/// rest of the process's own CPU (other threads, wake-ups, the UI) as "other".
/// Percent of one core since `init` or the last `take`.
public struct PhaseCost: Sendable {
    public enum Phase: String, CaseIterable, Sendable {
        /// libproc, host CPU, thermal, memory totals and `/bin/ps` (its parent side).
        case read
        /// `ProcessHistory.record`: rates, CPU series, crash-loop index.
        case record
        /// `CPUWindow.record`.
        case window
        /// The simulator children's fast poll.
        case poll
        case heat, heavy, loop
        /// Top CPU and Top Memory.
        case tops
        /// Episodes, notifications and the model update on the main thread.
        case publish
    }

    private var nanos = [UInt64](repeating: 0, count: Phase.allCases.count)
    private var startTime: Double
    private var startOwn: Double

    public init(now: Double = MonotonicClock.now()) {
        startTime = now
        startOwn = SelfCost.seconds(RUSAGE_SELF)
    }

    /// CPU time of the calling thread, nanoseconds.
    public static func threadNanos() -> UInt64 { clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) }

    public mutating func add(_ phase: Phase, nanos: UInt64) {
        self.nanos[Phase.allCases.firstIndex(of: phase)!] += nanos
    }

    /// Runs `body` and adds its thread CPU time to `phase`. `body` must not suspend.
    public mutating func measure<T>(_ phase: Phase, _ body: () throws -> T) rethrows -> T {
        let start = Self.threadNanos()
        defer { add(phase, nanos: Self.threadNanos() - start) }
        return try body()
    }

    /// Adds another tally's phases (not its "other").
    public mutating func add(_ other: PhaseCost) {
        for index in nanos.indices { nanos[index] += other.nanos[index] }
    }

    /// "read 0.05% record 0.02% … other 0.10% (own 0.30% over 60 s)", and starts over.
    public mutating func take(now: Double = MonotonicClock.now()) -> String {
        let elapsed = now - startTime
        let own = SelfCost.seconds(RUSAGE_SELF) - startOwn
        guard elapsed > 0 else { return "" }
        func percent(_ seconds: Double) -> String { String(format: "%.3f%%", seconds / elapsed * 100) }
        let phases = zip(Phase.allCases, nanos).map { phase, nanos in
            "\(phase.rawValue) \(percent(Double(nanos) / 1e9))"
        }
        let measured = Double(nanos.reduce(0, +)) / 1e9
        self = PhaseCost(now: now)
        return (phases + ["other \(percent(own - measured))"]).joined(separator: " ")
            + " (own \(percent(own)) over \(Int(elapsed.rounded())) s)"
    }
}
