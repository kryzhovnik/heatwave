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
        var limit: UsageLimits.Reached?
        var learning: (run: Int, task: Task<Void, Never>)?
        var launched: Launched?
        var instructionsAreOld = false
        var savedCommands = CommandHistory()
    }

    private struct Launched {
        var dryRun: Bool
        var model: String
        var claudePath: String?
        var instructions: String
    }

    private struct Send {
        var id: String
        var to: String
        var text: String
        var failed = false
    }

    private struct Session {
        var token: Int
        var transport: any StewardTransport
        var firstWake = true
        var costUSD = 0.0
        /// The turn that Heatwave started.
        var wake: (reason: StewardEngine.Wake, text: String, decision: String?)?
        /// The snapshot the session read last, its findings and its wake. Answers are about
        /// these: by now the facts may differ.
        var snapshot = ""
        var findings: [Finding] = []
        var wakeID: String?
        var sends: [Send] = []
    }

    private var live: Live?
    private let updates = Mutex<[SimulatorLogUpdate]>([])
    private var config = Config.Steward()
    private var latest: Snapshot?
    private var problems: [Problem] = []
    private var untoldProblems: Set<String> = []
    private var tokens = 0
    private var learningRuns = 0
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
        _ snapshot: Snapshot, problems: [Problem], untoldProblems: Set<String> = [], config: Config.Steward, simulatorInFront: Bool = false
    ) {
        self.config = config
        guard config.enabled else {
            turnOff()
            return
        }
        latest = snapshot
        self.problems = problems
        self.untoldProblems = untoldProblems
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
        live!.limit = UsageLimits.reached(live!.status, config: config, now: snapshot.date)
        if live!.limit != nil { pause() } else { step(snapshot) }
        publish()
    }

    private func step(_ snapshot: Snapshot) {
        var now = StewardEngine.Situation(time: snapshot.time, date: snapshot.date)
        now.problem = !live!.newKeys.isEmpty
        now.outcome = nextUseCase() != nil
        now.openQuestion = live!.decisions.contains { $0.isOpenQuestion(now: snapshot.date, questionMinutes: limits.questionMinutes) }
        if let launched = live!.launched {
            if (launched.dryRun, launched.model, launched.claudePath) != (config.dryRun, config.model, config.claudePath) {
                now.restart = .now
            } else if live!.instructionsAreOld {
                now.restart = .whenQuiet
            }
        }
        for effect in live!.engine.step(now, config: config) {
            switch effect {
            case .launch: launch(snapshot)
            case let .send(wake): send(wake, snapshot)
            case .stop:
                if case .waiting = live!.engine.phase { live!.problem = "no answer within \(Int(config.turnTimeoutSeconds)) s" }
                endSession()
            }
        }
    }

    /// At a limit the session ends, so that nothing more can be sent or spent.
    private func pause() {
        if live!.engine.isRunning { log.notice("paused: \(self.live!.limit?.reason ?? "", privacy: .public)") }
        endSession()
        live!.engine.pause()
    }

    public func background(of problem: Problem) -> ProblemBackground? {
        guard live != nil, let latest else { return nil }
        var found = ProblemBackground(culprit: problem.culprit, session: sessionName(of: problem, in: latest))
        guard let command = problem.culprit?.command,
              let process = latest.processes.first(where: { $0.identity == command }) else { return found }
        // The last check can be older than the command.
        refresh(latest)
        let parents = Dictionary(latest.processes.map { ($0.pid, $0.ppid) }, uniquingKeysWith: { first, _ in first })
        let above = Set(sequence(first: process.ppid) { parents[$0] }.prefix { $0 > 1 }.prefix(40))
        let job = live!.input!.queues.flatMap(\.running).first { above.contains($0.pid) }
        var details = live!.input!.details[command]
        if details?.isSessionShell == true {
            let children = latest.processes.filter { $0.ppid == command.pid }
            details = children.count == 1 ? live!.input!.details[children[0].identity] : nil
        }
        if let text = job?.command ?? details?.command {
            let place = (job?.directory ?? details?.directory).map { " in " + FindingRules.clean(($0 as NSString).lastPathComponent) }
            found.command = HeavyQueue.shortCommand(text) + (place ?? "")
        }
        found.expectation = job.flatMap { $0.expectation(lateFactor: config.lateFactor) }
        return found
    }

    private func sessionName(of problem: Problem, in snapshot: Snapshot) -> String? {
        let owner: ProcessOwner? = if case let .stop(.simulator(device)) = problem.action {
            live!.facts.simulators.use(of: device).owner
        } else {
            problem.culprit.flatMap { live!.facts.owners.owners[$0.identity] }
        }
        switch live!.facts.sessions.state(of: owner, running: Set(snapshot.processes.map(\.identity))) {
        case let .session(session): return FindingRules.clean(session.name)
        case .ended(SessionBook.unnamedEnded): return SessionBook.unnamedEnded
        case let .ended(name): return FindingRules.clean(name) + " (ended)"
        case .none, .unknown: return nil
        }
    }

    /// Call when the app quits.
    public func turnOff() {
        guard live != nil else {
            if published?.isOn == true { publish() }
            return
        }
        endSession()
        live!.learning?.task.cancel()
        for decision in live!.decisions where decision.kind == .notify && decision.outcome == nil {
            output(.withdraw(StewardNotice.prefix + decision.id))
        }
        if live!.status.tooFewTold != nil { output(.withdraw(StewardNotice.tooFewCases)) }
        live!.logSource.stop()
        Darwin.close(live!.lock)
        live = nil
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
        live.policy = WakePolicy(reopened: live.status.keysReopened)
        live.learned = store.learnedRules()
        live.facts.commands = store.read(CommandHistory.self, "commands.json") ?? .init()
        live.savedCommands = live.facts.commands
        live.logSource.start { [weak self] update in self?.updates.withLock { $0.append(update) } }
        log.notice("on, dry run \(self.config.dryRun, privacy: .public)")
        return live
    }

    private var limits: FindingLimits { FindingLimits(live?.learned.apply(to: config) ?? config) }

    /// The time of the facts; a sample is at most a few seconds old.
    private var now: Date { latest?.date ?? Date() }

    // MARK: Facts

    private func refresh(_ snapshot: Snapshot) {
        var input = live!.facts.gather(snapshot, problems: problems, config: config, userID: userID)
        input.untoldProblems = untoldProblems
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

        live!.policy.update(input, findings: live!.findings, limits: limits, reopenMinutes: config.criticalReopenMinutes)
        if live!.policy.reopened != live!.status.keysReopened {
            live!.status.keysReopened = live!.policy.reopened
            save(live!.status, "status.json")
        }
        let live = live!, limits = limits
        let new = self.live!.policy.new(live.findings) { finding in
            live.userRules.contains { $0.subject == finding.subject } || Self.isSettled(finding, in: live, limits)
        }
        self.live!.newKeys.formUnion(new.map(\.key))
        self.live!.newKeys.formIntersection(live.findings.map(\.key))
        if let launched = live.launched { self.live!.instructionsAreOld = (try? instructions()) != launched.instructions }

        if live.facts.commands != live.savedCommands {
            self.live!.savedCommands = live.facts.commands
            save(live.facts.commands, "commands.json")
        }
        considerLearning(input.now)
    }

    /// The steward already asked or told about this very process or simulator. It stays so
    /// after the outcome, until critical pressure reopens it or it is used and idle again.
    private static func isSettled(_ finding: Finding, in live: Live, _ limits: FindingLimits, kind: StewardDecision.Kind? = nil) -> Bool {
        live.decisions.contains { decision in
            guard let old = decision.finding, old.key == finding.key, old.target == finding.target, kind == nil || decision.kind == kind else { return false }
            if decision.outcome == nil { return true }
            return decision.date > live.policy.reopened ?? .distantPast
                && !FindingRules.wasUsedAndIsIdleAgain(finding, since: decision.date, live.input!, limits)
        }
    }

    private func instructions() throws -> String {
        try live!.learned.instructions(shipped: StewardResources.instructions(), config: config)
    }

    private func measureOutcomes(_ input: FactInput) {
        var changed = false
        for index in live!.decisions.indices where live!.decisions[index].outcome == nil {
            let alone = OutcomeRules.runningAlone(live!.decisions[index], input: input)
            if !alone.isSubset(of: live!.decisions[index].ranAlone) {
                live!.decisions[index].ranAlone.formUnion(alone)
                changed = true
            }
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
        if outcome == .hit, let wake = decision.wakeID { saveCase(wake: wake) }
    }

    /// A wake whose decisions were all good becomes a case that later rules must still get
    /// right. One case for all of them: the model answers the whole snapshot at once.
    private func saveCase(wake: String) {
        let decisions = live!.decisions.filter { $0.wakeID == wake }
        guard decisions.allSatisfy({ $0.outcome == .hit }) else { return }
        let expected = StewardCase.Expectation(asks: decisions.compactMap(\.to), notify: decisions.first { $0.kind == .notify }?.key)
        save(StewardCase(name: wake, snapshot: decisions[0].snapshot, expected: expected), "cases/\(wake).json")
        for old in store.files(in: "cases").dropLast(Self.localCaseLimit) { removeCase(String(old.dropLast(5))) }
    }

    private func removeCase(_ name: String) { try? FileManager.default.removeItem(at: store.url("cases/\(name).json")) }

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
        live!.launched = Launched(dryRun: config.dryRun, model: config.model, claudePath: config.claudePath, instructions: "")
        live!.instructionsAreOld = false
        do {
            let executable = try ProgramFinder.claude(config.claudePath)
            let text = try instructions()
            live!.launched?.instructions = text
            let file = store.url("instructions.md")
            try text.write(to: file, atomically: true, encoding: .utf8)
            let launch = StewardLaunch.session(
                executable: executable, model: config.model, instructions: file.path, dryRun: config.dryRun,
                budgetUSD: config.dailyCostLimitUSD - live!.status.cost(on: snapshot.date), directory: store.url("work").path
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
            live!.session!.findings = live!.findings
            live!.session!.wakeID = newID(input.now)
            live!.newKeys = []
        }
        live!.session!.wake = (wake, text, decision)
        do { try live!.session!.transport.send(text) } catch { fail("\(error)", time: snapshot.time) }
    }

    private func snapshotText(_ wake: String, _ input: FactInput, journal: [String]?) -> String {
        let open = live!.decisions.filter { $0.outcome == nil }
            .map { SnapshotText.open($0, now: input.now, questionMinutes: limits.questionMinutes) }
        let raised = Set(live!.decisions.map(\.key))
        return SnapshotText.render(
            wake: wake, input: input, findings: live!.findings, uses: live!.uses, open: open,
            rules: live!.userRules.map(\.text), journal: journal, newAgain: live!.newKeys.intersection(raised)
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

    /// Every end of a session goes through here: a message that is out must stay known.
    private func endSession() {
        guard let session = live!.session else { return }
        live!.session = nil
        session.transport.stop()
        recordSends(session.sends, of: session, reply: session.wake == nil)
    }

    /// The session does not work: stop it, show why and try again later.
    private func fail(_ reason: String, time: Double) {
        guard live != nil else { return }
        log.error("failed: \(reason, privacy: .public)")
        endSession()
        live!.problem = String(reason.prefix(300))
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
            live!.session!.sends.append(Send(id: id, to: to, text: text))
            live!.status.count(\.messages, now)
            save(live!.status, "status.json")
            log.notice("message to \(to, privacy: .private)")
        case let .toolResult(id, failed):
            if let index = live!.session!.sends.firstIndex(where: { $0.id == id }) { live!.session!.sends[index].failed = failed }
        case let .result(result):
            turnEnded(result, time: time)
        case .other:
            return
        }
        enforceLimits(after: event)
        publish()
    }

    /// Not between a message and its result: whether it went out must be known.
    private func enforceLimits(after event: StewardEvent) {
        if case .send = event, live!.status.messages.count <= Int(config.maxMessagesPerHour) { return }
        live!.limit = UsageLimits.reached(live!.status, config: config, now: now)
        if live!.limit != nil { pause() }
    }

    private func turnEnded(_ result: StewardEvent.Result, time: Double) {
        let now = now
        let own = result.peer == nil
        let session = live!.session!
        let wake = own ? session.wake : nil
        let cost = max(0, result.costUSD - session.costUSD)
        live!.session!.costUSD = result.costUSD
        spend(cost)
        if !own {
            live!.status.count(\.peerTurns, now)
            save(live!.status, "status.json")
        }

        var record = WakeRecord(
            date: now, reason: wake?.reason.rawValue ?? "message", snapshot: wake?.text, message: result.peer?.body,
            answer: result.text, error: nil, contextTokens: result.contextTokens, costUSD: cost
        )
        defer {
            do { try store.append(record, to: "wakes.jsonl") } catch { log.error("wakes.jsonl: \(error, privacy: .public)") }
        }
        if result.isError {
            record.error = result.text
            fail(result.text, time: time)
            return
        }
        live!.session!.sends = []
        if own { live!.session!.wake = nil }
        live!.engine.turnEnded(own: own, contextTokens: result.contextTokens, time: time, config: config)
        if let peer = result.peer { markReplied(peer, now) }

        let answer: StewardAnswer
        do {
            answer = try StewardAnswer.parse(result.text)
        } catch {
            record.error = error.description
            recordSends(session.sends, of: session, reply: !own)
            live!.problem = "its last answer was not usable: \(error.description)"
            return
        }
        live!.problem = config.dryRun ? nil : recordAsks(answer.asks, sends: session.sends, of: session, peer: result.peer)
        if live!.problem == nil {
            live!.status.lastGoodRun = now
            save(live!.status, "status.json")
        }
        if wake?.reason == .outcome {
            if let id = wake?.decision, let useCase = answer.useCase { write(useCase, decision: id, now) }
        } else {
            for line in answer.journal { journal(line) }
            if let notify = answer.notify { post(notify, of: session, own: own) }
        }
        record.error = live!.problem
    }

    // MARK: Questions

    /// Records the asks that really went out and returns what was wrong with them.
    private func recordAsks(_ asks: [StewardAnswer.Ask], sends: [Send], of session: Session, peer: StewardEvent.Peer?) -> String? {
        // A reply goes to the address of the message (`uds:…`) or to its sender's name.
        func isReply(_ send: Send) -> Bool { peer != nil && (send.to.hasPrefix("uds:") || send.to == peer?.name) }
        var problem = sends.first(where: \.failed).map { "its message to \"\($0.to)\" was not delivered" }
        var sent = sends.filter { !$0.failed && !isReply($0) }
        var replies = sends.count { !$0.failed && isReply($0) }
        for ask in asks {
            if let index = sent.firstIndex(where: { $0.to == ask.to }) {
                sent.remove(at: index)
                let finding = session.findings.first { $0.key == ask.key }
                problem = record(ask, about: finding, of: session, own: peer == nil) ?? problem
            } else if replies > 0 {
                replies -= 1
            } else {
                problem = problem ?? "it listed a message to \"\(ask.to)\" that it did not send"
            }
        }
        if let other = sent.first { problem = problem ?? "it wrote to \"\(other.to)\" without listing it" }
        recordSends(sent, of: session, reply: false)
        return problem
    }

    /// Records messages without a usable answer next to them, so that no later session
    /// asks the same again.
    private func recordSends(_ sends: [Send], of session: Session, reply: Bool) {
        for send in sends where !send.failed {
            journal("sent to \(send.to), not listed in an answer: \(send.text)")
            guard !reply, !send.to.hasPrefix("uds:") else { continue }
            let finding = Self.finding(in: send, of: session.findings)
            _ = record(.init(key: finding?.key ?? "message", to: send.to, text: send.text), about: finding, of: session, own: true)
        }
    }

    /// The finding that a message names by its PID or device, or the only one of its receiver.
    private static func finding(in send: Send, of findings: [Finding]) -> Finding? {
        let words = Set(send.text.split { !$0.isLetter && !$0.isNumber && $0 != "-" }.map(String.init))
        let named = findings.first { finding in
            switch finding.target {
            case let .process(identity): words.contains(String(identity.pid))
            case let .simulator(device): words.contains(device.udid)
            case .jointRun, nil: false
            }
        }
        let owned = findings.filter { finding in
            if case let .session(session) = finding.owner { session.name == send.to } else { false }
        }
        return named ?? (owned.count == 1 ? owned[0] : nil)
    }

    /// Returns why it is not a new question.
    private func record(_ ask: StewardAnswer.Ask, about finding: Finding?, of session: Session, own: Bool) -> String? {
        if finding != nil, live!.decisions.contains(where: { $0.kind == .ask && $0.key == ask.key && $0.outcome == nil }) {
            journal("\(ask.key): a second question to \(ask.to) while the first is open")
            return "it sent a second question about \(ask.key) while the first is open"
        }
        add(StewardDecision(
            id: newID(now), date: now, key: ask.key, kind: .ask, to: ask.to, text: ask.text, finding: finding,
            snapshot: session.snapshot, wakeID: own ? session.wakeID : nil
        ))
        return nil
    }

    private func markReplied(_ peer: StewardEvent.Peer, _ now: Date) {
        guard let index = OutcomeRules.answered(live!.decisions, by: peer) else { return }
        live!.decisions[index].replied = live!.decisions[index].replied ?? now
        saveDecisions()
    }

    private func post(_ notify: StewardAnswer.Notify, of session: Session, own: Bool) {
        guard let finding = session.findings.first(where: { $0.key == notify.key }) else {
            live!.problem = "it told the user about \"\(notify.key)\", which is not in the snapshot"
            return
        }
        // Checked here too, whatever the model decided.
        let obstacle: String? = if live!.userRules.contains(where: { $0.subject == finding.subject }) { "the user wants it left alone" }
            else if finding.userKnows || Self.isSettled(finding, in: live!, limits, kind: .notify) { "the user knows already" }
            else if let target = finding.target, live!.input?.has(target) == false { "it is gone" }
            else { nil }
        if let obstacle {
            journal("\(notify.key): Heatwave dropped a notification (\(obstacle))")
            return
        }
        let decision = StewardDecision(
            id: newID(now), date: now, key: notify.key, kind: .notify, text: notify.text, finding: finding,
            snapshot: session.snapshot, wakeID: own ? session.wakeID : nil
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
            live!.userRules.append(UserRule(subject: finding.subject, key: finding.key, date: now))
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

    /// "Report Missed Problem" in the menu.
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
        guard live!.learning == nil, live!.limit == nil, now >= live!.status.nextLearning ?? .distantPast else { return }
        let since = live!.status.lastLearning ?? live!.status.since ?? now
        switch LearningRules.trigger(newCases: newUseCases, since: since, now: now, config: config) {
        case .none:
            break
        case .ready:
            // The first run waits for the button.
            if live!.status.lastLearning != nil { startGeneralization() }
        case .tooFew:
            guard live!.status.tooFewTold ?? .distantPast < now.addingTimeInterval(-config.generalizeDays * 86_400) else { break }
            live!.status.tooFewTold = now
            save(live!.status, "status.json")
            output(.post(StewardNotice(
                identifier: StewardNotice.tooFewCases, title: "Steward", text: tooFewText, action: nil, canLeaveAlone: false
            )))
        }
    }

    private var tooFewText: String {
        "Only \(newUseCases) use cases in \(Int(config.generalizeDays)) days. Either the Mac does not need the steward, or it misses problems."
    }

    /// The button "Generalize".
    public func generalize() {
        guard live != nil, live!.learning == nil, live!.limit == nil, newUseCases > 0 else { return }
        startGeneralization()
        publish()
    }

    private func startGeneralization() {
        let date = now
        learn(isGeneralization: true) { run in try await run.generalize(date: date) }
    }

    /// "Accept" on a scenario: it applies when the case set still passes.
    public func accept(rule id: String) {
        guard live != nil, live!.learning == nil, live!.limit == nil, let rule = live!.learned.pending.first(where: { $0.id == id }) else { return }
        learn(isGeneralization: false) { run in try await run.accept(rule) }
        publish()
    }

    private func learn(isGeneralization: Bool, _ work: @escaping @Sendable (inout LearningRun) async throws -> LearningRun.Result) {
        learningRuns += 1
        let id = learningRuns
        let start = LearningRun(
            store: store, runner: runner, config: config, current: live!.learned,
            budgetUSD: config.dailyCostLimitUSD - live!.status.cost(on: now)
        ) { [weak self] cost in await self?.spend(cost, onRun: id) }
        live!.learning = (id, Task { [weak self] in
            var run = start
            let result: Result<LearningRun.Result, any Error>
            do { result = .success(try await work(&run)) } catch { result = .failure(error) }
            await self?.learned(result, run: id, isGeneralization: isGeneralization)
        })
    }

    /// False for a run that `turnOff` cancelled, also when the steward is on again.
    private func isCurrent(run: Int) -> Bool { live?.learning?.run == run }

    private func spend(_ cost: Double, onRun run: Int) {
        guard isCurrent(run: run) else { return }
        spend(cost)
        publish()
    }

    private func learned(_ result: Result<LearningRun.Result, any Error>, run: Int, isGeneralization: Bool) {
        guard isCurrent(run: run) else { return }
        live!.learning = nil
        switch result {
        case let .success(result):
            for name in result.staleCases { removeCase(name) }
            live!.status.learningNote = result.note
            if let rules = result.rules { adopt(rules, note: result.note) }
            for line in result.journal { journal("learning: \(line)") }
            if isGeneralization {
                live!.status.lastLearning = now
                live!.status.nextLearning = nil
            }
        case let .failure(error):
            live!.status.learningNote = "The last learning run failed: \(error)"
            if isGeneralization { live!.status.nextLearning = now.addingTimeInterval(config.learningRetryHours * 3600) }
        }
        save(live!.status, "status.json")
        publish()
    }

    private func adopt(_ rules: LearnedRules, note: String) {
        var rules = rules
        rules.version = live!.learned.version + 1
        rules.date = now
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

    /// "Refuse" on a scenario, or "Roll Back" on a rule in force. A timing's id is its name.
    public func remove(rule id: String) {
        guard live != nil, live!.learning == nil else { return }
        var rules = live!.learned
        let gone = (rules.pending + rules.lessons + rules.scenarios).filter { $0.id == id }
        guard !gone.isEmpty || rules.timings[id] != nil else { return }
        rules.pending.removeAll { $0.id == id }
        rules.lessons.removeAll { $0.id == id }
        rules.scenarios.removeAll { $0.id == id }
        rules.refused += gone.map(\.text)
        if let timing = rules.timings.removeValue(forKey: id) { rules.refused.append(LearnedRules.text(timing: id, timing.value)) }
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
        do { try store.append(StewardStore.JournalLine(date: now, text: line), to: "journal.jsonl") } catch {
            log.error("journal: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func spend(_ cost: Double) {
        live!.status.spend(cost, on: now)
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
        let date = now
        state.activity = switch live.engine.phase {
        case .off: .starting
        case let .waiting(until): .waiting(until: date.addingTimeInterval((until - (latest?.time ?? until)).rounded()))
        case .paused: .paused(until: live.limit?.until ?? date)
        case .idle: live.session?.firstWake == true ? .starting : .idle
        case .busy: .thinking
        }
        // A fixed moment, not a value that moves with every sample.
        if case .waiting = state.activity, case let .waiting(old) = published?.activity,
           case let .waiting(new) = state.activity, abs(old.timeIntervalSince(new)) < 5 { state.activity = .waiting(until: old) }
        state.dryRun = config.dryRun
        state.lastGoodRun = live.status.lastGoodRun
        state.problem = live.limit?.reason ?? live.problem
        state.costTodayUSD = live.status.cost(on: date)
        state.uses = live.uses.filter { $0.isNotable(minMemoryMB: config.menuSessionMB) }
        state.questions = live.decisions.filter { $0.isOpenQuestion(now: date, questionMinutes: limits.questionMinutes) }
            .map { "\($0.key): \($0.to ?? "")" }
        state.told = live.decisions.filter { $0.kind == .notify && $0.outcome == nil }.map(Self.notice)
        state.newUseCases = newUseCases
        state.useCasesNeeded = Int(config.generalizeCases)
        if let since = live.status.lastLearning ?? live.status.since {
            let trigger = LearningRules.trigger(newCases: newUseCases, since: since, now: date, config: config)
            state.canGeneralize = live.status.lastLearning == nil && trigger == .ready
            state.tooFewCases = trigger == .tooFew ? tooFewText : nil
        }
        state.isLearning = live.learning != nil
        state.learningNote = live.status.learningNote
        state.pending = live.learned.pending
        state.learned = live.learned.lessons + live.learned.scenarios + live.learned.timings.sorted { $0.key < $1.key }.map {
            LearnedRules.Rule(id: $0.key, text: LearnedRules.text(timing: $0.key, $0.value.value), cases: $0.value.cases)
        }
        state.leftAlone = live.userRules
        return state
    }
}
