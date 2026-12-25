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
    public var notification: ProblemNotification { notification(startedBySession: nil) }

    public func notification(startedBySession session: String?) -> ProblemNotification {
        ProblemNotification(
            identifier: key, title: title,
            body: [detail, session.map { "Session: \($0)" }, advice].compactMap { $0 }.joined(separator: "\n"),
            button: action.map { ProblemNotification.Button(categoryID: "action:\($0.buttonTitle)", title: $0.buttonTitle) }
        )
    }
}
