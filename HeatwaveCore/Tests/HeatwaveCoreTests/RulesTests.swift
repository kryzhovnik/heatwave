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

@Suite struct HeatRuleTests {
    func problems(_ thermal: ThermalState, _ processes: [P], config: Config = .default) -> [Problem] {
        evaluate(ProcessHistory(windowSeconds: 400, snapshots: [snapshot(0, processes, thermal: thermal)]), config)
    }

    let processes = [P(pid: 10, name: "esbuild", cpu: 86.4), P(pid: 11, name: "Xcode", cpu: 12)]

    @Test func nominalIsNoProblem() {
        #expect(problems(.nominal, processes).isEmpty)
    }

    @Test func fairIsAWarningNamingTheTopProcess() throws {
        let heat = try #require(problems(.fair, processes).first)
        #expect(heat.key == "heat")
        #expect(heat.kind == .heat)
        #expect(heat.level == .warning)
        #expect(heat.title == "Mac is warm and may slow down")
        #expect(heat.detail.hasPrefix("esbuild: 86% CPU, started "))
        #expect(heat.advice == "Kill it only if you do not need it.")
        #expect(heat.culprit?.name == "esbuild")
        #expect(heat.action == .kill(ProcessIdentity(pid: 10, startMicros: 10_000), name: "esbuild"))
        #expect(heat.action?.title == "Kill esbuild")
    }

    @Test func seriousAndCriticalAreCritical() {
        #expect(problems(.serious, processes).first?.level == .critical)
        #expect(problems(.critical, processes).first?.level == .critical)
        #expect(problems(.serious, processes).first?.title == "Mac is hot and slowed down")
    }

    @Test func aSmallLoadIsNotBlamed() throws {
        let heat = try #require(problems(.fair, [P(pid: 12, name: "ghostty", cpu: 15)]).first)
        #expect(heat.detail == "Nothing stands out: the busiest is ghostty, 15% CPU")
        #expect(heat.action == nil && heat.culprit == nil)
    }

    @Test func heatwaveDoesNotBlameItself() throws {
        let heat = try #require(problems(.fair, processes + [P(pid: 13, name: "Heatwave", cpu: 300)]).first)
        #expect(heat.culprit?.name == "esbuild")
    }

    @Test func aTerminalWithSessionsHasNoKill() throws {
        let ticks = stride(from: 0.0, through: 320, by: 2).map { time in
            var tick = snapshot(time, [P(pid: 12, name: "ghostty", cpu: 120), P(pid: 13, name: "zsh"), P(pid: 14, name: "claude")], thermal: .fair)
            tick.processes[1].ppid = 12
            tick.processes[2].ppid = 13
            return tick
        }
        let found = evaluate(ProcessHistory(windowSeconds: 400, snapshots: ticks))
        #expect(found.map(\.kind) == [.heavy, .heat] || found.map(\.kind) == [.heat, .heavy])
        #expect(found.allSatisfy { $0.action == nil })
        #expect(found.first { $0.kind == .heat }?.advice?.contains("Claude sessions") == true)
    }

    @Test func aSimulatorCountsAsOneLoad() throws {
        let inSimulator = [
            P(pid: 7, name: "launchd_sim", cpu: 1), P(pid: 20, name: "NewsToday2", cpu: 60), P(pid: 21, name: "PosterBoard", cpu: 40),
        ]
        var hot = snapshot(90, inSimulator + processes, thermal: .fair)
        hot.processes[1].ppid = 7
        hot.processes[2].ppid = 20
        let device = SimDevice(udid: "C2097C5F", name: "iPhone 18 Pro", launchd: hot.processes[0].identity)
        hot.simulators = [device]
        let heat = try #require(evaluate(ProcessHistory(windowSeconds: 400, snapshots: [hot]), .default).first)
        #expect(heat.detail == "iPhone 18 Pro simulator: 101% CPU (mostly NewsToday2), started 1 min ago")
        #expect(heat.action == .stop(.simulator(device)))
        #expect(heat.notification(startedBySession: "Chat").body == """
            iPhone 18 Pro simulator: 101% CPU (mostly NewsToday2), started 1 min ago
            Session: Chat
            Not needed? Shut it down. A fresh simulator calms down in a few minutes.
            """)
    }

    @Test func rootTopProcessHasNoAction() throws {
        let heat = try #require(problems(.serious, [P(pid: 5, name: "WindowServer", cpu: 90, uid: 88)] + processes).first)
        #expect(heat.culprit?.name == "WindowServer")
        #expect(heat.action == nil)
    }

    @Test func ignoredProcessIsNotTheCulprit() throws {
        var config = Config.default
        config.ignoreProcesses = ["esbuild"]
        let heat = try #require(problems(.fair, processes, config: config).first)
        #expect(heat.detail.contains("Xcode"))
    }

    @Test func noProcessWithCPUStillReportsTheHeat() throws {
        let heat = try #require(problems(.fair, [P(pid: 5, name: "launchd", cpu: nil, uid: 0)]).first)
        #expect(heat.culprit == nil)
        #expect(heat.action == nil)
        #expect(heat.detail == "")
    }
}

@Suite struct HeavyRuleTests {
    let busy = P(pid: 42, name: "yes", cpu: 99.8)
    let idle = P(pid: 43, name: "zsh", cpu: 0.1)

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
        let notification = problem.notification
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
        #expect(problem.notification.button == ProblemNotification.Button(categoryID: "action:Shut Down", title: "Shut Down"))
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
        #expect(problem.notification.button == nil)
    }
}
