import AppKit
import HeatwaveCore
import OSLog
import SwiftUI

/// Owns the menu bar item and its popover.
///
/// The popover is an `NSMenu` with one item that holds the SwiftUI content, as most
/// menu bar apps have: on macOS 26 a menu gets the system's menu material, which
/// stays readable over any window, while an `NSPopover`'s clear glass turns grey over
/// a dark window and its text drops to about 3:1 (ticket 11).
@MainActor
final class StatusItemController: NSObject {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let menu = NSMenu()
    private let contentItem = NSMenuItem()
    private let log = Logger(subsystem: "io.samsonov.Heatwave", category: "StatusItem")
    private var level: Level = .normal
    private var appearanceObservation: NSKeyValueObservation?
    private let model: AppModel
    private let openConfig: () -> Void

    /// Called with true when the popover opens, before its content is built, and
    /// with false when it closes.
    var onPopoverOpenChange: ((Bool) -> Void)?

    /// `openConfig` runs after the gear button closes the popover.
    init(model: AppModel, openConfig: @escaping () -> Void) {
        self.model = model
        self.openConfig = openConfig
        super.init()
        menu.delegate = self
        // Nil (follow the system) unless `--appearance` set one.
        menu.appearance = NSApp.appearance
        menu.addItem(contentItem)
        statusItem.menu = menu

        if let button = statusItem.button {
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
    ///
    /// Retries on a run loop timer, not the main queue: the menu's tracking loop
    /// opened from inside a main-queue block would hold that queue, and with it every
    /// main actor update, until the menu closes.
    /// The first attempt waits too, so launch finishes before the menu opens.
    func showPopoverWhenPlaced(attempts: Int = 50) {
        // An open menu would close and open again.
        guard attempts > 0, contentItem.view == nil else { return }
        Timer.scheduledTimer(withTimeInterval: 0.1, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if let window = self.statusItem.button?.window, window.screen != nil, window.frame.minY > 0 {
                    self.showPopover()
                } else {
                    self.showPopoverWhenPlaced(attempts: attempts - 1)
                }
            }
        }
    }

    /// Opens the menu. It returns only after the menu closes: the menu tracks events
    /// in a loop of its own, while the main queue keeps running.
    func showPopover() {
        statusItem.button?.performClick(nil)
    }

    private func close() {
        menu.cancelTracking()
    }
}

extension StatusItemController: NSMenuDelegate {
    func menuWillOpen(_ menu: NSMenu) {
        onPopoverOpenChange?(true)
        // The content exists only while the menu is open: a SwiftUI view kept while
        // closed still updates on every new state, which cost more CPU than the
        // sampling itself.
        let openConfig = openConfig
        let view = NSHostingView<AnyView>(rootView: AnyView(EmptyView()))
        view.rootView = AnyView(
            PopoverView(model: model) { [weak self] in
                self?.close()
                openConfig()
            }
            // Its own height, not the frame's: the view reports it below and the
            // frame follows.
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { [weak view] height in
                view?.resizeMenuItem(height: height)
            }
        )
        view.setFrameSize(view.fittingSize)
        contentItem.view = view
    }

    func menuDidClose(_ menu: NSMenu) {
        contentItem.view = nil
        onPopoverOpenChange?(false)
    }
}

extension NSView {
    /// Gives a menu item's view a new height while its menu is open and grows or
    /// shrinks the menu's window by as much, keeping its top edge under the menu bar.
    /// Some versions of macOS keep the size the menu opened with, and it then scrolls;
    /// 26.7 resizes the window itself. So the new frame comes from the one before the
    /// change: added to the current one, the height counts twice and leaves a gap.
    func resizeMenuItem(height: CGFloat) {
        let height = height.rounded(.up)
        guard height != frame.height else { return }
        let delta = height - frame.height
        let windowFrame = window?.frame
        setFrameSize(NSSize(width: frame.width, height: height))
        if let window, var frame = windowFrame {
            frame.origin.y -= delta
            frame.size.height += delta
            window.setFrame(frame, display: true)
        }
        Logger(subsystem: "io.samsonov.Heatwave", category: "StatusItem").notice(
            "menu resized by \(delta, privacy: .public) to \(String(describing: self.window?.frame), privacy: .public) on screen \(String(describing: self.window?.screen?.frame), privacy: .public)"
        )
    }
}
