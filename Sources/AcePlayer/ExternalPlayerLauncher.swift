import AppKit
import Foundation

public enum ExternalPlayerError: Error, LocalizedError, Sendable, Equatable {
    case vlcNotInstalled
    case invalidStreamURL
    case launchFailed(String)
}

public enum ExternalPlayerLauncher {
    public static func vlcApplicationURL() -> URL? {
        nil
    }

    public static func openInVLC(url: URL) throws {
        fatalError("unimplemented")
    }
}
