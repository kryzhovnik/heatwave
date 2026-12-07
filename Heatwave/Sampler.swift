import Foundation
import HeatwaveCore

/// Samples the Mac on one loop and publishes what the app shows.
///
/// Each tick reloads the config if its file changed (a rejected file keeps the last
/// good config, and its error goes to the UI), samples every process, evaluates the
/// rules, holds each problem through `Episodes` and publishes a `MonitorState`. One
/// loop task at a time: a tick never overlaps the next.
actor Sampler {
    private var store: ConfigStore
    private var collector: SnapshotCollector
    private var popoverOpen = false
    private var episodes = Episodes()
    private var loop: Task<Void, Never>?
    private let selfCost = SelfCost()
    private let userID = getuid()
    private let publish: @MainActor @Sendable (MonitorState) -> Void

    init(configPath: String?, publish: @escaping @MainActor @Sendable (MonitorState) -> Void) {
        let store = ConfigStore(path: configPath)
        self.store = store
        collector = SnapshotCollector(parameters: SamplingParameters(config: store.config))
        self.publish = publish
    }

    func start() {
        guard loop == nil else { return }
        loop = Task { await run() }
    }

    func stop() {
        loop?.cancel()
        loop = nil
    }

    /// While the popover is open, ps runs on every tick so the top lists include
    /// root processes.
    func setPopoverOpen(_ open: Bool) {
        popoverOpen = open
        collector.parameters = parameters()
    }

    private func run() async {
        // The suspending clock stops while the Mac sleeps, like the sample times.
        let clock = SuspendingClock()
        var next = clock.now
        while !Task.isCancelled {
            let state = tick()
            await publish(state)
            // A tick that overran (or a wake from sleep) starts the next one now
            // instead of catching up with a burst.
            next = max(next.advanced(by: .seconds(collector.parameters.intervalSeconds)), clock.now)
            // While a simulator runs, poll its children between ticks so a daemon
            // that crashes within a tick is still counted.
            while collector.hasSimulators, !Task.isCancelled {
                let poll = clock.now.advanced(by: .seconds(collector.parameters.simIntervalSeconds))
                guard poll < next.advanced(by: .milliseconds(-50)) else { break }
                try? await Task.sleep(until: poll, clock: clock)
                collector.pollSimulatorChildren()
            }
            try? await Task.sleep(until: next, clock: clock)
        }
    }

    private func tick() -> MonitorState {
        if store.reloadIfChanged() {
            collector.parameters = parameters()
        }
        let snapshot = collector.tick()
        let problems = episodes.update(
            Rules.evaluate(history: collector.history, config: store.config, now: snapshot.time, userID: userID),
            latest: snapshot, clearSeconds: store.config.episode.clearSeconds
        )
        return MonitorState(
            snapshot: snapshot, problems: problems, configError: store.error,
            psError: collector.psError, selfCPUPercent: selfCost.read()?.totalPercent
        )
    }

    private func parameters() -> SamplingParameters {
        SamplingParameters(config: store.config, psEveryTick: popoverOpen)
    }
}
