import Foundation

/// How to start a Claude session for the steward.
public struct StewardLaunch: Sendable, Equatable {
    public var executable: String
    public var arguments: [String]
    public var environment: [String: String]
    /// An empty directory: nothing of a project reaches the session.
    public var directory: String

    /// All the steward may do.
    public static let tools = ["ListAgents", "SendMessage"]

    /// The long-lived session.
    public static func session(
        executable: String, model: String, instructions: String, dryRun: Bool, budgetUSD: Double, directory: String
    ) -> StewardLaunch {
        StewardLaunch(
            executable: executable,
            arguments: ["-p", "--name", "steward", "--model", model] + common(instructions: instructions, tools: dryRun ? [] : tools, budgetUSD: budgetUSD) + [
                "--permission-mode", "bypassPermissions",
                "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
            ],
            environment: ProgramFinder.cleanEnvironment(), directory: directory
        )
    }

    /// One question without any tool: the case set and the generalization.
    public static func question(executable: String, model: String, instructions: String, budgetUSD: Double, directory: String) -> StewardLaunch {
        StewardLaunch(
            executable: executable,
            arguments: ["-p", "--model", model] + common(instructions: instructions, tools: [], budgetUSD: budgetUSD) + ["--output-format", "stream-json", "--verbose"],
            environment: ProgramFinder.cleanEnvironment(), directory: directory
        )
    }

    /// The budget stops one runaway turn, which Heatwave sees only when it ends.
    private static func common(instructions: String, tools: [String], budgetUSD: Double) -> [String] {
        [
            "--system-prompt-file", instructions, "--tools", tools.joined(separator: ","),
            "--setting-sources", "", "--strict-mcp-config", "--disable-slash-commands", "--no-session-persistence",
            "--max-budget-usd", String(format: "%.2f", max(0.01, budgetUSD)),
        ]
    }
}

/// A running session: lines in, events out.
public protocol StewardTransport: AnyObject, Sendable {
    var pid: Int32 { get }
    /// Ends when the process ends.
    var events: AsyncStream<StewardEvent> { get }
    func send(_ text: String) throws
    func stop()
    /// The end of stderr, for the reason of a failure.
    var errorText: String { get }
}

/// Starts sessions and asks single questions; tests replace it.
public protocol StewardRunner: Sendable {
    func start(_ launch: StewardLaunch) throws -> any StewardTransport
    /// The text of the answer and its cost.
    func ask(_ launch: StewardLaunch, text: String, timeout: Double) async throws -> (text: String, costUSD: Double)
}

public struct StewardFailure: Error, Equatable, Sendable, CustomStringConvertible {
    public var description: String
    public init(_ description: String) { self.description = description }
}

public struct SystemStewardRunner: StewardRunner {
    public init() {}

    public func start(_ launch: StewardLaunch) throws -> any StewardTransport { try StewardProcess(launch) }

    public func ask(_ launch: StewardLaunch, text: String, timeout: Double) async throws -> (text: String, costUSD: Double) {
        let process = try StewardProcess(launch)
        let watchdog = Task {
            try await Task.sleep(for: .seconds(timeout))
            process.stop()
        }
        defer { watchdog.cancel() }
        try process.sendRaw(Data(text.utf8))
        process.closeInput()
        return try await withTaskCancellationHandler {
            for await event in process.events {
                guard case let .result(result) = event else { continue }
                if result.isError { throw StewardFailure(String(result.text.prefix(200))) }
                return (result.text, result.costUSD)
            }
            try Task.checkCancellation()
            throw Self.noAnswer(process)
        } onCancel: {
            process.stop()
        }
    }

    private static func noAnswer(_ process: StewardProcess) -> StewardFailure {
        StewardFailure(process.errorText.isEmpty ? "no answer from Claude Code" : process.errorText)
    }
}

/// `claude` as a child process. When Heatwave ends, even by a crash, the pipe to its
/// stdin closes and the session ends too.
public final class StewardProcess: StewardTransport, @unchecked Sendable {
    private let process = Process()
    private let input = Pipe()
    private let lock = NSLock()
    private var errorTail = Data()
    public let events: AsyncStream<StewardEvent>
    public let pid: Int32

    static let errorLimit = 2_000

    public init(_ launch: StewardLaunch) throws {
        process.executableURL = URL(fileURLWithPath: launch.executable)
        process.arguments = launch.arguments
        process.environment = launch.environment
        process.currentDirectoryURL = URL(fileURLWithPath: launch.directory)
        let output = Pipe(), errors = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        let (events, continuation) = AsyncStream.makeStream(of: StewardEvent.self)
        self.events = events
        // A write to a session that just died must be an error, not a SIGPIPE.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        do { try process.run() } catch { throw StewardFailure("cannot start \(launch.executable): \(error.localizedDescription)") }
        pid = process.processIdentifier
        Thread.detachNewThread {
            var rest = Data()
            while true {
                let data = output.fileHandleForReading.availableData
                if data.isEmpty { break }
                rest.append(data)
                while let end = rest.firstIndex(of: UInt8(ascii: "\n")) {
                    for event in StewardEvent.parse(Data(rest[..<end])) { continuation.yield(event) }
                    rest = Data(rest[rest.index(after: end)...])
                }
            }
            if !rest.isEmpty { for event in StewardEvent.parse(rest) { continuation.yield(event) } }
            continuation.finish()
        }
        errors.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let self else { handle.readabilityHandler = nil; return }
            self.lock.withLock { self.errorTail = Data((self.errorTail + data).suffix(Self.errorLimit)) }
        }
    }

    public var errorText: String {
        lock.withLock { String(decoding: errorTail, as: UTF8.self) }.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// One user message as a line of JSON.
    public func send(_ text: String) throws {
        let message: [String: Any] = ["type": "user", "message": ["role": "user", "content": text]]
        try sendRaw(try JSONSerialization.data(withJSONObject: message) + Data("\n".utf8))
    }

    func sendRaw(_ data: Data) throws {
        do { try input.fileHandleForWriting.write(contentsOf: data) } catch { throw StewardFailure("the session does not read its input") }
    }

    func closeInput() { try? input.fileHandleForWriting.close() }

    public func stop() {
        closeInput()
        if process.isRunning { process.terminate() }
    }
}
