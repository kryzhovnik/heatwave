import Foundation

/// Holds each problem until its condition has failed for `episode.clear_seconds`, so
/// a crash loop that pauses for a few seconds, or a thermal state that dips to
/// nominal and back, stays one episode: the glyph, the popover and the notification
/// do not flap.
///
/// The count starts at the first sample on which the rules no longer report the
/// problem, so the first sample after a long sampler stall does not clear it at once.
/// A held problem keeps its last version. A problem whose `subject` (the heavy
/// process, the loop's respawner) is no longer running clears at once: its action
/// has nothing left to act on. Pure: the app's `Sampler` calls it after the rules.
public struct Episodes: Equatable, Sendable {
    private struct Held: Equatable, Sendable {
        var problem: Problem
        /// When the rules first stopped reporting the problem; nil while they do.
        var failingSince: Double?
    }

    private var held: [String: Held] = [:]

    public init() {}

    /// The problems to show at `latest`: `problems` (the rules' result) plus the
    /// held ones, worst first.
    public mutating func update(_ problems: [Problem], latest: Snapshot, clearSeconds: Double) -> [Problem] {
        let now = latest.time
        let reported = Set(problems.map(\.key))
        var running: Set<ProcessIdentity>?
        for (key, entry) in held where !reported.contains(key) {
            let since = entry.failingSince ?? now
            var gone = false
            if let subject = entry.problem.subject {
                if running == nil { running = Set(latest.processes.map(\.identity)) }
                gone = !running!.contains(subject)
            }
            if gone || now - since >= clearSeconds {
                held[key] = nil
            } else {
                held[key]?.failingSince = since
            }
        }
        for problem in problems {
            held[problem.key] = Held(problem: problem, failingSince: nil)
        }
        return held.values.map(\.problem).worstFirst()
    }
}
