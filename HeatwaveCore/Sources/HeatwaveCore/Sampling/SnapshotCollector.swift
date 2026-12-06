import Foundation

/// Intervals and thresholds of sampling. Defaults are the spec's; the app maps the
/// config onto these (`sample.*`, `ps_fallback.*`, the longest rule window).
public struct SamplingParameters: Sendable, Equatable {
    /// `sample.interval_seconds`.
    public var intervalSeconds: Double = 2
    /// `sample.sim_interval_seconds`.
    public var simIntervalSeconds: Double = 1
    /// How much history to keep: the longest rule window (`heavy.minutes` = 5 min).
    public var windowSeconds: Double = 300
    /// `ps_fallback.unexplained_percent`: run ps when total CPU exceeds the user's
    /// own processes by more than this, percent of one core.
    public var psUnexplainedPercent: Double = 50
    /// Keep running ps this long after the trigger clears, so root processes do not
    /// flip between a lifetime average and nothing.
    public var psHoldSeconds: Double = 10
    /// Run ps on every tick (the popover is open, or the probe asks for it).
    public var psEveryTick = false

    public init() {}
}

/// One sampling tick: read every process, decide whether `/bin/ps` must fill in the
/// root processes, and record the snapshot in the history. The app's `Sampler`
/// actor calls `tick` on its interval; the probe calls it in a loop.
public struct SnapshotCollector: Sendable {
    public var parameters: SamplingParameters
    public private(set) var history: ProcessHistory
    /// The last ps failure, if the latest run failed.
    public private(set) var psError: String?

    private let libproc: any LibprocReader
    private let ps: any PsReader
    private let hostCPU: any HostCPUReader
    private let memory: any MemoryReader
    private let thermal: any ThermalReader
    private var psUntil: Double = -.infinity

    public init(
        parameters: SamplingParameters = SamplingParameters(),
        libproc: any LibprocReader = SystemLibprocReader(),
        ps: any PsReader = SystemPsReader(),
        hostCPU: any HostCPUReader = SystemHostCPUReader(),
        memory: any MemoryReader = SystemMemoryReader(),
        thermal: any ThermalReader = SystemThermalReader()
    ) {
        self.parameters = parameters
        self.history = ProcessHistory(windowSeconds: parameters.windowSeconds)
        self.libproc = libproc
        self.ps = ps
        self.hostCPU = hostCPU
        self.memory = memory
        self.thermal = thermal
    }

    @discardableResult
    public mutating func tick(time: Double = MonotonicClock.now(), date: Date = Date()) -> Snapshot {
        var readings = libproc.readProcesses()
        let host = hostCPU.read()
        let thermalState = thermal.read()

        if shouldRunPs(readings: readings, host: host, thermal: thermalState, time: time) {
            do {
                let rows = try ps.read()
                Self.merge(rows, into: &readings, wallMicros: UInt64(date.timeIntervalSince1970 * 1e6))
                psError = nil
            } catch {
                psError = String(describing: error)
            }
        }
        let psRan = readings.contains { $0.cpuSource == .ps }
        return history.record(
            readings, host: host, memory: memory.read(), thermal: thermalState,
            psRan: psRan, time: time, date: date
        )
    }

    private mutating func shouldRunPs(
        readings: [ProcessReading], host: HostCPUTicks?, thermal: ThermalState, time: Double
    ) -> Bool {
        if parameters.psEveryTick { return true }
        var triggered = thermal >= .serious
        // The first tick has no host delta and only lifetime credits: no comparison.
        if !triggered, let total = history.totalCPUPercent(of: host) {
            let own = readings.reduce(0.0) { $0 + (history.cpuPercent(of: $1, at: time) ?? 0) }
            triggered = total - own > parameters.psUnexplainedPercent
        }
        if triggered { psUntil = time + parameters.psHoldSeconds }
        return time <= psUntil
    }

    /// Fills CPU (and memory, when rusage gave none) from ps rows into readings that
    /// rusage could not read. Rows match by pid and ppid; a pid libproc did not list
    /// (started between the two scans) is skipped.
    static func merge(_ rows: [PsRow], into readings: inout [ProcessReading], wallMicros: UInt64) {
        let byPID = Dictionary(rows.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        for index in readings.indices {
            guard let row = byPID[readings[index].pid], row.ppid == readings[index].ppid else { continue }
            if readings[index].memoryBytes == nil { readings[index].memoryBytes = row.rssBytes }
            guard readings[index].cpuNanos == nil else { continue }
            readings[index].cpuNanos = row.cpuNanos
            readings[index].cpuSource = .ps
            if wallMicros > readings[index].startMicros {
                readings[index].lifetimeNanos = (wallMicros - readings[index].startMicros) * 1000
            }
        }
    }
}
