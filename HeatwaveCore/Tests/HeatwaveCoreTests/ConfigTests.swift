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
            "ps:",
            "episode:", "clear_seconds:",
            "top:", "window_minutes:",
            "ignore_processes:",
            "debug:", "force_thermal_state:",
        ]
        for key in keys {
            #expect(Config.defaultFileText.contains(key), "missing \(key)")
        }
        // Both heavy and loop have one; both sample and ps have one.
        #expect(Config.defaultFileText.components(separatedBy: "cpu_percent:").count - 1 == 2)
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
            { sample: { interval_seconds: 0 }, heavy: { cpu_percent: 120 }, loop: { min_pids: 1 } }
            """)
        }
        #expect(error?.problems == [
            "sample.interval_seconds must be greater than 0, got 0",
            "heavy.cpu_percent must be greater than 0 and at most 100, got 120",
            "loop.min_pids must be at least 2, got 1",
        ])
    }

    @Test func episodeClearSecondsIsReadAndMayBeZero() throws {
        #expect(Config.default.episode.clearSeconds == 60)
        #expect(try Config.parse("{ episode: { clear_seconds: 0 } }").episode.clearSeconds == 0)
        let error = #expect(throws: ConfigError.self) {
            try Config.parse("{ episode: { clear_seconds: -1 } }")
        }
        #expect(error?.description == "episode.clear_seconds must be at least 0, got -1")
    }

    @Test func topWindowMinutesIsReadAndMustBePositive() throws {
        #expect(Config.default.top.windowMinutes == 10)
        #expect(try Config.parse("{ top: { window_minutes: 2.5 } }").top.windowMinutes == 2.5)
        let error = #expect(throws: ConfigError.self) {
            try Config.parse("{ top: { window_minutes: 0 } }")
        }
        #expect(error?.description == "top.window_minutes must be greater than 0, got 0")
    }

    @Test func validationRejectsNaN() {
        var config = Config.default
        config.loop.cpuPercent = .nan
        config.heavy.minutes = .nan
        #expect(throws: ConfigError.self) { try config.validate() }
    }
}
