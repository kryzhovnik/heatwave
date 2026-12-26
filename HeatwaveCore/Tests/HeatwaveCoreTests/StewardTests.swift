import Foundation
import Synchronization
import Testing
@testable import HeatwaveCore

@Suite struct StewardAnswerTests {
    @Test func readsAGoodAnswer() throws {
        let answer = try StewardAnswer.parse("""
        ```json
        {"asks": [{"key": "sim-A", "to": "Chat", "text": "Still needed?"}], "notify": null, "journal": ["sim-A: asked"]}
        ```
        """)
        #expect(answer.asks.first?.to == "Chat" && answer.notify == nil && answer.journal.count == 1)
    }

    @Test(arguments: [
        "", "Nothing to do.", "[]", "{}", #"{"asks": [], "journal": []} and more"#,
        #"{"asks": "none", "notify": null, "journal": []}"#,
        #"{"asks": [{"key": "a", "to": " ", "text": "x"}], "notify": null, "journal": []}"#,
        #"{"asks": [], "notify": {"key": "a", "text": ""}, "journal": []}"#,
    ])
    func everythingElseIsMalformed(text: String) {
        #expect(throws: StewardAnswer.Malformed.self) { try StewardAnswer.parse(text) }
    }

    /// Recorded with Claude Code 2.1.358: one question to another session, then its reply.
    @Test func readsARecordedSession() throws {
        let url = try #require(Bundle.module.url(forResource: "steward-stream", withExtension: "jsonl", subdirectory: "Fixtures"))
        let events = try String(contentsOf: url, encoding: .utf8).split(separator: "\n").flatMap { StewardEvent.parse(Data($0.utf8)) }
        var tools: [[String]] = [], sends: [(id: String, to: String, text: String)] = [], results: [StewardEvent.Result] = []
        for event in events {
            switch event {
            case let .started(list): tools.append(list)
            case let .send(id, to, text): sends.append((id, to, text))
            case let .toolResult(id, failed): #expect(id == sends.last?.id && !failed)
            case let .result(result): results.append(result)
            case .other: break
            }
        }
        #expect(tools == [StewardLaunch.tools, StewardLaunch.tools])
        try #require(sends.count == 1 && results.count == 2)
        let ask = try #require(StewardAnswer.parse(results[0].text).asks.first)
        #expect(ask.to == sends[0].to && ask.text == sends[0].text)
        #expect(results[0].peer == nil && results[0].contextTokens == 6_152)
        #expect(results[1].peer?.name == "heatwave-test-worker" && results[1].peer?.pid == 53678)
        #expect(results[1].peer?.body.hasPrefix("Yes, I still need simulator") == true)
        #expect(try StewardAnswer.parse(results[1].text).asks.isEmpty)
    }

    @Test func readsTheEventsOfASession() {
        func events(_ text: String) -> [StewardEvent] { StewardEvent.parse(Data(text.utf8)) }
        #expect(events(#"{"type":"system","subtype":"init","tools":["ListAgents","SendMessage"]}"#) == [.started(tools: ["ListAgents", "SendMessage"])])
        #expect(events(#"{"type":"assistant","message":{"content":[{"type":"text","text":"x"},{"type":"tool_use","id":"t1","name":"SendMessage","input":{"to":"Chat","message":"Hi"}}]}}"#)
            == [.send(id: "t1", to: "Chat", text: "Hi")])
        #expect(events(#"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t1","content":"blocked","is_error":true}]}}"#)
            == [.toolResult(id: "t1", failed: true)])
        #expect(events(#"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t1","content":[{"type":"text","text":"{\"success\":true}"}]}]}}"#)
            == [.toolResult(id: "t1", failed: false)])
        #expect(events("not json") == [.other])
        // The context is the last model call, not the sum of the turn.
        let result = #"{"type":"result","subtype":"success","is_error":false,"result":"{}","total_cost_usd":0.02,"usage":{"input_tokens":4,"cache_read_input_tokens":9685,"iterations":[{"input_tokens":2,"cache_read_input_tokens":5000,"cache_creation_input_tokens":600,"output_tokens":100}]},"origin":{"kind":"peer","name":"Chat","verifiedPeerPid":10,"body":"Yes"}}"#
        #expect(events(result) == [.result(.init(
            text: "{}", contextTokens: 5702, costUSD: 0.02, peer: .init(name: "Chat", pid: 10, body: "Yes")
        ))])
    }
}

@Suite struct StewardEngineTests {
    let config = Config.Steward()
    let start = Date(timeIntervalSince1970: 1_798_222_000)

    func at(_ time: Double, slept: Double = 0) -> StewardEngine.Situation {
        StewardEngine.Situation(time: time, date: start.addingTimeInterval(time + slept))
    }

    /// An engine after the first turn, at time 10.
    func running(context: Int = 6_000) -> StewardEngine {
        var engine = StewardEngine()
        #expect(engine.step(at(0), config: config) == [.launch])
        #expect(engine.step(at(2), config: config) == [.send(.timer)])
        engine.turnEnded(own: true, contextTokens: context, time: 10, config: config)
        return engine
    }

    @Test func wakesOnATimerAndOnAProblem() {
        var engine = running()
        #expect(engine.step(at(12), config: config) == [])
        var problem = at(60)
        problem.problem = true
        #expect(engine.step(problem, config: config) == [.send(.problem)])
        #expect(engine.step(problem, config: config) == [])
        engine.turnEnded(own: true, contextTokens: 7_000, time: 70, config: config)
        #expect(engine.step(at(600), config: config) == [])
        #expect(engine.step(at(661), config: config) == [.send(.timer)])
    }

    @Test func aFullContextStartsANewSessionAfterTheOpenQuestion() {
        var engine = running(context: 100_001)
        var asking = at(20)
        asking.openQuestion = true
        #expect(engine.step(asking, config: config) == [])
        asking.time = 10 + 600
        #expect(engine.step(asking, config: config) == [.stop, .launch])
        #expect(engine.step(at(612), config: config) == [.send(.timer)])
    }

    @Test func aLongSleepStartsANewSessionAndAShortOneDoesNot() {
        var engine = running()
        #expect(engine.step(at(12), config: config) == [])
        #expect(engine.step(at(14, slept: 3000), config: config) == [])
        #expect(engine.step(at(16, slept: 3000 + 3700), config: config) == [.stop, .launch])
    }

    @Test func failuresBackOffUntilASessionWorksForAWhile() {
        var engine = running()
        engine.failed(at: 100, config: config)
        #expect(engine.phase == .waiting(until: 130))
        #expect(engine.step(at(120), config: config) == [])
        #expect(engine.step(at(131), config: config) == [.launch])
        engine.failed(at: 140, config: config)
        #expect(engine.phase == .waiting(until: 200))
        for _ in 0..<20 { engine.failed(at: 0, config: config) }
        #expect(engine.phase == .waiting(until: 1800))
        #expect(engine.step(at(1801), config: config) == [.launch])
        engine.turnEnded(own: true, contextTokens: 1, time: 1810, config: config)
        #expect(engine.failures > 0)
        engine.turnEnded(own: true, contextTokens: 1, time: 1801 + 600, config: config)
        #expect(engine.failures == 0)
    }

    @Test func aTurnWithoutAnAnswerIsAFailure() {
        var engine = running()
        var problem = at(20)
        problem.problem = true
        #expect(engine.step(problem, config: config) == [.send(.problem)])
        #expect(engine.step(at(320), config: config) == [])
        #expect(engine.step(at(321), config: config) == [.stop])
        #expect(!engine.isRunning)
    }

    @Test func aPausedSessionStartsAgainOnTheNextStep() {
        var engine = running()
        engine.pause()
        #expect(!engine.isRunning)
        #expect(engine.step(at(20), config: config) == [.launch])
    }

    @Test func aWrongSessionRestartsAtOnceAndAnOldOneWhenQuiet() {
        var engine = running()
        var now = at(20)
        now.openQuestion = true
        now.restart = .whenQuiet
        #expect(engine.step(now, config: config) == [])
        now.restart = .now
        #expect(engine.step(now, config: config) == [.stop, .launch])
        engine.failed(at: 21, config: config)
        now.time = 22
        #expect(engine.step(now, config: config) == [.launch])
    }

    @Test func aFindingWakesOnceForAsLongAsItsTargetExists() {
        var policy = WakePolicy()
        let process = Facts.process(20, "node")
        var input = FactInput(now: Facts.now)
        func new(_ pressure: MemoryPressure, notable: Bool = true, minutes: Double = 0, closed: Bool = false, process: ProcessSample) -> Int {
            let finding = Finding(key: "a", subject: "a", kind: .unused, text: "", owner: .none, target: .process(process.identity), notable: notable)
            input.pressure = pressure
            input.now = Facts.now.addingTimeInterval(minutes * 60)
            input.processes = [process]
            policy.update(input, findings: [finding], limits: FindingLimits(Config.Steward()), reopenMinutes: 60)
            return policy.new([finding], isClosed: { _ in closed }).count
        }
        #expect(new(.warning, closed: true, process: process) == 0)
        #expect(new(.warning, process: process) == 1)
        #expect(new(.normal, notable: false, process: process) == 0)
        #expect(new(.warning, process: process) == 0)
        #expect(new(.critical, minutes: 5, process: process) == 1)
        #expect(new(.warning, minutes: 6, process: process) == 0)
        #expect(new(.critical, minutes: 7, process: process) == 0)
        #expect(new(.warning, minutes: 8, process: process) == 0)
        #expect(new(.critical, minutes: 70, process: process) == 1)
        #expect(new(.critical, minutes: 71, process: Facts.process(20, "node", age: 1)) == 1)
    }

    @Test func theSessionGetsTwoToolsAndADryRunNone() {
        func tools(_ dryRun: Bool) -> String {
            let launch = StewardLaunch.session(executable: "/c", model: "m", instructions: "/i", dryRun: dryRun, budgetUSD: 1, directory: "/")
            return launch.arguments[launch.arguments.firstIndex(of: "--tools")! + 1]
        }
        #expect(tools(false) == "ListAgents,SendMessage")
        #expect(tools(true) == "")
        #expect(ProgramFinder.cleanEnvironment(["CLAUDECODE": "1", "CLAUDE_CODE_SESSION_ID": "x", "HOME": "/h"]).keys.sorted() == ["HOME", "PATH"])
    }
}

@Suite struct OutcomeTests {
    let process = Facts.process(20, "node")

    func decision(_ kind: StewardDecision.Kind = .ask, target: Finding.Target? = nil) -> StewardDecision {
        let finding = Finding(
            key: "k", subject: "k", kind: .forgotten, text: "", owner: .none,
            target: target ?? .process(process.identity), notable: true
        )
        return StewardDecision(id: "1", date: Facts.now, key: "k", kind: kind, to: "Chat", text: "?", finding: finding, snapshot: "")
    }

    func outcome(_ decision: StewardDecision, minutes: Double, _ change: (inout FactInput) -> Void = { _ in }) -> StewardDecision.Outcome? {
        var input = FactInput(now: Facts.now.addingTimeInterval(minutes * 60))
        input.processes = [process]
        change(&input)
        return OutcomeRules.outcome(decision, input: input, questionMinutes: 30, outcomeHours: 2)?.0
    }

    @Test func theFactsSetTheOutcome() {
        #expect(outcome(decision(), minutes: 5) == nil)
        #expect(outcome(decision(), minutes: 5) { $0.processes = [] } == .hit)
        #expect(outcome(decision(), minutes: 119) == nil)
        #expect(outcome(decision(), minutes: 121) == .unclear)
        var answered = decision()
        answered.replied = Facts.now
        #expect(outcome(answered, minutes: 10) == nil)
        #expect(outcome(answered, minutes: 31) == .falseAlarm)
        #expect(outcome(answered, minutes: 31) { $0.processes = [] } == .hit)
    }

    @Test func aSimulatorUsedAfterTheQuestionWasNeeded() {
        let device = SimDevice(udid: "U", name: nil, launchd: ProcessIdentity(pid: 9, startMicros: 9))
        func used(_ minutes: Double, at end: Double) -> StewardDecision.Outcome? {
            outcome(decision(target: .simulator(device)), minutes: end) { input in
                input.simulators = [device]
                var use = SimulatorTracker.Use()
                use.lastUse = Facts.now.addingTimeInterval(minutes * 60)
                input.simulatorUses = ["U": use]
            }
        }
        // The owner may look at it once more before the shutdown: wait for the deadline.
        #expect(used(5, at: 10) == nil)
        #expect(used(5, at: 31) == .falseAlarm)
        #expect(used(-5, at: 31) == nil)
    }

    @Test func aLongShortageWithoutAnActionIsMissedOnce() {
        var watch = ShortageWatch()
        func update(_ minutes: Double, shortage: Bool = true, last: Double? = nil) -> Bool {
            watch.update(
                shortage: shortage, now: Facts.now.addingTimeInterval(minutes * 60),
                lastAction: last.map { Facts.now.addingTimeInterval($0 * 60) }, missedMinutes: 30
            )
        }
        #expect(!update(0) && !update(29) && update(30) && !update(60))
        #expect(!update(61, shortage: false) && !update(62) && !update(93, last: 70))
    }
}

// MARK: The whole steward with a scripted session

final class FakeTransport: StewardTransport {
    let pid: Int32 = 999
    let events: AsyncStream<StewardEvent>
    private let continuation: AsyncStream<StewardEvent>.Continuation
    private let state = Mutex<(sent: [String], stopped: Bool)>(([], false))
    var errorText: String { "boom" }

    init() { (events, continuation) = AsyncStream.makeStream() }
    var sent: [String] { state.withLock { $0.sent } }
    var stopped: Bool { state.withLock { $0.stopped } }
    func send(_ text: String) { state.withLock { $0.sent.append(text) } }
    func stop() { state.withLock { $0.stopped = true }; continuation.finish() }
    func emit(_ events: StewardEvent...) { events.forEach { continuation.yield($0) } }
    func crash() { continuation.finish() }
}

final class FakeRunner: StewardRunner {
    private let state = Mutex<(started: [(StewardLaunch, FakeTransport)], asked: [String])>(([], []))
    let reply: @Sendable (StewardLaunch, String) throws -> String
    let costUSD: Double

    init(costUSD: Double = 0.05, reply: @escaping @Sendable (StewardLaunch, String) throws -> String = { _, _ in "" }) {
        self.costUSD = costUSD
        self.reply = reply
    }
    var sessions: [FakeTransport] { state.withLock { $0.started.map(\.1) } }
    var launches: [StewardLaunch] { state.withLock { $0.started.map(\.0) } }
    var asked: [String] { state.withLock { $0.asked } }

    func start(_ launch: StewardLaunch) -> any StewardTransport {
        let transport = FakeTransport()
        state.withLock { $0.started.append((launch, transport)) }
        return transport
    }

    func ask(_ launch: StewardLaunch, text: String, timeout: Double) async throws -> (text: String, costUSD: Double) {
        state.withLock { $0.asked.append(text) }
        return (try reply(launch, text), costUSD)
    }
}

struct FakeReaders: ClaudeSessionReader, MachineReader, HeavyQueueReader {
    var list: [ClaudeSession]? = []
    var calls = Counter()
    var statuses: [String: String] = [:]
    var queueLog: String?
    func sessions(claudePath: String?) -> [ClaudeSession]? { calls.add(); return list }
    func pressure() -> MemoryPressure? { calls.add(); return .warning }
    func swap() -> SwapUse? { nil }
    func bootDate() -> Date? { nil }
    func status(pool: String) -> String? { calls.add(); return statuses[pool] }
    func log() -> String? { queueLog }
}

final class Counter: Sendable {
    private let value = Mutex(0)
    func add() { value.withLock { $0 += 1 } }
    var count: Int { value.withLock { $0 } }
}

final class FakeLog: SimulatorLogSource {
    let starts: Counter
    init(starts: Counter) { self.starts = starts }
    func start(_ handler: @escaping @Sendable (SimulatorLogUpdate) -> Void) { starts.add() }
    func stop() {}
}

/// A steward with one forgotten server of an ended session.
final class Harness: Sendable {
    let directory = FileManager.default.temporaryDirectory.appending(path: "steward-\(UUID().uuidString)")
    let runner: FakeRunner
    let calls = Counter()
    let steward: Steward
    let claude = Facts.process(10, "claude", age: 600)
    let server = Facts.process(20, "node", parent: 10, age: 60, memory: 900 << 20)

    init(
        runner: FakeRunner = FakeRunner(), details: FakeDetails = FakeDetails(), statuses: [String: String] = [:], queueLog: String? = nil
    ) {
        self.runner = runner
        let fake = FakeReaders(list: [Facts.session(11, "Chat")], calls: calls, statuses: statuses, queueLog: queueLog)
        let readers = FactReaders(details: details, sessions: fake, machine: fake, queue: fake, git: FakeGit())
        let box = Outbox()
        let starts = calls
        steward = Steward(directory: directory, readers: readers, runner: runner, logSource: { FakeLog(starts: starts) }, userID: Facts.user) { box.add($0) }
        outbox = box
    }

    let outbox: Outbox

    var config: Config.Steward {
        var config = Config.Steward()
        config.enabled = true
        config.claudePath = "/bin/claude"
        return config
    }

    /// The first tick sees the session's `claude`; later ones do not.
    func tick(_ time: Double, ended: Bool = true, serverGone: Bool = false, config: Config.Steward? = nil) async {
        let processes = [ended ? nil : claude, serverGone ? nil : server].compactMap { $0 }
        await steward.tick(Facts.snapshot(processes, at: time), problems: [], config: config ?? self.config)
    }

    /// Waits until the actor handled what the session sent.
    func settle(_ condition: @Sendable () -> Bool) async {
        for _ in 0..<400 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
        #expect(condition())
    }

    /// Starts the session and answers its first wake.
    func begin(_ answer: String, sends: [StewardEvent] = []) async -> FakeTransport {
        await tick(0, ended: false)
        await tick(2)
        let session = runner.sessions[0]
        session.emit(.started(tools: StewardLaunch.tools))
        for event in sends { session.emit(event) }
        session.emit(.result(.init(text: answer, contextTokens: 6_000, costUSD: 0.01)))
        let store = StewardStore(directory: directory)
        await settle { !store.lines(WakeRecord.self, "wakes.jsonl").isEmpty }
        return session
    }

    var journal: [String] { StewardStore(directory: directory).lines(StewardStore.JournalLine.self, "journal.jsonl").map(\.text) }
    var decisions: [StewardDecision] { StewardStore(directory: directory).read([StewardDecision].self, "decisions.json") ?? [] }
    deinit { try? FileManager.default.removeItem(at: directory) }
}

final class Outbox: Sendable {
    private let all = Mutex<[StewardOutput]>([])
    func add(_ output: StewardOutput) { all.withLock { $0.append(output) } }
    var notices: [StewardNotice] { all.withLock { $0.compactMap { if case let .post(notice) = $0 { notice } else { nil } } } }
    var withdrawn: [String] { all.withLock { $0.compactMap { if case let .withdraw(id) = $0 { id } else { nil } } } }
    var state: StewardState? { all.withLock { $0.compactMap { if case let .state(state) = $0 { state } else { nil } }.last } }
}

let quiet = #"{"asks": [], "notify": null, "journal": []}"#

@Suite struct StewardTests {
    @Test func offTouchesNothing() async {
        let harness = Harness()
        await harness.tick(0, config: Config.Steward())
        await harness.tick(2, config: Config.Steward())
        #expect(harness.calls.count == 0)
        #expect(harness.runner.sessions.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: harness.directory.path))
        #expect(harness.outbox.state == nil)
    }

    @Test func namesTheSessionBehindAProblem() async {
        let harness = Harness()
        let claude = Facts.process(11, "claude"), tool = Facts.process(30, "esbuild", parent: 11), other = Facts.process(31, "Xcode")
        func heat(_ process: ProcessSample) -> Problem {
            Problem(key: "heat", kind: .heat, level: .warning, title: "", detail: "", culprit: .init(identity: process.identity, name: process.name, cpuPercent: 90))
        }
        #expect(await harness.steward.background(of: heat(tool))?.session == nil)
        await harness.steward.tick(Facts.snapshot([claude, tool, other]), problems: [], config: harness.config)
        #expect(await harness.steward.background(of: heat(tool))?.session == "Chat")
        #expect(await harness.steward.background(of: heat(other))?.session == nil)
        await harness.steward.turnOff()
        #expect(await harness.steward.background(of: heat(tool))?.session == nil)
    }

    @Test(arguments: [("40s", "Usually ends in about 1 min. Nothing to do."), ("9m", "It usually takes 2 min: ask the session to check it.")])
    func aQueuedCommandHasItsTextAndItsUsualDuration(running: String, expectation: String) async throws {
        let arguments = ["heavy", "--pool", "suite", "--slots", "1", "--", "/x/duck/bin/heavy", "--when-free", "bin/rails", "test:system"]
        let harness = Harness(
            details: FakeDetails(argumentsByPID: [40: arguments], directories: [40: "/x/duck"]),
            statuses: ["suite": "slot 0: held by pid 40 for \(running): bin/rails"],
            queueLog: #"{"pool":"suite","command":"/y/bin/heavy --when-free bin/rails test:system","cwd":"/y","ran_ms":120000,"exit":0}"#
        )
        let claude = Facts.process(11, "claude"), heavy = Facts.process(40, "heavy", parent: 11)
        let shell = Facts.process(41, "bash", parent: 40), ruby = Facts.process(42, "ruby", parent: 41)
        await harness.steward.tick(Facts.snapshot([claude, heavy, shell, ruby]), problems: [], config: harness.config)
        let problem = Problem(
            key: "heat", kind: .heat, level: .warning, title: "", detail: "ruby: 400% CPU", advice: "Ask.",
            culprit: .init(identity: claude.identity, name: "ruby", cpuPercent: 400, command: ruby.identity)
        )
        let background = await harness.steward.background(of: problem)
        #expect(problem.notification(background).body == "bin/rails test:system in duck: 400% CPU\nSession: Chat\n\(expectation)")
        await harness.steward.turnOff()
    }

    @Test func theFirstWakeHasTheFactsAndTheAnswerBecomesANotification() async throws {
        let harness = Harness()
        let session = await harness.begin(#"{"asks": [], "notify": {"key": "left-20", "text": "Сервер забыт."}, "journal": ["left-20: told"]}"#)
        #expect(session.sent.count == 1)
        #expect(session.sent[0].contains("key left-20") && session.sent[0].contains("session ended") && session.sent[0].contains("journal: empty."))
        await harness.settle { harness.outbox.notices.count == 1 }
        let notice = try #require(harness.outbox.notices.first)
        #expect(notice.text == "Сервер забыт." && notice.action == .kill(harness.server.identity, name: "node") && notice.canLeaveAlone)
        #expect(harness.decisions.map(\.kind) == [.notify])
        #expect(harness.outbox.state?.told == [notice])

        // The server ends: a hit, the notification goes, and the case joins the set.
        await harness.tick(70, serverGone: true)
        #expect(harness.decisions.first?.outcome == .hit)
        #expect(harness.outbox.withdrawn == [notice.identifier] && harness.outbox.state?.told.isEmpty == true)
        #expect(StewardStore(directory: harness.directory).files(in: "cases").count == 1)
        // The next wake asks for the use case.
        #expect(session.sent.count == 2 && session.sent[1].hasPrefix("wake: outcome"))
        session.emit(.result(.init(text: #"{"asks": [], "notify": null, "journal": [], "use_case": {"situation": "s", "decision": "d", "outcome": "o", "better": "b"}}"#, costUSD: 0.02)))
        await harness.settle { harness.decisions.first?.useCase != nil }
        let file = try #require(harness.decisions.first?.useCase)
        let text = try String(contentsOf: harness.directory.appending(path: "use-cases/\(file)"), encoding: .utf8)
        #expect(text.contains("Outcome (measured by Heatwave): hit"))
        await harness.steward.turnOff()
        #expect(session.stopped)
    }

    @Test(arguments: [true, false])
    func theStewardTellsOfAProblemOnlyWhenHeatwaveCouldNot(untold: Bool) async {
        let harness = Harness()
        let command = Facts.process(30, "yes")
        let problem = Problem(
            key: "heavy:30", kind: .heavy, level: .warning, title: "Heavy process: yes", detail: "",
            action: .kill(command.identity, name: "yes"), subject: command.identity
        )
        for time in [0.0, 2] {
            await harness.steward.tick(
                Facts.snapshot([command], at: time), problems: [problem], untoldProblems: untold ? [problem.key] : [], config: harness.config
            )
        }
        let session = harness.runner.sessions[0]
        session.emit(.started(tools: StewardLaunch.tools))
        session.emit(.result(.init(text: #"{"asks": [], "notify": {"key": "heavy-30", "text": "Забыт."}, "journal": []}"#)))
        await harness.settle { !StewardStore(directory: harness.directory).lines(WakeRecord.self, "wakes.jsonl").isEmpty }
        #expect(session.sent[0].contains("could not tell the user") == untold)
        #expect(session.sent[0].contains("button: \"Kill yes\"") == untold)
        #expect(harness.outbox.state?.told.map(\.action) == (untold ? [problem.action] : []))
        await harness.steward.turnOff()
    }

    @Test func aMalformedAnswerCausesNoActionAndShows() async {
        let harness = Harness()
        _ = await harness.begin(#"I told the user. {"asks": [], "notify": {"key": "left-20", "text": "x"}, "journal": []}"#)
        await harness.settle { harness.outbox.state?.problem?.contains("not usable") == true }
        #expect(harness.outbox.notices.isEmpty && harness.decisions.isEmpty)
        #expect(harness.outbox.state?.lastGoodRun == nil)
    }

    @Test func aNotificationAboutSomethingElseIsRefused() async {
        let harness = Harness()
        _ = await harness.begin(#"{"asks": [], "notify": {"key": "invented", "text": "x"}, "journal": []}"#)
        await harness.settle { harness.outbox.state?.problem?.contains("invented") == true }
        #expect(harness.outbox.notices.isEmpty)
    }

    @Test func leaveAloneSilencesTheThingForGood() async throws {
        let harness = Harness()
        let answer = #"{"asks": [], "notify": {"key": "left-20", "text": "x"}, "journal": []}"#
        let session = await harness.begin(answer)
        await harness.settle { !harness.outbox.notices.isEmpty }
        await harness.steward.leaveAlone(decision: harness.outbox.notices[0].decisionID)
        #expect(harness.decisions.first?.outcome == .falseAlarm)
        #expect(harness.outbox.state?.leftAlone.count == 1)
        // The model repeats itself; Heatwave does not.
        await harness.tick(4)
        session.emit(.result(.init(text: quiet)))
        let store = StewardStore(directory: harness.directory)
        await harness.settle { store.lines(WakeRecord.self, "wakes.jsonl").count == 2 }
        await harness.tick(700)
        try #require(session.sent.count == 3)
        #expect(session.sent[2].contains("Leave node alone."))
        session.emit(.result(.init(text: answer)))
        await harness.settle { store.lines(WakeRecord.self, "wakes.jsonl").count == 3 }
        #expect(harness.outbox.notices.count == 1)
    }

    @Test func aMessageMustBeListed() async {
        let harness = Harness()
        _ = await harness.begin(quiet, sends: [.send(id: "t", to: "Chat", text: "?"), .toolResult(id: "t", failed: false)])
        await harness.settle { harness.outbox.state?.problem == "it wrote to \"Chat\" without listing it" }
        #expect(harness.decisions.map(\.key) == ["message"])
    }

    @Test func aReplyIsRecorded() async {
        let harness = Harness()
        let session = await harness.begin(
            #"{"asks": [{"key": "left-20", "to": "Chat", "text": "?"}], "notify": null, "journal": []}"#,
            sends: [.send(id: "t", to: "Chat", text: "?"), .toolResult(id: "t", failed: false)]
        )
        await harness.settle { harness.decisions.count == 1 }
        #expect(harness.outbox.state?.problem == nil)
        #expect(harness.outbox.state?.questions == ["left-20: Chat"])
        // The session writes back: Claude Code wakes the steward by itself.
        session.emit(.result(.init(text: quiet, peer: .init(name: "Chat", pid: 11, body: "Yes, I need it"))))
        await harness.settle { harness.decisions.first?.replied != nil }
    }

    @Test func aMessageThatWasNotDeliveredIsNoQuestion() async {
        let harness = Harness()
        _ = await harness.begin(
            #"{"asks": [{"key": "left-20", "to": "Chat", "text": "?"}], "notify": null, "journal": []}"#,
            sends: [.send(id: "t", to: "Chat", text: "?"), .toolResult(id: "t", failed: true)]
        )
        await harness.settle { harness.outbox.state?.problem?.contains("not delivered") == true }
        #expect(harness.decisions.isEmpty)
    }

    @Test func unexpectedToolsStopTheSession() async {
        let harness = Harness()
        await harness.tick(0)
        await harness.tick(2)
        let session = harness.runner.sessions[0]
        session.emit(.started(tools: ["ListAgents", "SendMessage", "Bash"]))
        await harness.settle { session.stopped }
        await harness.settle { harness.outbox.state?.problem?.contains("Bash") == true }
    }

    @Test func aCrashShowsAndTheNextSessionReadsTheJournal() async {
        let harness = Harness()
        let session = await harness.begin(#"{"asks": [], "notify": null, "journal": ["left-20: look again later"]}"#)
        session.crash()
        await harness.settle { harness.outbox.state?.problem == "the session ended: boom" }
        await harness.tick(40)
        await harness.tick(42)
        #expect(harness.runner.sessions.count == 2)
        #expect(harness.runner.sessions[1].sent.first?.contains("left-20: look again later") == true)
    }

    @Test func onlyOneStewardRuns() async {
        let first = Harness()
        await first.tick(0)
        let outbox = Outbox()
        let second = Steward(directory: first.directory, runner: first.runner, logSource: { FakeLog(starts: Counter()) }) { outbox.add($0) }
        await second.tick(Facts.snapshot([]), problems: [], config: first.config)
        #expect(outbox.state?.problem == "another Heatwave runs the steward")
        #expect(first.runner.sessions.count == 1)
    }

    @Test func dryRunRecordsNoQuestions() async {
        let harness = Harness()
        var config = harness.config
        config.dryRun = true
        await harness.tick(0, config: config)
        await harness.tick(2, config: config)
        let session = harness.runner.sessions[0]
        session.emit(.started(tools: []), .result(.init(text: #"{"asks": [{"key": "left-20", "to": "Chat", "text": "?"}], "notify": null, "journal": []}"#)))
        await harness.settle { harness.outbox.state?.lastGoodRun != nil }
        #expect(harness.decisions.isEmpty && harness.outbox.state?.problem == nil)
    }

    @Test func theUserReportsAMiss() async {
        let harness = Harness()
        let session = await harness.begin(quiet)
        await harness.steward.reportMiss()
        #expect(harness.decisions.map(\.outcome) == [.missed])
        await harness.tick(4)
        #expect(session.sent.last?.contains("outcome: missed") == true)
    }
}

@Suite struct SessionUseTests {
    @Test(arguments: [
        (499, [], false), (500, [], true), (10, ["server :3000"], true), (10, ["simulator"], true),
    ] as [(UInt64, [String], Bool)])
    func theMenuShowsLargeSessionsAndThoseWithResources(megabytes: UInt64, resources: [String], shown: Bool) {
        let use = SessionUse(id: "a", name: "Chat", status: nil, memoryBytes: megabytes * 1_048_576, resources: resources)
        #expect(use.isNotable(minMemoryMB: 500) == shown)
    }

    @Test func aSessionOutsideATerminalNamesItsApp() {
        let bb = "/Applications/bb.app/Contents/MacOS/bb", ghostty = "/Applications/Ghostty.app/Contents/MacOS/ghostty"
        var input = FactInput(now: Facts.now)
        input.processes = [
            Facts.process(100, "bb", path: bb), Facts.process(101, "bb", parent: 100, path: bb), Facts.process(11, "claude", parent: 101),
            Facts.process(200, "ghostty", path: ghostty), Facts.process(201, "login", parent: 200, uid: 0),
            Facts.process(202, "zsh", parent: 201), Facts.process(12, "claude", parent: 202),
            Facts.process(13, "claude"),
        ]
        var inApp = Facts.session(11, "In bb")
        inApp.cwd = "/code/shop"
        input.sessions.update([inApp, Facts.session(12, "In a terminal"), Facts.session(13, "Detached")]) { _ in nil }
        let uses = Dictionary(uniqueKeysWithValues: SessionUse.all(input, findings: []).map { ($0.name, $0) })
        #expect(uses.mapValues(\.appWithoutTerminal) == ["In bb": "bb", "In a terminal": nil, "Detached": nil])
        #expect(uses["In bb"]?.directory == "/code/shop")
    }
}

@Suite struct StewardProcessTests {
    /// The real pipes, with a shell script in place of Claude Code.
    func launch(_ script: String) -> StewardLaunch {
        StewardLaunch(executable: "/bin/sh", arguments: ["-c", script], environment: [:], directory: "/")
    }

    @Test func aLineGoesInAndAnEventComesOut() async throws {
        let process = try StewardProcess(launch(#"read line; case "$line" in *wake*) echo '{"type":"result","subtype":"success","result":"ok"}';; esac; read end; echo bye >&2; exit 3"#))
        try process.send("wake: \"timer\"\nsecond line")
        var results: [String] = []
        for await event in process.events {
            if case let .result(result) = event { results.append(result.text); process.closeInput() }
        }
        #expect(results == ["ok"])
    }

    @Test func aSessionThatDiedIsAnErrorNotASignal() async throws {
        let process = try StewardProcess(launch("exit 1"))
        for await _ in process.events {}
        #expect(throws: StewardFailure.self) { for _ in 0..<3 { try process.send("x") } }
    }

    @Test func aMissingProgramIsAFailure() {
        #expect(throws: StewardFailure.self) {
            try StewardProcess(StewardLaunch(executable: "/nope", arguments: [], environment: [:], directory: "/"))
        }
    }
}
