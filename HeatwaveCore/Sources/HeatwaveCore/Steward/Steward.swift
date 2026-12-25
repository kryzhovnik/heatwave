import Foundation
import OSLog
import Synchronization

/// Runs the steward: collects facts, wakes the session, checks its answers, records
/// decisions and outcomes, and learns. While `steward.enabled` is false it does
/// nothing: no process, no file, no log follower.
///
/// The model cannot act through this class except by a notification, whose button does
/// what Heatwave's own finding says.
public actor Steward {
    private let store: StewardStore
    private let runner: any StewardRunner
    private let makeLogSource: @Sendable () -> any SimulatorLogSource
    private let makeFacts: @Sendable () -> FactCollector
    private let userID: UInt32
    private let output: @Sendable (StewardOutput) -> Void
    private let log = Logger(subsystem: "io.samsonov.Heatwave", category: "Steward")

    /// Everything that exists only while the steward is on.
    private struct Live {
        var logSource: any SimulatorLogSource
        var lock: Int32
        var facts: FactCollector
        var engine = StewardEngine()
        var policy = WakePolicy()
        var shortage = ShortageWatch()
        var decisions: [StewardDecision] = []
        var userRules: [UserRule] = []
        var learned = LearnedRules()
        var status = StewardStore.Status()
        var lastCheck: Double?
        var input: FactInput?
        var findings: [Finding] = []
        var uses: [SessionUse] = []
        /// Keys of new findings that wait for a wake.
        var newKeys: Set<String> = []
        var session: Session?
        var problem: String?
        var isLearning = false
        var savedCommands = CommandHistory()
    }

    private struct Session {
        var token: Int
        var transport: any StewardTransport
        var firstWake = true
        var costUSD = 0.0
        /// The turn that Heatwave started.
        var wake: (reason: StewardEngine.Wake, text: String, decision: String?)?
        /// The snapshot the session read last.
        var snapshot = ""
        var sends: [(id: String, to: String, text: String, failed: Bool)] = []
    }

    private var live: Live?
    private let updates = Mutex<[SimulatorLogUpdate]>([])
    private var config = Config.Steward()
    private var latest: Snapshot?
    private var problems: [Problem] = []
    private var tokens = 0
    private var published: StewardState?

    static let decisionLimit = 500
    static let localCaseLimit = 20
    static let journalLineLimit = 400

    public init(
        directory: URL = StewardStore.defaultDirectory, readers: FactReaders = FactReaders(),
        runner: any StewardRunner = SystemStewardRunner(),
        logSource: @escaping @Sendable () -> any SimulatorLogSource = { SystemSimulatorLogSource() },
        userID: UInt32 = getuid(), output: @escaping @Sendable (StewardOutput) -> Void
    ) {
        store = StewardStore(directory: directory)
        self.runner = runner
        makeLogSource = logSource
        makeFacts = { FactCollector(readers: readers) }
        self.userID = userID
        self.output = output
    }

    // MARK: Samples

    /// Call with every sample. `simulatorInFront`: a simulator's window is the front one.
    public func tick(
        _ snapshot: Snapshot, problems: [Problem], config: Config.Steward, simulatorInFront: Bool = false
    ) {
        self.config = config
        guard config.enabled else {
            turnOff()
            return
        }
        latest = snapshot
        self.problems = problems
        if live == nil {
            do { live = try activate(snapshot.date) } catch {
                publish(problem: "\(error)")
                return
            }
        }
        live!.facts.observe(snapshot, ignoring: Set([live!.session?.transport.pid].compactMap { $0 }), userID: userID)
        for update in updates.withLock({ all in defer { all = [] }; return all }) { live!.facts.record(update) }
        if simulatorInFront { live!.facts.recordFrontmostSimulator(snapshot) }

        if live!.lastCheck.map({ snapshot.time - $0 >= config.checkSeconds }) ?? true {
            live!.lastCheck = snapshot.time
            check(snapshot)
        }
        guard live != nil else { return }
        var now = StewardEngine.Situation(time: snapshot.time, date: snapshot.date)
        now.problem = !live!.newKeys.isEmpty
        now.outcome = nextUseCase() != nil
        now.openQuestion = live!.decisions.contains { $0.isOpenQuestion(now: snapshot.date, questionMinutes: limits.questionMinutes) }
        let before = live!.engine.phase
        for effect in live!.engine.step(now, config: config) {
            switch effect {
            case .launch: launch(snapshot)
            case let .send(wake): send(wake, snapshot)
            case .stop: stopSession(timedOut: before)
            }
        }
        publish()
    }

    /// Call when the app quits.
    public func turnOff() {
        guard let live else {
            if published?.isOn == true { publish() }
            return
        }
        live.session?.transport.stop()
        live.logSource.stop()
        Darwin.close(live.lock)
        self.live = nil
        log.notice("off")
        publish()
    }

    private func activate(_ now: Date) throws -> Live {
        try store.prepare()
        // One steward at a time, also between two copies of Heatwave.
        let lock = open(store.url("lock").path, O_CREAT | O_RDWR | O_EXLOCK | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw StewardFailure("another Heatwave runs the steward") }
        var live = Live(logSource: makeLogSource(), lock: lock, facts: makeFacts())
        live.decisions = store.read([StewardDecision].self, "decisions.json") ?? []
        live.userRules = store.read([UserRule].self, "user-rules.json") ?? []
        live.status = store.read(StewardStore.Status.self, "status.json") ?? .init()
        live.status.since = live.status.since ?? now
        live.learned = store.learnedRules()
        live.facts.commands = store.read(CommandHistory.self, "commands.json") ?? .init()
        live.savedCommands = live.facts.commands
        live.logSource.start { [weak self] update in self?.updates.withLock { $0.append(update) } }
        log.notice("on, dry run \(self.config.dryRun, privacy: .public)")
        return live
    }

    private var limits: FindingLimits { live?.learned.apply(to: FindingLimits(config)) ?? FindingLimits(config) }

    // MARK: Facts

    private func refresh(_ snapshot: Snapshot) {
        let input = live!.facts.gather(snapshot, problems: problems, config: config, userID: userID)
        live!.input = input
        live!.findings = FindingRules.evaluate(input, limits: limits)
        live!.uses = SessionUse.all(input, findings: live!.findings)
    }

    private func check(_ snapshot: Snapshot) {
        refresh(snapshot)
        let input = live!.input!
        measureOutcomes(input)

        let lastAction = live!.decisions.last { $0.kind != .missed }?.date
        if live!.shortage.update(
            shortage: FindingRules.shortage(input), now: input.now, lastAction: lastAction, missedMinutes: config.missedMinutes
        ) {
            recordMiss("memory was short for \(Int(config.missedMinutes)) min and the steward did nothing", input)
        }

        let excluded = Set(live!.findings.filter { finding in live!.userRules.contains { $0.subject == finding.subject } }.map(\.key))
        let waiting = Set(live!.decisions.filter { $0.outcome == nil }.map(\.key))
        live!.newKeys.formUnion(live!.policy.new(live!.findings, pressure: input.pressure, closed: excluded.union(waiting)).map(\.key))
        live!.newKeys.formIntersection(live!.findings.map(\.key))

        if live!.facts.commands != live!.savedCommands {
            live!.savedCommands = live!.facts.commands
            save(live!.savedCommands, "commands.json")
        }
        considerLearning(input.now)
    }

    private func measureOutcomes(_ input: FactInput) {
        var changed = false
        for index in live!.decisions.indices {
            guard let (outcome, reason) = OutcomeRules.outcome(
                live!.decisions[index], input: input, questionMinutes: limits.questionMinutes, outcomeHours: config.outcomeHours
            ) else { continue }
            close(index, outcome, reason)
            changed = true
        }
        if changed { saveDecisions() }
    }

    private func close(_ index: Int, _ outcome: StewardDecision.Outcome, _ reason: String) {
        live!.decisions[index].outcome = outcome
        live!.decisions[index].reason = reason
        let decision = live!.decisions[index]
        journal("\(decision.key): outcome \(outcome.rawValue), \(reason)")
        if decision.kind == .notify { output(.withdraw(StewardNotice.prefix + decision.id)) }
        // A good decision becomes a case that later rules must still get right.
        if outcome == .hit {
            let expected = StewardCase.Expectation(asks: decision.to.map { [$0] } ?? [], notify: decision.kind == .notify ? decision.key : nil)
            save(StewardCase(name: decision.id, snapshot: decision.snapshot, expected: expected), "cases/\(decision.id).json")
            for old in store.files(in: "cases").dropLast(Self.localCaseLimit) {
                try? FileManager.default.removeItem(at: store.url("cases/\(old)"))
            }
        }
    }

    private func recordMiss(_ reason: String, _ input: FactInput) {
        let decision = StewardDecision(
            id: newID(input.now), date: input.now, key: "missed", kind: .missed, text: "", finding: nil,
            snapshot: snapshotText("missed", input, journal: nil), outcome: .missed, reason: reason
        )
        add(decision)
        journal("missed: \(reason)")
    }

    // MARK: Session

    private func launch(_ snapshot: Snapshot) {
        do {
            guard let executable = config.claudePath ?? ProgramFinder.find("claude") else {
                throw StewardFailure("Claude Code was not found; set steward.claude_path")
            }
            let instructions = store.url("instructions.md")
            try live!.learned.instructions(shipped: StewardResources.instructions()).write(to: instructions, atomically: true, encoding: .utf8)
            let launch = StewardLaunch.session(
                executable: executable, model: config.model, instructions: instructions.path, dryRun: config.dryRun,
                directory: store.url("work").path
            )
            let transport = try runner.start(launch)
            tokens += 1
            let token = tokens
            live!.session = Session(token: token, transport: transport)
            log.notice("session started, pid \(transport.pid, privacy: .public)")
            Task { [weak self] in
                for await event in transport.events { await self?.handle(event, token: token) }
                await self?.ended(token: token)
            }
        } catch {
            fail("\(error)", time: snapshot.time)
        }
    }

    private func send(_ wake: StewardEngine.Wake, _ snapshot: Snapshot) {
        guard live!.session != nil else { return }
        refresh(snapshot)
        let input = live!.input!
        var text: String
        var decision: String?
        if wake == .outcome, let index = nextUseCase() {
            decision = live!.decisions[index].id
            live!.decisions[index].useCaseAsked = true
            saveDecisions()
            text = Self.outcomeText(live!.decisions[index], now: input.now)
        } else {
            let journal = live!.session!.firstWake
                ? store.journal(now: input.now, hours: config.journalHours, limit: Int(config.journalLines)) : nil
            text = snapshotText(wake.rawValue, input, journal: journal)
            live!.session!.firstWake = false
            live!.session!.snapshot = text
            live!.newKeys = []
        }
        live!.session!.wake = (wake, text, decision)
        do { try live!.session!.transport.send(text) } catch { fail("\(error)", time: snapshot.time) }
    }

    private func snapshotText(_ wake: String, _ input: FactInput, journal: [String]?) -> String {
        let open = live!.decisions.filter { $0.outcome == nil }.map { decision in
            let time = FindingRules.clock(decision.date, now: input.now)
            guard decision.kind == .ask else { return "\(decision.key): told the user at \(time)" }
            let deadline = FindingRules.clock(decision.date.addingTimeInterval(limits.questionMinutes * 60), now: input.now)
            let answer = decision.replied.map { "it wrote back at \(FindingRules.clock($0, now: input.now))" } ?? "no answer yet, open until \(deadline)"
            return "\(decision.key): asked \"\(FindingRules.clean(decision.to ?? ""))\" at \(time), \(answer)"
        }
        return SnapshotText.render(
            wake: wake, input: input, findings: live!.findings, uses: live!.uses, open: open,
            rules: live!.userRules.map(\.text), journal: journal
        )
    }

    static func outcomeText(_ decision: StewardDecision, now: Date) -> String {
        let what = switch decision.kind {
        case .ask: "you asked \"\(FindingRules.clean(decision.to ?? ""))\": \(decision.text)"
        case .notify: "you told the user: \(decision.text)"
        case .missed: "you did nothing"
        }
        return """
        wake: outcome \(FindingRules.clock(now, now: now)).
        key: \(decision.key). At \(FindingRules.clock(decision.date, now: now)) \(what)
        outcome: \(decision.outcome?.rawValue ?? "unclear"), \(decision.reason ?? "").
        the snapshot of that moment:
        \(decision.snapshot)
        """
    }

    private func stopSession(timedOut phase: StewardEngine.Phase) {
        if case .waiting = live!.engine.phase, case .busy = phase {
            live!.problem = "no answer within \(Int(config.turnTimeoutSeconds)) s"
        }
        live!.session?.transport.stop()
        live!.session = nil
    }

    /// The session does not work: stop it, show why and try again later.
    private func fail(_ reason: String, time: Double) {
        guard live != nil else { return }
        log.error("failed: \(reason, privacy: .public)")
        live!.problem = String(reason.prefix(300))
        live!.session?.transport.stop()
        live!.session = nil
        live!.engine.failed(at: time, config: config)
    }

    private func ended(token: Int) {
        guard let session = live?.session, session.token == token else { return }
        let text = session.transport.errorText
        fail("the session ended" + (text.isEmpty ? "" : ": \(text)"), time: latest?.time ?? 0)
        publish()
    }

    // MARK: Events

    private func handle(_ event: StewardEvent, token: Int) {
        guard live?.session?.token == token else { return }
        let time = latest?.time ?? 0
        switch event {
        case let .started(tools):
            let allowed = config.dryRun ? [] : StewardLaunch.tools
            guard Set(tools).isSubset(of: allowed) else {
                fail("Claude Code gave the steward tools it must not have: \(tools.joined(separator: ", "))", time: time)
                break
            }
        case let .send(id, to, text):
            live!.session!.sends.append((id, to, text, false))
            log.notice("message to \(to, privacy: .private)")
        case let .toolResult(id, failed):
            if let index = live!.session!.sends.firstIndex(where: { $0.id == id }) { live!.session!.sends[index].failed = failed }
        case let .result(result):
            turnEnded(result, time: time)
        case .other:
            return
        }
        publish()
    }

    private func turnEnded(_ result: StewardEvent.Result, time: Double) {
        let now = Date()
        let own = result.peer == nil
        let wake = own ? live!.session!.wake : nil
        let sends = live!.session!.sends
        live!.session!.sends = []
        if own { live!.session!.wake = nil }
        let cost = max(0, result.costUSD - live!.session!.costUSD)
        live!.session!.costUSD = result.costUSD
        spend(cost, now)

        var record = WakeRecord(
            date: now, reason: wake?.reason.rawValue ?? "message", snapshot: wake?.text, message: result.peer?.body,
            answer: result.text, error: nil, contextTokens: result.contextTokens, costUSD: cost
        )
        defer {
            do { try store.append(record, to: "wakes.jsonl") } catch { log.error("wakes.jsonl: \(error, privacy: .public)") }
        }
        if result.isError {
            record.error = "Claude Code reported an error"
            fail(result.text.isEmpty ? record.error! : result.text, time: time)
            return
        }
        live!.engine.turnEnded(own: own, contextTokens: result.contextTokens, time: time, config: config)
        if let peer = result.peer { markReplied(peer, now) }

        let answer: StewardAnswer
        do {
            answer = try StewardAnswer.parse(result.text)
        } catch {
            record.error = error.description
            live!.problem = "its last answer was not usable: \(error.description)"
            // A message may be out although the answer is not usable: the next session must know.
            for send in sends where !send.failed { journal("sent to \(send.to) without a usable answer: \(send.text)") }
            return
        }
        live!.problem = Self.mismatch(answer.asks, sends: sends.map { ($0.to, $0.failed) }, dryRun: config.dryRun)
        record.error = live!.problem
        if live!.problem == nil {
            live!.status.lastGoodRun = now
            save(live!.status, "status.json")
        }
        if wake?.reason == .outcome {
            if let id = wake?.decision, let useCase = answer.useCase { write(useCase, decision: id, now) }
            return
        }
        for line in answer.journal { journal(line) }
        if !config.dryRun {
            let failed = Set(sends.filter(\.failed).map(\.to))
            for ask in answer.asks where !failed.contains(ask.to) { recordAsk(ask, now) }
        }
        if let notify = answer.notify { post(notify, now) }
    }

    /// The asks in the answer against the messages that really went out.
    static func mismatch(_ asks: [StewardAnswer.Ask], sends: [(to: String, failed: Bool)], dryRun: Bool) -> String? {
        if dryRun { return nil }
        if let failed = sends.first(where: \.failed) { return "its message to \"\(failed.to)\" was not delivered" }
        if asks.count != sends.count { return "it sent \(sends.count) messages but listed \(asks.count)" }
        // A reply goes to the address of the message (`uds:…`), not to a name.
        let names = Set(asks.map(\.to))
        if let other = sends.first(where: { !$0.to.hasPrefix("uds:") && !names.contains($0.to) }) {
            return "it wrote to \"\(other.to)\" without listing it"
        }
        return nil
    }

    private func markReplied(_ peer: StewardEvent.Peer, _ now: Date) {
        for index in live!.decisions.indices where live!.decisions[index].kind == .ask && live!.decisions[index].outcome == nil {
            var pid: Int32?
            if case let .session(session) = live!.decisions[index].finding?.owner { pid = session.pid }
            guard (pid != nil && pid == peer.pid) || live!.decisions[index].to == peer.name else { continue }
            live!.decisions[index].replied = live!.decisions[index].replied ?? now
        }
        saveDecisions()
    }

    /// Records a question about a finding; a reply about something else has no outcome.
    private func recordAsk(_ ask: StewardAnswer.Ask, _ now: Date) {
        guard let finding = live!.findings.first(where: { $0.key == ask.key }) else { return }
        add(StewardDecision(
            id: newID(now), date: now, key: ask.key, kind: .ask, to: ask.to, text: ask.text, finding: finding,
            snapshot: live!.session?.snapshot ?? ""
        ))
    }

    private func post(_ notify: StewardAnswer.Notify, _ now: Date) {
        guard let finding = live!.findings.first(where: { $0.key == notify.key }) else {
            live!.problem = "it told the user about \"\(notify.key)\", which is not in the snapshot"
            return
        }
        // Checked here too, whatever the model decided.
        let silenced = live!.userRules.contains { $0.subject == finding.subject }
        let told = live!.decisions.contains { $0.kind == .notify && $0.key == notify.key && $0.outcome == nil }
        guard !silenced, !told, finding.kind != .problem else {
            journal("\(notify.key): Heatwave dropped a notification (\(silenced ? "the user wants it left alone" : "the user knows already"))")
            return
        }
        let decision = StewardDecision(
            id: newID(now), date: now, key: notify.key, kind: .notify, text: notify.text, finding: finding,
            snapshot: live!.session?.snapshot ?? ""
        )
        add(decision)
        output(.post(Self.notice(decision)))
    }

    private static func notice(_ decision: StewardDecision) -> StewardNotice {
        StewardNotice(
            identifier: StewardNotice.prefix + decision.id, title: "Steward", text: decision.text,
            action: decision.finding?.action, canLeaveAlone: true
        )
    }

    private func write(_ useCase: StewardAnswer.UseCase, decision id: String, _ now: Date) {
        guard let index = live!.decisions.firstIndex(where: { $0.id == id }) else { return }
        let name = "\(id).md"
        do {
            try LearningRules.file(useCase, decision: live!.decisions[index])
                .write(to: store.url("use-cases/\(name)"), atomically: true, encoding: .utf8)
            live!.decisions[index].useCase = name
            live!.decisions[index].useCaseDate = now
            saveDecisions()
        } catch {
            log.error("use case: \(error, privacy: .public)")
        }
    }

    /// The next decision whose outcome is known and that has no use case.
    private func nextUseCase() -> Int? {
        live!.decisions.firstIndex { $0.outcome != nil && $0.outcome != .unclear && $0.useCase == nil && !$0.useCaseAsked }
    }

    // MARK: The user

    /// "Leave Alone" on a notification.
    public func leaveAlone(decision id: String) {
        guard live != nil, let index = live!.decisions.firstIndex(where: { $0.id == id }),
              let finding = live!.decisions[index].finding else { return }
        if !live!.userRules.contains(where: { $0.subject == finding.subject }) {
            live!.userRules.append(UserRule(subject: finding.subject, key: finding.key, date: Date()))
            save(live!.userRules, "user-rules.json")
        }
        if live!.decisions[index].outcome == nil { close(index, .falseAlarm, "the user wants it left alone") }
        saveDecisions()
        publish()
    }

    public func removeUserRule(_ id: String) {
        guard live != nil else { return }
        live!.userRules.removeAll { $0.id == id }
        save(live!.userRules, "user-rules.json")
        publish()
    }

    /// "The Steward Missed This" in the menu.
    public func reportMiss() {
        guard live != nil, let latest else { return }
        refresh(latest)
        recordMiss("the user says that the steward missed a problem at this moment", live!.input!)
        publish()
    }

    // MARK: Learning

    private var newUseCases: Int {
        let since = live!.status.lastLearning ?? .distantPast
        return live!.decisions.count { $0.useCaseDate.map { $0 > since } ?? false }
    }

    private func considerLearning(_ now: Date) {
        guard !live!.isLearning, now >= live!.status.nextLearning ?? .distantPast else { return }
        let since = live!.status.lastLearning ?? live!.status.since ?? now
        switch LearningRules.trigger(newCases: newUseCases, since: since, now: now, config: config) {
        case .none:
            break
        case .ready:
            // The first run waits for the button.
            if live!.status.lastLearning != nil { startLearning() }
        case .tooFew:
            guard live!.status.tooFewTold ?? .distantPast < now.addingTimeInterval(-config.generalizeDays * 86_400) else { break }
            live!.status.tooFewTold = now
            save(live!.status, "status.json")
            output(.post(StewardNotice(
                identifier: StewardNotice.prefix + "few-cases", title: "Steward",
                text: "Only \(newUseCases) use cases in \(Int(config.generalizeDays)) days. Either the Mac does not need the steward, or it misses problems.",
                action: nil, canLeaveAlone: false
            )))
        }
    }

    /// The button "Generalize".
    public func generalize() {
        guard live != nil, !live!.isLearning, newUseCases > 0 else { return }
        startLearning()
        publish()
    }

    private func startLearning() {
        live!.isLearning = true
        Task { await learn() }
    }

    private func learn() async {
        guard live != nil else { return }
        do {
            let current = live!.learned
            let cases = store.files(in: "use-cases").compactMap { name in
                (try? String(contentsOf: store.url("use-cases/\(name)"), encoding: .utf8)).map { (name: String(name.dropLast(3)), text: $0) }
            }
            let bounds = limits
            let timings = [
                "young_minutes": bounds.youngMinutes, "idle_minutes": bounds.idleMinutes, "unused_hours": bounds.unusedHours,
                "hung_minutes": bounds.hungMinutes, "question_minutes": bounds.questionMinutes, "joint_run_minutes": bounds.jointRunMinutes,
            ]
            let question = LearningRules.question(cases: cases, rules: current, limits: timings, config: config)
            let prompt = store.url("generalize.md")
            try StewardResources.generalize().write(to: prompt, atomically: true, encoding: .utf8)
            let answer = try await runner.ask(
                .question(executable: try executable(), model: config.generalizeModel, instructions: prompt.path, directory: store.url("work").path),
                text: question, timeout: config.turnTimeoutSeconds * 2
            )
            guard live != nil else { return }
            spend(answer.costUSD, Date())
            let messages = store.lines(WakeRecord.self, "wakes.jsonl").compactMap(\.message)
            var (rules, notes) = LearningRules.merge(
                try LearningRules.parse(answer.text), into: current, knownCases: Set(cases.map(\.name)),
                peerMessages: messages, config: config, date: Date()
            )
            if (rules.timings, rules.lessons, rules.scenarios) != (current.timings, current.lessons, current.scenarios),
               let failure = await failedCase(rules, current: current) {
                guard live != nil else { return }
                notes.append("not applied, a case failed: \(failure)")
                rules.timings = current.timings
                rules.lessons = current.lessons
                rules.scenarios = current.scenarios
            }
            guard live != nil else { return }
            adopt(rules, note: notes.isEmpty ? "no pattern in \(cases.count) use cases" : notes.joined(separator: "; "))
            for note in notes { journal("learning: \(note)") }
            live!.status.lastLearning = Date()
            live!.status.nextLearning = nil
        } catch {
            guard live != nil else { return }
            live!.status.learningNote = "The last generalization failed: \(error)"
            live!.status.nextLearning = Date().addingTimeInterval(86_400)
        }
        live!.isLearning = false
        save(live!.status, "status.json")
        publish()
    }

    private func executable() throws -> String {
        guard let path = config.claudePath ?? ProgramFinder.find("claude") else { throw StewardFailure("Claude Code was not found") }
        return path
    }

    /// Runs the case set on the changed rules; the first failure, or nil. A case from
    /// this Mac that the current rules fail too says nothing about the change: it goes.
    private func failedCase(_ rules: LearnedRules, current: LearnedRules) async -> String? {
        do {
            let shipped = try StewardResources.instructions()
            let candidate = store.url("candidate.md"), now = store.url("current.md")
            try rules.instructions(shipped: shipped).write(to: candidate, atomically: true, encoding: .utf8)
            try current.instructions(shipped: shipped).write(to: now, atomically: true, encoding: .utf8)
            let local = store.files(in: "cases").compactMap { store.read(StewardCase.self, "cases/\($0)") }
            var failures = try await runCases(StewardResources.cases() + local, candidate)
            let doubtful = local.filter { failures[$0.name] != nil }
            for name in try await runCases(doubtful, now).keys {
                failures[name] = nil
                try? FileManager.default.removeItem(at: store.url("cases/\(name).json"))
            }
            return failures.sorted { $0.key < $1.key }.first.map { "\($0.key): \($0.value)" }
        } catch {
            return "\(error)"
        }
    }

    private func runCases(_ cases: [StewardCase], _ instructions: URL) async throws -> [String: String] {
        let result = await StewardCase.check(
            cases, instructions: instructions.path, model: config.model, executable: try executable(),
            directory: store.url("work").path, runner: runner, timeout: config.turnTimeoutSeconds
        )
        if live != nil { spend(result.costUSD, Date()) }
        return result.failures
    }

    /// Saves a new version. The session reads it at its next start.
    private func adopt(_ rules: LearnedRules, note: String) {
        var rules = rules
        rules.version = live!.learned.version + 1
        rules.date = Date()
        rules.note = note
        do {
            try store.save(rules)
            live!.learned = rules
            live!.status.learningNote = note
        } catch {
            live!.status.learningNote = "Cannot save the rules: \(error.localizedDescription)"
        }
        save(live!.status, "status.json")
    }

    /// "Accept" on a scenario: it applies when the case set still passes.
    public func accept(rule id: String) async {
        guard live != nil, !live!.isLearning, let rule = live!.learned.pending.first(where: { $0.id == id }) else { return }
        live!.isLearning = true
        publish()
        let current = live!.learned
        var rules = current
        rules.pending.removeAll { $0.id == id }
        rules.scenarios.append(rule)
        let failure = await failedCase(rules, current: current)
        guard live != nil else { return }
        live!.isLearning = false
        if let failure {
            live!.status.learningNote = "\(id) was not applied, a case failed: \(failure)"
            save(live!.status, "status.json")
        } else {
            adopt(rules, note: "accepted \(id)")
        }
        journal("learning: \(live!.status.learningNote ?? "")")
        publish()
    }

    /// "Refuse" on a scenario, or "Roll Back" on a rule in force. A timing's id is its name.
    public func remove(rule id: String) {
        guard live != nil, !live!.isLearning else { return }
        var rules = live!.learned
        let gone = (rules.pending + rules.lessons + rules.scenarios).filter { $0.id == id }
        guard !gone.isEmpty || rules.timings[id] != nil else { return }
        rules.pending.removeAll { $0.id == id }
        rules.lessons.removeAll { $0.id == id }
        rules.scenarios.removeAll { $0.id == id }
        rules.timings[id] = nil
        rules.refused += gone.map(\.text)
        adopt(rules, note: "the user removed \(id)")
        journal("learning: the user removed \(id)")
        publish()
    }

    // MARK: Files and state

    private func newID(_ date: Date) -> String {
        date.formatted(.iso8601.year().month().day().dateTimeSeparator(.standard).time(includingFractionalSeconds: false).timeSeparator(.omitted))
            .replacingOccurrences(of: "Z", with: "") + "-" + UUID().uuidString.prefix(4).lowercased()
    }

    private func add(_ decision: StewardDecision) {
        live!.decisions.append(decision)
        live!.decisions.removeFirst(max(0, live!.decisions.count - Self.decisionLimit))
        saveDecisions()
    }

    private func saveDecisions() { save(live!.decisions, "decisions.json") }

    private func save(_ value: some Encodable, _ name: String) {
        do { try store.write(value, name) } catch {
            log.error("\(name, privacy: .public): \(error.localizedDescription, privacy: .public)")
            live?.problem = "cannot write \(name): \(error.localizedDescription)"
        }
    }

    private func journal(_ text: String) {
        let line = String(text.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(Self.journalLineLimit))
        do { try store.append(StewardStore.JournalLine(date: Date(), text: line), to: "journal.jsonl") } catch {
            log.error("journal: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func spend(_ cost: Double, _ now: Date) {
        live!.status.costByDay[StewardStore.day(now), default: 0] += cost
        save(live!.status, "status.json")
    }

    private func publish(problem: String? = nil) {
        let state = makeState(problem: problem)
        guard state != published else { return }
        published = state
        output(.state(state))
    }

    private func makeState(problem: String?) -> StewardState {
        var state = StewardState()
        guard let live else {
            if let problem {
                state.activity = .waiting(until: .distantFuture)
                state.problem = problem
            }
            return state
        }
        let date = latest?.date ?? Date()
        state.activity = switch live.engine.phase {
        case .off: .starting
        case let .waiting(until): .waiting(until: date.addingTimeInterval((until - (latest?.time ?? until)).rounded()))
        case .idle: live.session?.firstWake == true ? .starting : .idle
        case .busy: .thinking
        }
        // A fixed moment, not a value that moves with every sample.
        if case .waiting = state.activity, case let .waiting(old) = published?.activity,
           case let .waiting(new) = state.activity, abs(old.timeIntervalSince(new)) < 5 { state.activity = .waiting(until: old) }
        state.dryRun = config.dryRun
        state.lastGoodRun = live.status.lastGoodRun
        state.problem = live.problem
        state.costTodayUSD = live.status.costByDay[StewardStore.day(date)] ?? 0
        state.uses = live.uses
        state.questions = live.decisions.filter { $0.isOpenQuestion(now: date, questionMinutes: limits.questionMinutes) }
            .map { "\($0.key): \($0.to ?? "")" }
        state.told = live.decisions.filter { $0.kind == .notify && $0.outcome == nil }.map(Self.notice)
        state.newUseCases = newUseCases
        state.useCasesNeeded = Int(config.generalizeCases)
        if live.status.lastLearning == nil, let since = live.status.since {
            state.canGeneralize = LearningRules.trigger(newCases: newUseCases, since: since, now: date, config: config) == .ready
        }
        state.isLearning = live.isLearning
        state.learningNote = live.status.learningNote
        state.pending = live.learned.pending
        state.learned = live.learned.lessons + live.learned.scenarios + live.learned.timings.sorted { $0.key < $1.key }.map {
            LearnedRules.Rule(id: $0.key, text: "\($0.key) = \($0.value.value)", cases: $0.value.cases)
        }
        state.leftAlone = live.userRules
        return state
    }
}
