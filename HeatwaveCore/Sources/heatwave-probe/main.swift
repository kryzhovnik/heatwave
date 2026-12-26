import Foundation
import HeatwaveCore

// heatwave-probe: prints what the sampler sees and which rules fire.
//
//   heatwave-probe                       every sample: totals, problems, top 10 by CPU, top 10 groups by
//                                        CPU over each of top.windows (the popover's Top CPU), top 5 by memory
//   heatwave-probe --config PATH         read the config from PATH (default ~/.config/heatwave/config.json5)
//   heatwave-probe --once                one comparable sample (two readings, one interval apart)
//   heatwave-probe --ps-every-tick       run /bin/ps on every tick
//   heatwave-probe --seconds N           stop after N seconds
//   heatwave-probe --record FILE --seconds N   also write every snapshot as JSON
//   heatwave-probe --act-on-loop         perform the action of the first crash loop that fires, once
//   heatwave-probe --quiet               print only when the problems change, and the probe's own CPU
//                                        (by phase) and the window tops once a minute (for measuring the
//                                        sampler's cost)
//   heatwave-probe --facts [SECONDS]     the steward's snapshot of this Mac after SECONDS (default 5);
//                                        starts no session and sends nothing
//   heatwave-probe --steward-cases [MODEL]  run the steward's shipped case set on MODEL (default sonnet);
//                                        uses tokens (about $0.1), has no tools and sends nothing
//
// While a simulator runs, its children are polled every sample.sim_interval_seconds
// between samples, as in the app.
//
// Intervals and thresholds come from the config, reloaded on every tick like the app.

struct Options {
    var once = false
    var seconds: Double?
    var recordPath: String?
    var configPath: String?
    var psEveryTick = false
    var actOnLoop = false
    var quiet = false
}

func parseOptions() -> Options {
    var options = Options()
    var arguments = CommandLine.arguments.dropFirst().makeIterator()
    func value(_ flag: String) -> String {
        guard let value = arguments.next() else { fail("\(flag) needs a value") }
        return value
    }
    while let argument = arguments.next() {
        switch argument {
        case "--once": options.once = true
        case "--ps-every-tick": options.psEveryTick = true
        case "--act-on-loop": options.actOnLoop = true
        case "--quiet": options.quiet = true
        case "--config": options.configPath = value(argument)
        case "--seconds":
            guard let seconds = Double(value(argument)), seconds > 0 else { fail("--seconds needs a positive number") }
            options.seconds = seconds
        case "--record": options.recordPath = value(argument)
        default: fail("unknown argument \(argument)")
        }
    }
    if options.recordPath != nil, options.seconds == nil { fail("--record needs --seconds N") }
    return options
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("heatwave-probe: \(message)\n".utf8))
    exit(2)
}

extension SelfCost {
    /// The probe's own CPU (and its ps children's) since the first tick; starting
    /// after the first tick leaves out process start-up.
    func line() -> String {
        guard let reading = read() else { return "self -" }
        return String(
            format: "self %.2f%% (+ps %.2f%%) over %.0fs",
            reading.ownPercent, reading.childrenPercent, reading.elapsedSeconds
        )
    }
}

func gigabytes(_ bytes: UInt64) -> String { String(format: "%.1f", Double(bytes) / 1_073_741_824) }
func megabytes(_ bytes: UInt64) -> String { String(format: "%.0fM", Double(bytes) / 1_048_576) }

let timeFormat: DateFormatter = {
    let formatter = DateFormatter()
    formatter.dateFormat = "HH:mm:ss"
    return formatter
}()

func row(_ process: ProcessSample, _ value: String) -> String {
    let pid = String(process.pid).padding(toLength: 7, withPad: " ", startingAt: 0)
    let ppid = String(process.ppid).padding(toLength: 7, withPad: " ", startingAt: 0)
    let source = process.cpuSource == .ps ? "ps" : "  "
    return "  \(value.leftPad(8))  \(pid)\(ppid)\(source)  \(process.name)"
}

extension String {
    func leftPad(_ width: Int) -> String { String(repeating: " ", count: max(0, width - count)) + self }
}

/// The popover's Top CPU for each of `top.windows`, ten rows each: average percent of
/// one core over the window.
@MainActor func printWindowTops(_ window: CPUWindow) {
    for minutes in store.config.top.choices {
        let label = Config.Top.label(minutes: minutes)
        let covered = Int(window.coveredSeconds(windowSeconds: minutes * 60))
        print("  window CPU%  GROUP (Top CPU \(label), covered \(covered) s)")
        for group in window.top(10, windowSeconds: minutes * 60) {
            print("  \(String(format: "%.1f", group.percent).leftPad(10))  \(group.name)")
        }
    }
}

@MainActor func printSnapshot(_ snapshot: Snapshot, problems: [Problem], selfCost: SelfCost, psError: String?) {
    let total = snapshot.totalCPUPercent.map { String(format: "%.1f%%", $0) } ?? "-"
    let own = snapshot.processes.filter { $0.cpuSource == .rusage }.reduce(0.0) { $0 + ($1.cpuPercent ?? 0) }
    let unexplained = snapshot.totalCPUPercent.map { String(format: "%.1f%%", $0 - own) } ?? "-"
    print("""
        \(timeFormat.string(from: snapshot.date))  CPU \(total) of \(snapshot.cpuCount * 100)% \
        (own \(String(format: "%.1f%%", own)), not own \(unexplained))  \
        mem \(gigabytes(snapshot.memory.usedBytes)) of \(gigabytes(snapshot.memory.totalBytes)) GB  \
        thermal \(snapshot.thermal.rawValue)  ps \(snapshot.psRan ? "yes" : "no")  \
        processes \(snapshot.processes.count)  \(selfCost.line())
        """)
    if let psError { print("  ps failed: \(psError)") }
    for device in snapshot.simulators {
        print("  simulator \(device.displayName) \(device.udid) launchd_sim \(device.launchd.pid)")
    }
    if !snapshot.exited.isEmpty {
        print("  exited between samples: \(snapshot.exited.map { "\($0.name) \($0.pid)" }.joined(separator: ", "))")
    }
    if problems.isEmpty { print("  problems: none") }
    for problem in problems {
        let action = problem.action.map { "  [\($0.title)]" } ?? ""
        print("  \(problem.level)  \(problem.title) · \(problem.detail)\(action)")
    }
    print("       CPU%  PID    PPID     NAME")
    let byCPU = snapshot.processes.filter { $0.cpuPercent != nil }.sorted { $0.cpuPercent! > $1.cpuPercent! }
    for process in byCPU.prefix(10) { print(row(process, String(format: "%.1f", process.cpuPercent!))) }
    printWindowTops(collector.cpuWindow)
    print("        MEM  PID    PPID     NAME")
    let byMemory = snapshot.processes.filter { $0.memoryBytes != nil }.sorted { $0.memoryBytes! > $1.memoryBytes! }
    for process in byMemory.prefix(5) { print(row(process, megabytes(process.memoryBytes!))) }
    print("")
    fflush(stdout)
}

if CommandLine.arguments.contains("--facts") { printFacts() }
if CommandLine.arguments.contains("--steward-cases") {
    Task { await runStewardCases() }
    dispatchMain()
}

let options = parseOptions()
var store = ConfigStore(path: options.configPath)
print("config: \(store.url.path)\(store.error.map { " (rejected, using defaults: \($0))" } ?? "")")
var selfCost = SelfCost()
var collector = SnapshotCollector(parameters: SamplingParameters(config: store.config, psEveryTick: options.psEveryTick))
var recorded: [Snapshot] = []
let userID = getuid()
/// The rules' thread CPU; the collector keeps its own phases.
var phases = PhaseCost()

/// Reloads the config if the file changed, then samples and evaluates the rules.
@MainActor func tick() -> (Snapshot, [Problem]) {
    if store.reloadIfChanged() {
        print("config reloaded\(store.error.map { ", rejected: \($0)" } ?? "")")
        collector.parameters = SamplingParameters(config: store.config, psEveryTick: options.psEveryTick)
    }
    let snapshot = collector.tick()
    let problems = Rules.evaluate(
        history: collector.history, window: collector.cpuWindow, config: store.config, now: snapshot.time, userID: userID, phases: &phases
    )
    return (snapshot, problems)
}

/// `--quiet`: the problems when they change, the probe's own CPU once a minute.
var lastProblems: [String]?
var lastSelfLine = MonotonicClock.now()
@MainActor func printQuietly(_ snapshot: Snapshot, problems: [Problem]) {
    let time = timeFormat.string(from: snapshot.date)
    let titles = problems.map { "\($0.level)  \($0.title) · \($0.detail)" }
    if titles.map({ $0.prefix { $0 != "·" } }) != lastProblems?.map({ $0.prefix { $0 != "·" } }) {
        print("\(time)  problems: \(titles.isEmpty ? "none" : titles.joined(separator: "; "))")
    }
    lastProblems = titles
    if let psError = collector.psError { print("\(time)  ps failed: \(psError)") }
    if snapshot.time - lastSelfLine >= 60 {
        lastSelfLine = snapshot.time
        print("\(time)  processes \(snapshot.processes.count)  simulators \(snapshot.simulators.count)  \(selfCost.line())")
        phases.add(collector.phases)
        collector.phases = PhaseCost()
        print("\(time)  phases: \(phases.take())")
        printWindowTops(collector.cpuWindow)
    }
    fflush(stdout)
}

let start = MonotonicClock.now()
var next = start
let (first, firstProblems) = tick()
recorded.append(first)
selfCost = SelfCost()
phases = PhaseCost()
collector.phases = PhaseCost()
if !options.once, !options.quiet { printSnapshot(first, problems: firstProblems, selfCost: selfCost, psError: collector.psError) }

var acted = false

/// Performs the first crash loop's action once (`--act-on-loop`).
@MainActor func act(on problems: [Problem]) {
    guard options.actOnLoop, !acted,
          let loop = problems.first(where: { $0.kind == .loop && $0.action != nil }), let action = loop.action else { return }
    acted = true
    print("performing: \(action.title)")
    do {
        try Actions().perform(action)
        print("performed: \(action.title)")
    } catch {
        print("action failed: \(error)")
    }
}

while true {
    next += collector.parameters.intervalSeconds
    // While a simulator runs, poll its children between samples.
    while collector.hasSimulators {
        let poll = MonotonicClock.now() + collector.parameters.simIntervalSeconds
        guard poll < next - 0.05 else { break }
        Thread.sleep(forTimeInterval: poll - MonotonicClock.now())
        collector.pollSimulatorChildren()
    }
    let wait = next - MonotonicClock.now()
    if wait > 0 { Thread.sleep(forTimeInterval: wait) }
    let (snapshot, problems) = tick()
    recorded.append(snapshot)
    if options.quiet {
        printQuietly(snapshot, problems: problems)
    } else {
        printSnapshot(snapshot, problems: problems, selfCost: selfCost, psError: collector.psError)
    }
    act(on: problems)
    if options.once { break }
    if let seconds = options.seconds, snapshot.time - start >= seconds { break }
}

if let path = options.recordPath {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    encoder.outputFormatting = [.sortedKeys]
    do {
        try encoder.encode(recorded).write(to: URL(fileURLWithPath: path))
        print("recorded \(recorded.count) snapshots to \(path)")
    } catch {
        fail("cannot write \(path): \(error)")
    }
}
