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
    /// The processes with the most CPU and memory, `topCount` each, largest first.
    public var topCPU: [ProcessSample] = []
    public var topMemory: [ProcessSample] = []
    /// Why the config file was rejected (the last good config stays in use).
    public var configError: String?
    public var psError: String?
    /// Heatwave's own CPU and its children's (ps), percent of one core, averaged
    /// since launch.
    public var selfCPUPercent: Double?

    public static let topCount = 3

    public var level: Level { problems.level }

    public init() {}

    public init(
        snapshot: Snapshot, problems: [Problem], configError: String?, psError: String?,
        selfCPUPercent: Double?
    ) {
        thermal = snapshot.thermal
        totalCPUPercent = snapshot.totalCPUPercent
        cpuCount = snapshot.cpuCount
        memory = snapshot.memory
        self.problems = problems
        topCPU = Self.top(snapshot.processes, by: \.cpuPercent)
        topMemory = Self.top(snapshot.processes, by: \.memoryBytes)
        self.configError = configError
        self.psError = psError
        self.selfCPUPercent = selfCPUPercent
    }

    private static func top<Value: Comparable>(
        _ processes: [ProcessSample], by value: KeyPath<ProcessSample, Value?>
    ) -> [ProcessSample] {
        let known = processes.filter { $0[keyPath: value] != nil }
        return Array(known.sorted { $0[keyPath: value]! > $1[keyPath: value]! }.prefix(topCount))
    }
}
