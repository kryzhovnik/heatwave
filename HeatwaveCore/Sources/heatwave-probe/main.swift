import Foundation
import HeatwaveCore

// heatwave-probe: prints what the sampler sees.
//
//   heatwave-probe                       every interval: totals, top 10 by CPU, top 5 by memory
//   heatwave-probe --once                one comparable sample (two readings, one interval apart)
//   heatwave-probe --ps-every-tick       run /bin/ps on every tick (the popover-open mode)
//   heatwave-probe --ps-threshold PCT    run ps when CPU not owned by us exceeds PCT of one core (default 50)
//   heatwave-probe --interval S          seconds between samples (default 2)
//   heatwave-probe --seconds N           stop after N seconds
//   heatwave-probe --record FILE --seconds N   also write every snapshot as JSON

struct Options {
    var once = false
    var seconds: Double?
    var recordPath: String?
    var parameters = SamplingParameters()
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
        case "--ps-every-tick": options.parameters.psEveryTick = true
        case "--seconds":
            guard let seconds = Double(value(argument)), seconds > 0 else { fail("--seconds needs a positive number") }
            options.seconds = seconds
        case "--interval":
            guard let interval = Double(value(argument)), interval > 0 else { fail("--interval needs a positive number") }
            options.parameters.intervalSeconds = interval
        case "--ps-threshold":
            guard let percent = Double(value(argument)), percent >= 0 else { fail("--ps-threshold needs a percent") }
            options.parameters.psUnexplainedPercent = percent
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

/// The probe's own CPU (and its ps children's) since the first tick, percent of
/// one core. Starting after the first tick leaves out process start-up.
struct SelfCost {
    var startTime = MonotonicClock.now()
    var startOwn = Self.seconds(RUSAGE_SELF)
    var startChildren = Self.seconds(RUSAGE_CHILDREN)

    static func seconds(_ who: Int32) -> Double {
        var usage = rusage()
        getrusage(who, &usage)
        return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
            + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1e6
    }

    func line() -> String {
        let elapsed = MonotonicClock.now() - startTime
        guard elapsed > 0.5 else { return "self -" }
        let own = (Self.seconds(RUSAGE_SELF) - startOwn) / elapsed * 100
        let children = (Self.seconds(RUSAGE_CHILDREN) - startChildren) / elapsed * 100
        return String(format: "self %.2f%% (+ps %.2f%%) over %.0fs", own, children, elapsed)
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

func printSnapshot(_ snapshot: Snapshot, selfCost: SelfCost, psError: String?) {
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
    print("       CPU%  PID    PPID     NAME")
    let byCPU = snapshot.processes.filter { $0.cpuPercent != nil }.sorted { $0.cpuPercent! > $1.cpuPercent! }
    for process in byCPU.prefix(10) { print(row(process, String(format: "%.1f", process.cpuPercent!))) }
    print("        MEM  PID    PPID     NAME")
    let byMemory = snapshot.processes.filter { $0.memoryBytes != nil }.sorted { $0.memoryBytes! > $1.memoryBytes! }
    for process in byMemory.prefix(5) { print(row(process, megabytes(process.memoryBytes!))) }
    print("")
    fflush(stdout)
}

let options = parseOptions()
var selfCost = SelfCost()
var collector = SnapshotCollector(parameters: options.parameters)
var recorded: [Snapshot] = []
let start = MonotonicClock.now()
let interval = options.parameters.intervalSeconds

let first = collector.tick()
recorded.append(first)
selfCost = SelfCost()
if !options.once { printSnapshot(first, selfCost: selfCost, psError: collector.psError) }

while true {
    let next = start + interval * Double(recorded.count)
    let wait = next - MonotonicClock.now()
    if wait > 0 { Thread.sleep(forTimeInterval: wait) }
    let snapshot = collector.tick()
    recorded.append(snapshot)
    printSnapshot(snapshot, selfCost: selfCost, psError: collector.psError)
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
