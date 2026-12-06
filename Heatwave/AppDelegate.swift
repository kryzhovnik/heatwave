import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let options = LaunchOptions.current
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
