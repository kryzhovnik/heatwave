import Foundation

/// CPU of a recent window by who caused it, for the heat rule: a simulator with all in
/// it, a Claude session with all it started, or an app. Top CPU instead groups by name.
public struct CPULoad: Equatable, Sendable {
    public enum Source: Hashable, Sendable {
        /// The device's `launchd_sim`.
        case simulator(ProcessIdentity)
        /// The session's `claude`.
        case session(ProcessIdentity)
        case app
    }

    /// Processes that belong together, also those that exited in the window.
    public struct Part: Equatable, Sendable {
        /// A session's command; nil for an app or a simulator.
        public var command: ProcessIdentity?
        public var cpuSeconds: Double
        /// Percent of one core over the time it ran inside the window: a test run of one
        /// minute shows its real rate, not a fifth of it.
        public var percent: Double
        public var busiest: ProcessIdentity
        public var busiestName: String
        public var busiestPercent: Double
        public var runningCount: Int
        public var ranSeconds: Double
        public var endedSecondsAgo: Double?
    }

    public var source: Source
    /// The app, process or device name; "Claude session" for a session.
    public var name: String
    public var cpuSeconds: Double
    /// Percent of one core over the whole window.
    public var percent: Double
    /// Part of the CPU of all loads, 0...100.
    public var sharePercent: Double
    /// The session's command with the most CPU; for the other sources, everything.
    public var main: Part
}

extension CPUWindow {
    struct Origin: Sendable {
        var source: CPULoad.Source
        var command: ProcessIdentity?
        /// `claude`, and `heavy`, which can wait for an hour before the real command runs.
        var startsCommands = false
    }

    /// The nearest `claude` or simulator above a process, taken from its parent when it is
    /// first seen: later the parent may be gone.
    func origin(of process: ProcessSample, group: String, simulators: [Int32: SimDevice]) -> Origin {
        let identity = process.identity
        if simulators[process.pid]?.launchd == identity { return Origin(source: .simulator(identity)) }
        if process.name == Ancestry.claudeName {
            return Origin(source: .session(identity), command: identity, startsCommands: true)
        }
        guard let parent = origin(ofParent: process.ppid, startedBefore: process.startMicros), parent.source != .app else {
            return Origin(source: .app)
        }
        guard case .session = parent.source else { return parent }
        return Origin(
            source: parent.source, command: parent.startsCommands ? identity : parent.command, startsCommands: process.name == "heavy"
        )
    }

    /// The load of each source, largest first.
    public func loads(windowSeconds: Double, excluding names: Set<String>) -> [CPULoad] {
        struct Key: Hashable {
            var source: CPULoad.Source
            var name: String
        }
        let covered = coveredSeconds(windowSeconds: windowSeconds)
        guard covered > 0 else { return [] }
        var members: [Key: [Usage]] = [:]
        var total = 0.0
        for usage in usages(windowSeconds: windowSeconds) where !names.contains(usage.name) {
            let name = switch usage.origin.source {
            case .session: "Claude session"
            case let .simulator(launchd): group(of: launchd) ?? "Simulator"
            case .app: usage.group
            }
            members[Key(source: usage.origin.source, name: name), default: []].append(usage)
            total += usage.seconds
        }
        return members.map { key, all in
            let seconds = all.reduce(0) { $0 + $1.seconds }
            var main = part(all, command: nil, covered: covered)
            if case .session = key.source {
                main = Dictionary(grouping: all, by: \.origin.command)
                    .map { part($0.value, command: $0.key, covered: covered) }
                    .max { $0.cpuSeconds < $1.cpuSeconds }!
            }
            return CPULoad(
                source: key.source, name: key.name, cpuSeconds: seconds, percent: seconds / covered * 100,
                sharePercent: seconds / total * 100, main: main
            )
        }.sorted { ($0.cpuSeconds, $1.name) > ($1.cpuSeconds, $0.name) }
    }

    private func part(_ all: [Usage], command: ProcessIdentity?, covered: Double) -> CPULoad.Part {
        let ended = all.map(\.unseenSeconds).min()!
        /// The time inside the window; at least a second, so that a new process has no absurd rate.
        func percent(_ usages: [Usage]) -> Double {
            let end = usages.map(\.unseenSeconds).min()!
            let age = usages.map(\.ageSeconds).max()!
            return usages.reduce(0) { $0 + $1.seconds } / max(1, min(covered, age) - end) * 100
        }
        let byName = Dictionary(grouping: all, by: \.name).mapValues { $0.reduce(0) { $0 + $1.seconds } }
        let name = byName.max { ($0.value, $1.key) < ($1.value, $0.key) }!.key
        let busiest = all.filter { $0.name == name }.max { $0.seconds < $1.seconds }!
        return CPULoad.Part(
            command: command, cpuSeconds: all.reduce(0) { $0 + $1.seconds }, percent: percent(all),
            busiest: busiest.identity, busiestName: name, busiestPercent: percent([busiest]),
            runningCount: all.count { $0.unseenSeconds == 0 },
            ranSeconds: all.map(\.ageSeconds).max()! - ended, endedSecondsAgo: ended > 0 ? ended : nil
        )
    }
}
