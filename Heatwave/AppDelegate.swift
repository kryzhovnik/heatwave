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
    private var notifications: Notifications?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // One path for every action: the popover's (x) and the notification button
        // both go through `model.perform`, which calls `perform(_:)`.
        model.actionHandler = { [weak self] action in self?.perform(action) }
        model.loginItemNote = LoginItem.setUp()
        switch options.appearance {
        case "light": NSApp.appearance = NSAppearance(named: .aqua)
        case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
        default: break // Follow the system.
        }
        let notifications = Notifications(pressOnPost: options.pressNotification) { [model] action in
            model.perform(action)
        }
        self.notifications = notifications
        notifications.start()

        let sampler = Sampler(configPath: options.configPath, alwaysTops: options.renderPopover != nil) { [model] state in
            model.update(state)
            notifications.update(state.problems)
        }
        self.sampler = sampler

        let controller = StatusItemController(model: model) { [weak self] in self?.openConfig() }
        controller.onPopoverOpenChange = { [model] open in
            // Called before the menu's content exists: the first frame has the tops.
            if open { model.showTops(sampler.tops.tops()) }
            Task { await sampler.setPopoverOpen(open) }
        }
        statusItemController = controller
        if options.openPopover {
            // After the second sample, when Top CPU has data, so the menu opens at its
            // final size.
            Task { [model] in
                for await ready in Observations({ model.state.totalCPUPercent != nil }) where ready {
                    controller.showPopoverWhenPlaced()
                    return
                }
            }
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

    /// Runs the action off the main actor (`simctl shutdown` takes seconds) and logs
    /// the outcome. `Actions` re-checks the target's pid and start time first.
    private func perform(_ action: Problem.Action) {
        log.notice("perform \(action.title, privacy: .public)")
        Task.detached { [log] in
            do throws(Actions.Failure) {
                try Actions().perform(action)
                log.notice("performed \(action.title, privacy: .public)")
            } catch {
                log.error("\(action.title, privacy: .public) failed: \(error.description, privacy: .public)")
            }
        }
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
    /// `key` (or `key:…`, e.g. `heavy`) once, when that problem first has an action.
    private func fireAction(key: String) {
        Task { [model, log] in
            for await action in Observations({
                model.state.problems.first { Problem.key($0.key, matches: key) }?.action
            }) {
                guard let action else { continue }
                log.notice("fire-action \(key, privacy: .public)")
                model.perform(action)
                return
            }
        }
    }

    /// Debug: writes the popover's content as a PNG on every new state. The menu's
    /// own frame and material are not part of the picture: a plain window background
    /// stands in for them.
    ///
    /// Drawn by AppKit from a hosting view in an off-screen window, not by SwiftUI's
    /// `ImageRenderer`, which draws AppKit-backed controls (the Top CPU switcher) as
    /// a placeholder.
    private func renderPopover(to url: URL) {
        let window = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: 360, height: 600),
            styleMask: .borderless, backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        Task { [model, log] in
            for await _ in Observations({ (model.state, model.topWindow) }) {
                let view = NSHostingView(rootView: PopoverView(model: model) {}
                    .fixedSize(horizontal: false, vertical: true)
                    .background(Color(nsColor: .windowBackgroundColor)))
                window.contentView = view
                view.setFrameSize(view.fittingSize)
                window.setContentSize(view.fittingSize)
                view.layoutSubtreeIfNeeded()
                view.display()
                guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
                view.cacheDisplay(in: view.bounds, to: bitmap)
                guard let png = bitmap.representation(using: .png, properties: [:]) else { continue }
                do { try png.write(to: url) } catch {
                    log.error("render-popover: \(error.localizedDescription, privacy: .public)")
                }
            }
        }
    }
}
