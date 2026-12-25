import Foundation
import HeatwaveCore

/// `--facts [SECONDS]`: watches for a while, then prints what the steward would read.
func printFacts() -> Never {
    let arguments = CommandLine.arguments
    let index = arguments.firstIndex(of: "--facts")!
    let seconds = index + 1 < arguments.count ? Double(arguments[index + 1]) ?? 5 : 5
    let config = Config.default.steward
    let updates = Updates()
    let source = SystemSimulatorLogSource()
    source.start { updates.append($0) }
    var facts = FactCollector()
    var collector = SnapshotCollector()
    let end = Date().addingTimeInterval(seconds)
    var snapshot = collector.tick()
    while true {
        facts.observe(snapshot, ignoring: [], userID: getuid())
        for update in updates.take() { facts.record(update) }
        if Date() >= end { break }
        Thread.sleep(forTimeInterval: 2)
        snapshot = collector.tick()
    }
    let input = facts.gather(snapshot, problems: [], config: config, userID: getuid())
    let findings = FindingRules.evaluate(input, limits: FindingLimits(config))
    let uses = SessionUse.all(input, findings: findings)
    print(SnapshotText.render(
        wake: "probe", input: input, findings: findings, uses: uses, open: [], rules: [], journal: []
    ))
    exit(0)
}

/// What the log follower delivered on its queue.
final class Updates: @unchecked Sendable {
    private let lock = NSLock()
    private var updates: [SimulatorLogUpdate] = []

    func append(_ update: SimulatorLogUpdate) { lock.withLock { updates.append(update) } }
    func take() -> [SimulatorLogUpdate] { lock.withLock { defer { updates = [] }; return updates } }
}

/// `--steward-cases [MODEL]`: the check that every learned rule must pass, on the
/// shipped instructions.
func runStewardCases() async -> Never {
    let arguments = CommandLine.arguments
    let index = arguments.firstIndex(of: "--steward-cases")!
    let model = index + 1 < arguments.count ? arguments[index + 1] : Config.default.steward.model
    let directory = FileManager.default.temporaryDirectory.appending(path: "steward-cases-\(getpid())")
    do {
        try FileManager.default.createDirectory(at: directory.appending(path: "work"), withIntermediateDirectories: true)
        let instructions = directory.appending(path: "instructions.md")
        let config = Config.default.steward
        try LearnedRules().instructions(shipped: StewardResources.instructions(), config: config).write(to: instructions, atomically: true, encoding: .utf8)
        let launch = StewardLaunch.question(
            executable: try ProgramFinder.claude(nil), model: model, instructions: instructions.path, budgetUSD: 0.5,
            directory: directory.appending(path: "work").path
        )
        var cost = 0.0
        let failures = try await StewardCase.check(try StewardResources.cases()) { name, failure in
            print("\(failure == nil ? "ok  " : "FAIL") \(name)\(failure.map { ": \($0)" } ?? "")")
        } ask: { snapshot in
            let answer = try await SystemStewardRunner().ask(launch, text: snapshot, timeout: config.turnTimeoutSeconds)
            cost += answer.costUSD
            if let notify = try? StewardAnswer.parse(answer.text).notify { print("     tells: \(notify.text)") }
            return answer.text
        }
        try? FileManager.default.removeItem(at: directory)
        print(String(format: "%d failed, $%.3f", failures.count, cost))
        exit(failures.isEmpty ? 0 : 1)
    } catch {
        fail("\(error)")
    }
}
