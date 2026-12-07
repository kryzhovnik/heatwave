import Foundation
import Testing
@testable import HeatwaveCore

@Suite struct CPUWindowTests {
    /// Wall clock of monotonic time 0; snapshot times are seconds after it.
    static let epoch = Date(timeIntervalSince1970: 1_000_000)
    static func micros(_ time: Double) -> UInt64 { UInt64((epoch.timeIntervalSince1970 + time) * 1e6) }

    static func process(
        _ pid: Int32, _ name: String, cpu: Double?, started: Double = -1000, ppid: Int32 = 1,
        path: String? = nil, source: CPUSource = .rusage
    ) -> ProcessSample {
        ProcessSample(
            pid: pid, ppid: ppid, uid: 501, name: name, path: path, startMicros: micros(started),
            cpuSeconds: cpu, cpuSource: source
        )
    }

    static func snapshot(
        _ time: Double, _ processes: [ProcessSample], simulators: [SimDevice] = [], exited: [ProcessSample] = []
    ) -> Snapshot {
        Snapshot(
            time: time, date: epoch.addingTimeInterval(time), processes: processes, totalCPUPercent: nil,
            cpuCount: 8, memory: MemoryTotals(usedBytes: 0, totalBytes: 0), thermal: .nominal, psRan: false,
            simulators: simulators, exited: exited
        )
    }

    /// Records one snapshot every `step` seconds from `from` through `to`, with the
    /// processes `at` gives for that time.
    static func run(
        _ window: inout CPUWindow, from: Double = 0, to: Double, step: Double = 2,
        _ at: (Double) -> [ProcessSample]
    ) {
        var time = from
        while time <= to + 1e-9 {
            window.record(snapshot(time, at(time)))
            time += step
        }
    }

    static func percents(_ window: CPUWindow, windowSeconds: Double? = nil) -> [String: Double] {
        Dictionary(uniqueKeysWithValues: window.top(10, windowSeconds: windowSeconds).map {
            ($0.name, ($0.percent * 10).rounded() / 10)
        })
    }

    @Test func averagesOverTheWholeWindowOnceItIsFull() {
        // 600 s window; "busy" uses half a core the whole time, "idle" nothing.
        var window = CPUWindow(windowSeconds: 600)
        Self.run(&window, to: 900) { t in
            [Self.process(10, "busy", cpu: 100 + t * 0.5), Self.process(11, "idle", cpu: 5)]
        }
        #expect(window.coveredSeconds >= 600 && window.coveredSeconds <= 610)
        #expect(Self.percents(window) == ["busy": 50])
        #expect(window.top(3).map(\.name) == ["busy"])
    }

    @Test func aPartialWindowDividesByTheTimeCoveredSoFar() {
        var window = CPUWindow(windowSeconds: 600)
        Self.run(&window, to: 60) { t in [Self.process(10, "busy", cpu: 7 + t * 0.25)] }
        #expect(window.coveredSeconds == 60)
        #expect(Self.percents(window) == ["busy": 25])
    }

    @Test func nothingBeforeTheSecondSample() {
        var window = CPUWindow(windowSeconds: 600)
        window.record(Self.snapshot(0, [Self.process(10, "busy", cpu: 100)]))
        #expect(window.top(3).isEmpty)
    }

    @Test func anExitedProcessKeepsItsCPUUntilItLeavesTheWindow() {
        // "yes" burns a full core from 100 s to 280 s, then exits.
        var window = CPUWindow(windowSeconds: 600)
        Self.run(&window, to: 700) { t in
            var processes = [Self.process(10, "other", cpu: 1 + t * 0.1)]
            if t >= 100, t <= 280 { processes.append(Self.process(20, "yes", cpu: t - 100, started: 100)) }
            return processes
        }
        // 180 s of CPU over the covered window.
        let covered = window.coveredSeconds
        #expect(Self.percents(window)["yes"] == (180 / covered * 1000).rounded() / 10)
        #expect(window.top(1).map(\.name) == ["yes"])

        // Once the window starts after its exit, it is gone.
        Self.run(&window, from: 702, to: 920) { t in [Self.process(10, "other", cpu: 1 + t * 0.1)] }
        #expect(Self.percents(window)["yes"] == nil)
    }

    @Test func severalWindowsFromOneBuffer() {
        // 600 s kept. "steady" uses a tenth of a core all the time; "burst" a full
        // core only in the last 30 s.
        var window = CPUWindow(windowSeconds: 600)
        Self.run(&window, to: 900) { t in
            var processes = [Self.process(10, "steady", cpu: t * 0.1)]
            if t >= 870 { processes.append(Self.process(20, "burst", cpu: t - 870, started: 870)) }
            return processes
        }
        // Checkpoints every 10 s: a window covers at most 10 s more than its length.
        let minute = window.coveredSeconds(windowSeconds: 60)
        let five = window.coveredSeconds(windowSeconds: 300)
        #expect(minute >= 60 && minute < 70)
        #expect(five >= 300 && five < 310)
        #expect(window.coveredSeconds(windowSeconds: 600) == window.coveredSeconds)
        #expect(Self.percents(window, windowSeconds: 60) == [
            "steady": 10, "burst": (30 / minute * 1000).rounded() / 10,
        ])
        #expect(Self.percents(window, windowSeconds: 300) == [
            "steady": 10, "burst": (30 / five * 1000).rounded() / 10,
        ])
        #expect(window.top(1, windowSeconds: 60).map(\.name) == ["burst"])
        #expect(window.top(1, windowSeconds: 600).map(\.name) == ["steady"])
    }

    @Test func aWindowLongerThanTheCoveredTimeDividesByTheCoveredTime() {
        // 90 s of samples: the 5- and 10-minute windows both start at the first sample.
        var window = CPUWindow(windowSeconds: 600)
        Self.run(&window, to: 90) { t in [Self.process(10, "busy", cpu: 3 + t * 0.5)] }
        #expect(window.coveredSeconds(windowSeconds: 300) == 90)
        #expect(window.coveredSeconds(windowSeconds: 600) == 90)
        #expect(Self.percents(window, windowSeconds: 300) == ["busy": 50])
        #expect(Self.percents(window, windowSeconds: 600) == ["busy": 50])
        // Longer than what the buffer keeps: the kept part only.
        #expect(window.coveredSeconds(windowSeconds: 3600) == 90)
    }

    @Test func anExitedProcessLeavesAShortWindowFirst() {
        // "yes" burns a full core from 100 s to 220 s and exits; at 400 s the 1-minute
        // window starts after its exit, the 10-minute one before its start.
        var window = CPUWindow(windowSeconds: 600)
        Self.run(&window, to: 400) { t in
            var processes = [Self.process(10, "other", cpu: t * 0.01)]
            if t >= 100, t <= 220 { processes.append(Self.process(20, "yes", cpu: t - 100, started: 100)) }
            return processes
        }
        #expect(Self.percents(window, windowSeconds: 60)["yes"] == nil)
        #expect(Self.percents(window, windowSeconds: 600)["yes"] == (120.0 / 400 * 1000).rounded() / 10)
        #expect(window.tops(3, minutes: [1, 10]) == [
            CPUWindow.Top(minutes: 1, groups: window.top(3, windowSeconds: 60)),
            CPUWindow.Top(minutes: 10, groups: window.top(3, windowSeconds: 600)),
        ])
    }

    @Test func aProcessThatExitedSpansTheWindowStartCountsOnlyItsCPUInside() {
        // A full core from long before the window; exits at 500 s. At 900 s the window
        // starts at about 300 s, so about 200 s of its CPU is inside.
        var window = CPUWindow(windowSeconds: 600)
        Self.run(&window, to: 900) { t in
            t <= 500 ? [Self.process(20, "yes", cpu: 5000 + t)] : []
        }
        let inside = 500 - (900 - window.coveredSeconds)
        #expect(Self.percents(window)["yes"] == (inside / window.coveredSeconds * 1000).rounded() / 10)
    }

    @Test func simulatorChildrenThatExitedBetweenTicksCount() {
        let device = SimDevice(udid: "C2097C5F", name: "iPhone 18 Pro", launchd: ProcessIdentity(pid: 7, startMicros: Self.micros(-500)))
        var window = CPUWindow(windowSeconds: 600)
        let launchd = Self.process(7, "launchd_sim", cpu: 1, started: -500)
        window.record(Self.snapshot(0, [launchd], simulators: [device]))
        // Each tick, one PosterBoard lived and died between two reads with 1.5 s of CPU.
        for tick in 1...10 {
            let t = Double(tick * 2)
            let posterBoard = Self.process(
                Int32(100 + tick), "PosterBoard", cpu: 1.5, started: t - 1, ppid: 7,
                path: "/Library/Developer/CoreSimulator/Volumes/iOS/RuntimeRoot/System/Library/CoreServices/PosterBoard.app/PosterBoard"
            )
            window.record(Self.snapshot(t, [launchd], simulators: [device], exited: [posterBoard]))
        }
        #expect(Self.percents(window) == ["iPhone 18 Pro": 75])
    }

    @Test func aRootProcessReadEveryThirtySecondsUsesItsLastKnownValue() {
        // ps reads the root process every 30 s; the ticks between have no CPU for it.
        var window = CPUWindow(windowSeconds: 600)
        Self.run(&window, to: 900) { t in
            let readByPs = t.truncatingRemainder(dividingBy: 30) == 0
            return [Self.process(1, "kernel-ish", cpu: readByPs ? 50 + t * 0.4 : nil, source: .ps)]
        }
        // The last reading was at 900 s; the window started at a checkpoint that has a ps reading.
        #expect(Self.percents(window)["kernel-ish"] == 40)
    }

    @Test func aLateFirstReadingOfAnOldProcessIsNotCreditedWithItsLifetime() {
        // Started long before the window, no CPU readable until 300 s (as a root
        // process before ps first runs): its count starts at its first reading.
        var window = CPUWindow(windowSeconds: 600)
        Self.run(&window, to: 400) { t in
            [Self.process(1, "old", cpu: t >= 300 ? 10_000 + t * 0.2 : nil, started: -100_000)]
        }
        #expect(Self.percents(window)["old"] == (20.0 / 400 * 1000).rounded() / 10)
    }

    @Test func aReusedPIDIsAnotherProcess() {
        // pid 30 burns 60 s of CPU, exits; a new process gets pid 30 and has 2 s so far.
        var window = CPUWindow(windowSeconds: 600)
        Self.run(&window, to: 120) { t in
            t <= 60 ? [Self.process(30, "first", cpu: t, started: 0)]
                    : [Self.process(30, "second", cpu: (t - 60) / 30, started: 62)]
        }
        #expect(Self.percents(window) == ["first": 50, "second": (2.0 / 120 * 1000).rounded() / 10])
    }

    @Test func aCounterThatGoesBackDoesNotCountNegative() {
        var window = CPUWindow(windowSeconds: 600)
        window.record(Self.snapshot(0, [Self.process(1, "a", cpu: 10)]))
        window.record(Self.snapshot(2, [Self.process(1, "a", cpu: 9)]))
        #expect(window.top(3).isEmpty)
    }

    @Test func groupsByDeviceThenOutermostAppThenName() {
        let device = SimDevice(udid: "C2097C5F", name: "iPhone 18 Pro", launchd: ProcessIdentity(pid: 7, startMicros: Self.micros(-500)))
        let chrome = "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/Versions/1/Helpers/"
        func at(_ t: Double) -> [ProcessSample] {
            [
                Self.process(7, "launchd_sim", cpu: t * 0.01, started: -500),
                Self.process(70, "PosterBoard", cpu: t * 0.1, ppid: 7,
                             path: "/Library/Developer/CoreSimulator/Volumes/iOS/RuntimeRoot/System/Library/CoreServices/PosterBoard.app/PosterBoard"),
                Self.process(71, "backboardd", cpu: t * 0.09, ppid: 7, path: "/RuntimeRoot/usr/libexec/backboardd"),
                Self.process(80, "Google Chrome", cpu: t * 0.1, path: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"),
                Self.process(81, "Google Chrome Helper (Renderer)", cpu: t * 0.12, ppid: 80,
                             path: chrome + "Google Chrome Helper (Renderer).app/Contents/MacOS/Google Chrome Helper (Renderer)"),
                Self.process(90, "swift-frontend", cpu: t * 0.15,
                             path: "/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift-frontend"),
                Self.process(91, "yes", cpu: t * 0.05, path: "/usr/bin/yes"),
                Self.process(92, "kernel_task", cpu: t * 0.04),
            ]
        }
        var window = CPUWindow(windowSeconds: 600)
        for tick in 0...5 {
            let t = Double(tick * 2)
            window.record(Self.snapshot(t, at(t), simulators: [device]))
        }
        #expect(Self.percents(window) == [
            "iPhone 18 Pro": 20, "Google Chrome": 22, "Xcode": 15, "yes": 5, "kernel_task": 4,
        ])
        #expect(window.top(3).map(\.name) == ["Google Chrome", "iPhone 18 Pro", "Xcode"])
    }

    @Test func aDeviceGroupOutlivesItsSimulator() {
        // The device shuts down at 10 s: its launchd_sim and children are gone, and the
        // snapshot has no simulators; their CPU stays under the device's name.
        let device = SimDevice(udid: "C2097C5F", name: "iPhone 18 Pro", launchd: ProcessIdentity(pid: 7, startMicros: Self.micros(-500)))
        var window = CPUWindow(windowSeconds: 600)
        for tick in 0...10 {
            let t = Double(tick * 2)
            let running = t <= 10
            window.record(Self.snapshot(
                t, running ? [Self.process(70, "SpringBoard", cpu: t * 0.5, ppid: 7)] : [],
                simulators: running ? [device] : []
            ))
        }
        #expect(Self.percents(window) == ["iPhone 18 Pro": 25])
    }

    @Test func groupNames() {
        let device = SimDevice(udid: "U", name: nil, launchd: ProcessIdentity(pid: 7, startMicros: 1))
        let simulators: [Int32: SimDevice] = [7: device]
        func group(_ name: String, path: String?, ppid: Int32 = 1, pid: Int32 = 50, start: UInt64 = 5) -> String {
            CPUWindow.group(
                of: ProcessSample(pid: pid, ppid: ppid, uid: 0, name: name, path: path, startMicros: start),
                simulators: simulators
            )
        }
        #expect(group("x", path: "/a/X.app/b", ppid: 7) == "Simulator U")
        #expect(group("launchd_sim", path: "/sim/launchd_sim", pid: 7, start: 1) == "Simulator U")
        #expect(group("Finder", path: "/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder") == "Finder")
        #expect(group("x", path: "/Apps/Outer.app/Contents/Inner.app/Contents/MacOS/x") == "Outer")
        #expect(group("x", path: "/usr/libexec/x.application/x") == "x")
        #expect(group("trustd", path: nil) == "trustd")
    }
}
