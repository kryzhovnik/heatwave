import Darwin
import Synchronization

/// Reads processes through `sysctl` and libproc.
///
/// - One `sysctl(KERN_PROC_ALL)` lists every process with pid, ppid, uid, comm and
///   start time, root ones included (0.06 ms for 650 processes; `proc_listallpids`
///   plus a `sysctl` per pid costs 4 ms, and `PROC_PIDT_SHORTBSDINFO` has no start time).
/// - `proc_pid_rusage(RUSAGE_INFO_V4)` gives CPU time and footprint, but only for
///   the user's own processes (EPERM for root and other users), so it is called
///   only for processes with our uid.
/// - `proc_pidpath` gives the path and the name; read once per process and cached.
public final class SystemLibprocReader: LibprocReader {
    private let timebase: MachTimebase
    private let names = Mutex<[ProcessIdentity: Name]>([:])

    private struct Name: Sendable {
        var name: String
        var path: String?
        /// The 16-char `comm` the entry was read with: `exec` keeps pid and start
        /// time but changes `comm`, so a changed `comm` means the path is stale.
        var comm: String
    }

    public init(timebase: MachTimebase = .current) {
        self.timebase = timebase
    }

    public func readProcesses() -> [ProcessReading] {
        let processes = Self.allProcesses()
        let known = names.withLock { $0 }
        var seen: [ProcessIdentity: Name] = [:]
        seen.reserveCapacity(processes.count)
        let readings = read(processes, known: known, seen: &seen)
        names.withLock { $0 = seen }
        return readings
    }

    /// From one `KERN_PROC_ALL` list, filtered by parent: one call instead of
    /// `proc_listchildpids` plus a sysctl per child for the start time. Measured: any
    /// `sysctl(KERN_PROC…)` can block for 30–75 s while a simulator boots.
    public func readChildren(of parents: Set<Int32>) -> [ProcessReading] {
        let processes = Self.allProcesses().filter { parents.contains($0.kp_eproc.e_ppid) }
        let known = names.withLock { $0 }
        var seen: [ProcessIdentity: Name] = [:]
        let readings = read(processes, known: known, seen: &seen)
        // Added to the cache, not replacing it: the next full read prunes it.
        names.withLock { $0.merge(seen) { _, new in new } }
        return readings
    }

    private func read(
        _ processes: [kinfo_proc], known: [ProcessIdentity: Name], seen: inout [ProcessIdentity: Name]
    ) -> [ProcessReading] {
        let nowTicks = mach_absolute_time()
        let ownUID = getuid()
        var readings: [ProcessReading] = []
        readings.reserveCapacity(processes.count)

        for info in processes {
            let pid = info.kp_proc.p_pid
            guard pid > 0 else { continue }
            let start = info.kp_proc.p_un.__p_starttime
            let identity = ProcessIdentity(
                pid: pid, startMicros: UInt64(start.tv_sec) * 1_000_000 + UInt64(start.tv_usec)
            )
            let comm = withUnsafeBytes(of: info.kp_proc.p_comm) { raw in
                String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
            }
            let name = known[identity].flatMap { $0.comm == comm ? $0 : nil } ?? Self.name(pid: pid, comm: comm)
            seen[identity] = name
            var reading = ProcessReading(
                pid: pid, ppid: info.kp_eproc.e_ppid, uid: info.kp_eproc.e_ucred.cr_uid,
                name: name.name, path: name.path, startMicros: identity.startMicros
            )
            if reading.uid == ownUID, !readUsage(into: &reading, nowTicks: nowTicks), errno == ESRCH {
                continue  // exited during the scan
            }
            readings.append(reading)
        }
        return readings
    }

    /// The start time of a running process, microseconds since 1970; nil when no
    /// process has this pid. `Actions` re-checks a target with it.
    public static func startMicros(pid: Int32) -> UInt64? {
        allProcesses().first { $0.kp_proc.p_pid == pid }.map {
            let start = $0.kp_proc.p_un.__p_starttime
            return UInt64(start.tv_sec) * 1_000_000 + UInt64(start.tv_usec)
        }
    }

    public func arguments(pid: Int32) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return nil }
        return Self.parseProcargs2(Array(buffer.prefix(size)))
    }

    /// `KERN_PROCARGS2` layout: argc (Int32), the executable path, NUL padding, then
    /// argc NUL-terminated arguments, then the environment.
    static func parseProcargs2(_ bytes: [UInt8]) -> [String]? {
        guard bytes.count >= 4 else { return nil }
        let argc = bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        var index = 4
        while index < bytes.count, bytes[index] != 0 { index += 1 }  // executable path
        while index < bytes.count, bytes[index] == 0 { index += 1 }  // padding
        var arguments: [String] = []
        while arguments.count < Int(argc), index < bytes.count {
            let start = index
            while index < bytes.count, bytes[index] != 0 { index += 1 }
            arguments.append(String(decoding: bytes[start..<index], as: UTF8.self))
            index += 1
        }
        return arguments
    }

    private func readUsage(into reading: inout ProcessReading, nowTicks: UInt64) -> Bool {
        var usage = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(reading.pid, RUSAGE_INFO_V4, $0)
            }
        }
        guard result == 0 else { return false }
        reading.cpuNanos = timebase.nanoseconds(usage.ri_user_time &+ usage.ri_system_time)
        reading.memoryBytes = usage.ri_phys_footprint
        reading.cpuSource = .rusage
        if nowTicks > usage.ri_proc_start_abstime {
            reading.lifetimeNanos = timebase.nanoseconds(nowTicks - usage.ri_proc_start_abstime)
        }
        return true
    }

    private static func allProcesses() -> [kinfo_proc] {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL]
        let stride = MemoryLayout<kinfo_proc>.stride
        for _ in 0..<3 {
            var size = 0
            guard sysctl(&mib, 3, nil, &size, nil, 0) == 0 else { return [] }
            var buffer = [kinfo_proc](repeating: kinfo_proc(), count: size / stride + 32)
            size = buffer.count * stride
            if sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 { return Array(buffer.prefix(size / stride)) }
            guard errno == ENOMEM else { return [] }  // more processes than room: try again
        }
        return []
    }

    /// The basename of an executable path, or, when the basename is a version
    /// ("2.1.337" in `~/.local/share/claude/versions/2.1.337`), the nearest directory
    /// above it that is neither a version nor `versions` ("claude").
    static func displayName(path: String) -> String {
        func isVersion(_ part: Substring) -> Bool {
            part.contains { $0.isNumber } && part.allSatisfy { $0.isNumber || $0 == "." }
        }
        let parts = path.split(separator: "/")
        guard let last = parts.last else { return path }
        guard isVersion(last) else { return String(last) }
        let name = parts.dropLast().last { !isVersion($0) && $0 != "versions" }
        return name.map(String.init) ?? String(last)
    }

    /// The `proc_pidpath` basename (`comm` is cut at 16 characters); `comm` when the
    /// path is unreadable.
    private static func name(pid: pid_t, comm: String) -> Name {
        var buffer = [CChar](repeating: 0, count: Int(4 * MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        if length > 0 {
            let path = String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
            return Name(name: displayName(path: path), path: path, comm: comm)
        }
        return Name(name: comm, path: nil, comm: comm)
    }
}
