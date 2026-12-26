import Foundation

/// Intervals of sampling, mapped from the config by `init(config:)`.
public struct SamplingParameters: Sendable, Equatable {
    /// `sample.interval_seconds`.
    public var intervalSeconds: Double = 2
    /// `sample.sim_interval_seconds`.
    public var simIntervalSeconds: Double = 1
    /// `ps.interval_seconds`: seconds between two runs of `/bin/ps`.
    public var psIntervalSeconds: Double = 30
    /// `ps.open_interval_seconds`: the same while the menu is open.
    public var psOpenIntervalSeconds: Double = 10
    /// How much history to keep: the longest rule window plus one ps interval and a
    /// tick, so a 5-minute rule on a root process has a reading old enough.
    public var windowSeconds: Double = 300 + 30 + 2 * 2
    /// The longest of `top.windows` and `heat.minutes`, in seconds: how much history `CPUWindow` keeps.
    public var topWindowSeconds: Double = 600
    /// `top.windows`, sorted, each once (`Config.Top.choices`).
    public var topMinutes: [Double] = [1, 5, 10]
    /// Run ps on every tick (the probe asks for it).
    public var psEveryTick = false
    /// The menu is open: ps runs every `psOpenIntervalSeconds`.
    public var menuOpen = false
    /// `debug.force_thermal_state`: replaces the real thermal state everywhere.
    public var forceThermalState: ThermalState?

    public init() {}

    public init(config: Config, psEveryTick: Bool = false, menuOpen: Bool = false) {
        intervalSeconds = config.sample.intervalSeconds
        simIntervalSeconds = config.sample.simIntervalSeconds
        psIntervalSeconds = config.ps.intervalSeconds
        psOpenIntervalSeconds = config.ps.openIntervalSeconds
        let longestRule = max(config.heavy.minutes * 60, config.loop.windowSeconds + config.loop.sustainSeconds)
        windowSeconds = longestRule + config.ps.intervalSeconds + 2 * config.sample.intervalSeconds
        topWindowSeconds = max(config.top.windows.max() ?? 0, config.heat.minutes) * 60
        topMinutes = config.top.choices
        forceThermalState = config.debug.forceThermalState
        self.psEveryTick = psEveryTick
        self.menuOpen = menuOpen
    }
}

/// One sampling tick: read every process, decide whether `/bin/ps` must fill in the
/// root processes, and record the snapshot in the history. The app's `Sampler`
/// actor calls `tick` on its interval; the probe calls it in a loop.
///
/// ps runs every `psIntervalSeconds` (`psOpenIntervalSeconds` while the menu is
/// open, and on the first tick after `runPsNextTick`), and on every tick while
/// `psEveryTick` is set or the thermal state is serious or worse.
public struct SnapshotCollector: Sendable {
    public var parameters: SamplingParameters {
        didSet {
            history.windowSeconds = parameters.windowSeconds
            tops.configure(windowSeconds: parameters.topWindowSeconds, minutes: parameters.topMinutes)
        }
    }
    public private(set) var history: ProcessHistory
    /// CPU per group over the last `topWindowSeconds` and the latest processes: the
    /// menu's Top CPU and Top Memory, readable from another thread.
    public let tops: TopsSource
    /// A copy of the window of `tops`.
    public var cpuWindow: CPUWindow { tops.window }
    /// The last ps failure, if the latest run failed.
    public private(set) var psError: String?
    /// Thread CPU of `tick` and `pollSimulatorChildren` by phase; the caller takes it.
    public var phases = PhaseCost()

    private let libproc: any LibprocReader
    private let ps: any PsReader
    private let hostCPU: any HostCPUReader
    private let memory: any MemoryReader
    private let thermal: any ThermalReader
    private let simulatorReader: any SimulatorReader
    private var lastPsTime: Double?

    /// Booted simulators as of the latest tick.
    public private(set) var simulators: [SimDevice] = []
    /// Every `launchd_sim` of the latest tick, with the UDID in its argv (nil when
    /// the argv has none, e.g. an Xcode Previews device).
    private var launchds: [ProcessIdentity: String?] = [:]
    private var deviceNames: [String: String] = [:]
    /// The latest reading of each simulator child the fast poll saw since the last tick.
    private var polled: [ProcessIdentity: ProcessReading] = [:]

    public init(
        parameters: SamplingParameters = SamplingParameters(),
        libproc: any LibprocReader = SystemLibprocReader(),
        ps: any PsReader = SystemPsReader(),
        hostCPU: any HostCPUReader = SystemHostCPUReader(),
        memory: any MemoryReader = SystemMemoryReader(),
        thermal: any ThermalReader = SystemThermalReader(),
        simulators: any SimulatorReader = SystemSimulatorReader()
    ) {
        self.parameters = parameters
        self.history = ProcessHistory(windowSeconds: parameters.windowSeconds)
        self.tops = TopsSource(windowSeconds: parameters.topWindowSeconds, minutes: parameters.topMinutes)
        self.libproc = libproc
        self.ps = ps
        self.hostCPU = hostCPU
        self.memory = memory
        self.thermal = thermal
        self.simulatorReader = simulators
    }

    /// Whether any `launchd_sim` runs: then `pollSimulatorChildren` runs every
    /// `simIntervalSeconds` between ticks.
    public var hasSimulators: Bool { !launchds.isEmpty }

    @discardableResult
    public mutating func tick(time: Double = MonotonicClock.now(), date: Date = Date()) -> Snapshot {
        let readStart = PhaseCost.threadNanos()
        var readings = libproc.readProcesses()
        let host = hostCPU.read()
        let thermalState = parameters.forceThermalState ?? thermal.read()

        if shouldRunPs(thermal: thermalState, time: time) {
            lastPsTime = time
            do {
                let users = Set(readings.lazy.filter { $0.cpuNanos == nil && !$0.cpuDeferred }.map(\.uid))
                let rows = try ps.read(users: users)
                Self.merge(rows, into: &readings, wallMicros: UInt64(date.timeIntervalSince1970 * 1e6))
                psError = nil
            } catch {
                psError = String(describing: error)
            }
        }
        let psRan = readings.contains { $0.cpuSource == .ps }
        updateSimulators(readings)
        var exited: [ProcessSample] = []
        if !polled.isEmpty {
            let present = Set(readings.map(\.identity))
            exited = polled.values.filter { !present.contains($0.identity) }
                .sorted { $0.startMicros < $1.startMicros }.map(\.exitedSample)
        }
        polled = [:]
        let memoryTotals = memory.read()
        phases.add(.read, nanos: PhaseCost.threadNanos() - readStart)
        let snapshot = phases.measure(.record) {
            history.record(
                readings, host: host, memory: memoryTotals, thermal: thermalState,
                psRan: psRan, time: time, date: date, simulators: simulators, exited: exited
            )
        }
        let tops = tops
        phases.measure(.window) { tops.record(snapshot) }
        return snapshot
    }

    /// Reads the children of every `launchd_sim`, so a crashing
    /// daemon that lives less than a tick is still counted, with its CPU at the last
    /// reading. The next tick records the ones that exited in `Snapshot.exited`.
    public mutating func pollSimulatorChildren() {
        guard !launchds.isEmpty else { return }
        let start = PhaseCost.threadNanos()
        for reading in libproc.readChildren(of: Set(launchds.keys.map(\.pid))) {
            polled[reading.identity] = reading
        }
        phases.add(.poll, nanos: PhaseCost.threadNanos() - start)
    }

    /// Tracks the `launchd_sim` processes; reads the argv of a new one (cached by
    /// identity) and the device names only when the set changes.
    private mutating func updateSimulators(_ readings: [ProcessReading]) {
        let current = Set(readings.lazy.filter { $0.name == "launchd_sim" }.map(\.identity))
        guard current != Set(launchds.keys) else { return }
        var next: [ProcessIdentity: String?] = [:]
        for identity in current {
            next[identity] = launchds[identity] ?? libproc.arguments(pid: identity.pid).flatMap(SimDevice.udid(inArguments:))
        }
        launchds = next
        let udids = next.values.compactMap { $0 }
        if udids.contains(where: { deviceNames[$0] == nil }) { deviceNames = simulatorReader.deviceNames() }
        simulators = next.compactMap { identity, udid in
            udid.map { SimDevice(udid: $0, name: deviceNames[$0], launchd: identity) }
        }.sorted { $0.launchd.pid < $1.launchd.pid }
    }

    /// The next tick runs ps (the menu just opened, so its tops include root
    /// processes' recent CPU).
    public mutating func runPsNextTick() {
        lastPsTime = nil
    }

    private func shouldRunPs(thermal: ThermalState, time: Double) -> Bool {
        if parameters.psEveryTick || thermal >= .serious { return true }
        guard let lastPsTime else { return true }
        let interval = parameters.menuOpen ? parameters.psOpenIntervalSeconds : parameters.psIntervalSeconds
        // Half a tick of slack: ticks drift by milliseconds, and a run due at 30 s
        // must not slip to the tick at 32 s.
        return time - lastPsTime >= interval - parameters.intervalSeconds / 2
    }

    /// Fills CPU (and memory, when rusage gave none) from ps rows into readings that
    /// rusage could not read; not into the ones it skipped (`cpuDeferred`), whose
    /// counter must stay rusage's. Rows match by pid and ppid; a pid libproc did not
    /// list (started between the two scans) is skipped.
    static func merge(_ rows: [PsRow], into readings: inout [ProcessReading], wallMicros: UInt64) {
        let byPID = Dictionary(rows.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        for index in readings.indices {
            guard let row = byPID[readings[index].pid], row.ppid == readings[index].ppid else { continue }
            if readings[index].memoryBytes == nil { readings[index].memoryBytes = row.rssBytes }
            guard readings[index].cpuNanos == nil, !readings[index].cpuDeferred else { continue }
            readings[index].cpuNanos = row.cpuNanos
            readings[index].cpuSource = .ps
            if wallMicros > readings[index].startMicros {
                readings[index].lifetimeNanos = (wallMicros - readings[index].startMicros) * 1000
            }
        }
    }
}
