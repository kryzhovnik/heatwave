import Foundation
import HeatwaveCore
import Observation

/// What the UI shows, published by the `Sampler`.
@MainActor @Observable
final class AppModel {
    private(set) var state = MonitorState()
    /// Why the app does not open at login, for the popover footer; nil when it does.
    var loginItemNote: String?

    /// Runs a problem's action. The app delegate sets it; without it an action does nothing.
    @ObservationIgnored var actionHandler: (@MainActor (Problem.Action) -> Void)?

    /// The steward's part of the menu; off unless the config turns it on.
    var steward = StewardState()
    /// macOS does not show Heatwave's notifications.
    var notificationsDenied = false
    /// The steward section shows its details.
    var stewardExpanded = false
    /// By problem key, looked up when its notification is posted.
    var backgrounds: [String: ProblemBackground] = [:]

    /// The buttons of the steward section.
    enum StewardCommand: Sendable {
        case reportMiss, generalize
        case accept(String), remove(String), removeUserRule(String), leaveAlone(String)
    }

    @ObservationIgnored var stewardHandler: (@MainActor (StewardCommand) -> Void)?

    func perform(_ command: StewardCommand) { stewardHandler?(command) }

    var level: Level { state.level }

    /// The Top CPU window picked in the switcher, minutes; kept in UserDefaults
    /// (`topWindowMinutes`), never in the config file.
    private(set) var storedTopWindow: Double? = AppModel.readStoredTopWindow()

    /// The Top CPU window shown: the stored one when the config still has it, else
    /// the largest; nil before the first state.
    var topWindow: Double? {
        Config.Top.selection(stored: storedTopWindow, windows: state.topWindows)
    }

    /// The switcher's click.
    func selectTopWindow(_ minutes: Double) {
        storedTopWindow = minutes
        UserDefaults.standard.set(minutes, forKey: Self.topWindowKey)
    }

    private static let topWindowKey = "topWindowMinutes"

    private static func readStoredTopWindow() -> Double? {
        let defaults = UserDefaults.standard
        return defaults.object(forKey: topWindowKey) == nil ? nil : defaults.double(forKey: topWindowKey)
    }

    /// Assigns only a changed state, so observers do not run for nothing. A state
    /// without tops (the sampler skips them while the menu is closed) keeps the
    /// current ones.
    func update(_ state: MonitorState) {
        var state = state
        if state.tops == nil { state.tops = self.state.tops }
        if state != self.state { self.state = state }
    }

    /// The tops computed when the menu opens, before its first frame.
    func showTops(_ tops: Tops) {
        if tops != state.tops { state.tops = tops }
    }

    /// The (x) button of a problem row.
    func perform(_ action: Problem.Action) {
        actionHandler?(action)
    }
}
