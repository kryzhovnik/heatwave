import Foundation
import Testing
@testable import HeatwaveCore

/// `Fixtures/loop-broken-iphone-18-pro.json`: `heatwave-probe --record` with the
/// default config for 150 s, with `xcrun simctl boot` of the broken iPhone 18 Pro
/// (C2097C5F-E30D-4867-8E0B-AD0C2D2A6CEC) about 4 s in. Trimmed to its `launchd_sim`
/// and the children whose executable had more than one PID (only those can loop),
/// without paths and memory:
///
///     jq '([.[] | (.processes + .exited)[] | {name, pid}] | unique | group_by(.name)
///          | map(select(length > 1) | .[0].name)) as $multi | …'
///
/// The sampler stalled for 43 s right after the boot (`sysctl(KERN_PROC_ALL)` blocks
/// while a simulator boots), so the fixture has a gap there.
@Suite struct LoopFixtureTests {
    static let snapshots = loadFixture("loop-broken-iphone-18-pro")

    /// Crash-loop problems only: the Mac was at thermal state fair during the boot,
    /// so the heat rule fires too.
    static func replay(_ config: Config, snapshots: [Snapshot] = snapshots) -> [(time: Double, problems: [Problem])] {
        var history = ProcessHistory(windowSeconds: SamplingParameters(config: config).windowSeconds)
        return snapshots.map { snapshot in
            history.append(snapshot)
            return (snapshot.time, Rules.evaluate(history: history, config: config, now: snapshot.time, userID: 501)
                .filter { $0.kind == .loop })
        }
    }

    var bootTime: Double { Self.snapshots.first { !$0.simulators.isEmpty }!.time }

    @Test func posterBoardLoopFiresWithinNinetySecondsOfBoot() throws {
        let ticks = Self.replay(.default)
        let first = try #require(ticks.first { !$0.problems.isEmpty })
        #expect(first.time - bootTime <= 90)
        let loop = try #require(first.problems.first)
        #expect(loop.kind == .loop)
        #expect(loop.title == "Crash loop: PosterBoard")
        #expect(loop.detail.hasPrefix("iPhone 18 Pro simulator · "))
        guard case let .stop(.simulator(device)) = loop.action else {
            Issue.record("expected a simulator shutdown, got \(String(describing: loop.action))")
            return
        }
        #expect(device.udid == "C2097C5F-E30D-4867-8E0B-AD0C2D2A6CEC")
        // Only PosterBoard: xpcproxy_sim restarts more often but uses no CPU.
        #expect(Set(ticks.flatMap { $0.problems.map(\.title) }) == ["Crash loop: PosterBoard"])
    }

    @Test func oneEpisodeOnceTheLoopIsSteady() {
        var notifier = Notifier()
        let posts = Self.replay(.default).map { notifier.update($0.problems).post.count }
        #expect(posts.reduce(0, +) == 1)
    }

    @Test func fastPollAddsChildrenTheTicksMissed() {
        #expect(Self.snapshots.contains { $0.exited.contains { $0.name == "PosterBoard" } })
    }
}

/// `Fixtures/loop-synthetic-crashloop.json`: `heatwave-probe --record` with the
/// default config for 60 s while `scripts/crashloop.sh 50` ran, trimmed to the perl
/// children and their bash parent. Not a simulator: no fast poll, so a child that
/// lives between two ticks is missed and the CPU reads ~40% of a real ~100%.
@Suite struct SyntheticLoopFixtureTests {
    static let snapshots = loadFixture("loop-synthetic-crashloop")

    @Test func perlLoopFiresAndKillsItsOwnBashParent() throws {
        let ticks = LoopFixtureTests.replay(.default, snapshots: Self.snapshots)
        let first = try #require(ticks.first { !$0.problems.isEmpty })
        #expect(first.time - Self.snapshots[0].time <= 30)
        let loop = try #require(first.problems.first)
        #expect(loop.title == "Crash loop: perl")
        #expect(loop.detail.hasPrefix("Restarted by bash · "))
        #expect(loop.action?.title == "Kill bash")
        // The loop stops 50 s in; the problem clears once the window has no new perl.
        #expect(ticks.last!.problems.isEmpty)
    }
}

func loadFixture(_ name: String) -> [Snapshot] {
    let url = Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures")!
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return try! decoder.decode([Snapshot].self, from: Data(contentsOf: url))
}
