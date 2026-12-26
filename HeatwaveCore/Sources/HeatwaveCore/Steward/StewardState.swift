import Foundation

/// What the menu shows about the steward.
public struct StewardState: Sendable, Equatable {
    public enum Activity: Sendable, Equatable {
        case off, starting, idle, thinking
        /// After a failure, until this time.
        case waiting(until: Date)
        /// At a limit, until this time.
        case paused(until: Date)
    }

    public var activity: Activity = .off
    public var dryRun = false
    public var lastGoodRun: Date?
    /// Why the steward does not work, or what was wrong with its last turn.
    public var problem: String?
    public var costTodayUSD = 0.0
    /// Only the sessions worth a row in the menu; the steward reads all of them.
    public var uses: [SessionUse] = []
    /// Questions without an answer.
    public var questions: [String] = []
    /// What it told the user and what is not settled yet: a notification is easy to miss.
    public var told: [StewardNotice] = []
    /// Use cases since the last generalization, and how many start the next one.
    public var newUseCases = 0
    public var useCasesNeeded = 0
    /// The first generalization waits for the button.
    public var canGeneralize = false
    public var isLearning = false
    public var learningNote: String?
    public var tooFewCases: String?
    public var pending: [LearnedRules.Rule] = []
    /// Lessons, accepted scenarios and timings.
    public var learned: [LearnedRules.Rule] = []
    public var leftAlone: [UserRule] = []

    public init() {}

    public var isOn: Bool { activity != .off }
}

/// A notification with the steward's text.
public struct StewardNotice: Sendable, Equatable {
    public static let prefix = "steward:"
    static let tooFewCases = prefix + "few-cases"
    public static let leaveAloneIdentifier = "leave-alone"

    /// `steward:<decision id>`; the plain prefix for a notice of Heatwave itself.
    public var identifier: String
    public var title: String
    public var text: String
    /// From Heatwave's own finding, never from the model.
    public var action: Problem.Action?
    public var canLeaveAlone: Bool

    public init(identifier: String, title: String, text: String, action: Problem.Action?, canLeaveAlone: Bool) {
        self.identifier = identifier
        self.title = title
        self.text = text
        self.action = action
        self.canLeaveAlone = canLeaveAlone
    }

    public var decisionID: String { String(identifier.dropFirst(Self.prefix.count)) }

    /// One category per set of buttons.
    public var categoryID: String { "steward:\(action?.buttonTitle ?? ""):\(canLeaveAlone)" }
}

public enum StewardOutput: Sendable, Equatable {
    case state(StewardState)
    case post(StewardNotice)
    case withdraw(String)
}
