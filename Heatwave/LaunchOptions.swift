import Foundation

/// Launch arguments, parsed in one place.
///
/// - `--config PATH`: read the config from PATH instead of `~/.config/heatwave/config.json5`.
/// - `--open-popover`: open the popover at launch (for screenshots).
/// - `--demo-icon`: cycle the menu bar icon normal → warning → critical every 3 s.
/// - `--render-popover PATH`: after each sample, write the popover's content as a PNG
///   to PATH (evidence when the screen is locked and `screencapture` sees no popover).
/// - `--fire-action KEY`: perform the action of the problem with this key once, as
///   its (x) button would, when the problem first appears (e.g. `heat`; `heavy`
///   matches any `heavy:<pid>:<start>`).
/// - `--press-notification KEY`: press the action button of this problem's
///   notification once, right after it is posted (same key matching), as the user
///   would; it works without notification permission.
/// - `--leave-alone KEY`: press "Leave Alone" on this notification of the steward once
///   (`steward` matches any).
/// - `--steward-dir PATH`: keep the steward's files in PATH instead of
///   `~/Library/Application Support/Heatwave/steward`.
/// - `--expand-steward`: show the details of the menu's steward section.
/// - `--appearance light|dark`: draw the app in this appearance instead of the
///   system's (screenshots of both without changing the system setting).
struct LaunchOptions: Equatable, Sendable {
    var configPath: String?
    var openPopover = false
    var demoIcon = false
    var fireAction: String?
    var pressNotification: String?
    var renderPopover: String?
    var appearance: String?
    var leaveAlone: String?
    var stewardDirectory: String?
    var expandSteward = false

    static let current = LaunchOptions(arguments: CommandLine.arguments)

    init(arguments: [String]) {
        var rest = arguments.dropFirst()[...]
        while let argument = rest.popFirst() {
            switch argument {
            case "--config": configPath = rest.popFirst()
            case "--open-popover": openPopover = true
            case "--demo-icon": demoIcon = true
            case "--fire-action": fireAction = rest.popFirst()
            case "--press-notification": pressNotification = rest.popFirst()
            case "--render-popover": renderPopover = rest.popFirst()
            case "--leave-alone": leaveAlone = rest.popFirst()
            case "--steward-dir": stewardDirectory = rest.popFirst()
            case "--expand-steward": expandSteward = true
            case "--appearance": appearance = rest.popFirst()
            default: break // Ignore arguments the system or Xcode adds.
            }
        }
    }
}
