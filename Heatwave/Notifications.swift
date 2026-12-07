import HeatwaveCore
import OSLog
import UserNotifications

/// Posts one notification per problem episode and routes its button to the app's
/// one action path.
///
/// The `Notifier` reducer decides what to post and withdraw; this class performs it
/// with `UNUserNotificationCenter`. A notification's identifier is its problem key,
/// and its button comes from a category registered for that button's title.
/// Every effect is logged (category `Notifier`), which is the record of what was
/// posted even when the user has not allowed notifications.
@MainActor
final class Notifications: NSObject, UNUserNotificationCenterDelegate {
    private let center = UNUserNotificationCenter.current()
    private let log = Logger(subsystem: "io.samsonov.Heatwave", category: "Notifier")
    private let perform: @MainActor (Problem.Action) -> Void
    private var notifier = Notifier()
    /// The open episodes' actions and buttons, by problem key.
    private var actions: [String: Problem.Action] = [:]
    private var buttons: [String: ProblemNotification.Button] = [:]
    private var categories: Set<ProblemNotification.Button> = []
    /// Debug (`--press-notification`): the key of a problem whose notification button
    /// is pressed once, right after it is posted.
    private var pressOnPost: String?

    init(pressOnPost: String? = nil, perform: @escaping @MainActor (Problem.Action) -> Void) {
        self.pressOnPost = pressOnPost
        self.perform = perform
    }

    /// Call from `applicationDidFinishLaunching`: sets the delegate, removes what a
    /// previous run left on screen (its actions are gone), and asks for permission.
    func start() {
        center.delegate = self
        center.removeAllDeliveredNotifications()
        Task { await authorize() }
    }

    private func authorize() async {
        do {
            let granted = try await center.requestAuthorization(options: [.alert, .sound])
            log.notice("authorization granted: \(granted, privacy: .public)")
        } catch {
            log.error("authorization request failed: \(error.localizedDescription, privacy: .public)")
        }
        let settings = await center.notificationSettings()
        let status = switch settings.authorizationStatus {
        case .notDetermined: "not determined"
        case .denied: "denied"
        case .authorized: "authorized"
        case .provisional: "provisional"
        default: "unknown (\(settings.authorizationStatus.rawValue))"
        }
        let style = switch settings.alertStyle {
        case .none: "none"
        case .banner: "banners"
        case .alert: "alerts"
        @unknown default: "unknown (\(settings.alertStyle.rawValue))"
        }
        log.notice("authorization \(status, privacy: .public), style \(style, privacy: .public)")
    }

    /// Call with the problems of every new state.
    func update(_ problems: [Problem]) {
        let effects = notifier.update(problems)
        guard !effects.isEmpty else { return }
        if !effects.withdraw.isEmpty {
            for key in effects.withdraw {
                log.notice("withdraw \(key, privacy: .public)")
                actions[key] = nil
                buttons[key] = nil
            }
            center.removeDeliveredNotifications(withIdentifiers: effects.withdraw)
            center.removePendingNotificationRequests(withIdentifiers: effects.withdraw)
        }
        let posts = effects.post.map(\.notification)
        for problem in effects.post {
            actions[problem.key] = problem.action
            buttons[problem.key] = problem.notification.button
        }
        let categoriesChanged = registerCategories()
        guard !posts.isEmpty else { return }
        Task {
            // Read the categories back so the daemon has them before the first post
            // that needs a new one.
            if categoriesChanged { _ = await center.notificationCategories() }
            for notification in posts { await post(notification) }
        }
    }

    /// Keeps one category per button of an open episode. Returns whether the set changed.
    private func registerCategories() -> Bool {
        let needed = Set(buttons.values)
        guard needed != categories else { return false }
        categories = needed
        center.setNotificationCategories(Set(needed.map { button in
            UNNotificationCategory(
                identifier: button.categoryID,
                actions: [UNNotificationAction(identifier: ProblemNotification.actionIdentifier, title: button.title)],
                intentIdentifiers: []
            )
        }))
        return true
    }

    private func post(_ notification: ProblemNotification) async {
        let content = UNMutableNotificationContent()
        content.title = notification.title
        content.body = notification.body
        content.sound = .default
        if let button = notification.button { content.categoryIdentifier = button.categoryID }
        let request = UNNotificationRequest(identifier: notification.identifier, content: content, trigger: nil)
        log.notice("""
            post \(notification.identifier, privacy: .public): \(notification.title, privacy: .public) | \
            \(notification.body, privacy: .public) | button \(notification.button?.title ?? "none", privacy: .public)
            """)
        do {
            try await center.add(request)
        } catch {
            log.error("post \(notification.identifier, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
        }
        if let key = pressOnPost, Problem.key(notification.identifier, matches: key) {
            pressOnPost = nil
            log.notice("press-notification \(notification.identifier, privacy: .public)")
            respond(key: notification.identifier, actionIdentifier: ProblemNotification.actionIdentifier)
        }
    }

    /// A press on a notification: the action button performs the episode's action;
    /// a click on the body and "Close" do nothing.
    func respond(key: String, actionIdentifier: String) {
        log.notice("response \(actionIdentifier, privacy: .public) to \(key, privacy: .public)")
        guard actionIdentifier == ProblemNotification.actionIdentifier else { return }
        guard let action = actions[key] else {
            log.notice("\(key, privacy: .public) has no open episode with an action")
            return
        }
        perform(action)
    }

    // MARK: UNUserNotificationCenterDelegate (called off the main thread)

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let key = response.notification.request.identifier
        let actionIdentifier = response.actionIdentifier
        Task { @MainActor in self.respond(key: key, actionIdentifier: actionIdentifier) }
        completionHandler()
    }
}
