import AppKit
import HeatwaveCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let options = LaunchOptions.current
    private let model = AppModel()
    private var sampler: Sampler?
    private var statusItemController: StatusItemController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let controller = StatusItemController()
        statusItemController = controller
        if options.openPopover {
            controller.showPopoverWhenPlaced()
        }
        if options.demoIcon {
            controller.startIconDemo()
        } else {
            controller.follow(model)
        }

        let sampler = Sampler(configPath: options.configPath) { [model] state in model.update(state) }
        self.sampler = sampler
        Task { await sampler.start() }
    }
}
