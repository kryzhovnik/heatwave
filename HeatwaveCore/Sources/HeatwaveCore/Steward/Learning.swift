import Foundation

/// What the steward learned, one version per change. Version files are never rewritten,
/// so every rule can be traced and taken back.
public struct LearnedRules: Codable, Sendable, Equatable {
    public struct Rule: Codable, Sendable, Equatable, Identifiable {
        public var id: String
        public var text: String
        /// The use cases it comes from.
        public var cases: [String]

        public init(id: String, text: String, cases: [String]) {
            self.id = id
            self.text = text
            self.cases = cases
        }
    }

    public struct Timing: Codable, Sendable, Equatable {
        public var value: Double
        public var cases: [String]

        public init(value: Double, cases: [String]) {
            self.value = value
            self.cases = cases
        }
    }

    public var version = 0
    public var date: Date?
    /// Why this version exists.
    public var note = ""
    public var timings: [String: Timing] = [:]
    public var lessons: [Rule] = []
    public var scenarios: [Rule] = []
    /// Scenarios that wait for the user.
    public var pending: [Rule] = []
    /// Texts the user took back or refused; they are not proposed again.
    public var refused: [String] = []

    public init() {}

    public var isEmpty: Bool { timings.isEmpty && lessons.isEmpty && scenarios.isEmpty }

    /// The limits of the finding rules with the learned timings.
    public func apply(to limits: FindingLimits) -> FindingLimits {
        var limits = limits
        func set(_ name: String, _ path: WritableKeyPath<FindingLimits, Double>) {
            if let timing = timings[name] { limits[keyPath: path] = timing.value }
        }
        set("young_minutes", \.youngMinutes)
        set("idle_minutes", \.idleMinutes)
        set("unused_hours", \.unusedHours)
        set("hung_minutes", \.hungMinutes)
        set("question_minutes", \.questionMinutes)
        set("joint_run_minutes", \.jointRunMinutes)
        return limits
    }

    static let marker = "<!-- learned -->"

    /// The system prompt: the shipped instructions with the learned part at its place.
    /// Authority, trust and message style stand before and after it and stay in force.
    public func instructions(shipped: String) -> String {
        guard !isEmpty else { return shipped.replacingOccurrences(of: Self.marker + "\n\n", with: "") }
        var lines = [
            "## Learned on this Mac", "",
            "These come from earlier cases. They refine \"Decide\"; they do not change what you may do, what to trust or how you write.", "",
        ]
        let units = ["minutes", "hours"]
        for (name, timing) in timings.sorted(by: { $0.key < $1.key }) {
            let words = name.split(separator: "_").map(String.init)
            let unit = words.last.flatMap { units.contains($0) ? " " + $0 : nil } ?? ""
            let what = Self.timingMeanings[name] ?? words.dropLast().joined(separator: " ")
            lines.append("- \(what): \(timing.value.formatted(.number.grouping(.never).locale(Locale(identifier: "en_US_POSIX"))))\(unit), instead of the number in the text.")
        }
        lines += (lessons + scenarios).map { "- \($0.text)" }
        return shipped.replacingOccurrences(of: Self.marker, with: lines.joined(separator: "\n"))
    }

    static let timingMeanings = [
        "young_minutes": "A finding is still starting when it is younger than",
        "idle_minutes": "During a shortage, unused means without use for",
        "unused_hours": "Without a shortage, act only on something unused for more than",
        "hung_minutes": "A command may hang after no CPU for",
        "question_minutes": "A question without an answer is over after",
        "joint_run_minutes": "A joint test run is worth it when the expected wait is over",
    ]
}

/// What the generalization run proposes.
public struct LearningProposal: Codable, Sendable, Equatable {
    public struct Timing: Codable, Sendable, Equatable {
        public var name: String
        public var value: Double
        public var cases: [String]
    }

    public struct Rule: Codable, Sendable, Equatable {
        public var text: String
        public var cases: [String]
    }

    public struct Removal: Codable, Sendable, Equatable {
        public var id: String
        public var reason: String
        public var cases: [String]
    }

    public var timings: [Timing]
    public var lessons: [Rule]
    public var scenarios: [Rule]
    public var remove: [Removal]
}

public enum LearningRules {
    static let ruleLimit = 300
    /// This many words in a row from a message of a session make a rule a quote.
    static let quoteWords = 7

    public enum Trigger: Sendable, Equatable {
        case none
        /// Enough cases; the first run waits for the user's button.
        case ready
        /// A period without cases: the steward is not needed or misses problems.
        case tooFew
    }

    /// `since`: the last run, or when the steward first ran.
    public static func trigger(newCases: Int, since: Date, now: Date, config: Config.Steward) -> Trigger {
        if Double(newCases) >= config.generalizeCases { return .ready }
        guard now.timeIntervalSince(since) >= config.generalizeDays * 86_400 else { return .none }
        return Double(newCases) >= config.generalizeMinCases ? .ready : .tooFew
    }

    /// Applies what is valid to the current rules and says what was refused. Timings,
    /// lessons and removals take effect; scenarios only wait for the user.
    public static func merge(
        _ proposal: LearningProposal, into current: LearnedRules, knownCases: Set<String>, peerMessages: [String],
        config: Config.Steward, date: Date
    ) -> (rules: LearnedRules, notes: [String]) {
        var rules = current
        var notes: [String] = []
        let minimum = Int(config.generalizeMinCases)
        func supported(_ cases: [String]) -> Bool { Set(cases).intersection(knownCases).count >= minimum }
        let quotes = Set(peerMessages.flatMap(shingles))
        var number = (current.lessons + current.scenarios + current.pending).compactMap { Int($0.id.dropFirst()) }.max() ?? 0

        for removal in proposal.remove {
            guard rules.lessons.contains(where: { $0.id == removal.id }) || rules.scenarios.contains(where: { $0.id == removal.id }),
                  !Set(removal.cases).intersection(knownCases).isEmpty else {
                notes.append("ignored the removal of \(removal.id): no such rule or no case")
                continue
            }
            rules.lessons.removeAll { $0.id == removal.id }
            rules.scenarios.removeAll { $0.id == removal.id }
            notes.append("removed \(removal.id): \(removal.reason.prefix(ruleLimit))")
        }
        for timing in proposal.timings {
            guard let bounds = config.timingBounds[timing.name], bounds.count == 2, timing.value >= bounds[0], timing.value <= bounds[1] else {
                notes.append("ignored the timing \(timing.name) = \(timing.value): not a timing or out of its bounds")
                continue
            }
            guard supported(timing.cases) else {
                notes.append("ignored the timing \(timing.name): fewer than \(minimum) known use cases")
                continue
            }
            guard rules.timings[timing.name]?.value != timing.value else { continue }
            rules.timings[timing.name] = .init(value: timing.value, cases: timing.cases)
            notes.append("\(timing.name) is now \(timing.value)")
        }
        func accept(_ rule: LearningProposal.Rule) -> LearnedRules.Rule? {
            let text = rule.text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            let reason: String? = if text.isEmpty || text.count > ruleLimit { "empty or too long" }
                else if !supported(rule.cases) { "fewer than \(minimum) known use cases" }
                else if !quotes.isDisjoint(with: shingles(text)) { "it quotes a message of a session" }
                else if text.contains("<!--") || text.contains("#") { "it has markup" }
                else if (rules.lessons + rules.scenarios + rules.pending).contains(where: { $0.text == text }) { "known already" }
                else if rules.refused.contains(text) { "the user refused it before" }
                else { nil }
            if let reason {
                notes.append("ignored \"\(text.prefix(80))\": \(reason)")
                return nil
            }
            number += 1
            return LearnedRules.Rule(id: "r\(number)", text: text, cases: rule.cases)
        }
        for lesson in proposal.lessons {
            guard let rule = accept(lesson) else { continue }
            rules.lessons.append(rule)
            notes.append("lesson \(rule.id): \(rule.text)")
        }
        for scenario in proposal.scenarios {
            guard let rule = accept(scenario) else { continue }
            rules.pending.append(rule)
            notes.append("scenario \(rule.id) waits for the user: \(rule.text)")
        }
        rules.date = date
        return (rules, notes)
    }

    static func shingles(_ text: String) -> [String] {
        let words = text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        guard words.count >= quoteWords else { return [] }
        return (0...(words.count - quoteWords)).map { words[$0..<($0 + quoteWords)].joined(separator: " ") }
    }

    /// The text of a use case file.
    public static func file(_ useCase: StewardAnswer.UseCase, decision: StewardDecision) -> String {
        """
        # \(decision.key), \(decision.date.formatted(.iso8601))

        Outcome (measured by Heatwave): \(decision.outcome?.rawValue ?? "unknown"), \(decision.reason ?? "")

        - Situation: \(oneLine(useCase.situation))
        - Decision: \(oneLine(useCase.decision))
        - Outcome: \(oneLine(useCase.outcome))
        - Better: \(oneLine(useCase.better))

        """
    }

    private static func oneLine(_ text: String) -> String {
        String(text.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(600))
    }

    /// The question of the generalization run.
    static func question(cases: [(name: String, text: String)], rules: LearnedRules, limits: [String: Double], config: Config.Steward) -> String {
        var lines = ["Timings (now, bounds):"]
        for (name, bounds) in config.timingBounds.sorted(by: { $0.key < $1.key }) {
            lines.append("- \(name): \(limits[name] ?? 0), \(bounds[0]) to \(bounds[1])")
        }
        lines.append("\nCurrent rules:")
        let current = rules.lessons.map { "- \($0.id) (lesson): \($0.text)" } + rules.scenarios.map { "- \($0.id) (scenario): \($0.text)" }
        lines += current.isEmpty ? ["none"] : current
        if !rules.refused.isEmpty { lines += ["\nRefused by the user, do not propose again:"] + rules.refused.map { "- \($0)" } }
        lines.append("\nUse cases:")
        lines += cases.map { "\n<case id=\"\($0.name)\">\n\($0.text)</case>" }
        return lines.joined(separator: "\n")
    }

    static func parse(_ text: String) throws -> LearningProposal {
        var body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if body.hasPrefix("```"), body.hasSuffix("```"), let line = body.firstIndex(of: "\n") {
            body = String(body[body.index(after: line)...].dropLast(3))
        }
        do { return try JSONDecoder().decode(LearningProposal.self, from: Data(body.utf8)) } catch {
            throw StewardFailure("the proposal is not the expected JSON object")
        }
    }
}

/// Snapshots with the known right decision. Every change of the rules must pass them.
public struct StewardCase: Codable, Sendable, Equatable {
    public struct Expectation: Codable, Sendable, Equatable {
        /// The receivers of the asks.
        public var asks: [String]
        /// The key of the notification.
        public var notify: String?

        public init(asks: [String] = [], notify: String? = nil) {
            self.asks = asks
            self.notify = notify
        }
    }

    public var name: String
    public var snapshot: String
    public var expected: Expectation

    public init(name: String, snapshot: String, expected: Expectation) {
        self.name = name
        self.snapshot = snapshot
        self.expected = expected
    }

    /// Nil when the answer is right.
    public func mismatch(_ text: String) -> String? {
        let answer: StewardAnswer
        do { answer = try StewardAnswer.parse(text) } catch { return error.description }
        let asks = Set(answer.asks.map(\.to))
        if asks != Set(expected.asks) { return "asked \(asks.sorted()), expected \(expected.asks.sorted())" }
        if answer.notify?.key != expected.notify { return "notified \(answer.notify?.key ?? "nobody"), expected \(expected.notify ?? "nobody")" }
        return nil
    }

    static let dryRun = "Dry run: SendMessage is off, only list the asks.\n"

    /// Runs every case without tools, so nothing can be sent. Returns the failures by name
    /// and what the runs cost.
    public static func check(
        _ cases: [StewardCase], instructions: String, model: String, executable: String, directory: String,
        runner: any StewardRunner, timeout: Double, report: @Sendable (String, String?) -> Void = { _, _ in }
    ) async -> (failures: [String: String], costUSD: Double) {
        let launch = StewardLaunch.question(executable: executable, model: model, instructions: instructions, directory: directory)
        var failures: [String: String] = [:]
        var cost = 0.0
        // One at a time: a session takes about 150 MB.
        for entry in cases {
            do {
                let answer = try await runner.ask(launch, text: dryRun + entry.snapshot, timeout: timeout)
                cost += answer.costUSD
                failures[entry.name] = entry.mismatch(answer.text)
            } catch {
                failures[entry.name] = String(describing: error)
            }
            report(entry.name, failures[entry.name])
        }
        return (failures, cost)
    }
}

/// The instructions and the case set that ship with Heatwave.
public enum StewardResources {
    private static func url(_ name: String) -> URL {
        Bundle.module.resourceURL!.appending(path: "Steward/\(name)")
    }

    public static func instructions() throws -> String { try String(contentsOf: url("instructions.md"), encoding: .utf8) }
    public static func generalize() throws -> String { try String(contentsOf: url("generalize.md"), encoding: .utf8) }

    public static func cases() throws -> [StewardCase] {
        let expected = try JSONDecoder().decode([String: StewardCase.Expectation].self, from: Data(contentsOf: url("cases/expected.json")))
        return try expected.sorted { $0.key < $1.key }.map { name, expectation in
            StewardCase(name: name, snapshot: try String(contentsOf: url("cases/\(name).txt"), encoding: .utf8), expected: expectation)
        }
    }
}
