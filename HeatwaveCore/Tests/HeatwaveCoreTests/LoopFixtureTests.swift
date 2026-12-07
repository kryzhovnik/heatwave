import Foundation
import Testing
@testable import HeatwaveCore

/// `Fixtures/loop-broken-iphone-18-pro.json` and `loop-healthy-iphone-18-pro-max.json`:
/// `heatwave-probe --record` with the default config, with `xcrun simctl boot` about
/// 4 s in: the broken iPhone 18 Pro (C2097C5F-E30D-4867-8E0B-AD0C2D2A6CEC) for 370 s,
/// the healthy iPhone 18 Pro Max (88DD502C-02C7-4544-8368-44E4C369E0AF) for 400 s.
/// Trimmed to the `launchd_sim` and its children whose executable had more than one
/// PID (only those can loop), without paths and memory:
///
///     jq '([.[] | (.processes + .exited)[] | {name, pid}] | unique | group_by(.name)
///          | map(select(length > 1) | .[0].name)) as $multi | …'
///
/// `sysctl(KERN_PROC_ALL)` blocks while a simulator boots, so both have gaps
/// (broken: 36 s at 62 s; healthy: 10 s, 15 s, and 59 s at 72 s after boot).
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

    @Test func posterBoardLoopFiresAfterTheSustainPeriod() throws {
        let ticks = Self.replay(.default)
        let first = try #require(ticks.first { !$0.problems.isEmpty })
        // The loop starts ~2 min after boot; the 180 s average crosses the thresholds
        // once 144 s of it are sampled (the 36 s boot stall is left out), ~250 s.
        #expect(first.time - bootTime >= 180)
        #expect(first.time - bootTime <= 330)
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

    static let healthy = loadFixture("loop-healthy-iphone-18-pro-max")

    @Test func healthyDeviceDoesNotFire() {
        #expect(Self.healthy.contains { !$0.simulators.isEmpty })
        #expect(Self.replay(.default, snapshots: Self.healthy).allSatisfy { $0.problems.isEmpty })
    }

    /// The highest 180 s averages of any group on each device, once 80% of the period
    /// is sampled (printed for the record). Broken: PosterBoard, 6.0 starts per 30 s
    /// and 52% CPU; healthy: at most 2.6 starts and 4% CPU.
    @Test func theDevicesSeparate() {
        func highest(_ snapshots: [Snapshot]) -> (starts: Double, cpu: Double, both: Double) {
            var history = ProcessHistory(windowSeconds: SamplingParameters(config: .default).windowSeconds)
            var result = (starts: 0.0, cpu: 0.0, both: 0.0)
            for snapshot in snapshots {
                history.append(snapshot)
                for group in Rules.loopAverages(history, latest: snapshot, config: .default, ignored: []) {
                    result.starts = max(result.starts, group.startsPerWindow)
                    result.cpu = max(result.cpu, group.cpuPercent)
                    // How far the group gets toward both thresholds at once.
                    result.both = max(result.both, min(group.startsPerWindow / 4, group.cpuPercent / 30))
                }
            }
            print("highest 180 s averages: \(result)")
            return result
        }
        let broken = highest(Self.snapshots)
        let healthy = highest(Self.healthy)
        #expect(broken.starts >= 5.5 && broken.cpu >= 45 && broken.both >= 1.3)
        #expect(healthy.cpu < 20 && healthy.both < 0.7)
    }
}

/// `Fixtures/loop-synthetic-crashloop.json`: `heatwave-probe --record` with the
/// default config for 60 s while `scripts/crashloop.sh 50` ran, trimmed to the perl
/// children and their bash parent. Not a simulator: no fast poll, so a child that
/// lives between two ticks is missed and the CPU reads ~40% of a real ~100%.
/// Replayed with `scripts/crashloop.json5`, which makes bash a respawner.
@Suite struct SyntheticLoopFixtureTests {
    static let snapshots = loadFixture("loop-synthetic-crashloop")
    static let config: Config = {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().appending(path: "../../../scripts/crashloop.json5").standardized
        return try! Config.parse(Data(contentsOf: url))
    }()

    @Test func perlLoopFiresUnderBash() throws {
        let ticks = LoopFixtureTests.replay(Self.config, snapshots: Self.snapshots)
        let first = try #require(ticks.first { !$0.problems.isEmpty })
        #expect(first.time - Self.snapshots[0].time <= 30 + Self.config.loop.sustainSeconds)
        let loop = try #require(first.problems.first)
        #expect(loop.title == "Crash loop: perl")
        #expect(loop.detail.hasPrefix("Restarted by bash · "))
        #expect(loop.action == nil)
        // The loop stops 50 s in; the problem clears once the window has no new perl.
        #expect(ticks.last!.problems.isEmpty)
    }

    @Test func defaultsIgnoreIt() {
        #expect(LoopFixtureTests.replay(.default, snapshots: Self.snapshots).allSatisfy { $0.problems.isEmpty })
    }
}

func loadFixture(_ name: String) -> [Snapshot] {
    let url = Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures")!
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return try! decoder.decode([Snapshot].self, from: Data(contentsOf: url))
}
