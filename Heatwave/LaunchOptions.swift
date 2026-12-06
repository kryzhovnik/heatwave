import Foundation

/// Launch arguments, parsed in one place.
///
/// - `--config PATH`: read the config from PATH instead of `~/.config/heatwave/config.json5`.
/// - `--open-popover`: open the popover at launch (for screenshots).
/// - `--demo-icon`: cycle the menu bar icon normal → warning → critical every 3 s.
/// - `--render-popover PATH`: after each sample, write the popover's content as a PNG
///   to PATH (evidence when the screen is locked and `screencapture` sees no popover).
/// - `--fire-action KEY`: perform the action of the problem with this key once, as
///   its (x) button would, when the problem first appears (e.g. `heat`).
struct LaunchOptions: Equatable, Sendable {
    var configPath: String?
    var openPopover = false
    var demoIcon = false
    var fireAction: String?
    var renderPopover: String?

    static let current = LaunchOptions(arguments: CommandLine.arguments)

    init(arguments: [String]) {
        var rest = arguments.dropFirst()[...]
        while let argument = rest.popFirst() {
            switch argument {
            case "--config": configPath = rest.popFirst()
            case "--open-popover": openPopover = true
            case "--demo-icon": demoIcon = true
            case "--fire-action": fireAction = rest.popFirst()
            case "--render-popover": renderPopover = rest.popFirst()
            default: break // Ignore arguments the system or Xcode adds.
            }
        }
    }
}
