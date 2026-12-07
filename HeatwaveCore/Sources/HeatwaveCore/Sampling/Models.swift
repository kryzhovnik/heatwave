import Foundation

/// A process across samples. The start time tells a reused PID from the process
/// that had it before.
public struct ProcessIdentity: Hashable, Codable, Sendable {
    public var pid: Int32
    /// Process start, microseconds since 1970 (`kinfo_proc.p_starttime`; readable for
    /// every process, unlike `ri_proc_start_abstime`).
    public var startMicros: UInt64

    public init(pid: Int32, startMicros: UInt64) {
        self.pid = pid
        self.startMicros = startMicros
    }
}

/// `ProcessInfo.ThermalState` as a value the core can store and compare; also the
/// names `debug.force_thermal_state` accepts.
public enum ThermalState: String, Codable, Sendable, Comparable, CaseIterable {
    case nominal, fair, serious, critical

    private var rank: Int { Self.allCases.firstIndex(of: self)! }
    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rank < rhs.rank }
}

/// Where a process's CPU time came from.
public enum CPUSource: String, Codable, Sendable {
    /// `proc_pid_rusage`: the user's own processes, every tick.
    case rusage
    /// `/bin/ps` cumulative `time`: root and other users' processes, on demand.
    case ps
}

/// One process as the platform readers see it at one moment: cumulative counters,
/// not rates. `ProcessHistory` turns two of these into a CPU percentage.
public struct ProcessReading: Sendable, Equatable {
    public var pid: Int32
    public var ppid: Int32
    public var uid: UInt32
    /// `proc_pidpath` basename; the 16-char `comm` when the path is unreadable.
    public var name: String
    public var path: String?
    public var startMicros: UInt64
    /// Cumulative user + system CPU time, nanoseconds; nil when no reader could see it.
    public var cpuNanos: UInt64?
    /// Time since the process started, nanoseconds; spreads the first-seen CPU credit.
    public var lifetimeNanos: UInt64?
    /// Physical footprint (rusage) or resident size (ps), bytes.
    public var memoryBytes: UInt64?
    public var cpuSource: CPUSource?
    /// rusage could read the process but skipped it this time: it was quiet. No CPU
    /// now (ps does not fill it in either); the next read covers the time between.
    /// The memory is from the last read.
    public var cpuDeferred = false

    public init(
        pid: Int32, ppid: Int32, uid: UInt32, name: String, path: String? = nil,
        startMicros: UInt64, cpuNanos: UInt64? = nil, lifetimeNanos: UInt64? = nil,
        memoryBytes: UInt64? = nil, cpuSource: CPUSource? = nil
    ) {
        self.pid = pid
        self.ppid = ppid
        self.uid = uid
        self.name = name
        self.path = path
        self.startMicros = startMicros
        self.cpuNanos = cpuNanos
        self.lifetimeNanos = lifetimeNanos
        self.memoryBytes = memoryBytes
        self.cpuSource = cpuSource
    }

    public var identity: ProcessIdentity { ProcessIdentity(pid: pid, startMicros: startMicros) }

    public var cpuSeconds: Double? { cpuNanos.map { Double($0) / 1e9 } }

    /// As a snapshot entry with no rate: a process seen only between two ticks.
    var exitedSample: ProcessSample {
        ProcessSample(
            pid: pid, ppid: ppid, uid: uid, name: name, path: path, startMicros: startMicros,
            cpuSeconds: cpuSeconds, memoryBytes: memoryBytes, cpuSource: cpuSource
        )
    }
}

/// One process in a snapshot, with its CPU as a rate.
public struct ProcessSample: Codable, Sendable, Equatable {
    public var pid: Int32
    public var ppid: Int32
    public var uid: UInt32
    public var name: String
    public var path: String?
    public var startMicros: UInt64
    /// Percent of one core since the previous sample (or over the lifetime when the
    /// process is seen for the first time); nil when no reader could see its CPU.
    public var cpuPercent: Double?
    /// Cumulative CPU time since the process started, seconds; nil when no reader
    /// could see it. The crash-loop rule sums it over short-lived processes, whose
    /// `cpuPercent` is a lifetime average.
    public var cpuSeconds: Double?
    public var memoryBytes: UInt64?
    public var cpuSource: CPUSource?

    public init(
        pid: Int32, ppid: Int32, uid: UInt32, name: String, path: String? = nil,
        startMicros: UInt64, cpuPercent: Double? = nil, cpuSeconds: Double? = nil,
        memoryBytes: UInt64? = nil, cpuSource: CPUSource? = nil
    ) {
        self.pid = pid
        self.ppid = ppid
        self.uid = uid
        self.name = name
        self.path = path
        self.startMicros = startMicros
        self.cpuPercent = cpuPercent
        self.cpuSeconds = cpuSeconds
        self.memoryBytes = memoryBytes
        self.cpuSource = cpuSource
    }

    /// The executable a crash loop restarts: the path, or the name when it is unreadable.
    public var executable: String { path ?? name }

    public var identity: ProcessIdentity { ProcessIdentity(pid: pid, startMicros: startMicros) }
}

/// Everything the sampler saw at one tick.
public struct Snapshot: Codable, Sendable, Equatable {
    /// Monotonic seconds (`mach_absolute_time`, stops during sleep); rules use it for windows.
    public var time: Double
    public var date: Date
    public var processes: [ProcessSample]
    /// All cores together, percent of one core (0...cpuCount * 100); nil on the first tick.
    public var totalCPUPercent: Double?
    public var cpuCount: Int
    public var memory: MemoryTotals
    public var thermal: ThermalState
    /// Whether `/bin/ps` ran this tick, so root processes have CPU.
    public var psRan: Bool
    /// Booted simulators (a `launchd_sim` process each).
    public var simulators: [SimDevice]
    /// Simulator children that the fast poll saw since the previous tick and that
    /// exited before this one, at their last reading (`cpuSeconds`, no `cpuPercent`).
    /// Not in `processes`: they are gone, but the crash-loop rule counts them.
    public var exited: [ProcessSample]

    public init(
        time: Double, date: Date, processes: [ProcessSample], totalCPUPercent: Double?,
        cpuCount: Int, memory: MemoryTotals, thermal: ThermalState, psRan: Bool,
        simulators: [SimDevice] = [], exited: [ProcessSample] = []
    ) {
        self.time = time
        self.date = date
        self.processes = processes
        self.totalCPUPercent = totalCPUPercent
        self.cpuCount = cpuCount
        self.memory = memory
        self.thermal = thermal
        self.psRan = psRan
        self.simulators = simulators
        self.exited = exited
    }

    enum CodingKeys: String, CodingKey {
        case time, date, processes, totalCPUPercent, cpuCount, memory, thermal, psRan, simulators, exited
    }

    /// Recordings made before `simulators` and `exited` existed decode with none.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        time = try c.decode(Double.self, forKey: .time)
        date = try c.decode(Date.self, forKey: .date)
        processes = try c.decode([ProcessSample].self, forKey: .processes)
        totalCPUPercent = try c.decodeIfPresent(Double.self, forKey: .totalCPUPercent)
        cpuCount = try c.decode(Int.self, forKey: .cpuCount)
        memory = try c.decode(MemoryTotals.self, forKey: .memory)
        thermal = try c.decode(ThermalState.self, forKey: .thermal)
        psRan = try c.decode(Bool.self, forKey: .psRan)
        simulators = try c.decodeIfPresent([SimDevice].self, forKey: .simulators) ?? []
        exited = try c.decodeIfPresent([ProcessSample].self, forKey: .exited) ?? []
    }
}

/// A booted simulator: its `launchd_sim` process and the device it runs.
public struct SimDevice: Codable, Sendable, Equatable {
    public var udid: String
    /// `simctl` device name, e.g. "iPhone 18 Pro"; nil when simctl does not know the UDID.
    public var name: String?
    /// The device's `launchd_sim`, which restarts its crashed daemons.
    public var launchd: ProcessIdentity

    public init(udid: String, name: String?, launchd: ProcessIdentity) {
        self.udid = udid
        self.name = name
        self.launchd = launchd
    }

    /// The name, or "Simulator <first UDID group>" when simctl does not know it.
    public var displayName: String { name ?? "Simulator \(udid.prefix(8))" }

    /// The UDID in a `launchd_sim` argument: `…/CoreSimulator/Devices/<UDID>/…`.
    public static func udid(inArguments arguments: [String]) -> String? {
        for argument in arguments {
            guard let range = argument.range(of: "CoreSimulator/Devices/") else { continue }
            let udid = argument[range.upperBound...].prefix { $0 != "/" }
            if udid.count == 36 { return String(udid) }
        }
        return nil
    }
}

/// Cumulative CPU ticks of all cores (`host_processor_info`).
public struct HostCPUTicks: Sendable, Equatable {
    public var busy: UInt64
    public var total: UInt64
    public var cpuCount: Int

    public init(busy: UInt64, total: UInt64, cpuCount: Int) {
        self.busy = busy
        self.total = total
        self.cpuCount = cpuCount
    }
}

public struct MemoryTotals: Codable, Sendable, Equatable {
    public var usedBytes: UInt64
    public var totalBytes: UInt64

    public init(usedBytes: UInt64, totalBytes: UInt64) {
        self.usedBytes = usedBytes
        self.totalBytes = totalBytes
    }
}

/// A row of `/bin/ps -axo pid=,ppid=,rss=,time=,comm=`.
public struct PsRow: Sendable, Equatable {
    public var pid: Int32
    public var ppid: Int32
    public var rssBytes: UInt64
    /// Cumulative CPU time, nanoseconds (ps prints centiseconds).
    public var cpuNanos: UInt64
    public var command: String

    public init(pid: Int32, ppid: Int32, rssBytes: UInt64, cpuNanos: UInt64, command: String) {
        self.pid = pid
        self.ppid = ppid
        self.rssBytes = rssBytes
        self.cpuNanos = cpuNanos
        self.command = command
    }
}
