import Foundation

/// Reads simulator device names with `xcrun simctl list -j devices` (130–280 ms).
/// The collector calls it only when the set of `launchd_sim` processes changes.
/// It lists every device, not only booted ones: a device that is still booting is
/// not "booted" yet, and its name would be missing until the next change.
public struct SystemSimulatorReader: SimulatorReader {
    public init() {}

    public func deviceNames() -> [String: String] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = ["simctl", "list", "-j", "devices"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return [:] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return [:] }
        return Self.parse(data)
    }

    /// `{"devices": {"<runtime>": [{"udid": …, "name": …}, …]}}` → name by UDID.
    static func parse(_ data: Data) -> [String: String] {
        struct List: Decodable {
            struct Device: Decodable { var udid: String; var name: String }
            var devices: [String: [Device]]
        }
        guard let list = try? JSONDecoder().decode(List.self, from: data) else { return [:] }
        var names: [String: String] = [:]
        for device in list.devices.values.joined() { names[device.udid] = device.name }
        return names
    }
}
