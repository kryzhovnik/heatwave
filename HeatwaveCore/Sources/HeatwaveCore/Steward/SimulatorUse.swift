import Foundation

/// A request to a simulator in `CoreSimulator.log`:
/// `Dec 25 17:34:20 mac CoreSimulatorService[1169] <Debug>: Received request for device
/// <UDID> from peer simctl[62626]: device_boot`.
public struct SimulatorRequest: Codable, Sendable, Equatable {
    public var date: Date
    public var udid: String
    public var peer: String
    public var pid: Int32
    public var request: String

    public init(date: Date, udid: String, peer: String, pid: Int32, request: String) {
        self.date = date
        self.udid = udid
        self.peer = peer
        self.pid = pid
        self.request = request
    }

    /// macOS asks on its own account, every second while a device boots.
    static let servicePeers: Set<String> = ["CoreDeviceService"]
    static let marker = "Received request for device "

    public var isBoot: Bool { request == "device_boot" }
    /// Somebody works with the device; a shutdown is not a use.
    public var isUse: Bool { !Self.servicePeers.contains(peer) && request != "device_shutdown" }

    /// Nil for every other line. The log has no year: the latest one that is not in
    /// the future.
    public static func parse(_ line: Substring, now: Date, calendar: Calendar = .current) -> SimulatorRequest? {
        guard let range = line.range(of: marker), let date = date(of: line, now: now, calendar: calendar) else { return nil }
        let rest = line[range.upperBound...]
        let udid = rest.prefix(36)
        guard udid.count == 36, let from = rest.range(of: " from peer "), let open = rest.lastIndex(of: "["),
              let close = rest.lastIndex(of: "]"), from.upperBound < open, open < close,
              let pid = Int32(rest[rest.index(after: open)..<close]),
              let colon = rest[close...].range(of: ": ") else { return nil }
        return SimulatorRequest(
            date: date, udid: String(udid), peer: String(rest[from.upperBound..<open]), pid: pid,
            request: rest[colon.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    private static let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]

    /// The time at the start of a line: `Dec 25 17:34:20`.
    static func date(of line: Substring, now: Date, calendar: Calendar) -> Date? {
        let fields = line.prefix(20).split(separator: " ", omittingEmptySubsequences: true)
        guard fields.count >= 3, let month = months.firstIndex(of: String(fields[0])), let day = Int(fields[1]) else { return nil }
        let time = fields[2].split(separator: ":").compactMap { Int($0) }
        guard time.count == 3 else { return nil }
        var parts = DateComponents(
            year: calendar.component(.year, from: now), month: month + 1, day: day,
            hour: time[0], minute: time[1], second: time[2]
        )
        guard let date = calendar.date(from: parts) else { return nil }
        if date <= now.addingTimeInterval(86_400) { return date }
        parts.year! -= 1
        return calendar.date(from: parts)
    }
}

/// Who booted each simulator and when it was last used.
public struct SimulatorTracker: Sendable {
    public struct Use: Sendable, Equatable {
        public var bootDate: Date?
        public var bootOwner: ProcessOwner?
        /// The session that used the device last, when the boot has no owner.
        public var userOwner: ProcessOwner?
        /// The last command to the device; a lower bound of its last use. Nil: unknown.
        public var lastUse: Date?
        public var lastPeer: String?

        public init() {}

        public var owner: ProcessOwner? { bootOwner ?? userOwner }
    }

    public private(set) var uses: [String: Use] = [:]

    public init() {}

    public mutating func record(_ request: SimulatorRequest, owner: ProcessOwner?) {
        var use = uses[request.udid] ?? Use()
        if request.isBoot {
            use = Use()
            use.bootDate = request.date
            use.bootOwner = owner
        } else if request.isUse, let owner {
            use.userOwner = owner
        }
        if request.isUse, request.date >= use.lastUse ?? .distantPast {
            use.lastUse = request.date
            use.lastPeer = request.peer
        }
        uses[request.udid] = use
    }

    /// The person had a simulator window in front: any booted device may be in use.
    public mutating func recordFrontmost(udids: [String], at date: Date) {
        for udid in udids where date > uses[udid]?.lastUse ?? .distantPast {
            uses[udid, default: Use()].lastUse = date
            uses[udid]?.lastPeer = "the simulator window"
        }
    }

    /// What is known about the device since this boot: the log may still have the
    /// requests of an earlier one.
    public func use(of device: SimDevice) -> Use {
        let booted = Date(timeIntervalSince1970: Double(device.launchd.startMicros) / 1e6)
        var use = uses[device.udid] ?? Use()
        // `launchd_sim` starts within seconds of the request.
        if let date = use.bootDate, abs(date.timeIntervalSince(booted)) > 60 { use.bootOwner = nil }
        if let last = use.lastUse, last < booted.addingTimeInterval(-60) {
            use.lastUse = nil
            use.userOwner = nil
        }
        return use
    }
}
