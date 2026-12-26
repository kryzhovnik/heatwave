import Foundation

/// Runs `/bin/ps -o pid=,ppid=,rss=,time= -u UIDS` (setuid root, so it sees root
/// processes). The caller runs it only on demand, for the users whose processes
/// rusage cannot read; its cost is the child's, not ours (the larger part of
/// Heatwave's children's CPU). Listing those users halves its time against `-ax`:
/// the user's own processes are two thirds of all. No `comm` column: ps reads each
/// process's arguments for it, a sixth of its time, and the name comes from libproc.
public struct SystemPsReader: PsReader {
    public struct Failure: Error, CustomStringConvertible {
        public var description: String
    }

    public init() {}

    public func read(users: Set<UInt32>) throws -> [PsRow] {
        guard !users.isEmpty else { return [] }
        let output = try Command.run("/bin/ps", ["-o", "pid=,ppid=,rss=,time=", "-u", users.sorted().map(Self.user).joined(separator: ",")])
        guard output.status == 0 else { throw Failure(description: "/bin/ps exited with status \(output.status)") }
        return Self.parse(String(decoding: output.data, as: UTF8.self))
    }

    /// ps refuses the number of `nobody` (-2), and with it the whole list.
    static func user(_ id: UInt32) -> String { id == UInt32(bitPattern: -2) ? "nobody" : String(id) }

    /// Parses ps output. Lines that do not parse are skipped.
    public static func parse(_ text: String) -> [PsRow] {
        text.split(separator: "\n").compactMap { line in
            let fields = line.split(separator: " ", omittingEmptySubsequences: true)
            guard fields.count == 4,
                  let pid = Int32(fields[0]), let ppid = Int32(fields[1]),
                  let rssKB = UInt64(fields[2]), let cpu = parseTime(fields[3]) else { return nil }
            return PsRow(pid: pid, ppid: ppid, rssBytes: rssKB * 1024, cpuNanos: cpu)
        }
    }

    /// ps `time`: `[[dd-]hh:]mm:ss.cc`; minutes may exceed 59 (`166:03.36`).
    static func parseTime(_ text: Substring) -> UInt64? {
        var days: UInt64 = 0
        var rest = text
        if let dash = rest.firstIndex(of: "-") {
            guard let d = UInt64(rest[..<dash]) else { return nil }
            days = d
            rest = rest[rest.index(after: dash)...]
        }
        let parts = rest.split(separator: ":")
        guard (2...3).contains(parts.count), let seconds = Double(parts.last!) else { return nil }
        var minutes: UInt64 = 0
        for part in parts.dropLast() {
            guard let value = UInt64(part) else { return nil }
            minutes = minutes * 60 + value
        }
        let totalSeconds = Double(days * 86_400 + minutes * 60) + seconds
        return UInt64((totalSeconds * 1e9).rounded())
    }
}
