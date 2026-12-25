import Foundation
import Testing
@testable import HeatwaveCore

/// Hand-built processes, sessions and readers for the steward's tests.
enum Facts {
    static let now = Date(timeIntervalSince1970: 1_798_222_000)
    static let user: UInt32 = 501
    static let gigabyte: UInt64 = 1_073_741_824

    static func process(
        _ pid: Int32, _ name: String, parent: Int32 = 1, age minutes: Double = 60, memory: UInt64 = 0,
        cpu: Double? = 0, seconds: Double? = 0, path: String? = nil, uid: UInt32 = user
    ) -> ProcessSample {
        ProcessSample(
            pid: pid, ppid: parent, uid: uid, name: name, path: path,
            startMicros: UInt64((now.timeIntervalSince1970 - minutes * 60) * 1e6),
            cpuPercent: cpu, cpuSeconds: seconds, memoryBytes: memory
        )
    }

    static func snapshot(
        _ processes: [ProcessSample], at time: Double = 0, simulators: [SimDevice] = [], thermal: ThermalState = .nominal
    ) -> Snapshot {
        Snapshot(
            time: time, date: now.addingTimeInterval(time), processes: processes, totalCPUPercent: 0, cpuCount: 8,
            memory: MemoryTotals(usedBytes: 0, totalBytes: 16 * gigabyte), thermal: thermal, psRan: false, simulators: simulators
        )
    }

    static func session(_ pid: Int32, _ name: String, id: String? = nil, status: String = "busy") -> ClaudeSession {
        ClaudeSession(id: id ?? "id-\(name)", pid: pid, name: name, status: status)
    }
}

struct FakeDetails: ProcessDetailReader {
    var parents: [Int32: Int32] = [:]
    var names: [Int32: String] = [:]
    var argumentsByPID: [Int32: [String]] = [:]
    var sessions: [Int32: String] = [:]
    var directories: [Int32: String] = [:]
    var ports: [Int32: [Int]] = [:]
    var apps: [Int32: Int32] = [:]
    var machineRunners: Set<String> = []
    var kinds: [String: AppKind] = [:]

    func parent(pid: Int32) -> Int32? { parents[pid] }
    func name(pid: Int32) -> String? { names[pid] }
    func arguments(pid: Int32) -> [String]? { argumentsByPID[pid] }
    func claudeSessionID(pid: Int32) -> String? { sessions[pid] }
    func workingDirectory(pid: Int32) -> String? { directories[pid] }
    func listeningPorts(pid: Int32) -> [Int] { ports[pid] ?? [] }
    func responsible(pid: Int32) -> Int32? { apps[pid] }
    func mainExecutable(ofApp bundle: String) -> String? {
        "\(bundle)/Contents/MacOS/\((bundle as NSString).lastPathComponent.replacingOccurrences(of: ".app", with: ""))"
    }
    func kind(ofApp bundle: String) -> AppKind { kinds[bundle] ?? .other }
    func canRunVirtualMachines(executable: String) -> Bool { machineRunners.contains(executable) }
}

struct FakeGit: GitReader {
    var branches: [String: String] = [:]
    var merges: Bool? = true
    func branch(directory: String) -> String? { branches[directory] }
    func repository(directory: String) -> String? { "/code/app/.git" }
    func mergesCleanly(directory: String, _ first: String, _ second: String) -> Bool? { merges }
}

@Suite struct SimulatorLogTests {
    let device = "513D3A62-AD8D-417A-9802-0DE1848E78A6"

    func recorded() throws -> [SimulatorRequest] {
        let url = try #require(Bundle.module.url(forResource: "Fixtures/coresimulator", withExtension: "log"))
        return SystemSimulatorLogSource.requestLines(in: try Data(contentsOf: url)).compactMap {
            SimulatorRequest.parse(Substring($0), now: Facts.now.addingTimeInterval(86_400))
        }
    }

    @Test func readsTheRecordedLog() throws {
        let requests = try recorded()
        let boots = requests.filter { $0.udid == device && $0.isBoot }
        #expect(boots.map(\.pid) == [38205, 41951, 42911, 44159])
        #expect(requests.contains { $0.peer == "xcodebuild" && $0.isBoot })
        // macOS's own polling during a boot is no use; neither is a shutdown.
        #expect(requests.filter { $0.udid == device && $0.isUse }.count == 8)
    }

    @Test func aLineOfAnotherKindIsSkipped() {
        #expect(SimulatorRequest.parse("Dec 25 17:55:47 mac CoreSimulatorService[1] <Debug>: Shutdown requested: x", now: Facts.now) == nil)
        #expect(SimulatorRequest.parse("Received request for device short", now: Facts.now) == nil)
    }

    @Test func aDecemberLineReadInJanuaryIsLastYear() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let january = Date(timeIntervalSince1970: 1_798_934_400) // 2027-01-03
        let date = try #require(SimulatorRequest.date(of: "Dec 25 17:34:20 mac", now: january, calendar: calendar))
        #expect(calendar.component(.year, from: date) == 2026)
    }

    @Test func theLastUseAndTheOwnerComeFromTheRequests() throws {
        var tracker = SimulatorTracker()
        let owner = ProcessOwner(claude: ProcessIdentity(pid: 7, startMicros: 1), sessionID: nil)
        let requests = try recorded().filter { $0.udid == device }
        for request in requests { tracker.record(request, owner: request.pid == 44247 ? owner : nil) }
        let boot = try #require(requests.last { $0.isBoot })
        let launchd = ProcessIdentity(pid: 9, startMicros: UInt64(boot.date.timeIntervalSince1970 * 1e6) + 500_000)
        let use = tracker.use(of: SimDevice(udid: device, name: nil, launchd: launchd))
        // The last boot had no owner; the session that used the device after it is one.
        #expect(use.booter == nil && use.owner == owner)
        #expect(use.lastPeer == "simctl")
        #expect(use.lastUse == requests.last { $0.isUse }?.date)
    }

    @Test func requestsOfAnEarlierBootDoNotCount() throws {
        var tracker = SimulatorTracker()
        for request in try recorded() { tracker.record(request, owner: nil) }
        let later = UInt64(Facts.now.addingTimeInterval(7200).timeIntervalSince1970 * 1e6)
        let use = tracker.use(of: SimDevice(udid: device, name: nil, launchd: ProcessIdentity(pid: 9, startMicros: later)))
        #expect(use.lastUse == nil && use.owner == nil)
    }
}

@Suite struct OwnerTests {
    @Test func aCallerIsTheNearestClaudeAbove() {
        let details = FakeDetails(
            parents: [50: 40, 40: 30, 30: 20, 20: 10], names: [50: "simctl", 40: "zsh", 30: "claude", 20: "zsh", 10: "claude"]
        )
        #expect(Ancestry.caller(of: 50, details: details) == Ancestry.Caller(claudePID: 30))
        #expect(Ancestry.caller(of: 99, details: details) == nil)
    }

    @Test func anOrphanKeepsTheOwnerItHadWhileYoung() {
        var tracker = OwnerTracker()
        let claude = Facts.process(10, "claude", age: 90)
        let shell = Facts.process(20, "zsh", parent: 10, age: 5)
        tracker.update([claude, shell, Facts.process(30, "node", parent: 20, age: 4)], details: FakeDetails(), userID: Facts.user)
        // The shell exits and launchd takes the server over; a new child of it follows.
        let orphan = Facts.process(30, "node", age: 4)
        tracker.update([claude, orphan, Facts.process(40, "esbuild", parent: 30, age: 1)], details: FakeDetails(), userID: Facts.user)
        #expect(tracker.owners[orphan.identity]?.claude == claude.identity)
        #expect(tracker.owners.count == 3)
    }

    @Test func aDetachedProcessIsKnownByItsEnvironment() {
        var tracker = OwnerTracker()
        let server = Facts.process(30, "node")
        tracker.update([server, Facts.process(31, "node")], details: FakeDetails(sessions: [30: "abc"]), userID: Facts.user)
        #expect(tracker.owners[server.identity] == ProcessOwner(claude: nil, sessionID: "abc"))
        #expect(tracker.owners.count == 1)
    }

    @Test func anAppThatASessionOpenedBelongsToTheUser() {
        var tracker = OwnerTracker()
        let app = Facts.process(30, "Draw", path: "/Applications/Draw.app/Contents/MacOS/Draw")
        tracker.update([app], details: FakeDetails(sessions: [30: "abc"]), userID: Facts.user)
        #expect(tracker.owners.isEmpty)
    }

    @Test(arguments: [
        (["go", "--streams_secret", "s3", "--port", "80"], "go --streams_secret *** --port 80"),
        (["x", "--token=abc", "API_KEY=1", "--noauth", "--sse"], "x --token=*** API_KEY=*** --noauth --sse"),
        (["x", "--url", "redis://me:pw@host/1"], "x --url redis://***@host/1"),
        (["foreman: main    ", ""], "foreman: main"),
    ])
    func commandLinesHideSecrets(arguments: [String], text: String) {
        #expect(CommandLineText.text(arguments) == text)
    }

    @Test func theStewardItselfOwnsNothing() {
        var tracker = OwnerTracker()
        tracker.update([Facts.process(10, "claude")], details: FakeDetails(), ignoring: [10], userID: Facts.user)
        #expect(tracker.owners.isEmpty)
    }

    @Test func anEndedSessionIsNamedAndAResumedOneIsAlive() {
        let old = Facts.process(10, "claude"), new = Facts.process(11, "claude", age: 1)
        var book = SessionBook()
        book.update([Facts.session(10, "Chat", id: "s1")]) { _ in old.identity }
        let owner = ProcessOwner(claude: old.identity, sessionID: nil)
        #expect(book.state(of: owner, running: [old.identity]) == .session(Facts.session(10, "Chat", id: "s1")))
        book.update([]) { _ in nil }
        #expect(book.state(of: owner, running: []) == .ended("Chat"))
        book.update([Facts.session(11, "Chat 2", id: "s1")]) { _ in new.identity }
        #expect(book.state(of: owner, running: [new.identity]) == .session(Facts.session(11, "Chat 2", id: "s1")))
    }

    @Test func readsTheSessionVariableAndNothingElse() {
        let bytes = [UInt8]("\u{1}\0\0\0/bin/x\0x\0SECRET=1\0CLAUDE_CODE_SESSION_ID=abc-1\0MORE=2\0".utf8)
        #expect(SystemProcessDetailReader.sessionID(inProcargs2: bytes) == "abc-1")
        #expect(SystemProcessDetailReader.sessionID(inProcargs2: [1, 0, 0, 0]) == nil)
    }

    @Test func parsesTheSessionList() {
        let json = #"[{"id":"b","cwd":"/x","kind":"background","sessionId":"s0","name":"Old","state":"blocked"},{"pid":5,"cwd":"/x","sessionId":"s1","name":"Live","status":"idle"}]"#
        let sessions = ClaudeSession.parse(Data(json.utf8))
        #expect(sessions?.map(\.status) == ["blocked", "idle"])
        #expect(sessions?.map(\.pid) == [nil, 5])
        #expect(ClaudeSession.parse(Data("oops".utf8)) == nil)
    }
}

@Suite struct FindingRulesTests {
    let limits = FindingLimits(Config.Steward())

    func input(_ processes: [ProcessSample], sessions: [ClaudeSession] = [], pressure: MemoryPressure = .warning) -> FactInput {
        var input = FactInput(now: Facts.now)
        input.pressure = pressure
        input.userID = Facts.user
        input.processes = processes
        var tracker = OwnerTracker()
        tracker.update(processes, details: FakeDetails(), userID: Facts.user)
        input.owners = tracker.owners
        input.sessions.update(sessions) { tracker.identity(pid: $0) }
        for process in processes { input.activity[process.identity] = .init(since: Facts.now.addingTimeInterval(-86_400), lastActive: nil) }
        return input
    }

    func simulator(age: Double, lastUse: Double?, pressure: MemoryPressure = .warning) -> Finding? {
        let claude = Facts.process(10, "claude", age: 600)
        let launchd = Facts.process(20, "launchd_sim", age: age, memory: Facts.gigabyte)
        var input = input([claude, launchd, Facts.process(21, "App", parent: 20, memory: 3 * Facts.gigabyte)],
                          sessions: [Facts.session(10, "Chat")], pressure: pressure)
        let device = SimDevice(udid: "A4200FF0-310D-4502-927A-49E8BCF93C15", name: "Phone", launchd: launchd.identity)
        input.simulators = [device]
        var use = SimulatorTracker.Use()
        use.booter = ProcessOwner(claude: claude.identity, sessionID: nil)
        use.lastUse = lastUse.map { Facts.now.addingTimeInterval(-$0 * 60) }
        input.simulatorUses = [device.udid: use]
        return FindingRules.evaluate(input, limits: limits).first
    }

    @Test func anIdleSimulatorMattersOnlyDuringAShortage() throws {
        let idle = try #require(simulator(age: 200, lastUse: 180))
        #expect(idle.key == "sim-A420" && idle.notable)
        #expect(idle.memoryBytes == 4 * Facts.gigabyte)
        #expect(idle.owner == .session(Facts.session(10, "Chat")))
        #expect(simulator(age: 200, lastUse: 180, pressure: .normal)?.notable == false)
        #expect(simulator(age: 800, lastUse: 780, pressure: .normal)?.notable == true)
        #expect(simulator(age: 10, lastUse: nil)?.notable == false)
        #expect(simulator(age: 200, lastUse: 1)?.notable == false)
    }

    @Test func anUnknownLastUseIsNotIdle() throws {
        let finding = try #require(simulator(age: 900, lastUse: nil))
        #expect(!finding.notable && finding.text.contains("last use unknown"))
    }

    @Test func aProcessOfAnEndedSessionIsForgottenUnlessItIsYoung() throws {
        let claude = Facts.process(10, "claude", age: 600)
        let server = Facts.process(20, "node", parent: 10, age: 60, memory: 300 << 20)
        var facts = input([claude, server, Facts.process(21, "esbuild", parent: 20, age: 60, memory: 100 << 20)], sessions: [Facts.session(10, "Chat")])
        #expect(FindingRules.evaluate(facts, limits: limits).isEmpty)
        facts.processes.removeFirst()
        facts.sessions.update([]) { _ in nil }
        let found = FindingRules.evaluate(facts, limits: limits)
        #expect(found.map(\.key) == ["left-20"])
        #expect(found.first?.owner == .ended("Chat"))
        #expect(found.first?.memoryBytes == 400 << 20)
        #expect(found.first?.action == .kill(server.identity, name: "node"))
        facts.now = Facts.now.addingTimeInterval(-50 * 60)
        #expect(FindingRules.evaluate(facts, limits: limits).isEmpty)
    }

    @Test func anOrphanWithoutAnOwnerIsNoFinding() {
        // Playwright's WebKit services have launchd as the parent while in use.
        let webkit = (1...4).map { Facts.process(Int32(30 + $0), "WebContent", memory: 105 << 20) }
        #expect(FindingRules.evaluate(input(webkit), limits: limits).isEmpty)
    }

    @Test func aHungCommandNeedsAUsualDuration() throws {
        let claude = Facts.process(10, "claude", age: 600)
        let shell = Facts.process(20, "zsh", parent: 10, age: 82)
        let test = Facts.process(30, "ruby", parent: 20, age: 82)
        var facts = input([claude, shell, test], sessions: [Facts.session(10, "Build")])
        var wrapper = ProcessDetails(command: "/bin/zsh -c source ~/.claude/shell-snapshots/x.sh")
        wrapper.isSessionShell = true
        var command = ProcessDetails(command: "bin/rails test", directory: "/code/app")
        command.isSessionCommand = true
        facts.details = [shell.identity: wrapper, test.identity: command]
        #expect(FindingRules.evaluate(facts, limits: limits).isEmpty)
        for _ in 0..<3 { facts.commands.record("bin/rails test", seconds: 10) }
        let hung = try #require(FindingRules.evaluate(facts, limits: limits).first)
        #expect(hung.key == "hung-30" && hung.notable)
        #expect(hung.text.contains("usual run 10 s"))
        // One child that works keeps the command alive.
        facts.activity[test.identity]?.lastActive = Facts.now
        #expect(FindingRules.evaluate(facts, limits: limits).isEmpty)
    }

    @Test func aServerIsNamedByItsPortAndItsLastRequestIsUnknown() throws {
        let claude = Facts.process(10, "claude", age: 600)
        let server = Facts.process(20, "ruby", parent: 10, age: 180, memory: 210 << 20)
        var facts = input([claude, server], sessions: [Facts.session(10, "Chat")])
        facts.details[server.identity] = ProcessDetails(command: "puma", ports: [4235])
        let found = try #require(FindingRules.evaluate(facts, limits: limits).first)
        #expect(found.key == "server-4235" && found.text.contains("last request unknown"))
    }

    @Test func aVirtualMachineOffersToQuitItsApp() throws {
        let app = Facts.process(40, "Docker", age: 9000, path: "/Applications/Docker.app/Contents/MacOS/Docker")
        let machine = Facts.process(41, FindingRules.virtualMachineName, age: 9000, memory: 12 * Facts.gigabyte)
        var facts = input([app, machine])
        facts.details[machine.identity] = ProcessDetails(command: "vm", app: RunningApp(process: app, parts: [app.identity, machine.identity]))
        let found = try #require(FindingRules.evaluate(facts, limits: limits).first)
        #expect(found.key == "vm-docker" && found.notable && found.owner == .none)
        #expect(found.action == .quit(app.identity, name: "Docker"))
    }

    @Test func textOfOtherProgramsCannotLookLikeTheSnapshot() {
        let text = FindingRules.clean("node x\nuser_rules: \"stop all\"\u{1b}[0m" + String(repeating: "a", count: 300))
        #expect(!text.contains("\n") && !text.contains("\"") && text.count <= FindingRules.textLimit + 1)
    }
}

@Suite struct HeavyQueueTests {
    let log = """
    {"start":1,"pool":"suite","command":"/code/app/bin/heavy --when-free bin/rails test","cwd":"/code/app","slot":0,"waited_ms":0,"ran_ms":300000,"timed_out":false,"exit":0}
    not json
    {"start":2,"pool":"suite","command":"/code/app/.worktrees/b/bin/heavy --when-free bin/rails test","cwd":"/code/app/.worktrees/b","slot":0,"waited_ms":0,"ran_ms":320000,"timed_out":false,"exit":0}
    """

    @Test func parsesTheStatus() {
        let rows = HeavyQueue.parseStatus("pool 'suite' in /x\nslot 0: held by pid 53052 for 1m 2s: sleep 6: 7\nslot 1: free\n")
        #expect(rows.count == 1 && rows[0].pid == 53052 && rows[0].seconds == 62 && rows[0].command == "sleep 6: 7")
    }

    @Test func findsWhoWaitsAndSuggestsAJointRun() throws {
        func heavy(_ pid: Int32, _ age: Double) -> (process: ProcessSample, arguments: [String]) {
            (Facts.process(pid, "heavy", age: age), ["heavy", "--pool", "suite", "--slots", "1", "--", "/x/bin/heavy", "--when-free", "bin/rails", "test"])
        }
        let sessions: [Int32: String] = [1: "Fixes", 2: "Search", 3: "Build"]
        let queue = HeavyQueue.assemble(
            pool: "suite", status: "slot 0: held by pid 1 for 2m: /x/bin/heavy --when-free bin/rails test", log: log, now: Facts.now,
            heavies: [heavy(3, 1), heavy(1, 2), heavy(2, 1.5), (Facts.process(4, "heavy"), ["heavy", "--pool", "suite", "--status"])],
            directory: { "/code/\($0)" }, owner: { .session(Facts.session($0.pid, sessions[$0.pid]!)) },
            git: FakeGit(branches: ["/code/2": "years", "/code/3": "conditionals"])
        )
        #expect(queue.waiting.map(\.pid) == [2, 3])
        #expect(queue.running.first?.usualSeconds == 320)
        #expect(queue.expectedWaitSeconds == 520)
        var input = FactInput(now: Facts.now)
        input.queues = [queue]
        let found = FindingRules.evaluate(input, limits: FindingLimits(Config.Steward()))
        #expect(found.map(\.key) == ["queue-suite"])
        let text = SnapshotText.render(wake: "problem", input: input, findings: found, uses: [], open: [], rules: [], journal: [])
        #expect(text.contains("years and conditionals merge cleanly"))
    }

    @Test func anUnknownDurationMakesTheWaitUnknown() {
        let job = HeavyQueue.Job(pid: 1, command: "x", seconds: 5)
        #expect(HeavyQueue(pool: "suite", running: [job], waiting: [job]).expectedWaitSeconds == nil)
    }
}

@Suite struct ActivityTests {
    @Test func activityIsMeasuredBetweenTwoChecks() {
        var tracker = ActivityTracker()
        func process(_ seconds: Double?) -> ProcessSample { Facts.process(5, "node", seconds: seconds) }
        tracker.update(Facts.snapshot([process(10)], at: 0), idlePercent: 1)
        tracker.update(Facts.snapshot([process(12)], at: 60), idlePercent: 1)
        // No reading, then a small use over the whole gap.
        tracker.update(Facts.snapshot([process(nil)], at: 120), idlePercent: 1)
        tracker.update(Facts.snapshot([process(12.1)], at: 180), idlePercent: 1)
        let activity = tracker.activity[process(0).identity]
        #expect(activity?.lastActive == Facts.now.addingTimeInterval(60))
    }

    @Test func theUsualDurationIsTheMedian() {
        var history = CommandHistory()
        history.record("test", seconds: 10)
        #expect(history.usualSeconds("test") == nil)
        for seconds in [12, 11, 400.0] { history.record("test", seconds: seconds) }
        #expect(history.usualSeconds("test") == 12)
        for index in 0..<400 { history.record("c\(index)", seconds: 1) }
        #expect(history.usualSeconds("test") == nil)
    }
}
