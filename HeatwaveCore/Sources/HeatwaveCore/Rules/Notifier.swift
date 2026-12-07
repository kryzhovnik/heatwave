import Foundation

/// Decides which notifications to post and withdraw, one per problem episode.
///
/// An episode is the time a problem key stays in the problems it is given (the
/// rules' result, held by `Episodes` for `episode.clear_seconds`). A key that
/// appears is posted once; while it stays, changes to its level or text post nothing;
/// when it disappears, its notification is withdrawn, and the next appearance is a
/// new episode. Pure: the app's notification wrapper performs the effects.
public struct Notifier: Equatable, Sendable {
    /// Keys of the problems whose episode is open.
    public private(set) var activeKeys: Set<String> = []

    public struct Effects: Equatable, Sendable {
        /// Problems whose episode starts now, in the order given.
        public var post: [Problem] = []
        /// Keys whose episode ended, sorted.
        public var withdraw: [String] = []

        public init(post: [Problem] = [], withdraw: [String] = []) {
            self.post = post
            self.withdraw = withdraw
        }

        public var isEmpty: Bool { post.isEmpty && withdraw.isEmpty }
    }

    public init() {}

    public mutating func update(_ problems: [Problem]) -> Effects {
        let keys = Set(problems.map(\.key))
        let effects = Effects(
            post: problems.filter { !activeKeys.contains($0.key) },
            withdraw: activeKeys.subtracting(keys).sorted()
        )
        activeKeys = keys
        return effects
    }
}
