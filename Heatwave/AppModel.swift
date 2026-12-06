import Observation
import HeatwaveCore

/// What the UI shows, published by the `Sampler`.
@MainActor @Observable
final class AppModel {
    private(set) var state = MonitorState()

    var level: Level { state.level }

    /// Assigns only a changed state, so observers do not run for nothing.
    func update(_ state: MonitorState) {
        if state != self.state { self.state = state }
    }
}
