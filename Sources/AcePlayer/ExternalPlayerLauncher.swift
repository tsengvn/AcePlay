import AppKit
import Foundation

public enum ExternalPlayerError: Error, LocalizedError, Sendable, Equatable {
    case vlcNotInstalled
    case invalidStreamURL
    case launchFailed(String)

    public var errorDescription: String? {
        switch self {
        case .vlcNotInstalled:
            return "VLC is not installed on this Mac."
        case .invalidStreamURL:
            return "Only HTTP stream URLs can be opened in VLC."
        case .launchFailed(let detail):
            return "Failed to launch VLC: \(detail)"
        }
    }
}

public enum ExternalPlayerLauncher {
    private static let vlcBundleIdentifier = "org.videolan.vlc"

    public static func vlcApplicationURL() -> URL? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: vlcBundleIdentifier)
    }

    public static func openInVLC(url: URL) throws {
        guard let scheme = url.scheme?.lowercased(), scheme == "http",
              let host = url.host, !host.isEmpty
        else {
            throw ExternalPlayerError.invalidStreamURL
        }

        guard let appURL = vlcApplicationURL() else {
            throw ExternalPlayerError.vlcNotInstalled
        }

        guard FileManager.default.fileExists(atPath: appURL.path) else {
            throw ExternalPlayerError.launchFailed("Application bundle missing at \(appURL.path)")
        }

        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: configuration)
    }
}
