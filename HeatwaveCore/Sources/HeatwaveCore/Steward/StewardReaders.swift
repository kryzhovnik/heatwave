import Foundation

/// The steward's readers of the system, behind protocols like the sampler's. None of
/// them runs while the steward is off.

public protocol ProcessDetailReader: Sendable {
    func parent(pid: Int32) -> Int32?
    /// The display name, as in `ProcessReading.name`.
    func name(pid: Int32) -> String?
    func arguments(pid: Int32) -> [String]?
    /// `CLAUDE_CODE_SESSION_ID` of the process; nil when it has none or hides its
    /// environment (Apple's own programs do).
    func claudeSessionID(pid: Int32) -> String?
    func workingDirectory(pid: Int32) -> String?
    func listeningPorts(pid: Int32) -> [Int]
    /// The app that macOS holds responsible for a process. For a command in a terminal it
    /// is the terminal, so alone it does not tell whose process it is.
    func responsible(pid: Int32) -> Int32?
    func mainExecutable(ofApp bundle: String) -> String?
    func kind(ofApp bundle: String) -> AppKind
    /// macOS lets only a program with the virtualization entitlement start a machine.
    func canRunVirtualMachines(executable: String) -> Bool
}

public enum AppKind: Sendable, Equatable {
    case terminalOrEditor
    /// Many terminals and IDEs declare no more than this category, and so does Docker.
    case developerTool
    case other

    private static let sourceCode: Set<String> = ["public.source-code", "public.shell-script", "public.swift-source", "public.c-source"]
    private static let sourceExtensions: Set<String> = ["c", "py", "rb", "sh", "swift", "js"]

    public init(info: [String: Any]) {
        let types = info["CFBundleDocumentTypes"] as? [[String: Any]] ?? []
        let isTerminalOrEditor = types.contains { type in
            switch type["CFBundleTypeRole"] as? String {
            case "Shell": true
            case "Editor":
                !Self.sourceCode.isDisjoint(with: type["LSItemContentTypes"] as? [String] ?? [])
                    || !Self.sourceExtensions.isDisjoint(with: type["CFBundleTypeExtensions"] as? [String] ?? [])
            default: false
            }
        }
        self = if isTerminalOrEditor { .terminalOrEditor }
            else if info["LSApplicationCategoryType"] as? String == "public.app-category.developer-tools" { .developerTool }
            else { .other }
    }
}

public protocol ClaudeSessionReader: Sendable {
    /// Nil when Claude Code could not tell.
    func sessions(claudePath: String?) -> [ClaudeSession]?
}

public protocol MachineReader: Sendable {
    func pressure() -> MemoryPressure?
    func swap() -> SwapUse?
    func bootDate() -> Date?
}

public protocol HeavyQueueReader: Sendable {
    /// `heavy --status` of a pool; nil without `heavy`.
    func status(pool: String) -> String?
    /// The last part of `log.jsonl`.
    func log() -> String?
}

public protocol GitReader: Sendable {
    func branch(directory: String) -> String?
    /// The repository all its worktrees share.
    func repository(directory: String) -> String?
    /// Nil when git cannot tell.
    func mergesCleanly(directory: String, _ first: String, _ second: String) -> Bool?
}

/// One line of the CoreSimulator log with the owner of the process that sent it,
/// looked up at once: `simctl` lives for a second or two.
public struct ObservedSimulatorRequest: Sendable, Equatable {
    public var request: SimulatorRequest
    public var caller: Ancestry.Caller?

    public init(request: SimulatorRequest, caller: Ancestry.Caller?) {
        self.request = request
        self.caller = caller
    }
}

public protocol SimulatorLogSource: Sendable {
    /// Reads what the log already has, then follows it. The handler runs on a queue of
    /// the source.
    func start(_ handler: @escaping @Sendable (SimulatorLogUpdate) -> Void)
    func stop()
}

public enum SimulatorLogUpdate: Sendable, Equatable {
    /// The requests the log had at the start, without callers, and its first time.
    case history([SimulatorRequest], from: Date?)
    case requests([ObservedSimulatorRequest])
}
