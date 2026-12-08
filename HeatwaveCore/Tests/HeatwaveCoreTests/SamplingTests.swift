import Foundation
import Testing
@testable import HeatwaveCore

private func reading(
    pid: Int32 = 100, ppid: Int32 = 1, start: UInt64 = 1_000, cpu: UInt64?, lifetime: UInt64? = nil,
    source: CPUSource? = .rusage
) -> ProcessReading {
    ProcessReading(
        pid: pid, ppid: ppid, uid: 501, name: "p\(pid)", startMicros: start,
        cpuNanos: cpu, lifetimeNanos: lifetime, cpuSource: cpu == nil ? nil : source
    )
}

private let memory = MemoryTotals(usedBytes: 1, totalBytes: 2)

private extension ProcessHistory {
    @discardableResult
    mutating func record(_ readings: [ProcessReading], at time: Double, host: HostCPUTicks? = nil) -> Snapshot {
        record(readings, host: host, memory: memory, thermal: .nominal, psRan: false, time: time, date: Date())
    }
}

@Suite struct MachTimebaseTests {
    @Test func appleSiliconTicksToNanoseconds() {
        let timebase = MachTimebase(numer: 125, denom: 3)
        #expect(timebase.nanoseconds(24_000_000) == 1_000_000_000)
        #expect(timebase.nanoseconds(3) == 125)
    }

    @Test func largeTickCountsDoNotOverflow() {
        let timebase = MachTimebase(numer: 125, denom: 3)
        // ticks * 125 overflows 64 bits; the result still fits.
        let ticks: UInt64 = 1 << 58
        #expect(timebase.nanoseconds(ticks) == 12_009_599_006_321_322_666)
    }

    @Test func identityTimebase() {
        #expect(MachTimebase(numer: 1, denom: 1).nanoseconds(42) == 42)
    }
}

@Suite struct ProcessHistoryTests {
    @Test func cpuIsTheDeltaOverWallTime() {
        var history = ProcessHistory(windowSeconds: 300)
        history.record([reading(cpu: 10_000_000_000, lifetime: 100_000_000_000)], at: 10)
        // 1.6 s of CPU in 2 s of wall time: 80% of one core.
        let snapshot = history.record([reading(cpu: 11_600_000_000, lifetime: 102_000_000_000)], at: 12)
        #expect(abs(snapshot.processes[0].cpuPercent! - 80) < 1e-9)
    }

    @Test func multiThreadedProcessGoesAboveOneCore() {
        var history = ProcessHistory(windowSeconds: 300)
        history.record([reading(cpu: 0, lifetime: 1)], at: 0)
        let snapshot = history.record([reading(cpu: 6_000_000_000, lifetime: 2)], at: 2)
        #expect(abs(snapshot.processes[0].cpuPercent! - 300) < 1e-9)
    }

    @Test func firstSeenIsCreditedOverItsLifetime() {
        var history = ProcessHistory(windowSeconds: 300)
        // 30 s of CPU over a 60 s life: 50%.
        let snapshot = history.record([reading(cpu: 30_000_000_000, lifetime: 60_000_000_000)], at: 5)
        #expect(abs(snapshot.processes[0].cpuPercent! - 50) < 1e-9)
    }

    @Test func firstSeenWithoutLifetimeHasNoCPU() {
        var history = ProcessHistory(windowSeconds: 300)
        let snapshot = history.record([reading(cpu: 30_000_000_000, lifetime: nil)], at: 5)
        #expect(snapshot.processes[0].cpuPercent == nil)
    }

    @Test func reusedPIDIsANewProcess() {
        var history = ProcessHistory(windowSeconds: 300)
        history.record([reading(pid: 7, start: 1_000, cpu: 500_000_000_000, lifetime: 1_000_000_000_000)], at: 0)
        // Same pid, later start: the old counter must not be subtracted.
        let snapshot = history.record(
            [reading(pid: 7, start: 9_000_000, cpu: 1_000_000_000, lifetime: 4_000_000_000)], at: 2
        )
        #expect(abs(snapshot.processes[0].cpuPercent! - 25) < 1e-9)
    }

    @Test func counterGoingBackwardsFallsBackToLifetime() {
        var history = ProcessHistory(windowSeconds: 300)
        history.record([reading(cpu: 5_000_000_000, lifetime: 10_000_000_000)], at: 0)
        let snapshot = history.record([reading(cpu: 1_000_000_000, lifetime: 10_000_000_000)], at: 2)
        #expect(abs(snapshot.processes[0].cpuPercent! - 10) < 1e-9)
    }

    @Test func tickWithoutCPUKeepsTheCounter() {
        var history = ProcessHistory(windowSeconds: 300)
        history.record([reading(cpu: 1_000_000_000, lifetime: 10_000_000_000)], at: 0)
        history.record([reading(cpu: nil)], at: 2)  // ps did not run: no CPU this tick
        // 8 s of CPU over the 4 s since the last reading: the delta, not the lifetime.
        let snapshot = history.record([reading(cpu: 9_000_000_000, lifetime: 18_000_000_000)], at: 4)
        #expect(abs(snapshot.processes[0].cpuPercent! - 200) < 1e-9)
    }

    @Test func processMissingFromATickStartsOver() {
        var history = ProcessHistory(windowSeconds: 300)
        history.record([reading(cpu: 1_000_000_000, lifetime: 10_000_000_000)], at: 0)
        history.record([], at: 2)
        let snapshot = history.record([reading(cpu: 9_000_000_000, lifetime: 18_000_000_000)], at: 4)
        #expect(abs(snapshot.processes[0].cpuPercent! - 50) < 1e-9)
    }

    @Test func cpuSeriesSkipsTicksWithoutCPUAndDropsExitedProcesses() {
        var history = ProcessHistory(windowSeconds: 300)
        history.record([reading(pid: 1, cpu: 0, lifetime: 1), reading(pid: 2, cpu: 0, lifetime: 1)], at: 0)
        history.record([reading(pid: 1, cpu: nil), reading(pid: 2, cpu: 1_000_000_000)], at: 2)
        history.record([reading(pid: 1, cpu: 4_000_000_000)], at: 4)
        let one = ProcessIdentity(pid: 1, startMicros: 1_000)
        #expect(history.cpuSeries(one)?.map(\.time) == [0, 4])
        #expect(abs(history.cpuSeries(one)!.last!.percent - 100) < 1e-9)
        #expect(history.cpuSeries(ProcessIdentity(pid: 2, startMicros: 1_000)) == nil)
    }

    @Test func cpuSeriesKeepsOnlyTheWindow() {
        var history = ProcessHistory(windowSeconds: 10)
        for time in stride(from: 0.0, through: 30, by: 2) {
            history.record([reading(cpu: UInt64(time) * 1_000_000_000, lifetime: 1)], at: time)
        }
        #expect(history.cpuSeries(ProcessIdentity(pid: 100, startMicros: 1_000))?.map(\.time) == [20, 22, 24, 26, 28, 30])
    }

    @Test func cpuSeriesStaysTheWindowOverManyTicks() {
        // Points fall out in batches; the series still starts at the window.
        var history = ProcessHistory(windowSeconds: 10)
        for time in stride(from: 0.0, through: 400, by: 2) {
            history.record([reading(cpu: UInt64(time) * 1_000_000_000, lifetime: 1)], at: time)
            let times = history.cpuSeries(ProcessIdentity(pid: 100, startMicros: 1_000))!.map(\.time)
            #expect(times == Array(stride(from: max(0, time - 10), through: time, by: 2)))
        }
    }

    @Test func historyFromSnapshotsMatchesTheRecordedOne() {
        var recorded = ProcessHistory(windowSeconds: 300)
        let snapshots = [
            recorded.record([reading(cpu: 0, lifetime: 1)], at: 0),
            recorded.record([reading(cpu: 1_000_000_000)], at: 2),
        ]
        let replayed = ProcessHistory(windowSeconds: 300, snapshots: snapshots)
        let identity = ProcessIdentity(pid: 100, startMicros: 1_000)
        #expect(replayed.ticks == recorded.ticks)
        #expect(replayed.latest == recorded.latest)
        #expect(replayed.cpuSeries(identity) == recorded.cpuSeries(identity))
    }

    @Test func unreadableProcessHasNoCPU() {
        var history = ProcessHistory(windowSeconds: 300)
        let snapshot = history.record([reading(cpu: nil)], at: 0)
        #expect(snapshot.processes[0].cpuPercent == nil)
    }

    @Test func totalCPUFromHostTicks() {
        var history = ProcessHistory(windowSeconds: 300)
        let first = history.record([], at: 0, host: HostCPUTicks(busy: 100, total: 1_000, cpuCount: 8))
        #expect(first.totalCPUPercent == nil)
        #expect(first.cpuCount == 8)
        // A quarter of all ticks busy on 8 cores: 200% of one core.
        let second = history.record([], at: 2, host: HostCPUTicks(busy: 350, total: 2_000, cpuCount: 8))
        #expect(abs(second.totalCPUPercent! - 200) < 1e-9)
    }

    @Test func keepsOnlyTheWindow() {
        var history = ProcessHistory(windowSeconds: 10)
        for time in stride(from: 0.0, through: 30, by: 2) { history.record([], at: time) }
        #expect(history.ticks.first!.time == 20)
        #expect(history.ticks.last!.time == 30)
        #expect(history.ticks.count == 6)
        #expect(history.latest!.time == 30)
    }
}

@Suite struct PsReaderTests {
    // Captured from /bin/ps -axo pid=,ppid=,rss=,time=,comm= on the owner's Mac.
    static let output = """
            1     0   9104 166:03.36 /sbin/launchd
          355     1  13072  75:16.54 /usr/libexec/logd
          511     1   4448   5:42.76 Core Audio Driver (MSTeamsAudioDevice.driver)
          900   355    100   0:00.07 /Applications/Some App.app/Contents/MacOS/Some App
        garbage line
        """

    @Test func parsesRowsWithSpacesInTheCommand() {
        let rows = SystemPsReader.parse(Self.output)
        #expect(rows.count == 4)
        #expect(rows[0] == PsRow(pid: 1, ppid: 0, rssBytes: 9104 * 1024, cpuNanos: 9_963_360_000_000, command: "/sbin/launchd"))
        #expect(rows[2].command == "Core Audio Driver (MSTeamsAudioDevice.driver)")
        #expect(rows[3].command == "/Applications/Some App.app/Contents/MacOS/Some App")
        #expect(rows[3].cpuNanos == 70_000_000)
    }

    @Test func parsesTimeWithHoursAndDays() {
        #expect(SystemPsReader.parseTime("1:02:03.50") == 3_723_500_000_000)
        #expect(SystemPsReader.parseTime("2-00:00:01.00") == 172_801_000_000_000)
        #expect(SystemPsReader.parseTime("x:00") == nil)
    }
}

@Suite struct ProcargsTests {
    @Test func parsesArgumentsAfterTheExecutablePath() {
        var bytes: [UInt8] = []
        withUnsafeBytes(of: Int32(2)) { bytes += $0 }
        bytes += Array("/usr/bin/launchd_sim".utf8) + [0, 0, 0, 0]
        bytes += Array("launchd_sim".utf8) + [0]
        bytes += Array("/Users/x/Library/Developer/CoreSimulator/Devices/ABC/data/var/run/launchd_bootstrap.plist".utf8) + [0]
        bytes += Array("HOME=/x".utf8) + [0]
        let arguments = SystemLibprocReader.parseProcargs2(bytes)
        #expect(arguments?.count == 2)
        #expect(arguments?[1].contains("CoreSimulator/Devices/ABC/") == true)
    }

    @Test func readsOwnArguments() {
        let arguments = SystemLibprocReader().arguments(pid: getpid())
        #expect(arguments?.isEmpty == false)
    }
}

// MARK: - Collector with fake readers

private struct FakeLibproc: LibprocReader {
    var readings: [ProcessReading]
    func readProcesses() -> [ProcessReading] { readings }
    func arguments(pid: Int32) -> [String]? { nil }
    func readChildren(of parents: Set<Int32>) -> [ProcessReading] { readings.filter { parents.contains($0.ppid) } }
}

private final class FakePs: PsReader, @unchecked Sendable {
    var rows: [PsRow] = []
    var calls = 0
    var users: Set<UInt32> = []
    func read(users: Set<UInt32>) throws -> [PsRow] {
        calls += 1
        self.users = users
        return rows
    }
}

private final class FakeHost: HostCPUReader, @unchecked Sendable {
    var ticks = HostCPUTicks(busy: 0, total: 0, cpuCount: 8)
    func read() -> HostCPUTicks? { ticks }
}

private struct FakeMemory: MemoryReader {
    func read() -> MemoryTotals { memory }
}

private final class FakeThermal: ThermalReader, @unchecked Sendable {
    var state = ThermalState.nominal
    func read() -> ThermalState { state }
}

@Suite struct SnapshotCollectorTests {
    fileprivate let ps = FakePs()
    fileprivate let host = FakeHost()
    fileprivate let thermal = FakeThermal()
    // One own process idle, one root process (no rusage).
    let readings = [
        reading(pid: 10, start: 5, cpu: 0, lifetime: 1_000_000_000),
        reading(pid: 20, start: 6, cpu: nil),
    ]

    func collector(_ parameters: SamplingParameters = SamplingParameters()) -> SnapshotCollector {
        SnapshotCollector(
            parameters: parameters, libproc: FakeLibproc(readings: readings), ps: ps,
            hostCPU: host, memory: FakeMemory(), thermal: thermal
        )
    }

    @Test func psRunsOnTheFirstTickAndFillsRootCPU() {
        ps.rows = [PsRow(pid: 20, ppid: 1, rssBytes: 4096, cpuNanos: 2_000_000_000, command: "/usr/sbin/rootd")]
        var collector = collector()
        let snapshot = collector.tick(time: 0, date: Date(timeIntervalSince1970: 10))
        #expect(ps.calls == 1)
        #expect(snapshot.psRan)
        let root = snapshot.processes[1]
        #expect(root.cpuSource == .ps)
        #expect(root.memoryBytes == 4096)
        // First seen through ps: 2 s of CPU over a life of 10 s - 6 µs.
        #expect(abs(root.cpuPercent! - 20) < 0.01)
    }

    @Test func psRunsEveryPsInterval() {
        var collector = collector()  // ticks every 2 s, ps every 30 s
        for time in stride(from: 0.0, through: 62, by: 2) {
            // Ticks drift a little; the run due at 30 s must not slip to 32 s.
            collector.tick(time: time + (time == 30 ? -0.01 : 0), date: Date())
        }
        #expect(ps.calls == 3)  // 0, 30, 60
    }

    @Test func rootCPUIsTheDeltaBetweenTwoPsRuns() {
        ps.rows = [PsRow(pid: 20, ppid: 1, rssBytes: 1, cpuNanos: 2_000_000_000, command: "rootd")]
        var collector = collector()
        collector.tick(time: 0, date: Date(timeIntervalSince1970: 10))
        let between = collector.tick(time: 2, date: Date(timeIntervalSince1970: 12))
        #expect(between.processes[1].cpuPercent == nil)
        ps.rows[0].cpuNanos = 17_000_000_000
        let later = collector.tick(time: 30, date: Date(timeIntervalSince1970: 40))
        // 15 s of CPU over 30 s.
        #expect(abs(later.processes[1].cpuPercent! - 50) < 1e-9)
    }

    @Test func psRunsEveryTickWhenThermalIsSerious() {
        thermal.state = .serious
        var collector = collector()
        collector.tick(time: 0, date: Date())
        collector.tick(time: 2, date: Date())
        #expect(ps.calls == 2)
    }

    @Test func forcedThermalStateReplacesTheRealOne() {
        var parameters = SamplingParameters()
        parameters.forceThermalState = .critical
        var collector = collector(parameters)
        collector.tick(time: 0, date: Date())
        let snapshot = collector.tick(time: 2, date: Date())
        #expect(snapshot.thermal == .critical)
        #expect(ps.calls == 2)
    }

    @Test func psEveryTick() {
        var parameters = SamplingParameters()
        parameters.psEveryTick = true
        var collector = collector(parameters)
        collector.tick(time: 0, date: Date())
        collector.tick(time: 2, date: Date())
        #expect(ps.calls == 2)
    }

    @Test func psRunsOnOpenThenEveryOpenInterval() {
        var collector = collector()  // ps every 30 s, every 10 s while the menu is open
        collector.tick(time: 0, date: Date())
        collector.tick(time: 2, date: Date())
        #expect(ps.calls == 1)
        // The menu opens at 3 s: ps on the next tick, then every 10 s.
        collector.parameters.menuOpen = true
        collector.runPsNextTick()
        for time in stride(from: 4.0, through: 26, by: 2) { collector.tick(time: time, date: Date()) }
        #expect(ps.calls == 4)  // 0, 4, 14, 24
        // Closed again: back to every 30 s after the last run.
        collector.parameters.menuOpen = false
        for time in stride(from: 28.0, through: 56, by: 2) { collector.tick(time: time, date: Date()) }
        #expect(ps.calls == 5)  // 54
    }

    @Test func parametersFollowTheConfig() {
        var config = Config.default
        config.sample.intervalSeconds = 1
        config.ps.intervalSeconds = 10
        config.ps.openIntervalSeconds = 5
        config.heavy.minutes = 0.5
        config.loop.sustainSeconds = 0
        config.debug.forceThermalState = .fair
        let parameters = SamplingParameters(config: config, psEveryTick: true)
        #expect(parameters.intervalSeconds == 1)
        #expect(parameters.psIntervalSeconds == 10)
        #expect(parameters.psOpenIntervalSeconds == 5)
        #expect(parameters.forceThermalState == .fair)
        #expect(parameters.psEveryTick)
        // The longer of heavy (30 s) and loop (30 s) windows, plus a ps interval and two ticks.
        #expect(parameters.windowSeconds == 42)
        #expect(SamplingParameters(config: .default) == SamplingParameters())
    }

    @Test func historyWindowFollowsTheParameters() {
        var collector = collector()
        var parameters = collector.parameters
        parameters.windowSeconds = 7
        collector.parameters = parameters
        #expect(collector.history.windowSeconds == 7)
    }

    @Test func psRowWithADifferentParentIsNotMerged() {
        var merged = readings
        SnapshotCollector.merge(
            [PsRow(pid: 20, ppid: 99, rssBytes: 1, cpuNanos: 1, command: "other")],
            into: &merged, wallMicros: 100
        )
        #expect(merged[1].cpuNanos == nil)
    }
}

@Suite struct SystemReadersTests {
    @Test func libprocSeesAllProcessesAndOwnCPU() throws {
        let readings = SystemLibprocReader().readProcesses()
        #expect(readings.count > 50)
        let me = try #require(readings.first { $0.pid == getpid() })
        #expect(me.cpuSource == .rusage)
        #expect(me.cpuNanos != nil)
        #expect(me.startMicros > 0)
        let launchd = try #require(readings.first { $0.pid == 1 })
        #expect(launchd.name == "launchd")
        #expect(launchd.cpuNanos == nil)  // root: rusage is EPERM
        #expect(launchd.startMicros > 0)
    }

    @Test func hostCPUReadsEveryCore() throws {
        let ticks = try #require(SystemHostCPUReader().read())
        #expect(ticks.cpuCount == ProcessInfo.processInfo.processorCount)
        #expect(ticks.total > ticks.busy)
    }

    @Test func memoryUsedIsBelowInstalled() {
        let totals = SystemMemoryReader().read()
        #expect(totals.usedBytes > 0)
        #expect(totals.usedBytes < totals.totalBytes)
    }

    @Test func snapshotRoundTripsThroughJSON() throws {
        let snapshot = Snapshot(
            time: 1, date: Date(timeIntervalSince1970: 0),
            processes: [ProcessSample(pid: 1, ppid: 0, uid: 0, name: "launchd", startMicros: 1, cpuPercent: 0.5)],
            totalCPUPercent: 10, cpuCount: 8, memory: memory, thermal: .fair, psRan: true
        )
        let data = try JSONEncoder().encode(snapshot)
        #expect(try JSONDecoder().decode(Snapshot.self, from: data) == snapshot)
    }
}

@Suite struct ExecRenameTests {
    @Test func nameFollowsExec() throws {
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        shell.arguments = ["-c", "sleep 1; exec /bin/sleep 5"]
        try shell.run()
        defer { shell.terminate() }
        let reader = SystemLibprocReader()
        let before = try #require(reader.readProcesses().first { $0.pid == shell.processIdentifier })
        #expect(before.name == "sh" || before.name == "bash")
        Thread.sleep(forTimeInterval: 1.5)
        let after = try #require(reader.readProcesses().first { $0.pid == shell.processIdentifier })
        #expect(after.identity == before.identity)
        #expect(after.name == "sleep")
        #expect(after.path == "/bin/sleep")
    }
}

@Suite struct ProcessNameTests {
    @Test func versionedExecutableIsNamedByItsDirectory() {
        #expect(SystemLibprocReader.displayName(path: "/Users/kr/.local/share/claude/versions/2.1.337") == "claude")
        #expect(SystemLibprocReader.displayName(path: "/opt/tool/1.2/3") == "tool")
        #expect(SystemLibprocReader.displayName(path: "/usr/bin/yes") == "yes")
        #expect(SystemLibprocReader.displayName(path: "/usr/local/bin/python3.12") == "python3.12")
        #expect(SystemLibprocReader.displayName(path: "/2.0") == "2.0")
    }
}

@Suite struct SelfCostTests {
    @Test func recentAveragesOverTheLastWindowOnly() throws {
        var cost = SelfCost()
        let start = cost.startTime
        #expect(cost.recent(seconds: 60, now: start + 0.1) == nil)
        for second in stride(from: 10.0, through: 100, by: 10) {
            _ = cost.recent(seconds: 60, now: start + second)
        }
        // The calls at 50 s and later are kept: the window from 50 s to 110 s.
        let reading = cost.recent(seconds: 60, now: start + 110)
        #expect(reading?.elapsedSeconds == 60)
        // `read` stays the average since init.
        #expect(try #require(cost.read(now: start + 110)).elapsedSeconds == 110)
    }

    @Test func recentIsSinceInitWhileYoungerThanTheWindow() throws {
        var cost = SelfCost()
        _ = cost.recent(seconds: 60, now: cost.startTime + 10)
        let reading = cost.recent(seconds: 60, now: cost.startTime + 20)
        #expect(reading?.elapsedSeconds == 20)
    }
}

// MARK: - Reading less: quiet processes and ps by user

@Suite struct QuietProcessTests {
    func spawn(_ path: String, _ arguments: [String] = []) throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        return process
    }

    @Test func aQuietProcessIsReadOnOneCallInFive() throws {
        let sleeper = try spawn("/bin/sleep", ["30"])
        defer { sleeper.terminate() }
        let busy = try spawn("/usr/bin/yes")
        defer { busy.terminate() }
        Thread.sleep(forTimeInterval: 0.3)  // past exec and start-up
        let reader = SystemLibprocReader()
        var deferred: [Int] = []
        for call in 1...12 {
            let readings = reader.readProcesses()
            let quiet = try #require(readings.first { $0.pid == sleeper.processIdentifier })
            let yes = try #require(readings.first { $0.pid == busy.processIdentifier })
            #expect(!yes.cpuDeferred && yes.cpuNanos != nil)
            if quiet.cpuDeferred {
                deferred.append(call)
                #expect(quiet.cpuNanos == nil && quiet.cpuSource == nil)
                #expect(quiet.memoryBytes != nil)  // from the last read
            } else {
                #expect(quiet.cpuNanos != nil)
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        // Read on the first two calls (the first read cannot judge), then on the
        // calls whose number plus the pid is a multiple of five.
        let pid = Int(sleeper.processIdentifier)
        #expect(deferred == (3...12).filter { ($0 + pid) % 5 != 0 })
        // The fast poll of a simulator's children reads every child.
        let child = try #require(reader.readChildren(of: [getpid()]).first { $0.pid == sleeper.processIdentifier })
        #expect(child.cpuNanos != nil && !child.cpuDeferred)
    }

    @Test func aDeferredReadKeepsTheCounterForTheNextRead() {
        var history = ProcessHistory(windowSeconds: 60)
        var own = ProcessReading(pid: 10, ppid: 1, uid: 501, name: "idle", startMicros: 5, cpuNanos: 0, memoryBytes: 7, cpuSource: .rusage)
        history.record([own], host: nil, memory: memory, thermal: .nominal, psRan: false, time: 0, date: Date())
        var skipped = own
        skipped.cpuNanos = nil
        skipped.cpuSource = nil
        skipped.cpuDeferred = true
        let between = history.record([skipped], host: nil, memory: memory, thermal: .nominal, psRan: false, time: 2, date: Date())
        #expect(between.processes[0].cpuPercent == nil)
        #expect(between.processes[0].memoryBytes == 7)
        own.cpuNanos = 1_000_000_000
        let read = history.record([own], host: nil, memory: memory, thermal: .nominal, psRan: false, time: 4, date: Date())
        // 1 s of CPU over the 4 s since the last read.
        #expect(read.processes[0].cpuPercent == 25)
    }
}

@Suite struct PsByUserTests {
    fileprivate let ps = FakePs()

    @Test func psReadsOnlyTheUsersRusageCouldNot() {
        var skipped = ProcessReading(pid: 11, ppid: 1, uid: 501, name: "idle", startMicros: 5, memoryBytes: 7)
        skipped.cpuDeferred = true
        let readings = [
            ProcessReading(pid: 10, ppid: 1, uid: 501, name: "own", startMicros: 5, cpuNanos: 1, cpuSource: .rusage),
            skipped,
            ProcessReading(pid: 20, ppid: 1, uid: 0, name: "rootd", startMicros: 6),
            ProcessReading(pid: 30, ppid: 1, uid: 262, name: "windowd", startMicros: 6),
        ]
        ps.rows = [
            PsRow(pid: 11, ppid: 1, rssBytes: 9, cpuNanos: 5, command: "idle"),
            PsRow(pid: 20, ppid: 1, rssBytes: 9, cpuNanos: 5, command: "rootd"),
        ]
        var collector = SnapshotCollector(
            libproc: FakeLibproc(readings: readings), ps: ps, hostCPU: FakeHost(), memory: FakeMemory(), thermal: FakeThermal()
        )
        let snapshot = collector.tick(time: 0, date: Date(timeIntervalSince1970: 10))
        #expect(ps.users == [0, 262])
        // The skipped own process keeps rusage's counter: ps does not fill it.
        #expect(snapshot.processes[1].cpuSource == nil && snapshot.processes[1].memoryBytes == 7)
        #expect(snapshot.processes[2].cpuSource == .ps)
    }

    @Test func systemPsListsTheGivenUsersOnly() throws {
        let rows = try SystemPsReader().read(users: [0])
        #expect(rows.contains { $0.pid == 1 })
        #expect(!rows.contains { $0.pid == getpid() })
        #expect(try SystemPsReader().read(users: []).isEmpty)
    }
}
