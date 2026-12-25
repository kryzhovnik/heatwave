import Darwin
import Foundation
import Security

/// Runs a short command and returns its output; nil when it fails or takes too long.
enum Command {
    static func output(
        _ executable: String, _ arguments: [String], environment: [String: String]? = nil,
        directory: String? = nil, timeout: Double = 10, anyStatus: Bool = false
    ) -> (data: Data, status: Int32)? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let environment { process.environment = environment }
        if let directory { process.currentDirectoryURL = URL(fileURLWithPath: directory) }
        let pipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let watchdog = DispatchWorkItem { process.terminate() }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: watchdog)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        watchdog.cancel()
        guard process.terminationReason == .exit, anyStatus || process.terminationStatus == 0 else { return nil }
        return (data, process.terminationStatus)
    }
}

/// Where a program is when the app has no shell PATH.
public enum ProgramFinder {
    static let directories = [".local/bin", ".claude/local"]
    static let systemDirectories = ["/opt/homebrew/bin", "/usr/local/bin"]

    public static func find(
        _ name: String, home: String = NSHomeDirectory(),
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> String? {
        (directories.map { "\(home)/\($0)" } + systemDirectories).map { "\($0)/\(name)" }.first(where: isExecutable)
    }

    /// The environment for Claude Code: Heatwave may itself run under a session (in a
    /// test), and the marks of that session must not reach the child.
    public static func cleanEnvironment(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var clean = environment.filter { !$0.key.hasPrefix("CLAUDE") }
        clean["PATH"] = systemDirectories.joined(separator: ":") + ":/usr/bin:/bin:/usr/sbin:/sbin"
        return clean
    }
}

public struct SystemClaudeSessionReader: ClaudeSessionReader {
    public init() {}

    public func sessions(claudePath: String?) -> [ClaudeSession]? {
        guard let path = claudePath ?? ProgramFinder.find("claude"),
              let output = Command.output(path, ["agents", "--json"], environment: ProgramFinder.cleanEnvironment()) else { return nil }
        return ClaudeSession.parse(output.data)
    }
}

public struct SystemMemoryPressureReader: MemoryPressureReader {
    public init() {}

    public func pressure() -> MemoryPressure? {
        var level: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 else { return nil }
        return MemoryPressure(level: level)
    }

    public func swap() -> SwapUse? {
        var usage = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        guard sysctlbyname("vm.swapusage", &usage, &size, nil, 0) == 0 else { return nil }
        return SwapUse(usedBytes: usage.xsu_used, totalBytes: usage.xsu_total)
    }
}

public struct SystemHeavyQueueReader: HeavyQueueReader {
    private let directory = NSHomeDirectory() + "/.cache/heavy"
    static let logTailBytes: UInt64 = 64_000

    public init() {}

    public func status(pool: String) -> String? {
        guard let heavy = ProgramFinder.find("heavy"), FileManager.default.fileExists(atPath: "\(directory)/\(pool)"),
              let output = Command.output(heavy, ["--dir", directory, "--pool", pool, "--status"]) else { return nil }
        return String(decoding: output.data, as: UTF8.self)
    }

    public func log() -> String? {
        guard let file = FileHandle(forReadingAtPath: directory + "/log.jsonl") else { return nil }
        defer { try? file.close() }
        let end = (try? file.seekToEnd()) ?? 0
        try? file.seek(toOffset: end > Self.logTailBytes ? end - Self.logTailBytes : 0)
        return (try? file.readToEnd()).map { String(decoding: $0, as: UTF8.self) }
    }
}

public struct SystemGitReader: GitReader {
    public init() {}

    private func git(_ directory: String, _ arguments: [String]) -> String? {
        Command.output("/usr/bin/git", ["-C", directory] + arguments).map {
            String(decoding: $0.data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    public func branch(directory: String) -> String? { git(directory, ["branch", "--show-current"]).flatMap { $0.isEmpty ? nil : $0 } }

    public func repository(directory: String) -> String? {
        git(directory, ["rev-parse", "--path-format=absolute", "--git-common-dir"])
    }

    /// `merge-tree` works in memory and exits with 1 on a conflict.
    public func mergesCleanly(directory: String, _ first: String, _ second: String) -> Bool? {
        let arguments = ["-C", directory, "merge-tree", "--write-tree", "--no-messages", first, second]
        switch Command.output("/usr/bin/git", arguments, anyStatus: true)?.status {
        case 0: return true
        case 1: return false
        default: return nil
        }
    }
}

/// One process at a time through libproc and `KERN_PROCARGS2`, never `KERN_PROC_ALL`,
/// which can block for a minute while a simulator boots.
public struct SystemProcessDetailReader: ProcessDetailReader {
    private let libproc = SystemLibprocReader()

    public init() {}

    public func parent(pid: Int32) -> Int32? {
        var info = proc_bsdshortinfo()
        let size = Int32(MemoryLayout<proc_bsdshortinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &info, size) == size else { return nil }
        return Int32(bitPattern: info.pbsi_ppid)
    }

    public func name(pid: Int32) -> String? {
        path(pid: pid).map(SystemLibprocReader.displayName(path:))
    }

    private func path(pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(4 * MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    public func arguments(pid: Int32) -> [String]? { libproc.arguments(pid: pid) }

    public func claudeSessionID(pid: Int32) -> String? {
        guard let bytes = SystemLibprocReader.procargs2(pid: pid) else { return nil }
        return Self.sessionID(inProcargs2: bytes)
    }

    /// Reads only this one variable: the environment also holds secrets.
    static func sessionID(inProcargs2 bytes: [UInt8]) -> String? {
        let name = Data("\0CLAUDE_CODE_SESSION_ID=".utf8)
        guard let start = Data(bytes).range(of: name)?.upperBound else { return nil }
        let value = String(decoding: bytes[start...].prefix { $0 != 0 }, as: UTF8.self)
        return value.isEmpty ? nil : value
    }

    public func workingDirectory(pid: Int32) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        let path = withUnsafeBytes(of: info.pvi_cdir.vip_path) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
        return path.isEmpty ? nil : path
    }

    public func listeningPorts(pid: Int32) -> [Int] {
        let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard size > 0 else { return [] }
        var files = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / MemoryLayout<proc_fdinfo>.stride)
        let filled = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &files, size)
        guard filled > 0 else { return [] }
        var ports: Set<Int> = []
        for file in files.prefix(Int(filled) / MemoryLayout<proc_fdinfo>.stride) where file.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
            var info = socket_fdinfo()
            let wanted = Int32(MemoryLayout<socket_fdinfo>.size)
            guard proc_pidfdinfo(pid, file.proc_fd, PROC_PIDFDSOCKETINFO, &info, wanted) == wanted,
                  info.psi.soi_kind == SOCKINFO_TCP, info.psi.soi_proto.pri_tcp.tcpsi_state == TSI_S_LISTEN else { continue }
            let port = UInt16(truncatingIfNeeded: info.psi.soi_proto.pri_tcp.tcpsi_ini.insi_lport)
            ports.insert(Int(UInt16(bigEndian: port)))
        }
        return ports.sorted()
    }

    /// `responsibility_get_pid_responsible_for_pid` is not in a public header (Activity
    /// Monitor uses it); without it a virtual machine has no app and no action.
    public func responsible(pid: Int32) -> Int32? {
        typealias Function = @convention(c) (pid_t) -> pid_t
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid") else { return nil }
        let result = unsafeBitCast(symbol, to: Function.self)(pid)
        return result > 0 && result != pid ? result : nil
    }

    public func mainExecutable(ofApp bundle: String) -> String? { Bundle(path: bundle)?.executablePath }

    public func canRunVirtualMachines(executable: String) -> Bool {
        var code: SecStaticCode?
        var information: CFDictionary?
        guard SecStaticCodeCreateWithPath(URL(filePath: executable) as CFURL, [], &code) == errSecSuccess, let code,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
              let entitlements = (information as? [String: Any])?[kSecCodeInfoEntitlementsDict as String] as? [String: Any]
        else { return false }
        return entitlements["com.apple.security.virtualization"] as? Bool == true
    }
}

/// Follows `~/Library/Logs/CoreSimulator/CoreSimulator.log` with a file event source, so
/// the process that sent a request is looked up while it runs. The log rotates to
/// `CoreSimulator.prev.log` about once a day.
public final class SystemSimulatorLogSource: SimulatorLogSource, @unchecked Sendable {
    // All state is used on `queue` only.
    private let queue = DispatchQueue(label: "io.samsonov.Heatwave.simulator-log")
    private let directory: URL
    private let details: any ProcessDetailReader
    private var file: FileHandle?
    private var source: (any DispatchSourceFileSystemObject)?
    private var rest = Data()
    private var handler: (@Sendable (SimulatorLogUpdate) -> Void)?

    public init(
        directory: URL = FileManager.default.homeDirectoryForCurrentUser
            .appending(components: "Library", "Logs", "CoreSimulator"),
        details: any ProcessDetailReader = SystemProcessDetailReader()
    ) {
        self.directory = directory
        self.details = details
    }

    public func start(_ handler: @escaping @Sendable (SimulatorLogUpdate) -> Void) {
        queue.async { [self] in
            guard self.handler == nil else { return }
            self.handler = handler
            var requests: [SimulatorRequest] = []
            var first: Date?
            for name in ["CoreSimulator.prev.log", "CoreSimulator.log"] {
                guard let data = try? Data(contentsOf: directory.appending(component: name), options: .alwaysMapped) else { continue }
                let lines = Self.requestLines(in: data)
                if first == nil {
                    first = SimulatorRequest.date(
                        of: Substring(String(decoding: data.prefix(20), as: UTF8.self)), now: Date(), calendar: .current
                    )
                }
                requests += lines.compactMap { SimulatorRequest.parse(Substring($0), now: Date()) }
            }
            handler(.history(requests.sorted { $0.date < $1.date }, from: first))
            open(atEnd: true)
        }
    }

    public func stop() {
        queue.async { [self] in
            handler = nil
            close()
        }
    }

    private func close() {
        source?.cancel()
        source = nil
        file = nil
        rest = Data()
    }

    private func open(atEnd: Bool) {
        close()
        guard handler != nil else { return }
        guard let file = try? FileHandle(forReadingFrom: directory.appending(component: "CoreSimulator.log")) else {
            // No simulator ran yet, or the log is between two files.
            queue.asyncAfter(deadline: .now() + 5) { [weak self] in
                guard let self, self.file == nil else { return }
                self.open(atEnd: false)
            }
            return
        }
        self.file = file
        if atEnd { _ = try? file.seekToEnd() }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: file.fileDescriptor, eventMask: [.write, .extend, .rename, .delete], queue: queue
        )
        source.setEventHandler { [weak self, weak source] in
            guard let self, let source else { return }
            let events = source.data
            self.read()
            if !events.isDisjoint(with: [.rename, .delete]) { self.open(atEnd: false) }
        }
        source.resume()
        self.source = source
        if !atEnd { read() }
    }

    private func read() {
        guard let file, let new = try? file.readToEnd(), !new.isEmpty else { return }
        rest.append(new)
        guard let end = rest.lastIndex(of: UInt8(ascii: "\n")) else { return }
        let complete = rest[..<end]
        rest = Data(rest[rest.index(after: end)...])
        var callers: [Int32: Ancestry.Caller?] = [:]
        let observed = Self.requestLines(in: complete).compactMap { line -> ObservedSimulatorRequest? in
            guard let request = SimulatorRequest.parse(Substring(line), now: Date()) else { return nil }
            guard request.isUse else { return ObservedSimulatorRequest(request: request, caller: nil) }
            let caller = callers[request.pid] ?? Ancestry.caller(of: request.pid, details: details)
            callers[request.pid] = caller
            return ObservedSimulatorRequest(request: request, caller: caller)
        }
        if !observed.isEmpty { handler?(.requests(observed)) }
    }

    /// The lines with a device request; the rest of the log (19 MB a day) is skipped as bytes.
    static func requestLines(in data: Data) -> [String] {
        let marker = Data(SimulatorRequest.marker.utf8)
        let newline = UInt8(ascii: "\n")
        var lines: [String] = []
        var from = data.startIndex
        while let found = data.range(of: marker, in: from..<data.endIndex) {
            let start = data[data.startIndex..<found.lowerBound].lastIndex(of: newline).map { $0 + 1 } ?? data.startIndex
            let end = data[found.upperBound...].firstIndex(of: newline) ?? data.endIndex
            lines.append(String(decoding: data[start..<end], as: UTF8.self))
            from = end
        }
        return lines
    }
}
