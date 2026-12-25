import Foundation
import Testing
@testable import HeatwaveCore

private let ask = #"{"asks": [{"key": "left-20", "to": "Chat", "text": "Is PID 20 needed?"}], "notify": null, "journal": []}"#
private let tell = #"{"asks": [], "notify": {"key": "left-20", "text": "x"}, "journal": []}"#
private let send = StewardEvent.send(id: "t", to: "Chat", text: "Is PID 20 needed?")
private let delivered = StewardEvent.toolResult(id: "t", failed: false)

@Suite struct StewardMessageTests {
    enum End: CaseIterable { case error, timeout, crash, malformed, off }

    @Test(arguments: End.allCases)
    func aSentMessageSurvivesAFailedTurn(end: End) async {
        let harness = Harness()
        await harness.tick(0, ended: false)
        await harness.tick(2)
        let session = harness.runner.sessions[0]
        session.emit(.started(tools: StewardLaunch.tools), send, delivered)
        try? await Task.sleep(for: .milliseconds(50))
        switch end {
        case .error: session.emit(.result(.init(text: "API Error", isError: true)))
        case .malformed: session.emit(.result(.init(text: "Done.")))
        case .crash: session.crash()
        case .timeout: await harness.tick(310)
        case .off: await harness.tick(4, config: Config.Steward())
        }
        await harness.settle { harness.decisions.count == 1 }
        #expect(harness.decisions.map(\.key) == ["left-20"] && harness.decisions.first?.to == "Chat")
        #expect(harness.journal.contains { $0.contains("Is PID 20 needed?") })
        await harness.tick(400)
        await harness.tick(402)
        if end != .malformed {
            #expect(harness.runner.sessions.last?.sent.first?.contains("left-20: asked \"Chat\"") == true)
        }
    }

    @Test func aQuestionThatWasNotSentIsNotRecorded() async {
        let harness = Harness()
        _ = await harness.begin(ask)
        #expect(harness.decisions.isEmpty)
        #expect(harness.outbox.state?.problem?.contains("did not send") == true)
    }

    @Test func aSecondQuestionOnAnOpenKeyIsAFailure() async {
        let harness = Harness()
        let session = await harness.begin(ask, sends: [send, delivered])
        await harness.settle { harness.decisions.count == 1 }
        await harness.tick(700)
        session.emit(send, delivered, .result(.init(text: ask)))
        await harness.settle { harness.outbox.state?.problem?.contains("second question") == true }
        #expect(harness.decisions.count == 1)
    }

    @Test func aChangedDryRunStartsAnotherSession() async {
        let harness = Harness()
        var config = harness.config
        config.dryRun = true
        await harness.tick(0, config: config)
        await harness.tick(2, config: config)
        config.dryRun = false
        await harness.tick(4, config: config)
        #expect(harness.runner.sessions.count == 2 && harness.runner.sessions[0].stopped)
        #expect(harness.runner.launches.last?.arguments.contains("ListAgents,SendMessage") == true)
        config.model = "haiku"
        await harness.tick(6, config: config)
        #expect(harness.runner.launches.last?.arguments.contains("haiku") == true && harness.runner.sessions.count == 3)
    }

    @Test func aChangedThresholdStartsASessionWithNewInstructions() async throws {
        let harness = Harness()
        _ = await harness.begin(quiet)
        var config = harness.config
        config.unusedHours = 20
        await harness.tick(70, config: config)
        #expect(harness.runner.sessions.count == 2)
        let text = try String(contentsOf: harness.directory.appending(path: "instructions.md"), encoding: .utf8)
        #expect(text.contains("more than 20 hours"))
    }

    @Test func aSettledKeyIsNotToldAgain() async {
        let harness = Harness()
        let session = await harness.begin(tell)
        await harness.settle { harness.outbox.notices.count == 1 }
        await harness.tick(3 * 3600)
        #expect(harness.decisions.map(\.outcome) == [.unclear])
        session.emit(.result(.init(text: tell)))
        await harness.settle { harness.journal.contains { $0.contains("dropped") } }
        #expect(harness.outbox.notices.count == 1)
    }

    @Test func aThingUsedAfterTheNoticeMayBeToldAgain() async {
        let harness = Harness()
        let session = await harness.begin(tell)
        await harness.settle { harness.outbox.notices.count == 1 }
        func tick(_ hours: Double, cpu: Double) async {
            var server = harness.server
            server.cpuSeconds = cpu
            await harness.steward.tick(Facts.snapshot([server], at: hours * 3600), problems: [], config: harness.config)
        }
        func answers(_ text: String, dropped: Int) async {
            session.emit(.result(.init(text: text)))
            await harness.settle { harness.journal.filter { $0.contains("dropped") }.count == dropped }
        }
        let isWokenByIt = { session.sent.last?.hasPrefix("wake: problem") == true }
        await tick(3, cpu: 0)
        await answers(tell, dropped: 1)
        #expect(!isWokenByIt())
        // In use now: told again only when it is idle past the limit again.
        await tick(4, cpu: 3000)
        #expect(!isWokenByIt())
        await answers(tell, dropped: 2)
        #expect(harness.outbox.notices.count == 1)
        await tick(16.5, cpu: 3000)
        #expect(isWokenByIt() && session.sent.last!.contains("it is new again"))
        session.emit(.result(.init(text: tell)))
        await harness.settle { harness.outbox.notices.count == 2 }
        await tick(20, cpu: 3000)
        #expect(!isWokenByIt() && !session.sent.last!.contains("it is new again"))
        await answers(tell, dropped: 3)
        #expect(harness.outbox.notices.count == 2)
    }

    @Test func anAnswerIsAboutTheSnapshotThatWasSent() async {
        let harness = Harness()
        await harness.tick(0, ended: false)
        await harness.tick(2)
        await harness.tick(70, serverGone: true)
        let session = harness.runner.sessions[0]
        session.emit(send, delivered, .result(.init(text: ask)))
        await harness.settle { harness.decisions.count == 1 }
        #expect(harness.decisions[0].finding?.target == .process(harness.server.identity))
    }

    @Test func twoGoodDecisionsOfOneWakeAreOneCase() async {
        let harness = Harness()
        _ = await harness.begin(
            #"{"asks": [{"key": "left-20", "to": "Chat", "text": "Is PID 20 needed?"}], "notify": {"key": "left-20", "text": "x"}, "journal": []}"#,
            sends: [send, delivered]
        )
        await harness.settle { harness.decisions.count == 2 }
        await harness.tick(70, serverGone: true)
        let store = StewardStore(directory: harness.directory)
        let cases = store.files(in: "cases").compactMap { store.read(StewardCase.self, "cases/\($0)") }
        #expect(cases.map(\.expected) == [.init(asks: ["Chat"], notify: "left-20")])
    }

    @Test func offWithdrawsOpenNotices() async {
        let harness = Harness()
        _ = await harness.begin(tell)
        await harness.settle { harness.outbox.notices.count == 1 }
        await harness.steward.turnOff()
        #expect(harness.outbox.withdrawn == harness.outbox.notices.map(\.identifier))
    }

    @Test func aCancelledQuestionEndsItsProcess() async throws {
        let launch = StewardLaunch(executable: "/bin/sh", arguments: ["-c", "echo $$ > \"$OUT\"; exec sleep 30"], environment: [
            "OUT": FileManager.default.temporaryDirectory.appending(path: "steward-pid-\(getpid())").path,
        ], directory: "/")
        let question = Task { try await SystemStewardRunner().ask(launch, text: "x", timeout: 60) }
        var pid: Int32?
        for _ in 0..<200 where pid == nil {
            try await Task.sleep(for: .milliseconds(10))
            pid = (try? String(contentsOfFile: launch.environment["OUT"]!, encoding: .utf8)).flatMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        }
        let child = try #require(pid)
        question.cancel()
        await #expect(throws: CancellationError.self) { try await question.value }
        for _ in 0..<200 where kill(child, 0) == 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(kill(child, 0) != 0)
        try? FileManager.default.removeItem(atPath: launch.environment["OUT"]!)
    }

    @Test func aRunOfAnEarlierStewardChangesNothing() async throws {
        let gate = DispatchSemaphore(value: 0), ended = Counter()
        let runner = FakeRunner { _, _ in
            gate.wait()
            ended.add()
            throw StewardFailure("late")
        }
        let harness = Harness(runner: runner)
        let store = StewardStore(directory: harness.directory)
        try store.prepare()
        var rules = LearnedRules()
        rules.pending = [.init(id: "r1", text: "x", cases: [])]
        try store.save(rules)
        await harness.tick(0)
        await harness.steward.accept(rule: "r1")
        await harness.settle { !runner.asked.isEmpty }
        await harness.steward.turnOff()
        await harness.tick(2)
        gate.signal()
        await harness.settle { ended.count == 1 }
        try await Task.sleep(for: .milliseconds(50))
        await harness.tick(4)
        #expect(harness.outbox.state?.isOn == true)
        #expect(harness.outbox.state?.learningNote == nil)
    }

    @Test func tooFewUseCasesShowInTheMenu() async throws {
        let harness = Harness()
        let store = StewardStore(directory: harness.directory)
        try store.prepare()
        var status = StewardStore.Status()
        status.since = Facts.now.addingTimeInterval(-8 * 86_400)
        try store.write(status, "status.json")
        await harness.tick(0)
        #expect(harness.outbox.state?.tooFewCases?.contains("Only 0 use cases in 7 days") == true)
    }

    @Test func offCancelsALearningRun() async throws {
        let runner = FakeRunner { _, _ in Thread.sleep(forTimeInterval: 0.03); return quiet }
        let harness = Harness(runner: runner)
        let store = StewardStore(directory: harness.directory)
        try store.prepare()
        var rules = LearnedRules()
        rules.pending = [.init(id: "r1", text: "x", cases: [])]
        try store.save(rules)
        await harness.tick(0)
        let accept = Task { await harness.steward.accept(rule: "r1") }
        await harness.settle { !runner.asked.isEmpty }
        await harness.steward.turnOff()
        let asked = runner.asked.count
        await accept.value
        try await Task.sleep(for: .milliseconds(120))
        #expect(runner.asked.count <= asked + 1)
        #expect(store.files(in: "rules") == ["0000.json"])
    }
}

@Suite struct StewardLimitTests {
    let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Lisbon")!
        return calendar
    }()

    @Test func theHourAndTheDayEnd() throws {
        var config = Config.Steward()
        config.maxMessagesPerHour = 2
        var status = StewardStore.Status()
        func reached(_ minutes: Double) -> UsageLimits.Reached? {
            UsageLimits.reached(status, config: config, now: Facts.now.addingTimeInterval(minutes * 60), calendar: calendar)
        }
        status.messages = [0, 10].map { Facts.now.addingTimeInterval($0 * 60) }
        #expect(reached(11)?.until == Facts.now.addingTimeInterval(3600))
        #expect(reached(60) == nil)
        status.spend(5, on: Facts.now, calendar)
        let day = try #require(reached(60))
        #expect(day.reason == "$5.00 spent today, the limit is $5.00")
        #expect(calendar.component(.hour, from: day.until) == 0 && day.until > Facts.now)
        #expect(UsageLimits.reached(status, config: config, now: day.until, calendar: calendar) == nil)
    }

    @Test func theLastAllowedMessageIsRecordedAndEndsTheSession() async {
        let harness = Harness()
        var config = harness.config
        config.maxMessagesPerHour = 1
        await harness.tick(0, ended: false, config: config)
        await harness.tick(2, config: config)
        let session = harness.runner.sessions[0]
        session.emit(.started(tools: StewardLaunch.tools), send, delivered)
        await harness.settle { session.stopped }
        #expect(harness.decisions.map(\.key) == ["left-20"])
        #expect(harness.outbox.state?.problem?.contains("1 messages to sessions in an hour") == true)
        await harness.tick(3500, config: config)
        #expect(harness.runner.sessions.count == 1)
        await harness.tick(3610, config: config)
        #expect(harness.runner.sessions.count == 2 && harness.outbox.state?.problem == nil)
    }

    @Test func turnsOfOtherSessionsAreLimited() async {
        let harness = Harness()
        let session = await harness.begin(quiet)
        for _ in 0..<12 { session.emit(.result(.init(text: quiet, peer: .init(name: "Chat", pid: 11, body: "And now?")))) }
        await harness.settle { session.stopped }
        #expect(harness.outbox.state?.problem?.contains("12 turns started by sessions") == true)
    }

    @Test func theDailyCostStopsTheSessionAndLearning() async throws {
        let harness = Harness(runner: FakeRunner(costUSD: 3) { _, _ in quiet })
        let store = StewardStore(directory: harness.directory)
        try store.prepare()
        var rules = LearnedRules()
        rules.pending = [.init(id: "r1", text: "x", cases: [])]
        try store.save(rules)
        await harness.tick(0)
        await harness.steward.accept(rule: "r1")
        await harness.settle { harness.outbox.state?.learningNote?.contains("cost limit") == true }
        #expect(harness.runner.asked.count == 2)
        await harness.tick(2)
        #expect(harness.runner.sessions[0].stopped)
        guard case .paused = harness.outbox.state?.activity else { Issue.record("not paused"); return }
    }
}

@Suite struct StewardOutcomeFixesTests {
    func outcome(_ finding: Finding, kind: StewardDecision.Kind = .ask, minutes: Double, replied: Bool = false, _ change: (inout FactInput) -> Void = { _ in }) -> StewardDecision.Outcome? {
        var decision = StewardDecision(id: "1", date: Facts.now, key: "k", kind: kind, to: "Chat", text: "?", finding: finding, snapshot: "")
        if replied { decision.replied = Facts.now }
        var input = FactInput(now: Facts.now.addingTimeInterval(minutes * 60))
        change(&input)
        return OutcomeRules.outcome(decision, input: input, questionMinutes: 30, outcomeHours: 2)?.0
    }

    @Test func anAnswerAboutTheQueueIsUnclear() {
        let queue = Finding(key: "queue-suite", subject: "q", kind: .queue, text: "", owner: .none, notable: true)
        #expect(outcome(queue, minutes: 31, replied: true) != .falseAlarm)
        #expect(outcome(queue, minutes: 121, replied: true) == .unclear)
    }

    @Test func aJointRunIsSeenInTheQueue() {
        let first = Facts.process(1, "heavy"), second = Facts.process(2, "heavy")
        let queue = Finding(
            key: "queue-suite", subject: "q", kind: .queue, text: "", owner: .none,
            target: .jointRun(first.identity, second.identity), notable: true
        )
        #expect(outcome(queue, minutes: 5) { $0.processes = [first, second] } == nil)
        #expect(outcome(queue, minutes: 5, replied: true) { $0.processes = [first] } == .hit)
        #expect(outcome(queue, minutes: 5) { $0.processes = [first] } == nil)
        #expect(outcome(queue, minutes: 31) { $0.processes = [first] } == .unclear)
        #expect(outcome(queue, minutes: 5) == nil)
        var decision = StewardDecision(id: "1", date: Facts.now, key: "k", kind: .ask, text: "", finding: queue, snapshot: "")
        var input = FactInput(now: Facts.now.addingTimeInterval(60))
        input.queues = [HeavyQueue(pool: "suite", running: [.init(pid: 2, process: second.identity, command: "x", seconds: 1)], waiting: [])]
        decision.ranAlone = OutcomeRules.runningAlone(decision, input: input)
        input.processes = [first]
        #expect(decision.ranAlone == [second.identity])
        #expect(OutcomeRules.outcome(decision, input: input, questionMinutes: 30, outcomeHours: 2) == nil)
    }

    @Test func aReplyWithTwoOpenQuestionsMarksNone() {
        let peer = StewardEvent.Peer(name: "Chat", pid: 11, body: "Yes")
        var decisions = [StewardDecision(id: "1", date: Facts.now, key: "a", kind: .ask, to: "Chat", text: "", finding: nil, snapshot: "")]
        #expect(OutcomeRules.answered(decisions, by: peer) == 0)
        decisions.append(StewardDecision(id: "2", date: Facts.now, key: "b", kind: .ask, to: "Chat", text: "", finding: nil, snapshot: ""))
        #expect(OutcomeRules.answered(decisions, by: peer) == nil)
        decisions[0].outcome = .hit
        #expect(OutcomeRules.answered(decisions, by: peer) == 1)
    }

    @Test func whatEndedWhileNobodyWatchedIsUnclear() {
        let process = Finding(key: "k", subject: "k", kind: .forgotten, text: "", owner: .none, target: .process(.init(pid: 1, startMicros: 1)), notable: true)
        #expect(outcome(process, minutes: 60) == .hit)
        #expect(outcome(process, minutes: 600) == .unclear)
        #expect(outcome(process, minutes: 60) { $0.bootDate = Facts.now.addingTimeInterval(600) } == .unclear)
    }
}

@Suite struct LearningFixesTests {
    @Test func aRolledBackTimingIsNotTakenAgain() async throws {
        let harness = Harness()
        let store = StewardStore(directory: harness.directory)
        try store.prepare()
        var rules = LearnedRules()
        rules.timings["idle_minutes"] = .init(value: 60, cases: ["a", "b", "c"])
        try store.save(rules)
        await harness.tick(0)
        await harness.steward.remove(rule: "idle_minutes")
        let after = store.learnedRules()
        #expect(after.timings.isEmpty)
        let proposal = LearningProposal(timings: [.init(name: "idle_minutes", value: 60, cases: ["a", "b", "c"])], lessons: [], scenarios: [], remove: [])
        let merged = LearningRules.merge(proposal, into: after, knownCases: ["a", "b", "c"], peerMessages: [], config: .init(), date: Facts.now)
        #expect(merged.rules.timings.isEmpty)
        #expect(after.refused == ["idle_minutes = 60"])
        #expect(LearningRules.question(cases: [], rules: after, config: .init()).contains("- idle_minutes = 60"))
    }

    @Test func threeCasesAreTheMinimumWhateverTheConfigSays() throws {
        var config = Config.Steward()
        config.generalizeMinCases = 1
        let proposal = LearningProposal(timings: [], lessons: [.init(text: "One case.", cases: ["a"])], scenarios: [], remove: [])
        let merged = LearningRules.merge(proposal, into: LearnedRules(), knownCases: ["a"], peerMessages: [], config: config, date: Facts.now)
        #expect(merged.rules.lessons.isEmpty)
    }

    @Test func aRunReadsTheNewestCasesAndTheEvidenceOfTheRules() {
        var rules = LearnedRules()
        rules.lessons = [.init(id: "r1", text: "x", cases: ["a"])]
        #expect(LearningRules.selected(["a", "b", "c", "d"], rules: rules, limit: 2) == ["a", "c", "d"])
    }

    @Test func aBrokenRunnerDeletesNoCase() async throws {
        let harness = Harness(runner: FakeRunner { _, _ in throw StewardFailure("offline") })
        let store = StewardStore(directory: harness.directory)
        try store.prepare()
        try store.write(StewardCase(name: "mine", snapshot: "x", expected: .init()), "cases/mine.json")
        var rules = LearnedRules()
        rules.pending = [.init(id: "r1", text: "x", cases: [])]
        try store.save(rules)
        await harness.tick(0)
        await harness.steward.accept(rule: "r1")
        await harness.settle { harness.outbox.state?.learningNote != nil }
        #expect(store.files(in: "cases") == ["mine.json"])
        #expect(harness.runner.asked.count == 1)
    }
}
