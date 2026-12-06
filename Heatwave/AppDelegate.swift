import AppKit
import HeatwaveCore
import OSLog
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let options = LaunchOptions.current
    private let model = AppModel()
    private let log = Logger(subsystem: "io.samsonov.Heatwave", category: "App")
    private var sampler: Sampler?
    private var statusItemController: StatusItemController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let sampler = Sampler(configPath: options.configPath) { [model] state in model.update(state) }
        self.sampler = sampler

        // Ticket 09 connects this to `Actions`; until then an action is only logged.
        model.actionHandler = { [log] action in
            log.notice("perform action: \(action.title, privacy: .public)")
        }

        let controller = StatusItemController(model: model) { [weak self] in self?.openConfig() }
        controller.onPopoverOpenChange = { open in
            Task { await sampler.setPopoverOpen(open) }
        }
        statusItemController = controller
        if options.openPopover {
            controller.showPopoverWhenPlaced()
        }
        if options.demoIcon {
            controller.startIconDemo()
        } else {
            controller.follow(model)
        }
        if let key = options.fireAction {
            fireAction(key: key)
        }
        if let path = options.renderPopover {
            renderPopover(to: URL(filePath: path))
        }

        Task { await sampler.start() }
    }

    /// The gear button: writes the config file with every key at its default when it
    /// does not exist, then opens it in the app registered for it, else in the
    /// default plain-text editor (`.json5` usually has no app of its own).
    private func openConfig() {
        let url = ConfigStore.url(path: options.configPath)
        let files = FileManager.default
        do {
            if !files.fileExists(atPath: url.path) {
                try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Config.defaultFileText.write(to: url, atomically: true, encoding: .utf8)
            }
        } catch {
            log.error("cannot write \(url.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return
        }
        let workspace = NSWorkspace.shared
        if workspace.urlForApplication(toOpen: url) != nil {
            workspace.open(url)
        } else if let editor = workspace.urlForApplication(toOpen: .plainText) {
            workspace.open([url], withApplicationAt: editor, configuration: NSWorkspace.OpenConfiguration())
        }
    }

    /// Debug for checks an agent cannot click: performs the action of the problem with
    /// `key` once, when that problem first has an action.
    private func fireAction(key: String) {
        Task { [model, log] in
            for await action in Observations({ model.state.problems.first { $0.key == key }?.action }) {
                guard let action else { continue }
                log.notice("fire-action \(key, privacy: .public)")
                model.perform(action)
                return
            }
        }
    }

    /// Debug: writes the popover's content as a PNG on every new state. The popover's
    /// own frame and arrow are not part of the picture.
    private func renderPopover(to url: URL) {
        Task { [model, log] in
            for await _ in Observations({ model.state }) {
                let renderer = ImageRenderer(content: PopoverView(model: model) {})
                renderer.scale = 2
                guard let image = renderer.cgImage,
                      let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
                else { continue }
                do { try png.write(to: url) } catch {
                    log.error("render-popover: \(error.localizedDescription, privacy: .public)")
                }
            }
        }
    }
}
