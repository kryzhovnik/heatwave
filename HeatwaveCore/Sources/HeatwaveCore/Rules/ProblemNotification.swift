import Foundation

/// What a problem's notification shows: its texts and its one action button.
///
/// The system takes a notification's buttons from its category, so each distinct
/// button title gets a category of its own ("Kill esbuild", "Shut Down"); the system
/// adds "Close" itself.
public struct ProblemNotification: Equatable, Sendable {
    /// The problem key: a new episode of the same problem replaces the old notification.
    public var identifier: String
    public var title: String
    public var body: String
    /// Nil when the problem has no action.
    public var button: Button?

    public struct Button: Hashable, Sendable {
        public var categoryID: String
        public var title: String

        public init(categoryID: String, title: String) {
            self.categoryID = categoryID
            self.title = title
        }
    }

    /// The identifier of the action button in every category.
    public static let actionIdentifier = "perform"
}

extension Problem {
    public func notification(_ background: ProblemBackground? = nil) -> ProblemNotification {
        ProblemNotification(
            identifier: key, title: title, body: text(background, expectation: background?.expectation),
            button: action.map { ProblemNotification.Button(categoryID: "action:\($0.buttonTitle)", title: $0.buttonTitle) }
        )
    }

    /// `expectation` is true at one moment only: the menu, which stays open, leaves it out.
    public func text(_ background: ProblemBackground? = nil, expectation: String? = nil) -> String {
        // The menu can show a later cause than the one the steward looked up.
        guard let background, background.isAbout(self) else { return [detail, advice].compactMap { $0 }.joined(separator: "\n") }
        var detail = detail
        if let command = background.command, let culprit, detail.hasPrefix(culprit.name + ":") {
            detail = command + detail.dropFirst(culprit.name.count)
        }
        return [detail, background.session.map { "Session: \($0)" }, expectation ?? advice]
            .compactMap { $0 }.joined(separator: "\n")
    }
}

/// What only the steward knows about a problem's culprit; the rules see just processes.
public struct ProblemBackground: Equatable, Sendable {
    var culprit: Problem.Culprit?
    public var session: String?
    /// "bin/rails test:system in duck".
    public var command: String?
    /// How long the command still runs, from its earlier runs in the `heavy` queue.
    public var expectation: String?

    func isAbout(_ problem: Problem) -> Bool {
        problem.culprit?.identity == culprit?.identity && problem.culprit?.command == culprit?.command
    }
}
