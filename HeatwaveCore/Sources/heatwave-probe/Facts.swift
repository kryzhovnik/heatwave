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
