import Foundation

/// Runs a short command to its end. Every child process of Heatwave starts here, except
/// the steward's sessions, which stay open (`StewardProcess`).
enum Command {
    struct Output {
        var data: Data
        var status: Int32
    }

    /// Without a timeout it waits for as long as the command runs. A command that a signal
    /// ended, also the timeout's, is a failure.
    static func run(
        _ executable: String, _ arguments: [String], environment: [String: String]? = nil, timeout: Double? = nil
    ) throws -> Output {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let environment { process.environment = environment }
        let pipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let watchdog = DispatchWorkItem { process.terminate() }
        if let timeout { DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: watchdog) }
        // Read to the end before waiting: the output can be larger than the pipe's buffer.
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        watchdog.cancel()
        guard process.terminationReason == .exit else { throw CocoaError(.executableLoad) }
        return Output(data: data, status: process.terminationStatus)
    }

    /// The output of a command that succeeded within 10 s.
    static func output(_ executable: String, _ arguments: [String], environment: [String: String]? = nil) -> Data? {
        guard let output = try? run(executable, arguments, environment: environment, timeout: 10), output.status == 0 else { return nil }
        return output.data
    }
}
