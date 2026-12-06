import Foundation
import Testing
@testable import HeatwaveCore

/// `Fixtures/heavy-yes.json`: `heatwave-probe --record` with the default config for
/// 400 s while `yes > /dev/null` ran from about 10 s to 370 s, trimmed to `yes` and
/// `launchd` (a root process, read by ps every 30 s):
///
///     jq -c '[.[] | .processes |= map(select(.name == "yes" or .pid == 1))]' raw.json
@Suite struct HeavyFixtureTests {
    static let snapshots: [Snapshot] = {
        let url = Bundle.module.url(forResource: "heavy-yes", withExtension: "json", subdirectory: "Fixtures")!
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try! decoder.decode([Snapshot].self, from: Data(contentsOf: url))
    }()

    /// Replays the fixture tick by tick, as the sampler would, and returns the
    /// problems at each tick.
    static func replay(
        _ config: Config, snapshots: [Snapshot] = snapshots
    ) -> [(time: Double, problems: [Problem])] {
        var history = ProcessHistory(windowSeconds: SamplingParameters(config: config).windowSeconds)
        return snapshots.map { snapshot in
            history.append(snapshot)
            return (snapshot.time, Rules.evaluate(history: history, config: config, now: snapshot.time, userID: 501))
        }
    }

    var yesStart: Double { Self.snapshots.first { $0.processes.contains { $0.name == "yes" } }!.time }
    var yesEnd: Double { Self.snapshots.last { $0.processes.contains { $0.name == "yes" } }!.time }

    @Test func fixtureCoversTheRun() {
        #expect(yesEnd - yesStart > 330)
        #expect(Self.snapshots.last!.time > yesEnd)
        // yes holds a core on every tick but its first.
        let readings = Self.snapshots.compactMap { $0.processes.first { $0.name == "yes" }?.cpuPercent }
        #expect(readings.dropFirst().allSatisfy { $0 >= 80 })
    }

    /// Fires once yes has been seen for 5 minutes (its average is ~100%).
    @Test func heavyFiresAfterFiveMinutesAndClearsWhenYesExits() throws {
        let ticks = Self.replay(.default)
        let firing = ticks.filter { !$0.problems.isEmpty }
        let first = try #require(firing.first)
        #expect(first.time - yesStart >= 300)
        #expect(first.time - yesStart <= 300 + 2 * 2)
        let heavy = try #require(first.problems.first)
        #expect(heavy.kind == .heavy)
        #expect(heavy.title == "Heavy process: yes")
        #expect(heavy.action?.title == "Kill yes")
        // One episode: the same key on every tick from the first until yes exits.
        #expect(Set(firing.flatMap { $0.problems.map(\.key) }) == [heavy.key])
        #expect(firing.last!.time == yesEnd)
        #expect(ticks.filter { $0.time > yesEnd }.allSatisfy { $0.problems.isEmpty })
    }

    @Test func dipsUnderContentionDoNotRestartTheCount() throws {
        // Every tenth reading of yes drops to 40%, as when other work takes its core.
        var dipped = Self.snapshots
        for index in dipped.indices where index % 10 == 0 {
            for p in dipped[index].processes.indices where dipped[index].processes[p].name == "yes" {
                dipped[index].processes[p].cpuPercent = 40
            }
        }
        let first = try #require(Self.replay(.default, snapshots: dipped).first { !$0.problems.isEmpty })
        #expect(first.time - yesStart <= 300 + 2 * 2)
    }

    @Test func notifierPostsOnceAndWithdrawsOnce() {
        var notifier = Notifier()
        let effects = Self.replay(.default).map { notifier.update($0.problems) }
        #expect(effects.flatMap(\.post).count == 1)
        #expect(effects.flatMap(\.withdraw).count == 1)
    }

    @Test func shorterMinutesFireSooner() throws {
        var config = Config.default
        config.heavy.minutes = 1
        let first = try #require(Self.replay(config).first { !$0.problems.isEmpty })
        #expect(first.time - yesStart >= 60)
        #expect(first.time - yesStart <= 64)
    }

    @Test func ignoredProcessNeverFires() {
        var config = Config.default
        config.ignoreProcesses = ["yes"]
        #expect(Self.replay(config).allSatisfy { $0.problems.isEmpty })
    }
}
