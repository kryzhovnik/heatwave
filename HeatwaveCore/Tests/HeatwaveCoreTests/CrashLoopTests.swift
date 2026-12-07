import Foundation
import Testing
@testable import HeatwaveCore

private let me: UInt32 = 501
/// Wall clock of monotonic time 0 in the hand-built snapshots.
private let epoch = 1_800_000_000.0

private func micros(_ time: Double) -> UInt64 { UInt64((epoch + time) * 1e6) }

private let launchd = ProcessSample(
    pid: 100, ppid: 1, uid: me, name: "launchd_sim", path: "/sim/launchd_sim", startMicros: micros(-600)
)
private let device = SimDevice(
    udid: "C2097C5F-E30D-4867-8E0B-AD0C2D2A6CEC", name: "iPhone 18 Pro", launchd: launchd.identity
)

/// A child of `parent` started at `start` with `cpu` seconds of CPU so far.
private func child(
    _ pid: Int32, start: Double, cpu: Double?, name: String = "PosterBoard", parent: ProcessSample = launchd
) -> ProcessSample {
    ProcessSample(
        pid: pid, ppid: parent.pid, uid: me, name: name, path: "/sim/\(name)",
        startMicros: micros(start), cpuSeconds: cpu
    )
}

private func snapshot(
    _ time: Double, _ processes: [ProcessSample], exited: [ProcessSample] = [], simulators: [SimDevice] = [device]
) -> Snapshot {
    Snapshot(
        time: time, date: Date(timeIntervalSince1970: epoch + time), processes: processes,
        totalCPUPercent: nil, cpuCount: 8, memory: MemoryTotals(usedBytes: 1, totalBytes: 2),
        thermal: .nominal, psRan: false, simulators: simulators, exited: exited
    )
}

/// Every 2 s through `through`: a child restarted every `every` seconds that uses
/// `cpuPerLife` seconds of CPU over its life of `life` seconds. A child that exited
/// since the previous sample is in `exited` with all its CPU, as the fast poll of a
/// simulator's children reports it.
private func loop(
    through: Double, every: Double = 5, life: Double = 3, cpuPerLife: Double, parent: ProcessSample = launchd,
    simulators: [SimDevice] = [device], name: String = "PosterBoard"
) -> [Snapshot] {
    stride(from: 0.0, through: through, by: 2).map { time in
        var alive: [ProcessSample] = []
        var exited: [ProcessSample] = []
        for (index, start) in stride(from: 0.0, through: time, by: every).enumerated() {
            let pid = Int32(1000 + index)
            if time - start < life {
                alive.append(child(pid, start: start, cpu: cpuPerLife * (time - start) / life, name: name, parent: parent))
            } else if start + life > time - 2 {
                exited.append(child(pid, start: start, cpu: cpuPerLife, name: name, parent: parent))
            }
        }
        return snapshot(time, [parent] + alive, exited: exited, simulators: simulators)
    }
}

/// The snapshots with each child (in `processes` and `exited`) changed or removed.
private func editChildren(_ snapshots: [Snapshot], _ edit: (ProcessSample) -> ProcessSample?) -> [Snapshot] {
    snapshots.map { snapshot in
        var edited = snapshot
        edited.processes = snapshot.processes.compactMap { $0.ppid == launchd.pid ? edit($0) : $0 }
        edited.exited = snapshot.exited.compactMap(edit)
        return edited
    }
}

/// The defaults without the sustain period, so a short hand-built loop fires.
private let instant: Config = {
    var config = Config.default
    config.loop.sustainSeconds = 0
    return config
}()

private func evaluate(_ snapshots: [Snapshot], _ config: Config = instant) -> [Problem] {
    let history = ProcessHistory(windowSeconds: 400, snapshots: snapshots)
    return Rules.evaluate(history: history, config: config, now: history.latest!.time, userID: me)
}

/// The times of the snapshots at which the rules report a problem, replayed one by one.
private func replay(_ snapshots: [Snapshot], _ config: Config) -> [Double] {
    var history = ProcessHistory(windowSeconds: 400)
    return snapshots.compactMap { snapshot in
        history.append(snapshot)
        return Rules.evaluate(history: history, config: config, now: snapshot.time, userID: me).isEmpty ? nil : snapshot.time
    }
}

/// A hand-built process's start, in the snapshots' monotonic seconds.
private func start(of process: ProcessSample) -> Double { Double(process.startMicros) / 1e6 - epoch }

@Suite struct CrashLoopRuleTests {
    @Test func simulatorLoopIsCriticalAndShutsTheDeviceDown() throws {
        // A new PosterBoard every 5 s, 3 s of CPU each: 6 in 30 s, 60% CPU.
        // Defaults: averaged over 180 s, judged once 80% of it (144 s) is sampled.
        #expect(evaluate(loop(through: 140, cpuPerLife: 3), .default).isEmpty)
        #expect(evaluate(loop(through: 150, cpuPerLife: 3), .default).count == 1)
        let problems = evaluate(loop(through: 60, cpuPerLife: 3))
        let loop = try #require(problems.first)
        #expect(problems.count == 1)
        #expect(loop.kind == .loop)
        #expect(loop.level == .critical)
        #expect(loop.key == "loop:100:\(launchd.startMicros):/sim/PosterBoard")
        #expect(loop.title == "Crash loop: PosterBoard")
        #expect(loop.detail.hasPrefix("iPhone 18 Pro simulator · "))
        #expect(loop.culprit?.name == "PosterBoard")
        #expect(loop.action == .stop(.simulator(device)))
        #expect(loop.action?.title == "Shut down iPhone 18 Pro")
        #expect(loop.action?.buttonTitle == "Shut Down")
    }

    @Test func churnWithoutCPUIsNoProblem() {
        // SetStoreUpdateService on a healthy device: many PIDs, little CPU.
        #expect(evaluate(loop(through: 60, every: 2, life: 1, cpuPerLife: 0.05, name: "SetStoreUpdateService")).isEmpty)
    }

    @Test func fewerThanMinPidsIsNoProblem() {
        // One restart every 11 s: 3 in 30 s, however much CPU.
        #expect(evaluate(loop(through: 60, every: 11, life: 10, cpuPerLife: 10)).isEmpty)
    }

    @Test func processesStartedBeforeTheWindowAreNotNew() {
        // Eight helpers of one app, started long ago and busy, seen for the first time.
        let helpers = (0..<8).map { child(Int32(200 + $0), start: -3_600, cpu: 900, name: "Helper") }
        #expect(evaluate([snapshot(0, [launchd] + helpers), snapshot(2, [launchd] + helpers)]).isEmpty)
    }

    @Test func childrenSeenOnlyBetweenTicksCount() throws {
        // Each child lives less than a tick: only the fast poll saw it.
        let snapshots = stride(from: 0.0, through: 30, by: 2).map { time in
            snapshot(time, [launchd], exited: time == 0 ? [] : [child(Int32(time) + 500, start: time - 1.5, cpu: 1)])
        }
        let loop = try #require(evaluate(snapshots).first)
        #expect(loop.kind == .loop)
        #expect(loop.detail == "iPhone 18 Pro simulator · 50% CPU")  // 15 s of CPU over 30 s
    }

    @Test func oneEpisodeWhileTheLoopGoesOn() {
        let snapshots = loop(through: 90, cpuPerLife: 3)
        var notifier = Notifier()
        var history = ProcessHistory(windowSeconds: 400)
        var posts: [Problem] = []
        for snapshot in snapshots {
            history.append(snapshot)
            posts += notifier.update(Rules.evaluate(history: history, config: instant, now: snapshot.time, userID: me)).post
        }
        #expect(posts.count == 1)
    }

    @Test func loopEndsWhenItsParentIsGone() {
        // The simulator was shut down: launchd_sim and its children are gone.
        let snapshots = loop(through: 60, cpuPerLife: 3) + [snapshot(62, [], simulators: [])]
        #expect(evaluate(snapshots).isEmpty)
    }

    @Test func parentNotARespawnerIsNoProblem() {
        // A build tool starting many short compilers.
        let driver = ProcessSample(pid: 300, ppid: 1, uid: me, name: "swift-driver", startMicros: micros(-10))
        #expect(evaluate(loop(through: 60, cpuPerLife: 3, parent: driver, simulators: [], name: "swift-frontend")).isEmpty)
    }

    @Test func configuredParentCountsWithoutAction() throws {
        let bash = ProcessSample(pid: 300, ppid: 1, uid: me, name: "bash", path: "/bin/bash", startMicros: micros(-10))
        var config = instant
        config.loop.parents.append("bash")
        let loop = try #require(evaluate(loop(through: 60, cpuPerLife: 3, parent: bash, simulators: [], name: "perl"), config).first)
        #expect(loop.title == "Crash loop: perl")
        #expect(loop.detail.hasPrefix("Restarted by bash · "))
        #expect(loop.action == nil)
    }

    @Test func launchdLoopHasNoAction() throws {
        let root = ProcessSample(pid: 1, ppid: 0, uid: 0, name: "launchd", startMicros: micros(-9_000))
        let loop = try #require(evaluate(loop(through: 60, cpuPerLife: 3, parent: root, simulators: [], name: "crashd")).first)
        #expect(loop.detail.hasPrefix("Restarted by launchd · "))
        #expect(loop.action == nil)
    }

    @Test func firesOnceMostOfTheSustainPeriodIsSampled() throws {
        var config = Config.default
        config.loop.sustainSeconds = 60
        let firing = replay(loop(through: 150, cpuPerLife: 3), config)
        // Judged from 48 s (80% of 60 s); the loop runs from the start.
        let first = try #require(firing.first)
        #expect(first >= 48)
        #expect(first <= 52)
        #expect(firing.last == 150)
    }

    @Test func aDipBelowTheThresholdDoesNotRestartTheCount() {
        // The broken simulator's PosterBoard runs near the 30% threshold: for 30 s the
        // restarts use 1 s of CPU each (20%), otherwise 2.4 s (48%). Every sample of
        // the last 180 s did not hold, but the average did.
        let snapshots = editChildren(loop(through: 400, cpuPerLife: 2.4)) { process in
            var process = process
            if (200..<230).contains(start(of: process)), let cpu = process.cpuSeconds { process.cpuSeconds = cpu / 2.4 }
            return process
        }
        let firing = replay(snapshots, .default)
        // Judged from 144 s (80% of 180 s), then on every sample through the dip.
        #expect(firing == Array(stride(from: 144.0, through: 400, by: 2)))
    }

    @Test func aPauseLowersTheAverageBelowTheThreshold() {
        var config = Config.default
        config.loop.sustainSeconds = 60
        // No PosterBoard starts from 110 s on: at 150 s the last 60 s hold 4 starts.
        let snapshots = editChildren(loop(through: 150, cpuPerLife: 3)) { start(of: $0) < 110 ? $0 : nil }
        #expect(evaluate(snapshots, config).isEmpty)
    }

    @Test func aBootTransientDoesNotFire() {
        // The healthy iPhone 18 Pro Max, run 1 of ticket 06: MercuryPosterExtension
        // restarted 6 times in 30 s at ~60% CPU during the boot, then stopped. Over
        // 180 s that is 1 start per 30 s at 10% CPU.
        let snapshots = editChildren(loop(through: 400, cpuPerLife: 3, name: "MercuryPosterExtension")) {
            (100..<130).contains(start(of: $0)) ? $0 : nil
        }
        #expect(replay(snapshots, .default).isEmpty)
    }

    @Test func aGapBetweenSamplesIsMissingData() {
        // The sampler was blocked for 40 s (sysctl stalls while a simulator boots):
        // too little of the period is sampled to judge it.
        let snapshots = loop(through: 60, cpuPerLife: 3).filter { !(10..<50).contains($0.time) }
        #expect(evaluate(snapshots).isEmpty)
        var config = Config.default
        config.loop.sustainSeconds = 60
        let longer = loop(through: 150, cpuPerLife: 3).filter { !(100..<140).contains($0.time) }
        #expect(evaluate(longer, config).isEmpty)
    }

    @Test func aShortGapIsLeftOutOfTheAverage() throws {
        // A 32 s gap in 180 s leaves 148 s sampled: the loop still fires, and the
        // restarts the gap hid do not lower the average.
        let snapshots = loop(through: 300, cpuPerLife: 3).filter { !(200..<230).contains($0.time) }
        let problem = try #require(evaluate(snapshots, .default).first)
        // Close to the 60% without the gap: the child that exited during it keeps only
        // the CPU of its last reading.
        #expect(problem.culprit.map { (55...60).contains($0.cpuPercent) } == true)
        // A 38 s gap leaves 142 s: not judged.
        #expect(evaluate(loop(through: 300, cpuPerLife: 3).filter { !(200..<236).contains($0.time) }, .default).isEmpty)
    }

    @Test func ignoredExecutableNeverFires() {
        var config = instant
        config.ignoreProcesses = ["PosterBoard"]
        #expect(evaluate(loop(through: 60, cpuPerLife: 3), config).isEmpty)
    }

    @Test func thresholdsComeFromTheConfig() {
        var config = instant
        config.loop.minPids = 8  // 7 starts in (30, 60]
        #expect(evaluate(loop(through: 60, cpuPerLife: 3), config).isEmpty)
        config = instant
        config.loop.cpuPercent = 95
        #expect(evaluate(loop(through: 60, cpuPerLife: 3), config).isEmpty)
    }
}

@Suite struct SimDeviceTests {
    @Test func udidFromLaunchdSimArguments() {
        let arguments = [
            "launchd_sim",
            "/Users/kr/Library/Developer/CoreSimulator/Devices/C2097C5F-E30D-4867-8E0B-AD0C2D2A6CEC/data/var/run/launchd_bootstrap.plist",
        ]
        #expect(SimDevice.udid(inArguments: arguments) == "C2097C5F-E30D-4867-8E0B-AD0C2D2A6CEC")
        #expect(SimDevice.udid(inArguments: ["launchd_sim", "/elsewhere/launchd_bootstrap.plist"]) == nil)
    }

    @Test func displayNameFallsBackToTheUDID() {
        #expect(SimDevice(udid: device.udid, name: nil, launchd: device.launchd).displayName == "Simulator C2097C5F")
    }

    @Test func parsesSimctlList() {
        let json = #"{"devices": {"com.apple.CoreSimulator.SimRuntime.iOS-27-2": [{"udid": "A", "name": "iPhone 18 Pro", "state": "Booted"}], "other": []}}"#
        #expect(SystemSimulatorReader.parse(Data(json.utf8)) == ["A": "iPhone 18 Pro"])
        #expect(SystemSimulatorReader.parse(Data("nope".utf8)).isEmpty)
    }
}

// MARK: - Collector: simulators and the fast poll

private final class SimLibproc: LibprocReader, @unchecked Sendable {
    var readings: [ProcessReading] = []
    var argumentReads = 0
    func readProcesses() -> [ProcessReading] { readings }
    func readChildren(of parents: Set<Int32>) -> [ProcessReading] { readings.filter { parents.contains($0.ppid) } }
    func arguments(pid: Int32) -> [String]? {
        argumentReads += 1
        return ["launchd_sim", "/x/CoreSimulator/Devices/\(device.udid)/data/var/run/launchd_bootstrap.plist"]
    }
}

private final class FakeSimctl: SimulatorReader, @unchecked Sendable {
    var calls = 0
    func deviceNames() -> [String: String] {
        calls += 1
        return [device.udid: "iPhone 18 Pro"]
    }
}

private struct NoPs: PsReader { func read(users: Set<UInt32>) throws -> [PsRow] { [] } }
private struct NoHost: HostCPUReader { func read() -> HostCPUTicks? { nil } }
private struct NoMemory: MemoryReader { func read() -> MemoryTotals { MemoryTotals(usedBytes: 0, totalBytes: 0) } }
private struct Nominal: ThermalReader { func read() -> ThermalState { .nominal } }

@Suite struct SimulatorCollectorTests {
    fileprivate let libproc = SimLibproc()
    fileprivate let simctl = FakeSimctl()
    let launchdReading = ProcessReading(pid: 100, ppid: 1, uid: me, name: "launchd_sim", startMicros: 7)

    func collector() -> SnapshotCollector {
        SnapshotCollector(libproc: libproc, ps: NoPs(), hostCPU: NoHost(), memory: NoMemory(), thermal: Nominal(), simulators: simctl)
    }

    @Test func namesDevicesOnlyWhenTheLaunchdSimSetChanges() {
        var collector = collector()
        let none = collector.tick(time: 0, date: Date())
        #expect(none.simulators.isEmpty && !collector.hasSimulators && simctl.calls == 0)

        libproc.readings = [launchdReading]
        let booted = collector.tick(time: 2, date: Date())
        #expect(booted.simulators == [SimDevice(udid: device.udid, name: "iPhone 18 Pro", launchd: launchdReading.identity)])
        #expect(collector.hasSimulators)
        collector.tick(time: 4, date: Date())
        #expect(simctl.calls == 1)
        #expect(libproc.argumentReads == 1)

        libproc.readings = []
        #expect(collector.tick(time: 6, date: Date()).simulators.isEmpty)
        #expect(!collector.hasSimulators)
    }

    @Test func childThatExitsBetweenTicksIsRecordedAsExited() throws {
        libproc.readings = [launchdReading]
        var collector = collector()
        collector.tick(time: 0, date: Date())
        let crashing = ProcessReading(
            pid: 101, ppid: 100, uid: me, name: "PosterBoard", startMicros: 8, cpuNanos: 1_500_000_000
        )
        libproc.readings = [launchdReading, crashing]
        collector.pollSimulatorChildren()
        libproc.readings = [launchdReading]
        let snapshot = collector.tick(time: 2, date: Date())
        let exited = try #require(snapshot.exited.first)
        #expect(snapshot.exited.count == 1)
        #expect(exited.name == "PosterBoard")
        #expect(exited.cpuSeconds == 1.5)
        #expect(exited.cpuPercent == nil)
        // Once recorded, it is not reported again.
        #expect(collector.tick(time: 4, date: Date()).exited.isEmpty)
    }

    @Test func childStillAliveAtTheTickIsNotExited() {
        libproc.readings = [launchdReading]
        var collector = collector()
        collector.tick(time: 0, date: Date())
        libproc.readings.append(ProcessReading(pid: 101, ppid: 100, uid: me, name: "PosterBoard", startMicros: 8, cpuNanos: 1))
        collector.pollSimulatorChildren()
        #expect(collector.tick(time: 2, date: Date()).exited.isEmpty)
    }
}

// MARK: - Actions

private final class Calls: @unchecked Sendable {
    var terminated: [Int32] = []
    var ran: [[String]] = []
}

@Suite struct ActionsTests {
    fileprivate let calls = Calls()

    func actions(running: [Int32: UInt64], status: Int32 = 0) -> Actions {
        let calls = calls
        return Actions(
            startMicros: { running[$0] },
            terminate: { calls.terminated.append($0); return 0 },
            run: { executable, arguments in calls.ran.append([executable] + arguments); return status }
        )
    }

    let esbuild = ProcessIdentity(pid: 42, startMicros: 9)

    @Test func killsTheSameProcess() throws {
        try actions(running: [42: 9]).perform(.kill(esbuild, name: "esbuild"))
        #expect(calls.terminated == [42])
    }

    @Test func doesNotKillAReusedPid() {
        #expect(throws: Actions.Failure.gone("esbuild is no longer running")) {
            try actions(running: [42: 10]).perform(.kill(esbuild, name: "esbuild"))
        }
        #expect(throws: Actions.Failure.self) { try actions(running: [:]).perform(.kill(esbuild, name: "esbuild")) }
        #expect(calls.terminated.isEmpty)
    }

    @Test func shutsTheSimulatorDown() throws {
        try actions(running: [100: launchd.startMicros]).perform(.stop(.simulator(device)))
        #expect(calls.ran == [["/usr/bin/xcrun", "simctl", "shutdown", device.udid]])
    }

    @Test func doesNotShutDownADeviceThatAlreadyStopped() {
        #expect(throws: Actions.Failure.gone("iPhone 18 Pro is no longer running")) {
            try actions(running: [:]).perform(.stop(.simulator(device)))
        }
        #expect(calls.ran.isEmpty)
    }

    @Test func reportsAFailedShutdown() {
        #expect(throws: Actions.Failure.failed("Cannot shut down iPhone 18 Pro: simctl exited with status 149")) {
            try actions(running: [100: launchd.startMicros], status: 149).perform(.stop(.simulator(device)))
        }
    }
}

@Suite struct GapTests {
    /// `yes` at 100% of a core, sampled every 2 s for 400 s.
    func yes(skipping gap: Range<Double>? = nil) -> [Snapshot] {
        stride(from: 0.0, through: 400, by: 2).filter { gap?.contains($0) != true }.map { time in
            let yes = ProcessSample(pid: 7, ppid: 1, uid: me, name: "yes", startMicros: micros(-1), cpuPercent: 100)
            return snapshot(time, [yes], simulators: [])
        }
    }

    @Test func heavyFiresWithoutAGap() {
        #expect(evaluate(yes(), .default).map(\.kind) == [.heavy])
    }

    @Test func aShortGapInTheHeavyWindowIsLeftOut() {
        // The sampler was blocked for 42 s: 258 s of 300 are sampled, enough to judge.
        #expect(evaluate(yes(skipping: 200..<240), .default).map(\.kind) == [.heavy])
    }

    @Test func aLongGapInTheHeavyWindowIsMissingData() {
        // 72 s blocked: 228 s of 300 sampled, less than 80%.
        #expect(evaluate(yes(skipping: 200..<270), .default).isEmpty)
        // Once the gap leaves the window, the rule judges again.
        #expect(evaluate(yes(skipping: 20..<90), .default).map(\.kind) == [.heavy])
    }

    @Test func coverageLeavesOutStepsOfMoreThanThreeIntervals() {
        let config = Config.default  // 2 s interval
        let snapshots = { (times: [Double]) in times.map { snapshot($0, [], simulators: []) } }
        #expect(Rules.Coverage(snapshots([0, 2, 8]), from: 0, config: config).seconds(from: 0, to: 8) == 8)
        let gap = Rules.Coverage(snapshots([0, 2, 8.5, 10]), from: 1, config: config)
        #expect(gap.seconds(from: 1, to: 10) == 2.5)
        #expect(gap.contains(micros: micros(1.5)))
        #expect(!gap.contains(micros: micros(5)))
        #expect(gap.contains(micros: micros(9)))
        // Time before the first sample is missing too.
        #expect(Rules.Coverage(snapshots([5, 7]), from: 0, config: config).seconds(from: 0, to: 7) == 2)
    }

    @Test func coverageLeavesOutSleep() {
        // The monotonic clock stops while the Mac sleeps; the wall clock does not.
        var asleep = [snapshot(0, [], simulators: []), snapshot(2, [], simulators: [])]
        asleep[1].date += 3_600
        #expect(Rules.Coverage(asleep, from: 0, config: .default).seconds(from: 0, to: 2) == 0)
    }
}

