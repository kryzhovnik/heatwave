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
    /// Rules and timings the user took back or refused; they are not taken again.
    public var refused: [String] = []

    public init() {}

    public var isEmpty: Bool { timings.isEmpty && lessons.isEmpty && scenarios.isEmpty }

    /// The config with the learned timings.
    public func apply(to config: Config.Steward) -> Config.Steward {
        var config = config
        for timing in Config.Steward.timings {
            if let learned = timings[timing.name] { config[keyPath: timing.path] = learned.value }
        }
        return config
    }

    /// "idle_minutes = 60": in the menu, and in `refused` after a roll back.
    static func text(timing name: String, _ value: Double) -> String { "\(name) = \(number(value))" }

    private static func number(_ value: Double) -> String {
        value.formatted(.number.grouping(.never).locale(Locale(identifier: "en_US_POSIX")))
    }

    static let marker = "<!-- learned -->"

    /// The system prompt: the shipped instructions with the numbers in force and with the
    /// learned part at its place. Authority, trust and message style stand before and
    /// after it and stay in force.
    public func instructions(shipped: String, config: Config.Steward) -> String {
        let config = apply(to: config)
        var text = shipped
        for timing in Config.Steward.timings {
            text = text.replacingOccurrences(of: "{{\(timing.name)}}", with: Self.number(config[keyPath: timing.path]))
        }
        let rules = lessons + scenarios
        guard !rules.isEmpty else { return text.replacingOccurrences(of: Self.marker + "\n\n", with: "") }
        let lines = [
            "## Learned on this Mac", "",
            "These come from earlier cases. They refine \"Decide\"; they do not change what you may do, what to trust or how you write.", "",
        ] + rules.map { "- \($0.text)" }
        return text.replacingOccurrences(of: Self.marker, with: lines.joined(separator: "\n"))
    }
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
    static let minimumCases = 3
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
        let minimum = max(minimumCases, Int(config.generalizeMinCases))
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
            let text = LearnedRules.text(timing: timing.name, timing.value)
            guard !rules.refused.contains(text) else {
                notes.append("ignored the timing \(text): the user took it back")
                continue
            }
            guard rules.timings[timing.name]?.value != timing.value else { continue }
            rules.timings[timing.name] = .init(value: timing.value, cases: timing.cases)
            notes.append("\(text) from now on")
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

    /// The newest use cases, and those the current rules came from: a rule must not lose
    /// its evidence. `names` are sorted by date.
    static func selected(_ names: [String], rules: LearnedRules, limit: Int) -> [String] {
        let cited = Set((rules.lessons + rules.scenarios + rules.pending).flatMap(\.cases) + rules.timings.values.flatMap(\.cases))
        let newest = Set(names.suffix(limit))
        return names.filter { newest.contains($0) || cited.contains($0) }
    }

    static func question(cases: [(name: String, text: String)], rules: LearnedRules, config: Config.Steward) -> String {
        let current = rules.apply(to: config)
        var lines = ["Timings (now, bounds):"]
        for timing in Config.Steward.timings {
            guard let bounds = config.timingBounds[timing.name] else { continue }
            lines.append("- \(timing.name): \(current[keyPath: timing.path]), \(bounds[0]) to \(bounds[1])")
        }
        lines.append("\nCurrent rules:")
        let inForce = rules.lessons.map { "- \($0.id) (lesson): \($0.text)" } + rules.scenarios.map { "- \($0.id) (scenario): \($0.text)" }
        lines += inForce.isEmpty ? ["none"] : inForce
        if !rules.refused.isEmpty {
            lines += ["\nRefused or taken back by the user. Do not propose these or nearly the same again:"] + rules.refused.map { "- \($0)" }
        }
        lines.append("\nUse cases:")
        lines += cases.map { "\n<case id=\"\($0.name)\">\n\($0.text)</case>" }
        return lines.joined(separator: "\n")
    }

    static func parse(_ text: String) throws -> LearningProposal {
        do { return try StewardAnswer.decode(LearningProposal.self, from: text) } catch {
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

    /// Gives every case to `ask`, which must have no tools, and returns the failures by
    /// name. An error of `ask` ends the run: it says nothing about the case.
    public static func check(
        _ cases: [StewardCase], report: (String, String?) -> Void = { _, _ in }, ask: (String) async throws -> String
    ) async throws -> [String: String] {
        var failures: [String: String] = [:]
        // One at a time: a session takes about 150 MB.
        for entry in cases {
            let failure = entry.mismatch(try await ask(dryRun + entry.snapshot))
            failures[entry.name] = failure
            report(entry.name, failure)
        }
        return failures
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
