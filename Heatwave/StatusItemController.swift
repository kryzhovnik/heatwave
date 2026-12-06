import AppKit
import SwiftUI

/// Owns the menu bar item and its popover.
@MainActor
final class StatusItemController: NSObject {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let popover = NSPopover()

    override init() {
        super.init()
        popover.behavior = .transient
        let hosting = NSHostingController(rootView: PopoverView())
        hosting.sizingOptions = [.preferredContentSize]
        popover.contentViewController = hosting
        // Without a size the first show (at launch) is refused.
        popover.contentSize = hosting.view.fittingSize

        if let button = statusItem.button {
            let image = NSImage(systemSymbolName: "flame", accessibilityDescription: "Heatwave")
            image?.isTemplate = true
            button.image = image
            button.target = self
            button.action = #selector(togglePopover(_:))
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
