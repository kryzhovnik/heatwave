import AppKit
import Foundation

/// Performs a problem's action. Each target is re-checked (pid + start time) right
/// before acting, so a pid reused since the sample is never touched.
///
/// Blocking: `simctl shutdown` takes seconds. Call it off the main actor.
public struct Actions: Sendable {
    public enum Failure: Error, Equatable, Sendable, CustomStringConvertible {
        /// The target no longer runs (or its pid now belongs to another process).
        case gone(String)
        case failed(String)

        public var description: String {
            switch self {
            case let .gone(message), let .failed(message): message
            }
        }
    }

    /// The start time of the process with this pid now; nil when there is none.
    var startMicros: @Sendable (Int32) -> UInt64?
    /// Sends SIGTERM; returns 0 or the errno.
    var terminate: @Sendable (Int32) -> Int32
    /// Asks an app to quit; false when the pid is no app or it refuses the request.
    var quitApp: @Sendable (Int32) -> Bool
    /// Runs a command; returns its exit status.
    var run: @Sendable (_ executable: String, _ arguments: [String]) -> Int32

    public init() {
        startMicros = { SystemLibprocReader.startMicros(pid: $0) }
        terminate = { Darwin.kill($0, SIGTERM) == 0 ? 0 : errno }
        quitApp = { NSRunningApplication(processIdentifier: $0)?.terminate() ?? false }
        run = { executable, arguments in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            do { try process.run() } catch { return -1 }
            process.waitUntilExit()
            return process.terminationStatus
        }
    }

    init(
        startMicros: @escaping @Sendable (Int32) -> UInt64?,
        terminate: @escaping @Sendable (Int32) -> Int32,
        run: @escaping @Sendable (String, [String]) -> Int32,
        quitApp: @escaping @Sendable (Int32) -> Bool = { _ in false }
    ) {
        self.startMicros = startMicros
        self.terminate = terminate
        self.run = run
        self.quitApp = quitApp
    }

    /// The one entry point: what the notification button and the popover row call.
    public func perform(_ action: Problem.Action) throws(Failure) {
        switch action {
        case let .kill(identity, name): try kill(identity, name: name)
        case let .stop(respawner): try stop(respawner)
        case let .quit(identity, name): try quit(identity, name: name)
        }
    }

    /// SIGTERM to the process, if it still is the one the rule saw.
    public func kill(_ identity: ProcessIdentity, name: String) throws(Failure) {
        guard startMicros(identity.pid) == identity.startMicros else { throw .gone("\(name) is no longer running") }
        let error = terminate(identity.pid)
        guard error == 0 else { throw .failed("Cannot kill \(name): \(String(cString: strerror(error)))") }
    }

    /// Asks the app to quit, if it still is the one the rule saw.
    public func quit(_ identity: ProcessIdentity, name: String) throws(Failure) {
        guard startMicros(identity.pid) == identity.startMicros else { throw .gone("\(name) is no longer running") }
        guard quitApp(identity.pid) else { throw .failed("\(name) did not accept the request to quit") }
    }

    /// Stops a respawner: `xcrun simctl shutdown <udid>` for a simulator, if its
    /// `launchd_sim` still is the one the rule saw.
    public func stop(_ respawner: Problem.Respawner) throws(Failure) {
        switch respawner {
        case let .simulator(device):
            guard startMicros(device.launchd.pid) == device.launchd.startMicros else {
                throw .gone("\(device.displayName) is no longer running")
            }
            let status = run("/usr/bin/xcrun", ["simctl", "shutdown", device.udid])
            guard status == 0 else {
                throw .failed("Cannot shut down \(device.displayName): simctl exited with status \(status)")
            }
        }
    }
}
