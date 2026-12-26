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
    private var categories: Set<String> = []
    private var isDenied = false
    /// Keys of the open episodes that were posted while notifications were off. An episode is
    /// posted once, so it stays here also when the user allows them later.
    private(set) var untold: Set<String> = []
    /// Debug (`--press-notification`): the key of a problem whose notification button
    /// is pressed once, right after it is posted.
    private var pressOnPost: String?

    /// The steward's notices on screen, by identifier.
    private var notices: [String: StewardNotice] = [:]
    private let leaveAlone: @MainActor (_ decision: String) -> Void
    private let background: @MainActor (Problem) async -> ProblemBackground?
    private let openMenu: @MainActor () -> Void
    /// Debug (`--leave-alone`): the same for the steward's second button.
    private var leaveAloneOnPost: String?

    /// Whether the user has notifications of Heatwave off; read at launch and on every post.
    var onDenied: ((Bool) -> Void)?

    init(
        pressOnPost: String? = nil, leaveAloneOnPost: String? = nil,
        leaveAlone: @escaping @MainActor (_ decision: String) -> Void = { _ in },
        background: @escaping @MainActor (Problem) async -> ProblemBackground? = { _ in nil },
        openMenu: @escaping @MainActor () -> Void = {},
        perform: @escaping @MainActor (Problem.Action) -> Void
    ) {
        self.pressOnPost = pressOnPost
        self.leaveAloneOnPost = leaveAloneOnPost
        self.leaveAlone = leaveAlone
        self.background = background
        self.openMenu = openMenu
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
        setDenied(settings.authorizationStatus == .denied)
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

    private func setDenied(_ denied: Bool) {
        isDenied = denied
        onDenied?(denied)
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
                untold.remove(key)
            }
            center.removeDeliveredNotifications(withIdentifiers: effects.withdraw)
            center.removePendingNotificationRequests(withIdentifiers: effects.withdraw)
        }
        for problem in effects.post {
            actions[problem.key] = problem.action
            buttons[problem.key] = problem.notification().button
            // By the last known setting: the steward may read this before the post reads it again.
            if isDenied { untold.insert(problem.key) }
        }
        let categoriesChanged = registerCategories()
        guard !effects.post.isEmpty else { return }
        Task {
            // Read the categories back so the daemon has them before the first post
            // that needs a new one.
            if categoriesChanged { _ = await center.notificationCategories() }
            for problem in effects.post {
                let background = await background(problem)
                // The steward can take seconds to answer; the problem may be over by now.
                guard notifier.activeKeys.contains(problem.key) else { continue }
                setDenied(await center.notificationSettings().authorizationStatus == .denied)
                guard notifier.activeKeys.contains(problem.key) else { continue }
                if isDenied { untold.insert(problem.key) } else { untold.remove(problem.key) }
                await post(problem.notification(background))
            }
        }
    }

    /// Keeps one category per set of buttons on screen. Returns whether the set changed.
    private func registerCategories() -> Bool {
        var needed: [String: [UNNotificationAction]] = [:]
        for button in buttons.values {
            needed[button.categoryID] = [UNNotificationAction(identifier: ProblemNotification.actionIdentifier, title: button.title)]
        }
        for notice in notices.values {
            var actions: [UNNotificationAction] = []
            if let action = notice.action {
                actions.append(UNNotificationAction(identifier: ProblemNotification.actionIdentifier, title: action.buttonTitle))
            }
            if notice.canLeaveAlone {
                actions.append(UNNotificationAction(identifier: StewardNotice.leaveAloneIdentifier, title: "Leave Alone"))
            }
            needed[notice.categoryID] = actions
        }
        guard Set(needed.keys) != categories else { return false }
        categories = Set(needed.keys)
        center.setNotificationCategories(Set(needed.map { id, actions in
            UNNotificationCategory(identifier: id, actions: actions, intentIdentifiers: [])
        }))
        return true
    }

    // MARK: The steward

    func post(_ notice: StewardNotice) {
        notices[notice.identifier] = notice
        let categoriesChanged = registerCategories()
        Task {
            if categoriesChanged { _ = await center.notificationCategories() }
            let content = UNMutableNotificationContent()
            content.title = notice.title
            content.body = notice.text
            content.sound = .default
            content.categoryIdentifier = notice.categoryID
            // The text can name projects and sessions: private in the log.
            log.notice("post \(notice.identifier, privacy: .public): \(notice.text, privacy: .private) | button \(notice.action?.buttonTitle ?? "none", privacy: .public)")
            setDenied(await center.notificationSettings().authorizationStatus == .denied)
            await add(UNNotificationRequest(identifier: notice.identifier, content: content, trigger: nil))
            if let key = leaveAloneOnPost, Problem.key(notice.identifier, matches: key) {
                leaveAloneOnPost = nil
                respond(key: notice.identifier, actionIdentifier: StewardNotice.leaveAloneIdentifier)
            }
        }
    }

    func withdrawNotices() {
        for identifier in notices.keys { withdraw(notice: identifier) }
    }

    func withdraw(notice identifier: String) {
        guard notices.removeValue(forKey: identifier) != nil else { return }
        log.notice("withdraw \(identifier, privacy: .public)")
        center.removeDeliveredNotifications(withIdentifiers: [identifier])
        center.removePendingNotificationRequests(withIdentifiers: [identifier])
    }

    private func add(_ request: UNNotificationRequest) async {
        do {
            try await center.add(request)
        } catch {
            log.error("post \(request.identifier, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
        }
        if let key = pressOnPost, Problem.key(request.identifier, matches: key) {
            pressOnPost = nil
            log.notice("press-notification \(request.identifier, privacy: .public)")
            respond(key: request.identifier, actionIdentifier: ProblemNotification.actionIdentifier)
        }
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
            \(notification.body, privacy: .private) | button \(notification.button?.title ?? "none", privacy: .public)
            """)
        await add(request)
    }

    /// A press on a notification: the action button performs the episode's action, a
    /// click on the body opens the menu, "Close" does nothing.
    func respond(key: String, actionIdentifier: String) {
        log.notice("response \(actionIdentifier, privacy: .public) to \(key, privacy: .public)")
        if actionIdentifier == StewardNotice.leaveAloneIdentifier, let notice = notices[key] {
            leaveAlone(notice.decisionID)
            return
        }
        if actionIdentifier == UNNotificationDefaultActionIdentifier {
            openMenu()
            return
        }
        guard actionIdentifier == ProblemNotification.actionIdentifier else { return }
        guard let action = actions[key] ?? notices[key]?.action else {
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
