import AceCore
import AppKit
import Foundation
import Libmpv

public final class MPVPlayerController: PlaybackBackend, @unchecked Sendable {
    internal static func clientAPIVersion() -> UInt {
        UInt(mpv_client_api_version())
    }
    public var onSnapshot: (@Sendable (PlaybackSnapshot) -> Void)?
    public var onError: (@Sendable (String) -> Void)?

    private let hostView: MPVVideoHostView

    public init(hostView: MPVVideoHostView) {
        self.hostView = hostView
    }

    public func load(url: URL) {
        fatalError("unimplemented")
    }

    public func stop() {
        fatalError("unimplemented")
    }

    public func setPaused(_ paused: Bool) {
        fatalError("unimplemented")
    }

    public func seek(relativeSeconds: Double) {
        fatalError("unimplemented")
    }

    public func setVolume(_ volume: Double, muted: Bool) {
        fatalError("unimplemented")
    }

    public func selectTrack(type: TrackType, id: Int?) {
        fatalError("unimplemented")
    }

    public func setOptions(deinterlace: Bool, audioLang: String, aspectRatio: String) {
        fatalError("unimplemented")
    }

    public func shutdownSync(timeoutSeconds: Double) {
        fatalError("unimplemented")
    }
}
