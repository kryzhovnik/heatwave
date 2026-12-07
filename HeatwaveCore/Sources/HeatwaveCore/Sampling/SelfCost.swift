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
