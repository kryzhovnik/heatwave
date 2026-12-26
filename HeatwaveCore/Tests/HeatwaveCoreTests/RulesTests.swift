import Foundation
import Testing
@testable import HeatwaveCore

private let me: UInt32 = 501

struct P {  // a process in a hand-built snapshot
    var pid: Int32
    var name: String
    var cpu: Double?
    var uid: UInt32 = me

    var sample: ProcessSample {
        ProcessSample(
            pid: pid, ppid: 1, uid: uid, name: name, startMicros: UInt64(pid) * 1_000,
            cpuPercent: cpu, cpuSource: cpu == nil ? nil : (uid == me ? .rusage : .ps)
        )
    }
}

func snapshot(_ time: Double, _ processes: [P], thermal: ThermalState = .nominal) -> Snapshot {
    Snapshot(
        time: time, date: Date(timeIntervalSince1970: time), processes: processes.map(\.sample),
        totalCPUPercent: nil, cpuCount: 8, memory: MemoryTotals(usedBytes: 1, totalBytes: 2),
        thermal: thermal, psRan: false
    )
}

/// Snapshots every 2 s from `from` through `through`, each with `processes(time)`.
private func history(
    from: Double = 0, through: Double, every step: Double = 2, _ processes: (Double) -> [P]
) -> ProcessHistory {
    let snapshots = stride(from: from, through: through, by: step).map { snapshot($0, processes($0)) }
    return ProcessHistory(windowSeconds: 400, snapshots: snapshots)
}

private func evaluate(_ history: ProcessHistory, _ config: Config = .default) -> [Problem] {
    Rules.evaluate(history: history, config: config, now: history.latest!.time, userID: me)
}

extension Rules {
    /// For the rules that do not look at the window.
    static func evaluate(history: ProcessHistory, config: Config, now: Double, userID: UInt32) -> [Problem] {
        evaluate(history: history, window: CPUWindow(windowSeconds: 300), config: config, now: now, userID: userID)
    }
}

/// A process that uses `cpu` percent of one core from `from` until `to`, seconds.
private struct Run {
    var pid: Int32
    var name: String
    var cpu: Double
    var parent: Int32 = 1
    var from = 0.0
    var to = Double.infinity
    var uid: UInt32 = me
    var path: String?

    /// The clock starts at 1000 s, so that a process can be older than the first sample.
    func sample(_ time: Double) -> ProcessSample? {
        guard time >= from, time <= to else { return nil }
        return ProcessSample(
            pid: pid, ppid: parent, uid: uid, name: name, path: path, startMicros: UInt64((1000 + from) * 1e6),
            cpuPercent: cpu, cpuSeconds: (time - from) * cpu / 100, cpuSource: .rusage
        )
    }
}

@Suite struct HeatRuleTests {
    private func heat(
        _ runs: [Run], at end: Double = 300, thermal: ThermalState = .fair, config: Config = .default, simulator: SimDevice? = nil
    ) -> Problem? {
        var window = CPUWindow(windowSeconds: 600)
        var history = ProcessHistory(windowSeconds: 400)
        for time in stride(from: 0, through: end, by: 2) {
            let snapshot = Snapshot(
                time: time, date: Date(timeIntervalSince1970: 1000 + time), processes: runs.compactMap { $0.sample(time) },
                totalCPUPercent: nil, cpuCount: 8, memory: MemoryTotals(usedBytes: 1, totalBytes: 2),
                thermal: thermal, psRan: false, simulators: simulator.map { [$0] } ?? []
            )
            window.record(snapshot)
            history.append(snapshot)
        }
        return Rules.evaluate(history: history, window: window, config: config, now: end, userID: me).first { $0.kind == .heat }
    }

    private let esbuild = Run(pid: 10, name: "esbuild", cpu: 86.4), xcode = Run(pid: 11, name: "Xcode", cpu: 12)

    @Test func nominalIsNoProblem() {
        #expect(heat([esbuild], thermal: .nominal) == nil)
    }

    @Test func fairIsAWarningNamingTheTopProcess() throws {
        let heat = try #require(heat([esbuild, xcode]))
        #expect(heat.key == "heat" && heat.level == .warning)
        #expect(heat.title == "Mac is warm and may slow down")
        #expect(heat.detail == "esbuild: 86% CPU, running 5 min")
        #expect(heat.advice == "Kill it only if you do not need it.")
        #expect(heat.action?.title == "Kill esbuild")
    }

    @Test func seriousAndCriticalAreCritical() {
        #expect(heat([esbuild], thermal: .serious)?.level == .critical)
        #expect(heat([esbuild], thermal: .critical)?.level == .critical)
        #expect(heat([esbuild], thermal: .serious)?.title == "Mac is hot and slowed down")
    }

    /// Dec 26, 14:09: system tests ran for a minute in many processes, and a burst of `ctkd`
    /// at the moment of the alert got the blame.
    private var testRun: [Run] {
        [
            Run(pid: 5, name: "ctkd", cpu: 3, path: "/System/Library/Frameworks/CryptoTokenKit.framework/ctkd"),
            Run(pid: 100, name: "claude", cpu: 1), Run(pid: 101, name: "claude", cpu: 1),
            Run(pid: 110, name: "zsh", cpu: 0, parent: 101, from: 180, to: 230),
            Run(pid: 111, name: "ruby", cpu: 90, parent: 110, from: 182, to: 230),
            Run(pid: 120, name: "zsh", cpu: 0, parent: 100, from: 232),
            Run(pid: 121, name: "heavy", cpu: 0, parent: 120, from: 232),
            Run(pid: 122, name: "bash", cpu: 0, parent: 121, from: 233),
            Run(pid: 123, name: "ruby", cpu: 40, parent: 122, from: 233),
            // It ends before the alert and still counts.
            Run(pid: 130, name: "ruby", cpu: 60, parent: 123, from: 234, to: 280),
        ] + (131...136).map { Run(pid: $0, name: "ruby", cpu: 60, parent: 123, from: 234) }
    }

    @Test func aTestRunOfManyProcessesIsTheCauseAndNotABurst() throws {
        var runs = testRun
        runs[0].cpu = 0
        runs.append(Run(pid: 6, name: "ctkd", cpu: 100, from: 296, path: runs[0].path))
        let heat = try #require(heat(runs))
        #expect(heat.culprit?.identity.pid == 100 && heat.culprit?.command?.pid == 122)
        #expect(heat.detail.hasPrefix("ruby: ") && heat.detail.hasSuffix("% CPU, 7 processes, running 1 min"))
        #expect(try #require(heat.culprit).cpuPercent > 380)
        #expect(heat.action == nil)

        let background = ProblemBackground(
            culprit: heat.culprit, session: "Chat", command: "bin/rails test:system in duck", expectation: "Usually ends soon."
        )
        let lines = heat.notification(background).body.split(separator: "\n")
        #expect(lines.count == 3 && lines[0].hasPrefix("bin/rails test:system in duck: ") && lines[1] == "Session: Chat")
        #expect(lines[2] == "Usually ends soon.")
        #expect(!heat.text(background).contains("Usually ends"))
        var other = heat
        other.culprit?.command = nil
        #expect(!other.text(background).contains("Session"))
    }

    @Test func aRunThatEndedIsStillTheCause() throws {
        let runs = testRun.map { run in
            var run = run
            if run.pid > 119 { run.to = min(run.to, 290) }
            return run
        }
        let heat = try #require(heat(runs, at: 350))
        #expect(heat.detail.hasPrefix("ruby: ") && heat.detail.hasSuffix(", ended 1 min ago"))
        #expect(heat.advice == "It has ended: the Mac cools down by itself." && heat.action == nil)
    }

    @Test func manyShortCommandsOfASessionCountTogether() throws {
        let commands = (0..<30).map { Run(pid: 200 + Int32($0), name: "swiftc", cpu: 150, parent: 100, from: Double($0) * 10, to: Double($0) * 10 + 8) }
        let heat = try #require(heat([Run(pid: 100, name: "claude", cpu: 1)] + commands))
        #expect(heat.detail.hasPrefix("Claude session: ") && heat.detail.hasSuffix("over 5 min (mostly swiftc)"))
        #expect(heat.culprit?.command == nil)
    }

    @Test func smallLoadsAreNotBlamed() throws {
        let heat = try #require(heat([Run(pid: 12, name: "ghostty", cpu: 15), xcode]))
        #expect(heat.detail == "No single cause. Most CPU over 5 min: ghostty 15%, Xcode 12%")
        #expect(heat.action == nil && heat.culprit == nil)
    }

    @Test func nothingIsBlamedRightAfterTheStart() throws {
        #expect(heat([esbuild], at: 20) == nil)
        let heat = try #require(heat([esbuild], at: 20, thermal: .serious))
        #expect(heat.detail.hasPrefix("Heatwave has just started") && heat.culprit == nil)
    }

    @Test func heatwaveAndIgnoredProcessesAreNotTheCause() throws {
        #expect(heat([esbuild, Run(pid: 13, name: "Heatwave", cpu: 300)])?.culprit?.name == "esbuild")
        var config = Config.default
        config.ignoreProcesses = ["esbuild"]
        #expect(heat([esbuild, xcode], config: config)?.detail.contains("Xcode 12%") == true)
    }

    @Test func aTerminalWithSessionsHasNoKill() throws {
        let heat = try #require(heat([
            Run(pid: 12, name: "ghostty", cpu: 120), Run(pid: 13, name: "zsh", cpu: 0, parent: 12), Run(pid: 14, name: "claude", cpu: 1, parent: 13),
        ]))
        #expect(heat.culprit?.name == "ghostty" && heat.action == nil)
        #expect(heat.advice?.contains("Claude sessions") == true)
    }

    @Test func aSimulatorCountsAsOneLoad() throws {
        let runs = [
            Run(pid: 7, name: "launchd_sim", cpu: 1, from: 210), Run(pid: 20, name: "NewsToday2", cpu: 60, parent: 7, from: 210),
            Run(pid: 21, name: "PosterBoard", cpu: 40, parent: 20, from: 210), esbuild,
        ]
        let device = SimDevice(udid: "C2097C5F", name: "iPhone 18 Pro", launchd: runs[0].sample(210)!.identity)
        var config = Config.default
        config.ignoreProcesses = ["esbuild"]
        let heat = try #require(heat(runs, config: config, simulator: device))
        #expect(heat.detail == "iPhone 18 Pro simulator: 101% CPU (mostly NewsToday2), 3 processes, running 1 min")
        #expect(heat.action == .stop(.simulator(device)))
    }

    @Test(arguments: [
        ("/System/Library/Frameworks/CryptoTokenKit.framework/ctkd", me, false), ("/usr/libexec/secd", me, false),
        ("/usr/bin/yes", me, true), ("/usr/bin/yes", 0, false),
    ] as [(String, UInt32, Bool)])
    func onlyAnOwnProcessOutsideMacOSHasAKill(path: String, uid: UInt32, canKill: Bool) throws {
        let heat = try #require(heat([Run(pid: 5, name: "it", cpu: 95, uid: uid, path: path)]))
        #expect((heat.action != nil) == canKill)
        #expect(heat.advice?.hasPrefix("A system process") == !canKill)
    }

    @Test func noProcessWithCPUStillReportsTheHeat() throws {
        let heat = try #require(heat([Run(pid: 5, name: "launchd", cpu: 0, uid: 0)]))
        #expect(heat.culprit == nil && heat.action == nil && heat.detail == "")
    }
}

@Suite struct HeavyRuleTests {
    let busy = P(pid: 42, name: "yes", cpu: 99.8)
    let idle = P(pid: 43, name: "zsh", cpu: 0.1)

    @Test func aServiceOfMacOSHasNoKill() throws {
        let ticks = stride(from: 0.0, through: 320, by: 2).map { time in
            var tick = snapshot(time, [busy])
            tick.processes[0].path = "/usr/libexec/secd"
            return tick
        }
        let heavy = try #require(evaluate(ProcessHistory(windowSeconds: 400, snapshots: ticks)).first)
        #expect(heavy.kind == .heavy && heavy.action == nil)
    }

    @Test func firesAfterTheConfiguredMinutes() throws {
        #expect(evaluate(history(through: 298) { _ in [busy, idle] }).isEmpty)
        let problems = evaluate(history(through: 300) { _ in [busy, idle] })
        let heavy = try #require(problems.first)
        #expect(problems.count == 1)
        #expect(heavy.key == "heavy:42:42000")
        #expect(heavy.kind == .heavy)
        #expect(heavy.level == .warning)
        #expect(heavy.title == "Heavy process: yes")
        #expect(heavy.detail == "100% CPU for 5 min")
        #expect(heavy.action == .kill(ProcessIdentity(pid: 42, startMicros: 42_000), name: "yes"))
    }

    @Test func minutesAndThresholdComeFromTheConfig() {
        var config = Config.default
        config.heavy.minutes = 0.5
        #expect(evaluate(history(through: 30) { _ in [busy] }, config).count == 1)
        config.heavy.cpuPercent = 100
        #expect(evaluate(history(through: 30) { _ in [busy] }, config).isEmpty)
    }

    @Test func singleDipsStillFire() throws {
        // 100% with a 2 s dip to 40% every 50 s (contention on a hot Mac): average 97.6%.
        let history = history(through: 300) { time in
            [P(pid: 42, name: "yes", cpu: time.truncatingRemainder(dividingBy: 50) == 0 ? 40 : 100)]
        }
        let heavy = try #require(evaluate(history).first)
        #expect(heavy.detail == "98% CPU for 5 min")
    }

    @Test func averageBelowTheThresholdDoesNotFire() {
        // Every other tick at 40%: average 70%.
        let history = history(through: 400) { time in
            [P(pid: 42, name: "yes", cpu: time.truncatingRemainder(dividingBy: 4) == 0 ? 40 : 100)]
        }
        #expect(evaluate(history).isEmpty)
    }

    @Test func clearsWhenTheAverageDrops() {
        let processes: (Double) -> [P] = { time in [P(pid: 42, name: "yes", cpu: time <= 300 ? 100 : 20)] }
        // At 360: 240 s at 100% and 60 s at 20% average 84%; at 380, 78.7%.
        #expect(evaluate(history(through: 360, processes)).count == 1)
        #expect(evaluate(history(through: 380, processes)).isEmpty)
    }

    @Test func readingsMustCoverTheWholeWindow() {
        // First seen at 100: by 398 it has 298 s of readings.
        let history = history(through: 398) { time in time < 100 ? [] : [P(pid: 42, name: "yes", cpu: 100)] }
        #expect(evaluate(history).isEmpty)
    }

    @Test func rootProcessReadEveryPsIntervalIsHeavyWithoutAction() throws {
        // CPU only on ps ticks (every 30 s); between them the process has no reading.
        let history = history(through: 330) { time in
            [P(pid: 7, name: "mds_stores", cpu: time.truncatingRemainder(dividingBy: 30) == 0 ? 95 : nil, uid: 0)]
        }
        let heavy = try #require(evaluate(history).first)
        #expect(heavy.title == "Heavy process: mds_stores")
        #expect(heavy.action == nil)
    }

    @Test func staleReadingIsNotHeavy() {
        // The last reading is from 300; at 340 it is older than a ps interval and two ticks.
        let history = history(through: 340) { time in [P(pid: 7, name: "mds", cpu: time <= 300 ? 95 : nil, uid: 0)] }
        #expect(evaluate(history).isEmpty)
    }

    @Test func ignoredProcessIsNotReported() {
        var config = Config.default
        config.ignoreProcesses = ["yes"]
        #expect(evaluate(history(through: 300) { _ in [busy] }, config).isEmpty)
    }

    @Test func exitedProcessIsNotReported() {
        let history = history(through: 302) { time in time < 302 ? [busy] : [idle] }
        #expect(evaluate(history).isEmpty)
    }

    @Test func reusedPIDIsANewProcess() {
        // Same pid, new start time at 200: the run starts over.
        let snapshots = stride(from: 0.0, through: 300, by: 2).map { time in
            var sample = busy.sample
            if time >= 200 { sample.startMicros = 9_999 }
            return Snapshot(
                time: time, date: Date(), processes: [sample], totalCPUPercent: nil, cpuCount: 8,
                memory: MemoryTotals(usedBytes: 1, totalBytes: 2), thermal: .nominal, psRan: false
            )
        }
        #expect(evaluate(ProcessHistory(windowSeconds: 400, snapshots: snapshots)).isEmpty)
    }

    @Test func worstProblemComesFirst() {
        let snapshots = stride(from: 0.0, through: 300, by: 2).map { snapshot($0, [busy], thermal: .serious) }
        let problems = evaluate(ProcessHistory(windowSeconds: 400, snapshots: snapshots))
        #expect(problems.map(\.key) == ["heat", "heavy:42:42000"])
        #expect(problems.level == .critical)
        #expect([Problem]().level == .normal)
    }
}

@Suite struct NotifierTests {
    func problem(_ key: String, level: Level = .warning, detail: String = "") -> Problem {
        Problem(key: key, kind: .heavy, level: level, title: key, detail: detail)
    }

    @Test func postsOncePerEpisode() {
        var notifier = Notifier()
        #expect(notifier.update([problem("a")]).post.map(\.key) == ["a"])
        // Still there, with another level and text: nothing to post.
        #expect(notifier.update([problem("a", level: .critical, detail: "more")]).isEmpty)
        #expect(notifier.update([problem("a")]).isEmpty)
    }

    @Test func withdrawsWhenTheProblemClearsAndPostsAgainWhenItComesBack() {
        var notifier = Notifier()
        _ = notifier.update([problem("a"), problem("b")])
        #expect(notifier.update([problem("b")]) == Notifier.Effects(withdraw: ["a"]))
        #expect(notifier.activeKeys == ["b"])
        #expect(notifier.update([]) == Notifier.Effects(withdraw: ["b"]))
        #expect(notifier.update([problem("a")]).post.map(\.key) == ["a"])
    }

    @Test func nothingToDoWithoutProblems() {
        var notifier = Notifier()
        #expect(notifier.update([]).isEmpty)
    }
}

@Suite struct MonitorStateTests {
    @Test func summarizesTheSnapshot() {
        var processes = [P(pid: 1, name: "a", cpu: 5), P(pid: 2, name: "b", cpu: 50), P(pid: 3, name: "c", cpu: nil),
                         P(pid: 4, name: "d", cpu: 20), P(pid: 5, name: "e", cpu: 1)].map(\.sample)
        for index in processes.indices { processes[index].memoryBytes = UInt64(index * 100) }
        var snap = snapshot(0, [], thermal: .fair)
        snap.processes = processes
        let heat = Problem(key: "heat", kind: .heat, level: .warning, title: "", detail: "")
        let top = [
            CPUWindow.Top(minutes: 1, groups: [CPUWindow.Group(name: "yes", percent: 90)]),
            CPUWindow.Top(minutes: 10, groups: [CPUWindow.Group(name: "Xcode", percent: 40)]),
        ]
        let state = MonitorState(
            snapshot: snap, problems: [heat],
            tops: Tops(cpu: top, memory: Tops(window: CPUWindow(windowSeconds: 60), processes: processes, minutes: []).memory),
            configError: "bad", psError: nil, selfCPUPercent: 0.3
        )
        #expect(state.topWindows == [1, 10])
        #expect(state.topCPU(minutes: 10) == [CPUWindow.Group(name: "Xcode", percent: 40)])
        #expect(state.topCPU(minutes: 5).isEmpty)
        #expect(state.topMemory.map(\.name) == ["e", "d", "c"])
        #expect(state.level == .warning)
        #expect(state.thermal == .fair)
        #expect(state.configError == "bad")
        #expect(MonitorState().level == .normal)
        // Without tops (the menu is closed) both lists are empty.
        let closed = MonitorState(
            snapshot: snap, problems: [], tops: nil, configError: nil, psError: nil, selfCPUPercent: nil
        )
        #expect(closed.topCPU.isEmpty && closed.topMemory.isEmpty && closed.topWindows.isEmpty)
    }
}

@Suite struct ProblemNotificationTests {
    let device = SimDevice(
        udid: "C2097C5F", name: "iPhone 18 Pro",
        launchd: ProcessIdentity(pid: 7, startMicros: 70)
    )

    @Test func usesTheProblemTextsAndKeyAndTheActionButton() {
        let problem = Problem(
            key: "heavy:42:42000", kind: .heavy, level: .warning, title: "Heavy process: yes",
            detail: "100% CPU for 30 s", action: .kill(ProcessIdentity(pid: 42, startMicros: 42000), name: "yes")
        )
        let notification = problem.notification()
        #expect(notification.identifier == "heavy:42:42000")
        #expect(notification.title == "Heavy process: yes")
        #expect(notification.body == "100% CPU for 30 s")
        #expect(notification.button == ProblemNotification.Button(categoryID: "action:Kill yes", title: "Kill yes"))
    }

    @Test func aSimulatorLoopGetsTheShortShutDownButton() {
        let problem = Problem(
            key: "loop:7:70:PosterBoard", kind: .loop, level: .critical, title: "Crash loop: PosterBoard",
            detail: "iPhone 18 Pro simulator · 44% CPU", action: .stop(.simulator(device))
        )
        #expect(problem.notification().button == ProblemNotification.Button(categoryID: "action:Shut Down", title: "Shut Down"))
    }

    @Test func aKeyMatchesItselfAndItsPrefixUpToAColon() {
        #expect(Problem.key("heat", matches: "heat"))
        #expect(Problem.key("heavy:42:42000", matches: "heavy"))
        #expect(Problem.key("heavy:42:42000", matches: "heavy:42"))
        #expect(!Problem.key("heavy:42:42000", matches: "heav"))
        #expect(!Problem.key("heat", matches: "heavy"))
    }

    @Test func noActionNoButton() {
        let problem = Problem(key: "heat", kind: .heat, level: .warning, title: "Thermal state: Fair", detail: "")
        #expect(problem.notification().button == nil)
    }
}
