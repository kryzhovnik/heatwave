import Foundation

/// One generalization, or one scenario that the user accepted, with the check on the case
/// set. It works on copies and only returns what to change: the steward may be off, or on
/// again, before the run ends.
struct LearningRun: Sendable {
    struct Result: Sendable {
        /// Nil: a case failed, so the current rules stay.
        var rules: LearnedRules?
        var note: String
        var journal: [String] = []
        /// Local cases that the current rules fail too.
        var staleCases: [String] = []
    }

    let store: StewardStore
    let runner: any StewardRunner
    let config: Config.Steward
    let current: LearnedRules
    var budgetUSD: Double
    let spent: @Sendable (Double) async -> Void

    mutating func generalize(date: Date) async throws -> Result {
        let names = store.files(in: "use-cases").map { String($0.dropLast(3)) }
        let cases = LearningRules.selected(names, rules: current, limit: Int(config.generalizeMaxCases)).compactMap { name in
            (try? String(contentsOf: store.url("use-cases/\(name).md"), encoding: .utf8)).map { (name: name, text: $0) }
        }
        let prompt = store.url("generalize.md")
        try StewardResources.generalize().write(to: prompt, atomically: true, encoding: .utf8)
        let answer = try await ask(
            LearningRules.question(cases: cases, rules: current, config: config),
            model: config.generalizeModel, instructions: prompt, timeout: config.turnTimeoutSeconds * 2
        )
        var (rules, notes) = LearningRules.merge(
            try LearningRules.parse(answer), into: current, knownCases: Set(cases.map(\.name)),
            peerMessages: store.lines(WakeRecord.self, "wakes.jsonl").compactMap(\.message), config: config, date: date
        )
        var stale: [String] = []
        if (rules.timings, rules.lessons, rules.scenarios) != (current.timings, current.lessons, current.scenarios) {
            let check = try await check(rules)
            stale = check.stale
            if let failure = check.failure {
                notes.append("not applied, a case failed: \(failure)")
                (rules.timings, rules.lessons, rules.scenarios) = (current.timings, current.lessons, current.scenarios)
            }
        }
        return Result(
            rules: rules, note: notes.isEmpty ? "no pattern in \(cases.count) use cases" : notes.joined(separator: "; "),
            journal: notes, staleCases: stale
        )
    }

    mutating func accept(_ rule: LearnedRules.Rule) async throws -> Result {
        var rules = current
        rules.pending.removeAll { $0.id == rule.id }
        rules.scenarios.append(rule)
        let check = try await check(rules)
        let note = check.failure.map { "\(rule.id) was not applied, a case failed: \($0)" } ?? "accepted \(rule.id)"
        return Result(rules: check.failure == nil ? rules : nil, note: note, journal: [note], staleCases: check.stale)
    }

    private mutating func check(_ rules: LearnedRules) async throws -> (failure: String?, stale: [String]) {
        let local = store.files(in: "cases").compactMap { store.read(StewardCase.self, "cases/\($0)") }
        var failures = try await self.failures(of: StewardResources.cases() + local, with: rules, file: "candidate.md")
        // A case from this Mac that the current rules fail too says nothing about the change.
        let doubtful = local.filter { failures[$0.name] != nil }
        let stale = try await self.failures(of: doubtful, with: current, file: "current.md").keys
        for name in stale { failures[name] = nil }
        return (failures.min { $0.key < $1.key }.map { "\($0.key): \($0.value)" }, stale.sorted())
    }

    private mutating func failures(of cases: [StewardCase], with rules: LearnedRules, file: String) async throws -> [String: String] {
        let instructions = store.url(file)
        try rules.instructions(shipped: StewardResources.instructions(), config: config).write(to: instructions, atomically: true, encoding: .utf8)
        var run = self
        defer { self = run }
        return try await StewardCase.check(cases) { snapshot in
            try await run.ask(snapshot, model: config.model, instructions: instructions, timeout: config.turnTimeoutSeconds)
        }
    }

    private mutating func ask(_ text: String, model: String, instructions: URL, timeout: Double) async throws -> String {
        try Task.checkCancellation()
        guard budgetUSD > 0 else { throw StewardFailure("the daily cost limit is reached") }
        let launch = StewardLaunch.question(
            executable: try ProgramFinder.claude(config.claudePath), model: model, instructions: instructions.path,
            budgetUSD: budgetUSD, directory: store.url("work").path
        )
        let answer = try await runner.ask(launch, text: text, timeout: timeout)
        budgetUSD -= answer.costUSD
        await spent(answer.costUSD)
        try Task.checkCancellation()
        return answer.text
    }
}
