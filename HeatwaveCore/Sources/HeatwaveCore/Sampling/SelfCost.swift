import Darwin

/// This process's own CPU and its children's (`/bin/ps`, `simctl`) since `init`,
/// percent of one core. Children count once they have been waited for.
public struct SelfCost: Sendable {
    public let startTime: Double
    private let startOwn: Double
    private let startChildren: Double

    public init() {
        startTime = MonotonicClock.now()
        startOwn = Self.seconds(RUSAGE_SELF)
        startChildren = Self.seconds(RUSAGE_CHILDREN)
    }

    public struct Reading: Sendable, Equatable {
        public var ownPercent: Double
        public var childrenPercent: Double
        public var elapsedSeconds: Double
        public var totalPercent: Double { ownPercent + childrenPercent }
    }

    /// Nil during the first half second, when the average means nothing.
    public func read(now: Double = MonotonicClock.now()) -> Reading? {
        let elapsed = now - startTime
        guard elapsed > 0.5 else { return nil }
        return Reading(
            ownPercent: (Self.seconds(RUSAGE_SELF) - startOwn) / elapsed * 100,
            childrenPercent: (Self.seconds(RUSAGE_CHILDREN) - startChildren) / elapsed * 100,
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
