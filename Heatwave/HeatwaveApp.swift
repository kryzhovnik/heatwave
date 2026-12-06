import SwiftUI

@main
struct HeatwaveApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        // The app lives in the menu bar (LSUIElement); it has no windows.
        Settings { EmptyView() }
    }
}
