import AppKit
import HeatwaveCore
import OSLog
import SwiftUI

/// Owns the menu bar item and its popover.
@MainActor
final class StatusItemController: NSObject {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let popover = NSPopover()
    private let log = Logger(subsystem: "io.samsonov.Heatwave", category: "StatusItem")
    private var level: Level = .normal
    private var appearanceObservation: NSKeyValueObservation?
    private let model: AppModel
    private let openConfig: () -> Void

    /// Called with true when the popover opens and false when it closes.
    var onPopoverOpenChange: ((Bool) -> Void)?

    /// `openConfig` runs after the gear button closes the popover.
    init(model: AppModel, openConfig: @escaping () -> Void) {
        self.model = model
        self.openConfig = openConfig
        super.init()
        popover.behavior = .transient
        popover.delegate = self
        // The content's background covers the arrow too.
        popover.hasFullSizeContent = true

        if let button = statusItem.button {
            button.target = self
            button.action = #selector(togglePopover(_:))
            // The menu bar's appearance follows the wallpaper and can change at any
            // time; the colored glyph picks its palette variant from it.
            appearanceObservation = button.observe(\.effectiveAppearance) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.render(level: self?.level ?? .normal) }
            }
        }
        render(level: .normal)
    }

    /// Renders the level of the model's worst problem whenever it changes.
    func follow(_ model: AppModel) {
        Task { [weak self] in
            for await level in Observations({ model.level }) {
                guard let self else { return }
                if level != self.level { self.render(level: level) }
            }
        }
    }

    /// Shows the level on the menu bar item: the template glyph when normal, the
    /// glyph in the level's color otherwise. Never any text.
    func render(level: Level) {
        self.level = level
        guard let button = statusItem.button else { return }
        let dark = button.effectiveAppearance.isDark
        button.image = HeatwaveGlyph.image(color: HeatwaveGlyph.color(for: level, dark: dark))
        button.title = ""
        log.info("render level=\(String(describing: level), privacy: .public) dark=\(dark, privacy: .public)")
    }

    /// Debug for ticket 02: cycles normal → warning → critical every 3 s.
    func startIconDemo() {
        Task { [weak self] in
            var index = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                index += 1
                guard let self else { return }
                self.render(level: Level.allCases[index % Level.allCases.count])
            }
        }
    }

    /// Shows the popover once the status bar has placed the item on screen.
    /// At launch the item's window has a zero frame for a short time and a
    /// popover shown then is refused or appears in the wrong place.
    func showPopoverWhenPlaced(attempts: Int = 50) {
        if let window = statusItem.button?.window, window.screen != nil, window.frame.minY > 0 {
            showPopover()
        } else if attempts > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                self?.showPopoverWhenPlaced(attempts: attempts - 1)
            }
        }
    }

    func showPopover() {
        guard let button = statusItem.button else { return }
        // The content exists only while the popover is shown: a SwiftUI view kept
        // while closed still updates on every new state, which cost more CPU than
        // the sampling itself.
        let popover = popover
        let openConfig = openConfig
        let hosting = NSHostingController(rootView: PopoverView(model: model) {
            popover.performClose(nil)
            openConfig()
        })
        hosting.sizingOptions = [.preferredContentSize]
        popover.contentViewController = hosting
        NSApp.activate()
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    }

    @objc private func togglePopover(_ sender: Any?) {
        if popover.isShown {
            popover.performClose(sender)
        } else {
            showPopover()
        }
    }
}

extension StatusItemController: NSPopoverDelegate {
    func popoverWillShow(_ notification: Notification) {
        onPopoverOpenChange?(true)
    }

    func popoverDidClose(_ notification: Notification) {
        popover.contentViewController = nil
        onPopoverOpenChange?(false)
    }
}
