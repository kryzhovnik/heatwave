import Foundation

/// Launch arguments, parsed in one place.
///
/// - `--config PATH`: read the config from PATH instead of `~/.config/heatwave/config.json5`.
/// - `--open-popover`: open the popover at launch (for screenshots).
/// - `--demo-icon`: cycle the menu bar icon normal → warning → critical every 3 s.
struct LaunchOptions: Equatable, Sendable {
    var configPath: String?
    var openPopover = false
    var demoIcon = false

    static let current = LaunchOptions(arguments: CommandLine.arguments)

    init(arguments: [String]) {
        var rest = arguments.dropFirst()[...]
        while let argument = rest.popFirst() {
            switch argument {
            case "--config": configPath = rest.popFirst()
            case "--open-popover": openPopover = true
            case "--demo-icon": demoIcon = true
            default: break // Ignore arguments the system or Xcode adds.
            }
        }
    }
}
