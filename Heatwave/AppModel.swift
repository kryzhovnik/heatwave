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

    /// Assigns only a changed state, so observers do not run for nothing.
    func update(_ state: MonitorState) {
        if state != self.state { self.state = state }
    }

    /// The (x) button of a problem row.
    func perform(_ action: Problem.Action) {
        actionHandler?(action)
    }
}
