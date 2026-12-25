import Foundation

/// One decision of the steward and, later, what came of it. Heatwave sets the outcome
/// from facts; the steward's opinion does not count.
public struct StewardDecision: Codable, Sendable, Equatable, Identifiable {
    public enum Kind: String, Codable, Sendable {
        case ask, notify, missed
    }

    public enum Outcome: String, Codable, Sendable {
        case hit
        case falseAlarm = "false alarm"
        case unclear
        case missed
    }

    public var id: String
    public var date: Date
    public var key: String
    public var kind: Kind
    /// The session asked; nil for the user.
    public var to: String?
    public var text: String
    /// The finding as it was; nil for `missed`.
    public var finding: Finding?
    /// The whole snapshot the decision was made on.
    public var snapshot: String
    /// When the asked session wrote back.
    public var replied: Date?
    public var outcome: Outcome?
    public var reason: String?
    /// The commands of a proposed joint run that ran on their own.
    public var ranAlone: Set<ProcessIdentity> = []
    /// The wake that led to it; nil when a message of a session did.
    public var wakeID: String?
    /// The file of its use case, once written.
    public var useCase: String?
    public var useCaseDate: Date?
    /// The steward was already asked for the use case.
    public var useCaseAsked = false

    public init(
        id: String, date: Date, key: String, kind: Kind, to: String? = nil, text: String, finding: Finding?,
        snapshot: String, wakeID: String? = nil, outcome: Outcome? = nil, reason: String? = nil
    ) {
        self.id = id
        self.date = date
        self.key = key
        self.kind = kind
        self.to = to
        self.text = text
        self.finding = finding
        self.snapshot = snapshot
        self.wakeID = wakeID
        self.outcome = outcome
        self.reason = reason
    }

    /// A question that still waits for an answer.
    public func isOpenQuestion(now: Date, questionMinutes: Double) -> Bool {
        kind == .ask && outcome == nil && replied == nil && now.timeIntervalSince(date) < questionMinutes * 60
    }
}

public enum OutcomeRules {
    /// What the facts say about a decision without an outcome yet; nil: wait. What
    /// Heatwave did not see happen in time is `unclear`, never a success.
    public static func outcome(
        _ decision: StewardDecision, input: FactInput, questionMinutes: Double, outcomeHours: Double
    ) -> (StewardDecision.Outcome, reason: String)? {
        guard decision.outcome == nil else { return nil }
        if let boot = input.bootDate, boot > decision.date { return (.unclear, "the Mac restarted") }
        let age = input.now.timeIntervalSince(decision.date)
        let isLate = age >= outcomeHours * 3600
        let questionIsOver = age >= questionMinutes * 60
        func released(_ reason: String) -> (StewardDecision.Outcome, reason: String) {
            isLate ? (.unclear, "\(reason), but Heatwave does not know when") : (.hit, reason)
        }
        switch decision.finding?.target {
        case let .process(identity):
            if !input.has(identity) { return released("the process ended") }
        case let .simulator(device):
            if !input.has(.simulator(device)) { return released("the simulator was shut down") }
            if questionIsOver, let last = input.simulatorUses[device.udid]?.lastUse, last > decision.date {
                return (.falseAlarm, "the simulator was used again at \(FindingRules.clock(last, now: input.now))")
            }
        case let .jointRun(first, second):
            let left = [first, second].filter { !input.has($0) && !decision.ranAlone.contains($0) }
            if left.count == 1 {
                if decision.replied != nil { return released("one run did the work of both") }
                if questionIsOver { return (.unclear, "one of the two runs is gone, but nobody answered") }
            }
            return isLate ? (.unclear, "no joint run was seen") : nil
        case nil:
            return isLate ? (.unclear, "nothing to measure") : nil
        }
        if questionIsOver, decision.kind == .ask, decision.replied != nil {
            return (.falseAlarm, "the owner answered and kept it")
        }
        return isLate ? (.unclear, "nothing changed in \(Int(outcomeHours)) h") : nil
    }

    /// Commands of a proposed joint run that hold a slot of the queue now.
    static func runningAlone(_ decision: StewardDecision, input: FactInput) -> Set<ProcessIdentity> {
        guard case let .jointRun(first, second) = decision.finding?.target else { return [] }
        return Set([first, second]).intersection(input.queues.flatMap(\.running).compactMap(\.process))
    }

    /// The question that a message of a session answers. With several open ones only the
    /// session knows which, so none is.
    static func answered(_ decisions: [StewardDecision], by peer: StewardEvent.Peer) -> Int? {
        let open = decisions.indices.filter { index in
            let decision = decisions[index]
            guard decision.kind == .ask, decision.outcome == nil else { return false }
            if case let .session(session) = decision.finding?.owner, let pid = session.pid, pid == peer.pid { return true }
            return decision.to == peer.name
        }
        return open.count == 1 ? open[0] : nil
    }
}

/// How much the steward may do in an hour and spend in a day.
public enum UsageLimits {
    public struct Reached: Sendable, Equatable {
        public var reason: String
        public var until: Date
    }

    public static func reached(_ status: StewardStore.Status, config: Config.Steward, now: Date, calendar: Calendar = .current) -> Reached? {
        func hourly(_ times: [Date], _ limit: Double, _ what: String) -> Reached? {
            let recent = times.filter { now.timeIntervalSince($0) < 3600 }.sorted()
            guard recent.count >= Int(limit) else { return nil }
            return Reached(
                reason: "\(recent.count) \(what) in an hour, the limit is \(Int(limit))",
                until: recent[recent.count - Int(limit)].addingTimeInterval(3600)
            )
        }
        if status.cost(on: now, calendar) >= config.dailyCostLimitUSD {
            return Reached(
                reason: String(format: "$%.2f spent today, the limit is $%.2f", status.cost(on: now, calendar), config.dailyCostLimitUSD),
                until: calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now))!
            )
        }
        return hourly(status.messages, config.maxMessagesPerHour, "messages to sessions")
            ?? hourly(status.peerTurns, config.maxPeerTurnsPerHour, "turns started by sessions")
    }
}

/// Notices a long shortage in which the steward did nothing.
public struct ShortageWatch: Sendable, Equatable {
    private var since: Date?
    private var recorded = false

    public init() {}

    /// True once per shortage. `lastAction`: the latest ask or notification.
    public mutating func update(shortage: Bool, now: Date, lastAction: Date?, missedMinutes: Double) -> Bool {
        guard shortage else {
            since = nil
            recorded = false
            return false
        }
        let start = since ?? now
        since = start
        guard !recorded, now.timeIntervalSince(start) >= missedMinutes * 60 else { return false }
        if let lastAction, lastAction >= start { return false }
        recorded = true
        return true
    }
}

/// "Leave it alone", set by the user with the button of a notification.
public struct UserRule: Codable, Sendable, Equatable, Identifiable {
    public var subject: String
    public var key: String
    public var date: Date
    public var id: String { subject }

    public init(subject: String, key: String, date: Date) {
        self.subject = subject
        self.key = key
        self.date = date
    }

    public var text: String { "Leave \(FindingRules.clean(subject)) alone." }
}

/// Everything one wake did, for the record.
public struct WakeRecord: Codable, Sendable, Equatable {
    public var date: Date
    /// "timer", "problem", "outcome", "message".
    public var reason: String
    public var snapshot: String?
    /// The peer message that started the turn.
    public var message: String?
    public var answer: String
    public var error: String?
    public var contextTokens: Int
    public var costUSD: Double
}

/// The steward's files, in `~/Library/Application Support/Heatwave/steward/`:
/// `wakes.jsonl`, `journal.jsonl`, `decisions.json`, `user-rules.json`, `commands.json`,
/// `status.json`, `use-cases/*.md`, `cases/*.json`, `rules/NNNN.json`.
public struct StewardStore: Sendable {
    public let directory: URL

    public static var defaultDirectory: URL {
        URL.applicationSupportDirectory.appending(components: "Heatwave", "steward")
    }

    public init(directory: URL = StewardStore.defaultDirectory) {
        self.directory = directory
    }

    public struct JournalLine: Codable, Sendable, Equatable {
        public var date: Date
        public var text: String
    }

    /// Numbers for the menu that must survive a restart.
    public struct Status: Codable, Sendable, Equatable {
        public var lastGoodRun: Date?
        /// Cost per day, "2026-12-25".
        public var costByDay: [String: Double] = [:]
        /// When the steward first ran.
        public var since: Date?
        /// The last generalization that finished.
        public var lastLearning: Date?
        /// After a failure: not again before this.
        public var nextLearning: Date?
        public var learningNote: String?
        /// The user was told about a period with too few use cases.
        public var tooFewTold: Date?
        /// Messages to sessions, and turns their messages started, in the last hour.
        public var messages: [Date] = []
        public var peerTurns: [Date] = []
        /// When critical pressure last reopened settled findings.
        public var keysReopened: Date?
        public init() {}

        public func cost(on date: Date, _ calendar: Calendar = .current) -> Double {
            costByDay[StewardStore.day(date, calendar)] ?? 0
        }

        public mutating func spend(_ cost: Double, on date: Date, _ calendar: Calendar = .current) {
            costByDay[StewardStore.day(date, calendar), default: 0] += cost
        }

        mutating func count(_ path: WritableKeyPath<Status, [Date]>, _ date: Date) {
            self[keyPath: path].removeAll { date.timeIntervalSince($0) >= 3600 }
            self[keyPath: path].append(date)
        }
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    public func url(_ name: String) -> URL { directory.appending(path: name) }

    public func prepare() throws {
        // Snapshots hold names of projects and command lines: for this user only.
        for folder in ["", "use-cases", "rules", "cases", "work"] {
            try FileManager.default.createDirectory(
                at: url(folder), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
            )
        }
    }

    public func read<Value: Decodable>(_ type: Value.Type, _ name: String) -> Value? {
        (try? Data(contentsOf: url(name))).flatMap { try? Self.decoder.decode(type, from: $0) }
    }

    public func write(_ value: some Encodable, _ name: String) throws {
        try Self.encoder.encode(value).write(to: url(name), options: .atomic)
    }

    static let sizeLimit = 20_000_000

    /// Adds a line; a file above `sizeLimit` first becomes `<name>.old`.
    public func append(_ value: some Encodable, to name: String) throws {
        let line = try Self.encoder.encode(value) + Data("\n".utf8)
        if let size = try? url(name).resourceValues(forKeys: [.fileSizeKey]).fileSize, size > Self.sizeLimit {
            try? FileManager.default.removeItem(at: url(name + ".old"))
            try FileManager.default.moveItem(at: url(name), to: url(name + ".old"))
        }
        if let file = try? FileHandle(forWritingTo: url(name)) {
            defer { try? file.close() }
            try file.seekToEnd()
            try file.write(contentsOf: line)
        } else {
            try line.write(to: url(name), options: .atomic)
        }
    }

    /// Lines that do not parse are skipped.
    public func lines<Value: Decodable>(_ type: Value.Type, _ name: String) -> [Value] {
        ((try? Data(contentsOf: url(name))) ?? Data()).split(separator: UInt8(ascii: "\n")).compactMap {
            try? Self.decoder.decode(type, from: Data($0))
        }
    }

    /// The journal of the last hours, the newest `limit` lines, as the snapshot shows it.
    public func journal(now: Date, hours: Double, limit: Int) -> [String] {
        lines(JournalLine.self, "journal.jsonl").filter { now.timeIntervalSince($0.date) <= hours * 3600 }.suffix(limit)
            .map { "\(FindingRules.clock($0.date, now: now)) \($0.text)" }
    }

    /// Files of a folder by name, oldest name first.
    public func files(in folder: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: url(folder).path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
    }

    /// The newest version of the learned rules.
    public func learnedRules() -> LearnedRules {
        files(in: "rules").last.flatMap { read(LearnedRules.self, "rules/\($0)") } ?? LearnedRules()
    }

    public func save(_ rules: LearnedRules) throws {
        try write(rules, "rules/\(String(format: "%04d", rules.version)).json")
    }

    /// The day of the user, not of UTC.
    static func day(_ date: Date, _ calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year!, parts.month!, parts.day!)
    }
}
