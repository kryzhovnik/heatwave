import Foundation

/// Decides when to start, wake, restart and stop the steward's session. Pure: the
/// `Steward` actor performs the effects.
public struct StewardEngine: Sendable, Equatable {
    public enum Wake: String, Codable, Sendable {
        case timer, problem, outcome
    }

    public enum Phase: Sendable, Equatable {
        case off
        /// Waits after a failure, until this monotonic time.
        case waiting(until: Double)
        case idle
        /// A turn that Heatwave started runs since this monotonic time.
        case busy(since: Double)
    }

    public enum Effect: Sendable, Equatable {
        case launch
        case send(Wake)
        /// End the session. A `launch` may follow.
        case stop
    }

    /// What the actor knows at one moment.
    public struct Situation: Sendable, Equatable {
        /// Monotonic seconds, which stop while the Mac sleeps, and the wall clock.
        public var time: Double
        public var date: Date
        public var enabled = true
        /// A new finding is worth a wake.
        public var problem = false
        /// The outcome of a decision is known and has no use case.
        public var outcome = false
        public var openQuestion = false

        public init(time: Double, date: Date) {
            self.time = time
            self.date = date
        }
    }

    public private(set) var phase: Phase = .off
    public private(set) var failures = 0
    private var lastWake = -Double.infinity
    private var contextTokens = 0
    private var restartSince: Double?
    private var last: (time: Double, date: Date)?
    private var fresh = false

    public init() {}

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.phase == rhs.phase && lhs.failures == rhs.failures }

    /// A session runs.
    public var isRunning: Bool {
        switch phase {
        case .off, .waiting: false
        case .idle, .busy: true
        }
    }

    public mutating func step(_ now: Situation, config: Config.Steward) -> [Effect] {
        guard now.enabled else {
            let effects: [Effect] = isRunning ? [.stop] : []
            self = StewardEngine()
            return effects
        }
        if let last {
            let slept = now.date.timeIntervalSince(last.date) - (now.time - last.time)
            if slept > config.sleepRestartMinutes * 60, isRunning { restartSince = restartSince ?? now.time }
        }
        last = (now.time, now.date)

        switch phase {
        case .off:
            return launch(now)
        case let .waiting(until):
            return now.time >= until ? launch(now) : []
        case let .busy(since):
            guard now.time - since > config.turnTimeoutSeconds else { return [] }
            failed(at: now.time, config: config)
            return [.stop]
        case .idle:
            if let since = restartSince, !now.openQuestion || now.time - since >= config.restartWaitMinutes * 60 {
                return [.stop] + launch(now)
            }
            let wake: Wake? = if now.problem { .problem }
                else if now.outcome { .outcome }
                else if fresh || now.time - lastWake >= config.timerMinutes * 60 { .timer }
                else { nil }
            guard let wake else { return [] }
            fresh = false
            lastWake = now.time
            phase = .busy(since: now.time)
            return [.send(wake)]
        }
    }

    /// The first wake follows on the next step.
    private mutating func launch(_ now: Situation) -> [Effect] {
        phase = .idle
        fresh = true
        contextTokens = 0
        restartSince = nil
        return [.launch]
    }

    /// A turn ended with a result; `own`: one that Heatwave started.
    public mutating func turnEnded(own: Bool, contextTokens: Int, time: Double, config: Config.Steward) {
        failures = 0
        if own, case .busy = phase { phase = .idle }
        self.contextTokens = contextTokens
        if Double(contextTokens) > config.contextLimitTokens { restartSince = restartSince ?? time }
    }

    /// The session ended by itself, could not start, or gave an error.
    public mutating func failed(at time: Double, config: Config.Steward) {
        guard phase != .off else { return }
        failures += 1
        let wait = min(config.backoffSeconds * pow(2, Double(min(failures, 20) - 1)), config.backoffMaxSeconds)
        phase = .waiting(until: time + wait)
    }
}

/// Which findings are new: a finding wakes the steward once, not on every check.
public struct WakePolicy: Sendable, Equatable {
    private var seen: Set<String> = []
    private var pressure: MemoryPressure = .normal

    public init() {}

    /// The findings to wake for. `closed`: keys the user excluded or that wait for an answer.
    public mutating func new(_ findings: [Finding], pressure: MemoryPressure?, closed: Set<String>) -> [Finding] {
        let notable = findings.filter { $0.notable && !closed.contains($0.key) }
        let pressure = pressure ?? .normal
        // Critical is a new situation for what the steward left alone during a warning.
        if pressure == .critical, self.pressure < .critical { seen.removeAll() }
        self.pressure = pressure
        let new = notable.filter { !seen.contains($0.key) }
        seen = Set(notable.map(\.key))
        return new
    }
}
