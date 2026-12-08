import Foundation
import Testing
@testable import HeatwaveCore

/// `Rules.loopAverages` scans only `ProcessHistory.youngProcesses`. These tests replay
/// recordings and generated histories tick by tick and compare every tick's result
/// with the full rescan of every kept snapshot that the rule did before (the oracle).

/// The crash-loop averages as computed before the young-process index: every process
/// of every snapshot in the period. `snapshots` are the kept ones, oldest first.
private func oracleLoopAverages(
    _ snapshots: [Snapshot], latest: Snapshot, config: Config, ignored: Set<String>
) -> [Rules.LoopAverage] {
    let window = config.loop.windowSeconds
    let period = max(config.loop.sustainSeconds, window)
    let respawners = Set(config.loop.parents)
    let coverage = Rules.Coverage(snapshots, from: latest.time - period, config: config)
    let covered = coverage.seconds(from: latest.time - period, to: latest.time)
    guard covered >= Rules.minimumCoverage * period, let earliest = coverage.segments.first?.startMicros else { return [] }
    var parents: [Int32: ProcessSample] = [:]
    for process in latest.processes where respawners.contains(process.name) {
        parents[process.pid] = parents[process.pid] ?? process
    }
    guard !parents.isEmpty else { return [] }
    var cpu: [Rules.LoopKey: [ProcessIdentity: Double]] = [:]
    var newest: [Rules.LoopKey: ProcessSample] = [:]
    func consider(_ process: ProcessSample) {
        guard process.startMicros > earliest, let parent = parents[process.ppid],
              parent.startMicros <= process.startMicros, coverage.contains(micros: process.startMicros),
              !ignored.contains(process.name) else { return }
        let key = Rules.LoopKey(parent: parent.identity, executable: process.executable)
        cpu[key, default: [:]][process.identity] = max(cpu[key]?[process.identity] ?? 0, process.cpuSeconds ?? 0)
        if process.startMicros >= newest[key]?.startMicros ?? 0 { newest[key] = process }
    }
    for snapshot in snapshots.reversed() {
        guard snapshot.time > latest.time - period - 3 * config.sample.intervalSeconds else { break }
        for process in snapshot.processes { consider(process) }
        for process in snapshot.exited { consider(process) }
    }
    return cpu.compactMap { key, processes in
        newest[key].map { culprit in
            Rules.LoopAverage(
                key: key, parent: parents[key.parent.pid]!, newest: culprit,
                startsPerWindow: Double(processes.count) / covered * window,
                cpuPercent: processes.values.reduce(0, +) / covered * 100
            )
        }
    }
}

/// Replays `snapshots` one by one, as the sampler appends them, with the config of
/// each tick (`config(index)`: it may change mid-replay, as a reload does), and
/// returns the ticks whose index result differs from the oracle's, and how many
/// ticks had any group.
private func compare(
    _ snapshots: [Snapshot], ignored: Set<String> = [], config: (Int) -> Config
) -> (mismatches: [String], ticksWithGroups: Int) {
    var history = ProcessHistory(windowSeconds: SamplingParameters(config: config(0)).windowSeconds)
    var kept: [Snapshot] = []
    var mismatches: [String] = []
    var withGroups = 0
    for (index, snapshot) in snapshots.enumerated() {
        let config = config(index)
        let windowSeconds = SamplingParameters(config: config).windowSeconds
        history.windowSeconds = windowSeconds
        history.append(snapshot)
        kept.append(snapshot)
        if let keep = kept.firstIndex(where: { $0.time >= snapshot.time - windowSeconds }), keep > 0 {
            kept.removeFirst(keep)
        }
        let actual = Rules.loopAverages(history, latest: snapshot, config: config, ignored: ignored)
        let expected = oracleLoopAverages(kept, latest: snapshot, config: config, ignored: ignored)
        if !expected.isEmpty { withGroups += 1 }
        if let difference = difference(actual, expected) {
            mismatches.append("tick \(index) at \(snapshot.time): \(difference)")
        }
    }
    return (mismatches, withGroups)
}

/// Nil when both have the same groups with the same values; the CPU sums may differ
/// in the last bits (dictionary order).
private func difference(_ actual: [Rules.LoopAverage], _ expected: [Rules.LoopAverage]) -> String? {
    let actual = Dictionary(uniqueKeysWithValues: actual.map { ($0.key, $0) })
    let expected = Dictionary(uniqueKeysWithValues: expected.map { ($0.key, $0) })
    guard Set(actual.keys) == Set(expected.keys) else {
        return "groups \(actual.keys.map(\.executable).sorted()) vs \(expected.keys.map(\.executable).sorted())"
    }
    for (key, want) in expected {
        let got = actual[key]!
        guard got.parent == want.parent, got.newest == want.newest, got.startsPerWindow == want.startsPerWindow,
              abs(got.cpuPercent - want.cpuPercent) <= 1e-9 * max(1, abs(want.cpuPercent)) else {
            return "\(key.executable): \(got) vs \(want)"
        }
    }
    return nil
}

private extension Config {
    func with(_ edit: (inout Config) -> Void) -> Config {
        var config = self
        edit(&config)
        return config
    }
}

@Suite struct LoopIndexOracleTests {
    @Test func brokenIPhone18ProFixture() {
        let result = compare(LoopFixtureTests.snapshots) { _ in .default }
        #expect(result.mismatches.isEmpty, "\(result.mismatches.prefix(3))")
        #expect(result.ticksWithGroups > 50)
    }

    @Test func healthyIPhone18ProMaxFixture() {
        let result = compare(LoopFixtureTests.healthy) { _ in .default }
        #expect(result.mismatches.isEmpty, "\(result.mismatches.prefix(3))")
        #expect(result.ticksWithGroups > 50)
    }

    @Test func syntheticFixture() {
        let result = compare(SyntheticLoopFixtureTests.snapshots) { _ in SyntheticLoopFixtureTests.config }
        #expect(result.mismatches.isEmpty, "\(result.mismatches.prefix(3))")
        #expect(result.ticksWithGroups > 10)
    }

    @Test func configReloadsMidReplay() {
        // The period grows and shrinks and the respawners change while replaying, as a
        // config reload does; the kept window follows the config.
        let configs: [Config] = [
            .default,
            Config.default.with { $0.loop.sustainSeconds = 60 },
            Config.default.with { $0.loop.sustainSeconds = 400; $0.loop.parents = ["launchd_sim"] },
            Config.default.with { $0.loop.windowSeconds = 10; $0.loop.sustainSeconds = 20 },
            Config.default.with { $0.heavy.minutes = 1; $0.loop.parents = [] },
        ]
        let broken = compare(LoopFixtureTests.snapshots) { configs[($0 / 25) % configs.count] }
        #expect(broken.mismatches.isEmpty, "\(broken.mismatches.prefix(3))")
        let healthy = compare(LoopFixtureTests.healthy, ignored: ["xpcproxy_sim"]) { configs[($0 / 40) % configs.count] }
        #expect(healthy.mismatches.isEmpty, "\(healthy.mismatches.prefix(3))")
    }

    @Test func generatedHistories() {
        var ticksWithGroups = 0
        for seed in 1...40 {
            var generator = HistoryGenerator(seed: UInt64(seed))
            let snapshots = generator.snapshots(count: 250)
            let config = Config.default.with {
                $0.loop.sustainSeconds = [0, 20, 60, 180][seed % 4]
                $0.loop.parents = ["launchd_sim", "launchd", "bash"]
            }
            let result = compare(snapshots, ignored: seed % 3 == 0 ? ["helper"] : []) { _ in config }
            #expect(result.mismatches.isEmpty, "seed \(seed): \(result.mismatches.prefix(3))")
            ticksWithGroups += result.ticksWithGroups
        }
        #expect(ticksWithGroups > 2_000)
    }
}

/// Random histories with what the recordings lack: many old processes, reused
/// pids, parents younger than a child with their pid, a parent that exits and comes
/// back, a child that execs or is adopted by launchd, gaps (a blocked sysctl,
/// sleep), and wall-clock jumps forward while the monotonic time runs on.
private struct HistoryGenerator {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    /// SplitMix64.
    private mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    private mutating func chance(_ p: Double) -> Bool { Double(next() % 1_000_000) / 1_000_000 < p }
    private mutating func int(_ range: ClosedRange<Int>) -> Int {
        range.lowerBound + Int(next() % UInt64(range.count))
    }

    private struct Live {
        var sample: ProcessSample
        /// Monotonic times: a child lives on through a wall-clock jump.
        var born: Double
        var death: Double
        var cpuPerSecond: Double
    }

    mutating func snapshots(count: Int) -> [Snapshot] {
        var time = 0.0
        var wall = 1_800_000_000.0
        func micros(_ wall: Double) -> UInt64 { UInt64(wall * 1e6) }
        let names = ["PosterBoard", "SetStore", "perl", "helper"]
        let parentNames = ["launchd_sim", "launchd", "bash", "zsh"]
        // Parents 100…103; old processes 200…259, started an hour ago.
        var parents: [Int32: ProcessSample] = [:]
        for (index, name) in parentNames.enumerated() {
            let pid = Int32(100 + index)
            parents[pid] = ProcessSample(pid: pid, ppid: 1, uid: 501, name: name, startMicros: micros(wall - 3_600))
        }
        let old: [ProcessSample] = (0..<60).map { (index: Int) -> ProcessSample in
            let name = names[index % 4]
            let start: Double = wall - 3_600 + Double(index)
            return ProcessSample(
                pid: Int32(200 + index), ppid: Int32(100 + index % 4), uid: 501, name: name,
                path: "/bin/" + name, startMicros: micros(start), cpuSeconds: Double(index)
            )
        }
        var live: [Live] = []
        var nextPID: Int32 = 1_000
        var result: [Snapshot] = []
        for _ in 0..<count {
            // A step: usually 2 s; sometimes a gap (blocked sysctl, sleep), and the wall
            // clock sometimes jumps forward on its own.
            var step = 2.0
            if chance(0.03) { step = Double(int(7...80)) }
            var wallStep = step
            if chance(0.02) { wallStep += Double(int(30...4_000)) }
            if chance(0.02) { wallStep = step + Double(int(1...6)) / 10 }
            let previousWall = wall
            time += step
            wall += wallStep
            // Children started since the previous tick, some already gone (exited).
            var exited: [ProcessSample] = []
            for _ in 0..<int(0...3) {
                let parentPID = Int32(100 + int(0...3))
                let name = names[int(0...3)]
                let offset = Double(int(1...19)) / 10
                let start = previousWall + offset
                let born = time - step + offset
                // Reuse a pid now and then: a new process with an old number.
                let pid: Int32 = chance(0.1) ? Int32(1_000 + int(0...max(0, Int(nextPID) - 1_000))) : nextPID
                if pid == nextPID { nextPID += 1 }
                let sample = ProcessSample(
                    pid: pid, ppid: parentPID, uid: 501, name: name, path: chance(0.8) ? "/bin/\(name)" : nil,
                    startMicros: micros(start), cpuSeconds: 0
                )
                // Most live seconds; some for minutes, past the crash-loop period.
                let life = Double(chance(0.8) ? int(1...12) : int(20...400))
                let rate = Double(int(0...10)) / 10
                if born + life < time {
                    var gone = sample
                    gone.cpuSeconds = life * rate
                    exited.append(gone)
                } else {
                    live.append(Live(sample: sample, born: born, death: born + life, cpuPerSecond: rate))
                }
            }
            live.removeAll { $0.death <= time }
            for index in live.indices {
                let age = time - live[index].born
                live[index].sample.cpuSeconds = chance(0.05) ? nil : age * live[index].cpuPerSecond
                // An exec: same pid and start, another executable and name.
                if chance(0.02) {
                    let name = names[int(0...3)]
                    live[index].sample.name = name
                    // Mostly a new path too; sometimes only the name differs.
                    if !chance(0.3) { live[index].sample.path = chance(0.5) ? "/usr/bin/\(name)" : nil }
                }
                // Its parent exits: launchd adopts it.
                if chance(0.02) { live[index].sample.ppid = 101 }
            }
            // A parent restarts: a new start time for its pid, younger than its children.
            if chance(0.02) {
                let pid = Int32(100 + int(0...3))
                parents[pid]!.startMicros = micros(wall - 0.5)
            }
            let present = parents.values.sorted { $0.pid < $1.pid }.filter { _ in !chance(0.02) }
            result.append(Snapshot(
                time: time, date: Date(timeIntervalSince1970: wall),
                processes: present + old + live.map(\.sample), totalCPUPercent: nil, cpuCount: 8,
                memory: MemoryTotals(usedBytes: 1, totalBytes: 2), thermal: .nominal, psRan: false,
                exited: exited
            ))
        }
        return result
    }
}
