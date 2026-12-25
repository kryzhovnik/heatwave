import Foundation

/// Time without the hours the Mac slept. Nothing can use a server or a simulator then,
/// so a weekend with a closed lid is not idle time.
public struct AwakeTime: Sendable, Equatable {
    private struct Sleep: Sendable, Equatable {
        var end: Date
        var seconds: Double
    }

    private var sleeps: [Sleep] = []
    private var watchedSince: Date?
    private var last: (time: Double, date: Date)?

    private static let keptDays = 30.0
    /// The two clocks drift apart by less than this between two samples.
    private static let shortestSleep = 5.0

    public init() {}

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.sleeps == rhs.sleeps && lhs.watchedSince == rhs.watchedSince }

    /// `Snapshot.time` stops while the Mac sleeps, and its date does not.
    public mutating func observe(_ snapshot: Snapshot) {
        if let last {
            let slept = snapshot.date.timeIntervalSince(last.date) - (snapshot.time - last.time)
            if slept > Self.shortestSleep { sleeps.append(Sleep(end: snapshot.date, seconds: slept)) }
            sleeps.removeAll { snapshot.date.timeIntervalSince($0.end) > Self.keptDays * 86_400 }
        }
        watchedSince = watchedSince ?? snapshot.date
        last = (snapshot.time, snapshot.date)
    }

    public func slept(from start: Date, to end: Date) -> Double {
        sleeps.reduce(0) { sum, sleep in
            guard sleep.end > start, sleep.end <= end else { return sum }
            return sum + min(sleep.seconds, sleep.end.timeIntervalSince(start))
        }
    }

    public func seconds(from start: Date, to end: Date) -> Double {
        end.timeIntervalSince(start) - slept(from: start, to: end)
    }

    /// A lower bound: sleep before Heatwave started to watch is not known, so the time
    /// before that does not count.
    public func idleSeconds(since lastUse: Date, now: Date) -> Double {
        max(0, seconds(from: max(lastUse, watchedSince ?? lastUse), to: now))
    }
}
