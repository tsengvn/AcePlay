import AceCore
import AppKit
import Foundation

public enum TrackType: String, Sendable, Equatable, Codable {
    case audio
    case subtitle
}

public struct MediaTrack: Identifiable, Sendable, Equatable {
    public let id: Int
    public let type: TrackType
    public let title: String
    public let lang: String?
    public let codec: String?
    public let isSelected: Bool

    public init(
        id: Int,
        type: TrackType,
        title: String,
        lang: String? = nil,
        codec: String? = nil,
        isSelected: Bool = false
    ) {
        self.id = id
        self.type = type
        self.title = title
        self.lang = lang
        self.codec = codec
        self.isSelected = isSelected
    }
}

public struct PlaybackSnapshot: Sendable, Equatable {
    public let isPlaying: Bool
    public let isPaused: Bool
    public let isBuffering: Bool
    public var cacheBufferingPercent: Int?
    public let demuxerCacheDuration: Double
    public let duration: Double
    public let volume: Double
    public let isMuted: Bool
    public let videoWidth: Int
    public let videoHeight: Int
    public let fps: Double
    public let videoCodec: String?
    public let audioTracks: [MediaTrack]
    public let subtitleTracks: [MediaTrack]
    public let aspectRatio: String

    public init(
        isPlaying: Bool = false,
        isPaused: Bool = false,
        isBuffering: Bool = false,
        volume: Double = 80,
        isMuted: Bool = false,
        videoWidth: Int = 0,
        videoHeight: Int = 0,
        fps: Double = 0,
        videoCodec: String? = nil,
        audioTracks: [MediaTrack] = [],
        subtitleTracks: [MediaTrack] = [],
        aspectRatio: String = "auto",
        demuxerCacheDuration: Double = 0,
        duration: Double = 0,
        cacheBufferingPercent: Int? = nil
    ) {
        self.isPlaying = isPlaying
        self.isPaused = isPaused
        self.isBuffering = isBuffering
        self.cacheBufferingPercent = cacheBufferingPercent
        self.demuxerCacheDuration = demuxerCacheDuration
        self.duration = duration
        self.volume = volume
        self.isMuted = isMuted
        self.videoWidth = videoWidth
        self.videoHeight = videoHeight
        self.fps = fps
        self.videoCodec = videoCodec
        self.audioTracks = audioTracks
        self.subtitleTracks = subtitleTracks
        self.aspectRatio = aspectRatio
    }
}

public protocol PlaybackBackend: AnyObject {
    var onSnapshot: (@Sendable (PlaybackSnapshot) -> Void)? { get set }
    var onError: (@Sendable (String) -> Void)? { get set }
    var onEndOfFile: (@Sendable () -> Void)? { get set }
    func load(url: URL)
    func stop()
    func setPaused(_ paused: Bool)
    func seek(relativeSeconds: Double)
    func setVolume(_ volume: Double, muted: Bool)
    func selectTrack(type: TrackType, id: Int?)
    func setOptions(
        deinterlaceMode: DeinterlaceMode,
        audioLang: String,
        aspectRatio: String,
        videoResolution: VideoResolutionPreset
    )
    func setOptions(deinterlaceMode: DeinterlaceMode, audioLang: String, aspectRatio: String)
    func setOptions(deinterlace: Bool, audioLang: String, aspectRatio: String)
}

public extension PlaybackBackend {
    func setOptions(deinterlaceMode: DeinterlaceMode, audioLang: String, aspectRatio: String) {
        setOptions(
            deinterlaceMode: deinterlaceMode,
            audioLang: audioLang,
            aspectRatio: aspectRatio,
            videoResolution: .original
        )
    }

    func setOptions(deinterlace: Bool, audioLang: String, aspectRatio: String) {
        setOptions(
            deinterlaceMode: deinterlace ? .auto : .off,
            audioLang: audioLang,
            aspectRatio: aspectRatio,
            videoResolution: .original
        )
    }
}
