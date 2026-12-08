import Foundation

/// Every threshold and interval Heatwave uses. Defaults live here; the config file
/// overrides only the keys it has.
public struct Config: Equatable, Sendable {
    public var sample = Sample()
    public var heavy = Heavy()
    public var loop = Loop()
    public var ps = Ps()
    public var episode = Episode()
    public var top = Top()
    /// Process names (the `proc_pidpath` basename) that no rule reports.
    public var ignoreProcesses: [String] = []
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
        case sample, heavy, loop, ps, episode, top, debug
        case ignoreProcesses = "ignore_processes"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Config()
        sample = try c.decodeIfPresent(Sample.self, forKey: .sample) ?? d.sample
        heavy = try c.decodeIfPresent(Heavy.self, forKey: .heavy) ?? d.heavy
        loop = try c.decodeIfPresent(Loop.self, forKey: .loop) ?? d.loop
        ps = try c.decodeIfPresent(Ps.self, forKey: .ps) ?? d.ps
        episode = try c.decodeIfPresent(Episode.self, forKey: .episode) ?? d.episode
        top = try c.decodeIfPresent(Top.self, forKey: .top) ?? d.top
        ignoreProcesses = try c.decodeIfPresent([String].self, forKey: .ignoreProcesses) ?? d.ignoreProcesses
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

      debug: {
        // Simulate heat: "nominal", "fair", "serious", "critical", or null for the real state.
        force_thermal_state: null,
      },
    }

    """
}
