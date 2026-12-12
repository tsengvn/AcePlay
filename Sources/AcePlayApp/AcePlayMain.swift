import AceCore
import AceEngineRuntime
import AcePlayer
import Darwin
import Foundation

@main
struct AcePlayAppEntry {
    static func main() {
        signal(SIGPIPE, SIG_IGN)
    }
}
