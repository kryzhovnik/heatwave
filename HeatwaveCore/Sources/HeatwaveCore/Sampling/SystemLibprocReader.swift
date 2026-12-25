import Darwin
import Synchronization

/// Reads processes through `sysctl` and libproc.
///
/// - One `sysctl(KERN_PROC_ALL)` lists every process with pid, ppid, uid, comm and
///   start time, root ones included (`proc_listallpids` plus a `sysctl` per pid costs
///   4 ms, and `PROC_PIDT_SHORTBSDINFO` has no start time). It writes into a buffer
///   kept between calls that grows when the list does not fit (ENOMEM), so a call
///   is one `sysctl` with no size probe and no new buffer.
/// - `proc_pid_rusage(RUSAGE_INFO_V0)` gives CPU time, footprint and start time, but
///   only for the user's own processes (EPERM for root and other users), so it is
///   called only for processes with our uid. V0 has every field read here and costs
///   about a third less than V4 (0.39 against 0.57 µs a call over 409 processes).
/// - `proc_pidpath` gives the path and the name; read once per process and cached.
///   The cache is updated in place, and a process's `comm` is compared as bytes.
/// - A quiet process (less than `quietPercent` of a core since its previous read) is
///   read on one call of `readProcesses` in `quietReadEvery` (by pid, so the reads
///   spread over the calls): most of the user's ~450 processes sleep, and rusage on
///   all of them every tick was the larger part of the sampler's own CPU. The other
///   calls return its reading with `cpuDeferred` set and no CPU; the history keeps its
///   counter, so the next read gives the CPU over the whole time between. A process
///   that wakes up is seen at most `quietReadEvery` ticks late.
public final class SystemLibprocReader: LibprocReader {
    private let timebase: MachTimebase
    private let quietPercent: Double
    private let quietReadEvery: Int
    private let state = Mutex(State())

    private struct State: Sendable {
        var entries: [ProcessIdentity: Entry] = [:]
        var calls = 0
        /// The `KERN_PROC_ALL` buffer, kept between calls.
        var buffer = ProcBuffer()
    }

    /// `kinfo_proc` holds kernel addresses, so it is not `Sendable`; they are never
    /// followed here, and the buffer has one owner at a time (moved out of the lock).
    private struct ProcBuffer: @unchecked Sendable {
        var list: [kinfo_proc] = []
    }

    private struct Entry: Sendable {
        var name: String
        var path: String?
        /// The `comm` the entry was read with: `exec` keeps pid and start time but
        /// changes `comm`, so a changed `comm` means the path is stale.
        var comm: Comm
        /// The last rusage read: CPU and footprint, and when (mach ticks).
        var cpuNanos: UInt64?
        var memoryBytes: UInt64?
        var readTicks: UInt64 = 0
        var quiet = false
        /// The number of the last call that listed the process.
        var seen = 0
    }

    /// `kinfo_proc.p_comm` as bytes: at most 16 characters and a NUL.
    private struct Comm: Equatable, Sendable {
        var low: UInt64
        var high: UInt64

        init(_ info: kinfo_proc) {
            (low, high) = withUnsafeBytes(of: info.kp_proc.p_comm) {
                ($0.loadUnaligned(fromByteOffset: 0, as: UInt64.self), $0.loadUnaligned(fromByteOffset: 8, as: UInt64.self))
            }
        }

        static func string(_ info: kinfo_proc) -> String {
            withUnsafeBytes(of: info.kp_proc.p_comm) { raw in
                String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
            }
        }
    }

    /// `quietReadEvery` 1 reads every process on every call.
    public init(timebase: MachTimebase = .current, quietPercent: Double = 0.5, quietReadEvery: Int = 5) {
        self.timebase = timebase
        self.quietPercent = quietPercent
        self.quietReadEvery = max(1, quietReadEvery)
    }

    public func readProcesses() -> [ProcessReading] {
        // Out of the lock while reading: the sysctl can block for a minute.
        var current = state.withLock { state in
            state.calls += 1
            return take(&state)
        }
        let count = Self.listAll(into: &current.buffer.list)
        let buffer = current.buffer
        let readings = buffer.list.withUnsafeBufferPointer { all in
            read(all.prefix(count), state: &current, quietCall: current.calls)
        }
        // Forget the processes this call did not list.
        let call = current.calls
        if current.entries.count > readings.count {
            let gone = current.entries.compactMap { $0.value.seen == call ? nil : $0.key }
            for identity in gone { current.entries.removeValue(forKey: identity) }
        }
        state.withLock { $0 = current }
        return readings
    }

    /// From one `KERN_PROC_ALL` list, filtered by parent: one call instead of
    /// `proc_listchildpids` plus a sysctl per child for the start time. Measured: any
    /// `sysctl(KERN_PROC…)` can block for 30–75 s while a simulator boots.
    public func readChildren(of parents: Set<Int32>) -> [ProcessReading] {
        var current = state.withLock { take(&$0) }
        let count = Self.listAll(into: &current.buffer.list)
        let buffer = current.buffer
        // Every child is read: the crash-loop rule needs each one's CPU. Its entry is
        // added to the cache; the next full read forgets it once it is gone.
        let readings = buffer.list.withUnsafeBufferPointer { all in
            read(all.prefix(count).lazy.filter { parents.contains($0.kp_eproc.e_ppid) }, state: &current, quietCall: nil)
        }
        state.withLock { $0 = current }
        return readings
    }

    /// Moves the state out of the lock, leaving an empty one, so it is mutated in
    /// place (one owner, no copy) while unlocked.
    private func take(_ state: inout State) -> State {
        let current = state
        state = State()
        return current
    }

    /// `quietCall` is the number of the `readProcesses` call, which picks the quiet
    /// processes due for a read; nil reads every process.
    private func read(
        _ processes: some Sequence<kinfo_proc>, state: inout State, quietCall: Int?
    ) -> [ProcessReading] {
        let nowTicks = mach_absolute_time()
        let ownUID = getuid()
        let call = state.calls
        var readings: [ProcessReading] = []
        readings.reserveCapacity(state.entries.count + 32)

        for info in processes {
            let pid = info.kp_proc.p_pid
            guard pid > 0 else { continue }
            let start = info.kp_proc.p_un.__p_starttime
            let identity = ProcessIdentity(
                pid: pid, startMicros: UInt64(start.tv_sec) * 1_000_000 + UInt64(start.tv_usec)
            )
            let comm = Comm(info)
            var index = state.entries.index(forKey: identity)
            if index == nil || state.entries.values[index!].comm != comm {
                state.entries[identity] = Self.entry(pid: pid, comm: comm, name: Comm.string(info))
                index = state.entries.index(forKey: identity)
            }
            let entry = state.entries.values[index!]
            var reading = ProcessReading(
                pid: pid, ppid: info.kp_eproc.e_ppid, uid: info.kp_eproc.e_ucred.cr_uid,
                name: entry.name, path: entry.path, startMicros: identity.startMicros
            )
            if reading.uid == ownUID {
                if entry.quiet, let quietCall, (quietCall + Int(pid)) % quietReadEvery != 0 {
                    reading.cpuDeferred = true
                    reading.memoryBytes = entry.memoryBytes
                } else if readUsage(into: &reading, nowTicks: nowTicks) {
                    let quiet = isQuiet(previous: entry, cpuNanos: reading.cpuNanos!, nowTicks: nowTicks)
                    state.entries.values[index!].quiet = quiet
                    state.entries.values[index!].cpuNanos = reading.cpuNanos
                    state.entries.values[index!].memoryBytes = reading.memoryBytes
                    state.entries.values[index!].readTicks = nowTicks
                } else if errno == ESRCH {
                    state.entries.remove(at: index!)
                    continue  // exited during the scan
                }
            }
            state.entries.values[index!].seen = call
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
        Self.procargs2(pid: pid).flatMap(Self.parseProcargs2)
    }

    /// The raw `KERN_PROCARGS2` buffer: arguments and environment.
    static func procargs2(pid: Int32) -> [UInt8]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return nil }
        return Array(buffer.prefix(size))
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

    /// Whether the process used less than `quietPercent` of a core since its
    /// previous read; never on its first read.
    private func isQuiet(previous: Entry, cpuNanos: UInt64, nowTicks: UInt64) -> Bool {
        guard let before = previous.cpuNanos, cpuNanos >= before, nowTicks > previous.readTicks else { return false }
        let elapsed = Double(timebase.nanoseconds(nowTicks - previous.readTicks))
        return Double(cpuNanos - before) < elapsed * quietPercent / 100
    }

    private func readUsage(into reading: inout ProcessReading, nowTicks: UInt64) -> Bool {
        var usage = rusage_info_v0()
        let result = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(reading.pid, RUSAGE_INFO_V0, $0)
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

    /// Lists every process into `buffer`, growing it when they do not fit; returns
    /// how many it holds (0 on failure).
    private static func listAll(into buffer: inout [kinfo_proc]) -> Int {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL]
        let stride = MemoryLayout<kinfo_proc>.stride
        if buffer.isEmpty { buffer = [kinfo_proc](repeating: kinfo_proc(), count: 1_024) }
        for _ in 0..<4 {
            var size = buffer.count * stride
            if buffer.withUnsafeMutableBytes({ sysctl(&mib, 3, $0.baseAddress, &size, nil, 0) }) == 0 {
                return size / stride
            }
            guard errno == ENOMEM else { return 0 }
            // More processes than room: grow and try again.
            buffer = [kinfo_proc](repeating: kinfo_proc(), count: buffer.count * 2)
        }
        return 0
    }

    /// A one-off list, for `startMicros(pid:)`.
    private static func allProcesses() -> [kinfo_proc] {
        var buffer: [kinfo_proc] = []
        let count = listAll(into: &buffer)
        return Array(buffer.prefix(count))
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
    private static func entry(pid: pid_t, comm: Comm, name commName: String) -> Entry {
        let path = path(pid: pid)
        return Entry(name: path.map(displayName(path:)) ?? commName, path: path, comm: comm)
    }

    static func path(pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(4 * MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}
