import Foundation
import Testing
@testable import HeatwaveCore

@Suite struct ConfigTests {
    @Test func emptyObjectGivesDefaults() throws {
        #expect(try Config.parse("{}") == .default)
    }

    @Test func partialFileOverridesOnlyItsKeys() throws {
        let config = try Config.parse("""
        { heavy: { minutes: 0.5 }, ignore_processes: ["ffmpeg"] }
        """)
        var expected = Config.default
        expected.heavy.minutes = 0.5
        expected.ignoreProcesses = ["ffmpeg"]
        #expect(config == expected)
    }

    @Test func stewardIsOffByDefaultAndItsNumbersMustBePositive() throws {
        #expect(!Config.default.steward.enabled)
        let config = try Config.parse("{ steward: { enabled: true, young_minutes: 5, model: 'haiku' } }")
        #expect(config.steward.enabled && config.steward.youngMinutes == 5 && config.steward.model == "haiku")
        #expect(throws: ConfigError(problems: ["steward.timer_minutes must be greater than 0, got 0"])) {
            try Config.parse("{ steward: { timer_minutes: 0 } }")
        }
    }

    @Test func timingBoundsAreMergedAndChecked() throws {
        let config = try Config.parse("{ steward: { timing_bounds: { young_minutes: [10, 20] } } }")
        #expect(config.steward.timingBounds["young_minutes"] == [10, 20])
        #expect(config.steward.timingBounds["idle_minutes"] == [10, 240])
        #expect(throws: ConfigError.self) { try Config.parse("{ steward: { timing_bounds: { young_minutes: [20, 10] } } }") }
        #expect(throws: ConfigError.self) { try Config.parse("{ steward: { timing_bounds: { tools: [1, 2] } } }") }
    }

    @Test func countsAreWholeNumbers() {
        #expect(throws: ConfigError(problems: ["steward.generalize_min_cases must be a whole number, got 2.5"])) {
            try Config.parse("{ steward: { generalize_min_cases: 2.5 } }")
        }
    }

    @Test func unknownKeysAreIgnored() throws {
        let config = try Config.parse("""
        { colour: "red", heavy: { cpu_percent: 90, flavour: 1 } }
        """)
        #expect(config.heavy.cpuPercent == 90)
        #expect(config.heavy.minutes == Config.default.heavy.minutes)
    }

    @Test func commentsAndJSON5SyntaxAreAccepted() throws {
        let config = try Config.parse("""
        // line comment
        {
          /* block comment */
          loop: { min_pids: 6, }, // trailing comma, unquoted keys
          'debug': { force_thermal_state: 'serious' },
        }
        """)
        #expect(config.loop.minPids == 6)
        #expect(config.debug.forceThermalState == .serious)
    }

    @Test func defaultFileTextParsesToDefaults() throws {
        #expect(try Config.parse(Config.defaultFileText) == .default)
    }

    @Test func defaultFileTextNamesEveryKey() {
        let keys = [
            "sample:", "sim_interval_seconds:",
            "heavy:", "minutes:",
            "loop:", "min_pids:", "window_seconds:", "sustain_seconds:", "parents:",
            "ps:", "open_interval_seconds:",
            "episode:", "clear_seconds:",
            "top:", "windows:",
            "ignore_processes:",
            "steward:", "enabled:", "dry_run:", "claude_path:", "model:", "generalize_model:",
            "debug:", "force_thermal_state:",
        ]
        for key in keys {
            #expect(Config.defaultFileText.contains(key), "missing \(key)")
        }
        for number in Config.Steward.numbers {
            #expect(Config.defaultFileText.contains("\(number.name):"), "missing \(number.name)")
        }
        // Heat, heavy and loop have one, and the steward an idle_cpu_percent; both sample and ps have one.
        #expect(Config.defaultFileText.components(separatedBy: "cpu_percent:").count - 1 == 4)
        #expect(Config.defaultFileText.components(separatedBy: " interval_seconds:").count - 1 == 2)
    }

    @Test func invalidJSON5IsAnError() {
        #expect(throws: ConfigError.self) { try Config.parse("{ heavy: ") }
    }

    @Test func wrongTypeNamesTheKey() {
        let error = #expect(throws: ConfigError.self) {
            try Config.parse(#"{ loop: { min_pids: "four" } }"#)
        }
        #expect(error?.description == "loop.min_pids: expected a number")
    }

    @Test func errorsAreReadable() {
        let cases = [
            "{ heavy: ": "Invalid JSON5: Unexpected end of file",
            "{ loop: { min_pids: 4.5 } }": "loop.min_pids: expected a whole number",
            "[]": "config: expected an object",
            "{ ignore_processes: [1] }": "ignore_processes[0]: expected a string",
        ]
        for (text, message) in cases {
            let error = #expect(throws: ConfigError.self) { try Config.parse(text) }
            #expect(error?.description == message)
        }
    }

    @Test func unknownThermalStateIsAnError() {
        let error = #expect(throws: ConfigError.self) {
            try Config.parse(#"{ debug: { force_thermal_state: "hot" } }"#)
        }
        #expect(error?.description.hasPrefix("debug.force_thermal_state: must be one of nominal, fair, serious, critical") == true)
    }

    @Test func validationCollectsEveryProblem() {
        let error = #expect(throws: ConfigError.self) {
            try Config.parse("""
            { sample: { interval_seconds: 0 }, heavy: { cpu_percent: 120 }, loop: { min_pids: 1 },
              ps: { open_interval_seconds: 0 } }
            """)
        }
        #expect(error?.problems == [
            "sample.interval_seconds must be greater than 0, got 0",
            "heavy.cpu_percent must be greater than 0 and at most 100, got 120",
            "loop.min_pids must be at least 2, got 1",
            "ps.open_interval_seconds must be greater than 0, got 0",
        ])
    }

    @Test func psOpenIntervalIsRead() throws {
        #expect(Config.default.ps.openIntervalSeconds == 10)
        #expect(try Config.parse("{ ps: { open_interval_seconds: 4 } }").ps.openIntervalSeconds == 4)
    }

    @Test func episodeClearSecondsIsReadAndMayBeZero() throws {
        #expect(Config.default.episode.clearSeconds == 60)
        #expect(try Config.parse("{ episode: { clear_seconds: 0 } }").episode.clearSeconds == 0)
        let error = #expect(throws: ConfigError.self) {
            try Config.parse("{ episode: { clear_seconds: -1 } }")
        }
        #expect(error?.description == "episode.clear_seconds must be at least 0, got -1")
    }

    @Test func topWindowsAreReadAndMustBePositive() throws {
        #expect(Config.default.top.windows == [1, 5, 10])
        #expect(try Config.parse("{ top: { windows: [2.5, 30] } }").top.windows == [2.5, 30])
        // The old key is not read.
        #expect(try Config.parse("{ top: { window_minutes: 2 } }").top.windows == [1, 5, 10])
        let empty = #expect(throws: ConfigError.self) { try Config.parse("{ top: { windows: [] } }") }
        #expect(empty?.description == "top.windows must not be empty")
        let zero = #expect(throws: ConfigError.self) { try Config.parse("{ top: { windows: [1, 0, -2] } }") }
        #expect(zero?.description == "top.windows[1] must be greater than 0, got 0; top.windows[2] must be greater than 0, got -2")
        let type = #expect(throws: ConfigError.self) { try Config.parse("{ top: { windows: 5 } }") }
        #expect(type?.description == "top.windows: expected a list")
    }

    @Test func topChoicesAreSortedAndUnique() {
        var top = Config.Top()
        top.windows = [10, 1, 5, 1]
        #expect(top.choices == [1, 5, 10])
    }

    @Test func theSelectedWindowFallsBackToTheLargest() {
        let windows: [Double] = [1, 5, 10]
        #expect(Config.Top.selection(stored: 5, windows: windows) == 5)
        #expect(Config.Top.selection(stored: 2, windows: windows) == 10)
        #expect(Config.Top.selection(stored: nil, windows: windows) == 10)
        #expect(Config.Top.selection(stored: 5, windows: []) == nil)
    }

    @Test func windowLabels() {
        #expect(Config.Top.label(minutes: 1) == "1m")
        #expect(Config.Top.label(minutes: 10) == "10m")
        #expect(Config.Top.label(minutes: 0.5) == "0.5m")
    }

    @Test func validationRejectsNaN() {
        var config = Config.default
        config.loop.cpuPercent = .nan
        config.heavy.minutes = .nan
        #expect(throws: ConfigError.self) { try config.validate() }
    }
}
