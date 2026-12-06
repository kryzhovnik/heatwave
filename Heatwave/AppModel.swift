import Observation
import HeatwaveCore

/// What the UI shows, published by the `Sampler`.
@MainActor @Observable
final class AppModel {
    private(set) var state = MonitorState()

    /// Runs a problem's action. The app delegate sets it; without it an action does nothing.
    @ObservationIgnored var actionHandler: (@MainActor (Problem.Action) -> Void)?

    var level: Level { state.level }

    /// Assigns only a changed state, so observers do not run for nothing.
    func update(_ state: MonitorState) {
        if state != self.state { self.state = state }
    }

    /// The (x) button of a problem row.
    func perform(_ action: Problem.Action) {
        actionHandler?(action)
    }
}
