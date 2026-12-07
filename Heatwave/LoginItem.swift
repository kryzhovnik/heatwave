import Foundation
import OSLog
import ServiceManagement

/// Launch at login through `SMAppService.mainApp`.
///
/// Registers only when the app runs from `~/Applications` (where `bin/install` puts
/// it), so a build run from `build/` never becomes the login item. Registers while
/// not registered; when the user turns it off in System Settings the status is
/// `requiresApproval`, and the app leaves it off.
@MainActor
enum LoginItem {
    private static let log = Logger(subsystem: "io.samsonov.Heatwave", category: "LoginItem")

    /// Registers if needed and returns a short line for the popover footer when
    /// launch at login is not on; nil when it is.
    static func setUp(bundleURL: URL = Bundle.main.bundleURL) -> String? {
        let applications = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Applications")
        guard bundleURL.deletingLastPathComponent().standardizedFileURL.path == applications.standardizedFileURL.path else {
            log.notice("not registered: runs from \(bundleURL.path, privacy: .public), not ~/Applications")
            return "Open at login: off (not in ~/Applications)"
        }
        let service = SMAppService.mainApp
        // A never-registered app can read as `notFound` as well as `notRegistered`.
        let before = service.status
        if before == .notRegistered || before == .notFound {
            log.notice("registering (status \(name(before), privacy: .public))")
            do {
                try service.register()
            } catch {
                log.error("register failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        let status = service.status
        log.notice("status \(name(status), privacy: .public)")
        return switch status {
        case .enabled: nil
        case .requiresApproval: "Open at login: needs approval in System Settings"
        default: "Open at login: \(name(status))"
        }
    }

    /// System Settings > General > Login Items, where the user approves or turns it off.
    static func openSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    private static func name(_ status: SMAppService.Status) -> String {
        switch status {
        case .notRegistered: "not registered"
        case .enabled: "enabled"
        case .requiresApproval: "requires approval"
        case .notFound: "not found"
        @unknown default: "unknown (\(status.rawValue))"
        }
    }
}
