import Foundation

/// Every threshold and interval Heatwave uses. Defaults live here; the config file
/// overrides only the keys it has.
public struct Config: Equatable, Sendable {
    public var sample = Sample()
    public var heat = Heat()
    public var heavy = Heavy()
    public var loop = Loop()
    public var ps = Ps()
    public var episode = Episode()
    public var top = Top()
    /// Process names (the `proc_pidpath` basename) that no rule reports.
    public var ignoreProcesses: [String] = []
    public var steward = Steward()
    public var debug = Debug()

    public static let `default` = Config()

    public init() {}

    public struct Sample: Equatable, Sendable {
        /// Seconds between two samples of all processes.
        public var intervalSeconds: Double = 2
        /// Seconds between two polls of a simulator's children while any `launchd_sim` exists.
        public var simIntervalSeconds: Double = 1
        public init() {}
    }

    public struct Heat: Equatable, Sendable {
        public var minutes: Double = 5
        public var warmupSeconds: Double = 60
        public var cpuPercent: Double = 80
        public var sharePercent: Double = 50
        public init() {}
    }

    public struct Heavy: Equatable, Sendable {
        /// CPU threshold, percent of one core.
        public var cpuPercent: Double = 80
        /// How long a process stays above the threshold before it is a problem.
        public var minutes: Double = 5
        public init() {}
    }

    public struct Loop: Equatable, Sendable {
        /// Distinct new PIDs of one executable under one parent within the window.
        public var minPids: Int = 4
        public var windowSeconds: Double = 30
        /// CPU the looping processes use together, percent of one core.
        public var cpuPercent: Double = 30
        /// The period the restarts and CPU are averaged over (at least one window):
        /// a booting simulator restarts some extensions for a minute or two.
        public var sustainSeconds: Double = 180
        /// Executable names of the parents that count: the respawners. A build tool
        /// that starts many short compilers is not a crash loop.
        public var parents: [String] = ["launchd_sim", "launchd"]
        public init() {}
    }

    public struct Ps: Equatable, Sendable {
        /// Seconds between two runs of `/bin/ps`, which reads root processes' CPU.
        /// It also runs on every sample while the Mac is hot (thermal state serious
        /// or critical).
        public var intervalSeconds: Double = 30
        /// Seconds between two runs while the menu is open; it also runs on the first
        /// sample after the menu opens.
        public var openIntervalSeconds: Double = 10
        public init() {}
    }

    public struct Episode: Equatable, Sendable {
        /// How long a problem's condition must fail before the problem clears and its
        /// notification is withdrawn: a crash loop that pauses for a few seconds stays
        /// one episode instead of a withdraw and a new post.
        public var clearSeconds: Double = 60
        public init() {}
    }

    public struct Top: Equatable, Sendable {
        /// The windows of the popover's Top CPU, minutes: the switcher offers each, and
        /// the longest sets how much history is kept.
        public var windows: [Double] = [1, 5, 10]
        public init() {}

        /// The switcher's options: `windows` sorted, each once.
        public var choices: [Double] { Array(Set(windows)).sorted() }

        /// The window to show: the stored selection when it is one of `windows`,
        /// else the largest; nil when there are none.
        public static func selection(stored: Double?, windows: [Double]) -> Double? {
            if let stored, windows.contains(stored) { return stored }
            return windows.max()
        }

        /// "1m", "0.5m".
        public static func label(minutes: Double) -> String {
            (minutes == minutes.rounded() && minutes.isFinite ? String(Int(minutes)) : String(minutes)) + "m"
        }
    }

    /// The steward: a long-lived Claude session that gets facts about the Mac and asks,
    /// tells or suggests. Off by default: it uses tokens.
    public struct Steward: Equatable, Sendable {
        public var enabled = false
        /// Start the steward without any tool, so it can send nothing.
        public var dryRun = false
        /// The `claude` program; nil looks in the usual places.
        public var claudePath: String?
        public var model = "sonnet"
        /// The model that turns use cases into rules.
        public var generalizeModel = "opus"
        /// Minutes between two wakes when nothing happens.
        public var timerMinutes: Double = 10
        /// Seconds between two evaluations of the facts.
        public var checkSeconds: Double = 60
        /// A new session starts when the context is larger than this.
        public var contextLimitTokens: Double = 100_000
        /// A new session starts after the Mac slept this long (life of the prompt cache).
        public var sleepRestartMinutes: Double = 60
        /// How long a restart waits for an open question.
        public var restartWaitMinutes: Double = 10
        /// A turn without a result after this many seconds counts as a failure.
        public var turnTimeoutSeconds: Double = 300
        /// The wait after a failure; it doubles up to `backoffMaxSeconds`.
        public var backoffSeconds: Double = 30
        public var backoffMaxSeconds: Double = 1800
        /// A session that worked this long makes the next failure a first one again.
        public var stableMinutes: Double = 10

        /// At one of these limits the session stops until the hour or the day is over.
        public var maxMessagesPerHour: Double = 6
        /// Turns that a message of another session started: two agents can keep each
        /// other busy.
        public var maxPeerTurnsPerHour: Double = 12
        public var dailyCostLimitUSD: Double = 5
        /// What a new session reads of the journal.
        public var journalHours: Double = 24
        public var journalLines: Double = 50

        /// A finding younger than this is still starting.
        public var youngMinutes: Double = 15
        /// Unused this long is worth a question while memory is short.
        public var idleMinutes: Double = 30
        /// Unused this long is worth a question at any time.
        public var unusedHours: Double = 12
        /// A command without CPU for this long may hang.
        public var hungMinutes: Double = 30
        /// ... when it also runs this many times longer than usual.
        public var hungFactor: Double = 10
        /// A queued command that runs this many times longer than usual is worth a look.
        public var lateFactor: Double = 3
        /// Below this, percent of one core over a check interval, a process does nothing.
        public var idleCPUPercent: Double = 1
        /// A smaller process without a living session is not worth a wake.
        public var minMemoryMB: Double = 200
        /// The menu leaves out a smaller session without a server or a simulator.
        public var menuSessionMB: Double = 500
        /// How long a question stays open without an answer.
        public var questionMinutes: Double = 30
        /// The expected queue wait that makes a joint test run worth suggesting.
        public var jointRunMinutes: Double = 5

        /// When a decision without a clear result is closed as `unclear`.
        public var outcomeHours: Double = 2
        /// A shortage this long without any action is recorded as `missed`.
        public var missedMinutes: Double = 30
        /// Critical memory pressure lets the steward speak again about what it already
        /// raised, at most this often.
        public var criticalReopenMinutes: Double = 60
        /// New use cases that start a generalization.
        public var generalizeCases: Double = 10
        /// ... or this many days with at least `generalizeMinCases`.
        public var generalizeDays: Double = 7
        public var generalizeMinCases: Double = 3
        /// The newest use cases a generalization reads, besides those its rules came from.
        public var generalizeMaxCases: Double = 40
        public var learningRetryHours: Double = 24
        /// Lowest and highest value that learning may give a timing by itself.
        public var timingBounds: [String: [Double]] = Dictionary(uniqueKeysWithValues: timings.map { ($0.name, $0.bounds!) })
        public init() {}
    }

    public struct Debug: Equatable, Sendable {
        /// Use this thermal state instead of the real one; nil means the real one.
        public var forceThermalState: ThermalState?
        public init() {}
    }
}

// MARK: - Parsing

extension Config {
    /// Parses JSON5 text, applies defaults for missing keys and validates the result.
    /// The error is a `ConfigError` whose description names the key as the file spells it.
    public static func parse(_ data: Data) throws(ConfigError) -> Config {
        let decoder = JSONDecoder()
        decoder.allowsJSON5 = true
        let config: Config
        do {
            config = try decoder.decode(Config.self, from: data)
        } catch let error as DecodingError {
            throw ConfigError(problems: [describe(error)])
        } catch {
            throw ConfigError(problems: [error.localizedDescription])
        }
        try config.validate()
        return config
    }

    public static func parse(_ text: String) throws(ConfigError) -> Config {
        try parse(Data(text.utf8))
    }

    private static func describe(_ error: DecodingError) -> String {
        func path(_ codingPath: [any CodingKey]) -> String {
            let keys = codingPath.map { $0.intValue.map { "[\($0)]" } ?? $0.stringValue }
            return keys.isEmpty ? "config" : keys.joined(separator: ".").replacingOccurrences(of: ".[", with: "[")
        }
        switch error {
        case let .typeMismatch(type, context):
            return "\(path(context.codingPath)): expected \(typeName(type))"
        case let .valueNotFound(type, context):
            return "\(path(context.codingPath)): expected \(typeName(type)), got null"
        case let .keyNotFound(key, context):
            return "\(path(context.codingPath + [key])): missing"
        case let .dataCorrupted(context):
            let underlying = (context.underlyingError as NSError?)?.userInfo[NSDebugDescriptionErrorKey] as? String
            let reason = underlying ?? context.debugDescription
            return context.codingPath.isEmpty ? "Invalid JSON5: \(reason)" : "\(path(context.codingPath)): \(reason)"
        @unknown default:
            return error.localizedDescription
        }
    }

    private static func typeName(_ type: Any.Type) -> String {
        switch type {
        case is Double.Type, is Int.Type: "a number"
        case is String.Type: "a string"
        case is Bool.Type: "true or false"
        // JSONDecoder names any list `[Any]`, whatever its elements.
        case is [Any].Type: "a list"
        default: "an object"
        }
    }

    /// Checks ranges; collects every problem, not only the first.
    public func validate() throws(ConfigError) {
        var problems: [String] = []
        func positive(_ value: Double, _ key: String) {
            if !(value > 0 && value.isFinite) { problems.append("\(key) must be greater than 0, got \(format(value))") }
        }
        func percent(_ value: Double, _ key: String) {
            if !(value > 0 && value <= 100) { problems.append("\(key) must be greater than 0 and at most 100, got \(format(value))") }
        }
        positive(sample.intervalSeconds, "sample.interval_seconds")
        positive(sample.simIntervalSeconds, "sample.sim_interval_seconds")
        positive(heat.minutes, "heat.minutes")
        positive(heat.warmupSeconds, "heat.warmup_seconds")
        percent(heat.cpuPercent, "heat.cpu_percent")
        percent(heat.sharePercent, "heat.share_percent")
        percent(heavy.cpuPercent, "heavy.cpu_percent")
        positive(heavy.minutes, "heavy.minutes")
        if loop.minPids < 2 { problems.append("loop.min_pids must be at least 2, got \(loop.minPids)") }
        positive(loop.windowSeconds, "loop.window_seconds")
        percent(loop.cpuPercent, "loop.cpu_percent")
        if !(loop.sustainSeconds >= 0 && loop.sustainSeconds.isFinite) {
            problems.append("loop.sustain_seconds must be at least 0, got \(format(loop.sustainSeconds))")
        }
        positive(ps.intervalSeconds, "ps.interval_seconds")
        positive(ps.openIntervalSeconds, "ps.open_interval_seconds")
        if !(episode.clearSeconds >= 0 && episode.clearSeconds.isFinite) {
            problems.append("episode.clear_seconds must be at least 0, got \(format(episode.clearSeconds))")
        }
        if top.windows.isEmpty { problems.append("top.windows must not be empty") }
        for (index, minutes) in top.windows.enumerated() { positive(minutes, "top.windows[\(index)]") }
        for key in Steward.numbers {
            let value = steward[keyPath: key.path]
            positive(value, "steward.\(key.name)")
            if key.isCount, value > 0, value != value.rounded() {
                problems.append("steward.\(key.name) must be a whole number, got \(value)")
            }
        }
        for (name, bounds) in steward.timingBounds.sorted(by: { $0.key < $1.key }) {
            if Config.default.steward.timingBounds[name] == nil {
                problems.append("steward.timing_bounds.\(name) is not a timing")
            } else if bounds.count != 2 || !(bounds[0] > 0 && bounds[0] <= bounds[1] && bounds[1].isFinite) {
                problems.append("steward.timing_bounds.\(name) must be [lowest, highest], both greater than 0")
            }
        }
        if !problems.isEmpty { throw ConfigError(problems: problems) }
    }

    private func format(_ value: Double) -> String {
        value == value.rounded() && value.isFinite ? String(Int(value)) : String(value)
    }
}

/// A config that does not parse or does not validate.
public struct ConfigError: Error, Equatable, Sendable, CustomStringConvertible {
    public var problems: [String]
    public var description: String { problems.joined(separator: "; ") }
}

// MARK: - Decoding (snake_case keys, every key optional)

extension Config: Decodable {
    enum CodingKeys: String, CodingKey {
        case sample, heat, heavy, loop, ps, episode, top, steward, debug
        case ignoreProcesses = "ignore_processes"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Config()
        sample = try c.decodeIfPresent(Sample.self, forKey: .sample) ?? d.sample
        heat = try c.decodeIfPresent(Heat.self, forKey: .heat) ?? d.heat
        heavy = try c.decodeIfPresent(Heavy.self, forKey: .heavy) ?? d.heavy
        loop = try c.decodeIfPresent(Loop.self, forKey: .loop) ?? d.loop
        ps = try c.decodeIfPresent(Ps.self, forKey: .ps) ?? d.ps
        episode = try c.decodeIfPresent(Episode.self, forKey: .episode) ?? d.episode
        top = try c.decodeIfPresent(Top.self, forKey: .top) ?? d.top
        ignoreProcesses = try c.decodeIfPresent([String].self, forKey: .ignoreProcesses) ?? d.ignoreProcesses
        steward = try c.decodeIfPresent(Steward.self, forKey: .steward) ?? d.steward
        debug = try c.decodeIfPresent(Debug.self, forKey: .debug) ?? d.debug
    }
}

extension Config.Sample: Decodable {
    enum CodingKeys: String, CodingKey {
        case intervalSeconds = "interval_seconds"
        case simIntervalSeconds = "sim_interval_seconds"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Self()
        intervalSeconds = try c.decodeIfPresent(Double.self, forKey: .intervalSeconds) ?? d.intervalSeconds
        simIntervalSeconds = try c.decodeIfPresent(Double.self, forKey: .simIntervalSeconds) ?? d.simIntervalSeconds
    }
}

extension Config.Heat: Decodable {
    enum CodingKeys: String, CodingKey {
        case minutes
        case warmupSeconds = "warmup_seconds"
        case cpuPercent = "cpu_percent"
        case sharePercent = "share_percent"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Self()
        minutes = try c.decodeIfPresent(Double.self, forKey: .minutes) ?? d.minutes
        warmupSeconds = try c.decodeIfPresent(Double.self, forKey: .warmupSeconds) ?? d.warmupSeconds
        cpuPercent = try c.decodeIfPresent(Double.self, forKey: .cpuPercent) ?? d.cpuPercent
        sharePercent = try c.decodeIfPresent(Double.self, forKey: .sharePercent) ?? d.sharePercent
    }
}

extension Config.Heavy: Decodable {
    enum CodingKeys: String, CodingKey {
        case cpuPercent = "cpu_percent"
        case minutes
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Self()
        cpuPercent = try c.decodeIfPresent(Double.self, forKey: .cpuPercent) ?? d.cpuPercent
        minutes = try c.decodeIfPresent(Double.self, forKey: .minutes) ?? d.minutes
    }
}

extension Config.Loop: Decodable {
    enum CodingKeys: String, CodingKey {
        case minPids = "min_pids"
        case windowSeconds = "window_seconds"
        case cpuPercent = "cpu_percent"
        case sustainSeconds = "sustain_seconds"
        case parents
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Self()
        // Decoded as Double: Foundation rejects 4.5 for Int without naming the key.
        if let value = try c.decodeIfPresent(Double.self, forKey: .minPids) {
            guard value == value.rounded(), let whole = Int(exactly: value) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .minPids, in: c, debugDescription: "expected a whole number"
                )
            }
            minPids = whole
        } else {
            minPids = d.minPids
        }
        windowSeconds = try c.decodeIfPresent(Double.self, forKey: .windowSeconds) ?? d.windowSeconds
        cpuPercent = try c.decodeIfPresent(Double.self, forKey: .cpuPercent) ?? d.cpuPercent
        sustainSeconds = try c.decodeIfPresent(Double.self, forKey: .sustainSeconds) ?? d.sustainSeconds
        parents = try c.decodeIfPresent([String].self, forKey: .parents) ?? d.parents
    }
}

extension Config.Ps: Decodable {
    enum CodingKeys: String, CodingKey {
        case intervalSeconds = "interval_seconds"
        case openIntervalSeconds = "open_interval_seconds"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        intervalSeconds = try c.decodeIfPresent(Double.self, forKey: .intervalSeconds) ?? Self().intervalSeconds
        openIntervalSeconds = try c.decodeIfPresent(Double.self, forKey: .openIntervalSeconds)
            ?? Self().openIntervalSeconds
    }
}

extension Config.Episode: Decodable {
    enum CodingKeys: String, CodingKey {
        case clearSeconds = "clear_seconds"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        clearSeconds = try c.decodeIfPresent(Double.self, forKey: .clearSeconds) ?? Self().clearSeconds
    }
}

extension Config.Top: Decodable {
    enum CodingKeys: String, CodingKey {
        case windows
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        windows = try c.decodeIfPresent([Double].self, forKey: .windows) ?? Self().windows
    }
}

extension Config.Steward: Decodable {
    struct Number {
        var name: String
        var path: WritableKeyPath<Config.Steward, Double> & Sendable
        var isCount = false
        /// The default bounds of a timing: a number that learning may change.
        var bounds: [Double]?
    }

    static let timings = numbers.filter { $0.bounds != nil }

    /// Every numeric key: all are greater than 0.
    static let numbers: [Number] = [
        Number(name: "timer_minutes", path: \.timerMinutes),
        Number(name: "check_seconds", path: \.checkSeconds),
        Number(name: "context_limit_tokens", path: \.contextLimitTokens, isCount: true),
        Number(name: "sleep_restart_minutes", path: \.sleepRestartMinutes),
        Number(name: "restart_wait_minutes", path: \.restartWaitMinutes),
        Number(name: "turn_timeout_seconds", path: \.turnTimeoutSeconds),
        Number(name: "backoff_seconds", path: \.backoffSeconds),
        Number(name: "backoff_max_seconds", path: \.backoffMaxSeconds),
        Number(name: "stable_minutes", path: \.stableMinutes),
        Number(name: "max_messages_per_hour", path: \.maxMessagesPerHour, isCount: true),
        Number(name: "max_peer_turns_per_hour", path: \.maxPeerTurnsPerHour, isCount: true),
        Number(name: "daily_cost_limit_usd", path: \.dailyCostLimitUSD),
        Number(name: "journal_hours", path: \.journalHours),
        Number(name: "journal_lines", path: \.journalLines, isCount: true),
        Number(name: "young_minutes", path: \.youngMinutes, bounds: [5, 60]),
        Number(name: "idle_minutes", path: \.idleMinutes, bounds: [10, 240]),
        Number(name: "unused_hours", path: \.unusedHours, bounds: [4, 72]),
        Number(name: "hung_minutes", path: \.hungMinutes, bounds: [10, 240]),
        Number(name: "hung_factor", path: \.hungFactor),
        Number(name: "late_factor", path: \.lateFactor),
        Number(name: "idle_cpu_percent", path: \.idleCPUPercent),
        Number(name: "min_memory_mb", path: \.minMemoryMB),
        Number(name: "menu_session_mb", path: \.menuSessionMB),
        Number(name: "question_minutes", path: \.questionMinutes, bounds: [10, 120]),
        Number(name: "joint_run_minutes", path: \.jointRunMinutes, bounds: [3, 30]),
        Number(name: "outcome_hours", path: \.outcomeHours),
        Number(name: "missed_minutes", path: \.missedMinutes),
        Number(name: "critical_reopen_minutes", path: \.criticalReopenMinutes),
        Number(name: "generalize_cases", path: \.generalizeCases, isCount: true),
        Number(name: "generalize_days", path: \.generalizeDays),
        Number(name: "generalize_min_cases", path: \.generalizeMinCases, isCount: true),
        Number(name: "generalize_max_cases", path: \.generalizeMaxCases, isCount: true),
        Number(name: "learning_retry_hours", path: \.learningRetryHours),
    ]

    private struct Key: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init(_ name: String) { stringValue = name }
        init?(stringValue: String) { self.init(stringValue) }
        init?(intValue: Int) { nil }
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        self.init()
        enabled = try c.decodeIfPresent(Bool.self, forKey: Key("enabled")) ?? enabled
        dryRun = try c.decodeIfPresent(Bool.self, forKey: Key("dry_run")) ?? dryRun
        claudePath = try c.decodeIfPresent(String.self, forKey: Key("claude_path"))
        model = try c.decodeIfPresent(String.self, forKey: Key("model")) ?? model
        generalizeModel = try c.decodeIfPresent(String.self, forKey: Key("generalize_model")) ?? generalizeModel
        let bounds = try c.decodeIfPresent([String: [Double]].self, forKey: Key("timing_bounds")) ?? [:]
        timingBounds.merge(bounds) { $1 }
        for number in Self.numbers {
            if let value = try c.decodeIfPresent(Double.self, forKey: Key(number.name)) {
                self[keyPath: number.path] = value
            }
        }
    }
}

extension Config.Debug: Decodable {
    enum CodingKeys: String, CodingKey {
        case forceThermalState = "force_thermal_state"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let name = try c.decodeIfPresent(String.self, forKey: .forceThermalState)
        if let name {
            guard let state = ThermalState(rawValue: name) else {
                let names = ThermalState.allCases.map(\.rawValue).joined(separator: ", ")
                throw DecodingError.dataCorruptedError(
                    forKey: .forceThermalState, in: c,
                    debugDescription: "must be one of \(names) or null, got \"\(name)\""
                )
            }
            forceThermalState = state
        }
    }
}

// MARK: - Default file

extension Config {
    /// The config file with every key at its default and a short comment on each.
    /// "Open Config" writes this text when the file does not exist.
    public static let defaultFileText = """
    // Heatwave config. Delete a key to use its built-in default.
    // Changes apply on the next sample, no restart needed.
    {
      sample: {
        // Seconds between two samples of all processes.
        interval_seconds: 2,
        // Seconds between two polls of a simulator's processes while a simulator runs.
        sim_interval_seconds: 1,
      },

      // Rule 1: the Mac is warm or hot. These name the cause.
      heat: {
        // Heat builds up over minutes, so the cause is what used the most CPU over this long.
        minutes: 5,
        // After its start Heatwave names no cause before it watched this long.
        warmup_seconds: 60,
        // A cause used at least this much, percent of one core...
        cpu_percent: 80,
        // ...or ran shorter at this rate and used this part of all CPU.
        share_percent: 50,
      },

      // Rule 2: one process holds a core for a long time.
      heavy: {
        // CPU threshold, percent of one core.
        cpu_percent: 80,
        // How long the process stays above the threshold.
        minutes: 5,
      },

      // Rule 3: a process crashes and restarts in a loop.
      loop: {
        // Distinct new PIDs of one executable under one parent within the window.
        min_pids: 4,
        window_seconds: 30,
        // CPU the looping processes use together, percent of one core.
        cpu_percent: 30,
        // Seconds the restarts and CPU are averaged over before it is a problem.
        sustain_seconds: 180,
        // Executable names of the parents that restart a crashed process.
        parents: ["launchd_sim", "launchd"],
      },

      ps: {
        // Seconds between two reads of root processes' CPU with /bin/ps. It also
        // runs on every sample while the Mac is hot.
        interval_seconds: 30,
        // The same while the menu is open; it also runs right after the menu opens.
        open_interval_seconds: 10,
      },

      episode: {
        // Seconds a problem's condition must fail before the problem clears and its
        // notification is withdrawn.
        clear_seconds: 60,
      },

      top: {
        // Minutes the menu's Top CPU can average over: one switcher option each.
        windows: [1, 5, 10],
      },

      // Process names that no rule reports, e.g. ["ffmpeg"].
      ignore_processes: [],

      // The steward: a Claude session that watches shared resources, asks the owner of a
      // wasted one and tells you about the rest. It uses tokens (see the README).
      steward: {
        enabled: false,
        // Start it without tools: it decides, but can send nothing to other sessions.
        dry_run: false,
        // The claude program; null looks in ~/.local/bin, ~/.claude/local, Homebrew and
        // /usr/local/bin.
        claude_path: null,
        model: "sonnet",
        // Turns use cases into rules.
        generalize_model: "opus",
        // Minutes between two wakes when nothing happens.
        timer_minutes: 10,
        // Seconds between two evaluations of the facts.
        check_seconds: 60,
        // A new session starts above this context size, or after the Mac slept this long.
        context_limit_tokens: 100000,
        sleep_restart_minutes: 60,
        // How long a restart waits for an open question.
        restart_wait_minutes: 10,
        // A turn longer than this is a failure; the wait after a failure doubles.
        turn_timeout_seconds: 300,
        backoff_seconds: 30,
        backoff_max_seconds: 1800,
        // After this many minutes of work the next failure starts with the short wait.
        stable_minutes: 10,

        // At one of these limits the session stops until the hour or the day is over.
        // Learning counts in the cost, at API prices.
        max_messages_per_hour: 6,
        max_peer_turns_per_hour: 12,
        daily_cost_limit_usd: 5,

        // What a new session reads of the journal.
        journal_hours: 24,
        journal_lines: 50,

        // A finding younger than this is still starting.
        young_minutes: 15,
        // Unused this long matters while memory is short; unused_hours matters always.
        idle_minutes: 30,
        unused_hours: 12,
        // A command hangs: no CPU this long, and this many times its usual run.
        hung_minutes: 30,
        hung_factor: 10,
        // A queued command this many times over its usual run is worth a look.
        late_factor: 3,
        // Less CPU than this, percent of one core, is no activity.
        idle_cpu_percent: 1,
        // A smaller process without a living session is not worth a wake.
        min_memory_mb: 200,
        // The menu leaves out a smaller session without a server or a simulator.
        menu_session_mb: 500,
        // How long a question stays open without an answer.
        question_minutes: 30,
        // Expected queue wait that makes a joint test run worth suggesting.
        joint_run_minutes: 5,

        // A decision without a clear result closes after this.
        outcome_hours: 2,
        // A shortage this long without any action is recorded as missed.
        missed_minutes: 30,
        // Critical memory pressure reopens what the steward already raised, this often at most.
        critical_reopen_minutes: 60,
        // Rules are made after this many new use cases, or after this many days with
        // at least generalize_min_cases. A rule always needs 3 cases or more.
        generalize_cases: 10,
        generalize_days: 7,
        generalize_min_cases: 3,
        // A run reads this many of the newest use cases, and tries again this long after a failure.
        generalize_max_cases: 40,
        learning_retry_hours: 24,
        // The lowest and highest value that learning may set by itself.
        timing_bounds: {
          young_minutes: [5, 60],
          idle_minutes: [10, 240],
          unused_hours: [4, 72],
          hung_minutes: [10, 240],
          question_minutes: [10, 120],
          joint_run_minutes: [3, 30],
        },
      },

      debug: {
        // Simulate heat: "nominal", "fair", "serious", "critical", or null for the real state.
        force_thermal_state: null,
      },
    }

    """
}
