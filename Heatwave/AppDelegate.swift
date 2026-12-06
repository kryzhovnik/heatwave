import AppKit
import HeatwaveCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let options = LaunchOptions.current
    /// Whoever owns the sampling tick calls `reloadIfChanged()` on each tick.
    private var configStore = ConfigStore(path: LaunchOptions.current.configPath)
    private var statusItemController: StatusItemController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let controller = StatusItemController()
        statusItemController = controller
        if options.openPopover {
            controller.showPopoverWhenPlaced()
        }
        if options.demoIcon {
            controller.startIconDemo()
        }
    }
}
