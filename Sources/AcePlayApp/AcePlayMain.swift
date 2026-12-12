import AppKit
import Darwin
import Foundation

@main
struct AcePlayAppEntry {
    @MainActor
    static func main() {
        signal(SIGPIPE, SIG_IGN)

        let app = NSApplication.shared
        app.setActivationPolicy(.regular)

        let delegate = AppDelegate()
        app.delegate = delegate

        withExtendedLifetime(delegate) {
            app.run()
        }
    }
}
