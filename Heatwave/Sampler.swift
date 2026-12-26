import Foundation
import HeatwaveCore
import OSLog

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
    private var selfCost = SelfCost()
    private var lastSelfCostLog: Double?
    /// The self-cost the menu shows: the latest minute that the menu was closed all
    /// through, so opening the menu (ps, tops, drawing) does not raise the number.
    private var shownSelfCost: Double?
    /// When the menu last closed, monotonic seconds.
    private var menuClosedAt = 0.0
    /// The menu was open at some point since the last self-cost log line.
    private var menuOpenSinceLog = false
    /// Thread CPU per phase since the last self-cost log line.
    private var phases = PhaseCost()
    private let log = Logger(subsystem: "io.samsonov.Heatwave", category: "Sampler")
    private let userID = getuid()
    private var loggedPsError: String?
    private let publish: @MainActor @Sendable (MonitorState) -> Void
    /// Gets every sample with its problems and the config: the steward.
    private let observe: @Sendable (StewardSample) -> Void
    /// Compute the tops on every tick even while the menu is closed (`--render-popover`).
    private let alwaysTops: Bool
    /// The menu's tops as of the latest tick, for the main thread when the menu opens.
    nonisolated let tops: TopsSource

    init(
        configPath: String?, alwaysTops: Bool = false,
        observe: @escaping @Sendable (StewardSample) -> Void = { _ in },
        publish: @escaping @MainActor @Sendable (MonitorState) -> Void
    ) {
        let store = ConfigStore(path: configPath)
        self.store = store
        collector = SnapshotCollector(parameters: SamplingParameters(config: store.config))
        tops = collector.tops
        self.alwaysTops = alwaysTops
        self.publish = publish
        self.observe = observe
    }

    func start() {
        guard loop == nil else { return }
        loop = Task { await run() }
    }

    func stop() {
        loop?.cancel()
        loop = nil
    }

    /// While the popover is open, ps runs on the next tick and then every
    /// `ps.open_interval_seconds` so the top lists include root processes, and each
    /// tick computes the tops (`TopsSource`; the menu computes them itself when it
    /// opens).
    func setPopoverOpen(_ open: Bool) {
        guard open != popoverOpen else { return }
        popoverOpen = open
        collector.parameters = parameters()
        if open {
            collector.runPsNextTick()
            menuOpenSinceLog = true
        } else {
            menuClosedAt = MonotonicClock.now()
        }
    }

    private func run() async {
        // The suspending clock stops while the Mac sleeps, like the sample times.
        let clock = SuspendingClock()
        var next = clock.now
        while !Task.isCancelled {
            let state = tick()
            let publish = publish
            let nanos = await MainActor.run {
                let start = PhaseCost.threadNanos()
                publish(state)
                return PhaseCost.threadNanos() - start
            }
            phases.add(.publish, nanos: nanos)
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
        if collector.psError != loggedPsError {
            loggedPsError = collector.psError
            log.error("ps: \(self.loggedPsError ?? "works again", privacy: .public)")
        }
        let found = Rules.evaluate(
            history: collector.history, window: collector.cpuWindow, config: store.config, now: snapshot.time, userID: userID, phases: &phases
        )
        let problems = phases.measure(.publish) {
            episodes.update(found, latest: snapshot, clearSeconds: store.config.episode.clearSeconds)
        }
        observe(StewardSample(snapshot: snapshot, problems: problems, config: store.config.steward))
        let now = MonotonicClock.now()
        let recent = selfCost.recent(now: now)
        if !popoverOpen, let recent, now - recent.elapsedSeconds >= menuClosedAt {
            shownSelfCost = recent.totalPercent
        }
        logSelfCost(recent, now: snapshot.time)
        return phases.measure(.tops) {
            MonitorState(
                snapshot: snapshot, problems: problems,
                tops: popoverOpen || alwaysTops ? collector.tops.tops() : nil,
                configError: store.error,
                psError: collector.psError, selfCPUPercent: shownSelfCost
            )
        }
    }

    /// Once a minute: the record of Heatwave's own cost (`log show … category
    /// Sampler`), over the last minute and since launch, by phase; marked when the
    /// menu was open during the minute.
    private func logSelfCost(_ recent: SelfCost.Reading?, now: Double) {
        guard let recent, now - (lastSelfCostLog ?? selfCost.startTime) >= 60,
              let total = selfCost.read() else { return }
        lastSelfCostLog = now
        func format(_ value: Double) -> String { String(format: "%.2f%%", value) }
        phases.add(collector.phases)
        collector.phases = PhaseCost()
        let phaseLine = phases.take(now: now)
        let menu = menuOpenSinceLog ? "; menu was open" : ""
        menuOpenSinceLog = popoverOpen
        log.notice("""
            self-cost last \(Int(recent.elapsedSeconds.rounded()), privacy: .public) s: \
            own \(format(recent.ownPercent), privacy: .public) + children \(format(recent.childrenPercent), privacy: .public); \
            since launch (\(Int(total.elapsedSeconds), privacy: .public) s): \
            own \(format(total.ownPercent), privacy: .public) + children \(format(total.childrenPercent), privacy: .public); \
            phases: \(phaseLine, privacy: .public)\(menu, privacy: .public)
            """)
    }

    private func parameters() -> SamplingParameters {
        SamplingParameters(config: store.config, menuOpen: popoverOpen)
    }
}

/// What the steward gets from one tick.
struct StewardSample: Sendable {
    var snapshot: Snapshot
    var problems: [Problem]
    var config: Config.Steward
}
