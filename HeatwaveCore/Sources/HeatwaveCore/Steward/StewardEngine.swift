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
        /// A limit was reached.
        case paused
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

    public enum Restart: Sendable, Equatable {
        /// The running session has the wrong tools or model.
        case now
        /// Its instructions are old: an open question may end first.
        case whenQuiet
    }

    /// What the actor knows at one moment.
    public struct Situation: Sendable, Equatable {
        /// Monotonic seconds, which stop while the Mac sleeps, and the wall clock.
        public var time: Double
        public var date: Date
        /// A new finding is worth a wake.
        public var problem = false
        /// The outcome of a decision is known and has no use case.
        public var outcome = false
        public var openQuestion = false
        public var restart: Restart?

        public init(time: Double, date: Date) {
            self.time = time
            self.date = date
        }
    }

    public private(set) var phase: Phase = .off
    public private(set) var failures = 0
    private var lastWake = -Double.infinity
    private var launched = 0.0
    private var restartSince: Double?
    private var last: (time: Double, date: Date)?
    private var fresh = false

    public init() {}

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.phase == rhs.phase && lhs.failures == rhs.failures }

    /// A session runs.
    public var isRunning: Bool {
        switch phase {
        case .off, .waiting, .paused: false
        case .idle, .busy: true
        }
    }

    public mutating func step(_ now: Situation, config: Config.Steward) -> [Effect] {
        if let last, isRunning {
            let slept = now.date.timeIntervalSince(last.date) - (now.time - last.time)
            if slept > config.sleepRestartMinutes * 60 { restartSince = restartSince ?? now.time }
        }
        last = (now.time, now.date)
        switch now.restart {
        case .now: return (isRunning ? [.stop] : []) + launch(now)
        case .whenQuiet: restartSince = restartSince ?? now.time
        case nil: break
        }

        switch phase {
        case .off, .paused:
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
        launched = now.time
        restartSince = nil
        return [.launch]
    }

    /// The next `step` starts a new session; until then the caller waits for its limit.
    public mutating func pause() { phase = .paused }

    /// A turn ended with a result; `own`: one that Heatwave started.
    public mutating func turnEnded(own: Bool, contextTokens: Int, time: Double, config: Config.Steward) {
        // One good answer between two crashes is not a session that works.
        if time - launched >= config.stableMinutes * 60 { failures = 0 }
        if own, case .busy = phase { phase = .idle }
        if Double(contextTokens) > config.contextLimitTokens { restartSince = restartSince ?? time }
    }

    /// The session ended by itself, could not start, or gave an error.
    public mutating func failed(at time: Double, config: Config.Steward) {
        guard phase != .off, phase != .paused else { return }
        failures += 1
        let wait = min(config.backoffSeconds * pow(2, Double(min(failures, 20) - 1)), config.backoffMaxSeconds)
        phase = .waiting(until: time + wait)
    }
}

/// Which findings are new. One finding wakes the steward once for as long as its process,
/// simulator or waiting command exists, also when it is not notable for a while.
public struct WakePolicy: Sendable, Equatable {
    private struct Seen: Sendable, Equatable {
        var target: Finding.Target?
        var date: Date
    }

    private var seen: [String: Seen] = [:]
    private var pressure: MemoryPressure = .normal
    private var now = Date.distantPast
    /// When critical pressure last made old findings new.
    public private(set) var reopened: Date?

    public init(reopened: Date? = nil) { self.reopened = reopened }

    /// Call before `new`: critical pressure is a new situation for what was left alone.
    public mutating func update(_ input: FactInput, findings: [Finding], limits: FindingLimits, reopenMinutes: Double) {
        now = input.now
        seen = seen.filter { key, entry in
            let finding = findings.first { $0.key == key }
            if let finding, FindingRules.wasUsedAndIsIdleAgain(finding, since: entry.date, input, limits) { return false }
            return entry.target.map { input.has($0) } ?? (finding != nil)
        }
        let pressure = input.pressure ?? .normal
        defer { self.pressure = pressure }
        guard pressure == .critical, self.pressure < .critical,
              input.now.timeIntervalSince(reopened ?? .distantPast) >= reopenMinutes * 60 else { return }
        seen = [:]
        reopened = input.now
    }

    public mutating func new(_ findings: [Finding], isClosed: (Finding) -> Bool) -> [Finding] {
        let new = findings.filter { $0.notable && !isClosed($0) && seen[$0.key]?.target != .some($0.target) }
        for finding in new { seen[finding.key] = Seen(target: finding.target, date: now) }
        return new
    }
}
