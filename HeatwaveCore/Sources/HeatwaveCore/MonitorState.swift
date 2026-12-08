import Foundation
import Synchronization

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
    /// Top CPU and Top Memory; nil when the state was built without them: while the
    /// menu is closed nobody sees them, so the sampler does not compute them.
    public var tops: Tops?
    /// Why the config file was rejected (the last good config stays in use).
    public var configError: String?
    public var psError: String?
    /// Heatwave's own CPU and its children's (ps), percent of one core, averaged
    /// over the latest minute that the menu was closed all through
    /// (`SelfCost.recent`): looking at the menu costs CPU of its own.
    public var selfCPUPercent: Double?

    /// Rows of each top.
    public static let topCount = 3

    public var level: Level { problems.level }

    public init() {}

    public init(
        snapshot: Snapshot, problems: [Problem], tops: Tops?,
        configError: String?, psError: String?, selfCPUPercent: Double?
    ) {
        thermal = snapshot.thermal
        totalCPUPercent = snapshot.totalCPUPercent
        cpuCount = snapshot.cpuCount
        memory = snapshot.memory
        self.problems = problems
        self.tops = tops
        self.configError = configError
        self.psError = psError
        self.selfCPUPercent = selfCPUPercent
    }

    /// The groups with the most CPU over each of `top.windows` (`CPUWindow`), shortest
    /// window first; empty without `tops`.
    public var topCPU: [CPUWindow.Top] { tops?.cpu ?? [] }

    /// The processes with the most memory now; empty without `tops`.
    public var topMemory: [ProcessSample] { tops?.memory ?? [] }

    /// The Top CPU windows, minutes, shortest first: the switcher's options.
    public var topWindows: [Double] { topCPU.map(\.minutes) }

    /// The Top CPU of the window `minutes` long; empty when there is none.
    public func topCPU(minutes: Double) -> [CPUWindow.Group] {
        topCPU.first { $0.minutes == minutes }?.groups ?? []
    }
}

/// The menu's Top CPU (one top per `CPUWindow` window) and Top Memory, `topCount`
/// rows each, largest first.
public struct Tops: Equatable, Sendable {
    public var cpu: [CPUWindow.Top]
    public var memory: [ProcessSample]

    public init(cpu: [CPUWindow.Top], memory: [ProcessSample]) {
        self.cpu = cpu
        self.memory = memory
    }

    /// From the window and the latest snapshot's processes.
    public init(
        window: CPUWindow, processes: [ProcessSample], minutes: [Double], count: Int = MonitorState.topCount
    ) {
        cpu = window.tops(count, minutes: minutes)
        memory = Self.top(processes, count: count) { $0.memoryBytes }
    }

    /// The `count` largest by `value`, largest first; one pass, no full sort.
    private static func top<Value: Comparable>(
        _ processes: [ProcessSample], count: Int, by value: (ProcessSample) -> Value?
    ) -> [ProcessSample] {
        var best: [(value: Value, index: Int)] = []
        best.reserveCapacity(count + 1)
        for (index, process) in processes.enumerated() {
            guard let current = value(process) else { continue }
            guard best.count < count || current > best[best.count - 1].value else { continue }
            let position = best.firstIndex { current > $0.value } ?? best.count
            best.insert((current, index), at: position)
            if best.count > count { best.removeLast() }
        }
        return best.map { processes[$0.index] }
    }
}

/// The `CPUWindow` and the latest processes behind a lock, so the main thread can
/// compute the tops at once when the menu opens, before its first frame, while the
/// sampler keeps recording on its own thread. The lock is held only for `record`
/// and `tops`, never across a read of the processes (a `sysctl` can block for a
/// minute while a simulator boots). The window is mutated in place under the lock:
/// a copy handed out on every tick would make the next `record` copy all of it.
public final class TopsSource: Sendable {
    private struct State: Sendable {
        var window: CPUWindow
        var processes: [ProcessSample] = []
        var minutes: [Double]
    }

    private let state: Mutex<State>

    public init(windowSeconds: Double, minutes: [Double]) {
        state = Mutex(State(window: CPUWindow(windowSeconds: windowSeconds), minutes: minutes))
    }

    /// Follows the config: the longest window to keep and the windows to show.
    public func configure(windowSeconds: Double, minutes: [Double]) {
        state.withLock {
            $0.window.windowSeconds = windowSeconds
            $0.minutes = minutes
        }
    }

    public func record(_ snapshot: Snapshot) {
        state.withLock {
            $0.window.record(snapshot)
            $0.processes = snapshot.processes
        }
    }

    /// The tops as of the latest `record`.
    public func tops() -> Tops {
        state.withLock { Tops(window: $0.window, processes: $0.processes, minutes: $0.minutes) }
    }

    /// A copy of the window, for the probe and tests.
    public var window: CPUWindow { state.withLock { $0.window } }
}
