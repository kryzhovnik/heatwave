import Foundation

/// What the app shows, built by the sampler on each tick and published to the UI.
/// A summary of the latest snapshot, not the snapshot itself.
public struct MonitorState: Equatable, Sendable {
    public var thermal: ThermalState = .nominal
    /// All cores together, percent of one core; nil until the second tick.
    public var totalCPUPercent: Double?
    public var cpuCount: Int = 0
    public var memory = MemoryTotals(usedBytes: 0, totalBytes: 0)
    /// Worst first.
    public var problems: [Problem] = []
    /// The groups with the most CPU over the last `topCPUMinutes` (`CPUWindow`), and
    /// the processes with the most memory now; `topCount` each, largest first.
    public var topCPU: [CPUWindow.Group] = []
    public var topCPUMinutes: Double = 10
    public var topMemory: [ProcessSample] = []
    /// Why the config file was rejected (the last good config stays in use).
    public var configError: String?
    public var psError: String?
    /// Heatwave's own CPU and its children's (ps), percent of one core, averaged
    /// over the last minute (`SelfCost.recent`).
    public var selfCPUPercent: Double?

    public static let topCount = 3

    public var level: Level { problems.level }

    public init() {}

    public init(
        snapshot: Snapshot, problems: [Problem], topCPU: [CPUWindow.Group], topCPUMinutes: Double,
        configError: String?, psError: String?, selfCPUPercent: Double?
    ) {
        thermal = snapshot.thermal
        totalCPUPercent = snapshot.totalCPUPercent
        cpuCount = snapshot.cpuCount
        memory = snapshot.memory
        self.problems = problems
        self.topCPU = topCPU
        self.topCPUMinutes = topCPUMinutes
        topMemory = Self.top(snapshot.processes) { $0.memoryBytes }
        self.configError = configError
        self.psError = psError
        self.selfCPUPercent = selfCPUPercent
    }

    /// The `topCount` largest by `value`, largest first; one pass, no full sort (it
    /// runs on every tick over all processes).
    private static func top<Value: Comparable>(
        _ processes: [ProcessSample], by value: (ProcessSample) -> Value?
    ) -> [ProcessSample] {
        var best: [(value: Value, index: Int)] = []
        best.reserveCapacity(topCount + 1)
        for (index, process) in processes.enumerated() {
            guard let current = value(process) else { continue }
            guard best.count < topCount || current > best[best.count - 1].value else { continue }
            let position = best.firstIndex { current > $0.value } ?? best.count
            best.insert((current, index), at: position)
            if best.count > topCount { best.removeLast() }
        }
        return best.map { processes[$0.index] }
    }

    /// "Top CPU · 10 min".
    public var topCPUTitle: String { Self.topCPUTitle(minutes: topCPUMinutes) }

    public static func topCPUTitle(minutes: Double) -> String {
        let text = minutes == minutes.rounded() ? String(Int(minutes)) : String(minutes)
        return "Top CPU · \(text) min"
    }
}
