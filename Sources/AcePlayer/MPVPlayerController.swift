import AceCore
import AppKit
import Darwin
import Foundation
import Libmpv
import os

private final class EventCallbackBox: @unchecked Sendable {
    weak var controller: MPVPlayerController?

    init(controller: MPVPlayerController) {
        self.controller = controller
    }
}

private let mpvWakeupCallback: @convention(c) (UnsafeMutableRawPointer?) -> Void = { ctx in
    guard let ctx else { return }
    let box = Unmanaged<EventCallbackBox>.fromOpaque(ctx).takeUnretainedValue()
    box.controller?.scheduleEventDrain()
}

public final class MPVPlayerController: PlaybackBackend, @unchecked Sendable {
    internal static func clientAPIVersion() -> UInt {
        UInt(mpv_client_api_version())
    }

    private enum ObservedProperty: UInt64, CaseIterable {
        case idleActive = 1
        case pause = 2
        case pausedForCache = 3
        case volume = 4
        case mute = 5
        case width = 6
        case height = 7
        case estimatedVFFps = 8
        case videoCodec = 9
        case trackList = 10
        case videoAspectOverride = 11
        case demuxerCacheDuration = 12
        case duration = 13
        case cacheBufferingState = 14

        var mpvName: String {
            switch self {
            case .idleActive: return "idle-active"
            case .pause: return "pause"
            case .pausedForCache: return "paused-for-cache"
            case .volume: return "volume"
            case .mute: return "mute"
            case .width: return "width"
            case .height: return "height"
            case .estimatedVFFps: return "estimated-vf-fps"
            case .videoCodec: return "video-codec"
            case .trackList: return "track-list"
            case .videoAspectOverride: return "video-aspect-override"
            case .demuxerCacheDuration: return "demuxer-cache-duration"
            case .duration: return "duration"
            case .cacheBufferingState: return "cache-buffering-state"
            }
        }

        var mpvFormat: mpv_format {
            switch self {
            case .idleActive, .pause, .pausedForCache, .mute:
                return MPV_FORMAT_FLAG
            case .volume, .estimatedVFFps, .demuxerCacheDuration, .duration:
                return MPV_FORMAT_DOUBLE
            case .width, .height, .cacheBufferingState:
                return MPV_FORMAT_INT64
            case .videoCodec, .videoAspectOverride:
                return MPV_FORMAT_STRING
            case .trackList:
                return MPV_FORMAT_NODE
            }
        }
    }

    private struct Callbacks: Sendable {
        var onSnapshot: (@Sendable (PlaybackSnapshot) -> Void)?
        var onError: (@Sendable (String) -> Void)?
        var onEndOfFile: (@Sendable () -> Void)?
    }

    private static let logger = Logger(subsystem: "com.aceplay.player", category: "mpv")

    private struct LifecycleState: Sendable {
        var mpvHandle: SendableOpaquePointer?
        var eventCallbackBoxPtr: SendableRawPointer?
        var isDrainScheduled: Bool = false
        var isShutdown: Bool = false
        var securityHardeningError: String? = nil
    }

    internal struct SnapshotAccumulator {
        var isIdle: Bool = true
        var isPaused: Bool = false
        var isBuffering: Bool = false
        var cacheBufferingPercent: Int? = nil
        var demuxerCacheDuration: Double = 0
        var duration: Double = 0
        var volume: Double = 80
        var isMuted: Bool = false
        var videoWidth: Int = 0
        var videoHeight: Int = 0
        var fps: Double = 0
        var videoCodec: String? = nil
        var audioTracks: [MediaTrack] = []
        var subtitleTracks: [MediaTrack] = []
        var aspectRatio: String = "auto"

        mutating func updateFPS(_ newValue: Double?) -> Bool {
            let sanitized: Double
            if let value = newValue, value.isFinite, value > 0 {
                sanitized = value
            } else {
                sanitized = 0
            }
            guard sanitized != fps else { return false }
            if sanitized == 0 || fps == 0 || abs(sanitized - fps) >= 0.5 {
                fps = sanitized
                return true
            }
            return false
        }

        mutating func updateCacheBufferingPercent(_ newValue: Int?) -> Bool {
            let normalized = newValue.map { max(0, min(100, $0)) }
            guard normalized != cacheBufferingPercent else { return false }
            guard let next = normalized, let current = cacheBufferingPercent else {
                cacheBufferingPercent = normalized
                return true
            }
            if next == 0 || next == 100 || abs(next - current) >= 5 {
                cacheBufferingPercent = next
                return true
            }
            return false
        }

        func build() -> PlaybackSnapshot {
            PlaybackSnapshot(
                isPlaying: !isIdle && !isPaused,
                isPaused: isPaused,
                isBuffering: isBuffering,
                volume: volume,
                isMuted: isMuted,
                videoWidth: videoWidth,
                videoHeight: videoHeight,
                fps: fps,
                videoCodec: videoCodec,
                audioTracks: audioTracks,
                subtitleTracks: subtitleTracks,
                aspectRatio: aspectRatio,
                demuxerCacheDuration: demuxerCacheDuration,
                duration: duration,
                cacheBufferingPercent: cacheBufferingPercent
            )
        }
    }

    public var onSnapshot: (@Sendable (PlaybackSnapshot) -> Void)? {
        get { callbacksLock.withLock { $0.onSnapshot } }
        set { callbacksLock.withLock { $0.onSnapshot = newValue } }
    }

    public var onError: (@Sendable (String) -> Void)? {
        get { callbacksLock.withLock { $0.onError } }
        set { callbacksLock.withLock { $0.onError = newValue } }
    }

    public var onEndOfFile: (@Sendable () -> Void)? {
        get { callbacksLock.withLock { $0.onEndOfFile } }
        set { callbacksLock.withLock { $0.onEndOfFile = newValue } }
    }

    private let hostView: MPVVideoHostView
    private let eventQueue = DispatchQueue(label: "com.aceplay.mpv.events")
    private let callbackQueue = DispatchQueue(label: "com.aceplay.mpv.callbacks")
    private let callbacksLock = OSAllocatedUnfairLock<Callbacks>(initialState: Callbacks())
    private let lifecycleLock = OSAllocatedUnfairLock<LifecycleState>(initialState: LifecycleState())

    internal private(set) var failedOptions: [String] = []

    // Only mutated on `eventQueue`.
    private var accumulator = SnapshotAccumulator()

    public init(hostView: MPVVideoHostView) {
        self.hostView = hostView
        setupMPV()
    }

    deinit {
        shutdownSync(timeoutSeconds: 2.0)
    }

    private func setupMPV() {
        // libmpv requires LC_NUMERIC="C" before mpv_create().
        setlocale(LC_NUMERIC, "C")

        guard let mpv = mpv_create() else {
            emitErrorSync("Failed to create libmpv handle")
            return
        }

        // Rendering & pacing options (F7, F5, F9)
        let renderingOptions: [(String, String)] = [
            ("vo", "libmpv"),
            ("hwdec", "videotoolbox"),
            ("target-prim", "bt.709"),
            ("deinterlace", "auto"),
            ("subs-with-matching-audio", "forced"),
            ("cache", "yes"),
            ("demuxer-max-bytes", "96MiB"),
            ("stream-buffer-size", "512KiB"),
            ("cache-pause-initial", "no"),
            ("cache-pause-wait", "8"),
            ("network-timeout", "30"),
            ("volume", "80"),
        ]

        // Security hardening options (E15)
        let securityOptions: [(String, String)] = [
            ("ytdl", "no"),
            ("load-scripts", "no"),
            ("osc", "no"),
            ("input-default-bindings", "no"),
            ("input-vo-keyboard", "no"),
            ("config", "no"),
            ("load-unsafe-playlists", "no"),
            ("demuxer-lavf-o", "protocol_whitelist=[http,tcp]"),
        ]

        let mandatorySecurityKeys: Set<String> = [
            "ytdl",
            "load-scripts",
            "config",
            "load-unsafe-playlists",
            "demuxer-lavf-o",
        ]
        var failedSecurityOptions: [String] = []

        for (key, value) in renderingOptions + securityOptions {
            let rc = mpv_set_option_string(mpv, key, value)
            if rc < 0 {
                let msg = mpv_error_string(rc).map { String(cString: $0) } ?? "error \(rc)"
                let detail = "\(key)=\(value) (\(msg))"
                failedOptions.append(detail)
                if mandatorySecurityKeys.contains(key) {
                    failedSecurityOptions.append(detail)
                }
            }
        }

        if !failedSecurityOptions.isEmpty {
            let errMsg = "Refusing playback: failed to apply mandatory mpv security options: \(failedSecurityOptions.joined(separator: ", "))"
            Self.logger.error("\(errMsg, privacy: .public)")
            lifecycleLock.withLock { state in
                state.securityHardeningError = errMsg
                state.isShutdown = true
            }
            mpv_terminate_destroy(mpv)
            emitErrorSync(errMsg)
            return
        }

        let initStatus = mpv_initialize(mpv)
        guard initStatus >= 0 else {
            let msg = mpv_error_string(initStatus).map { String(cString: $0) } ?? "error \(initStatus)"
            mpv_terminate_destroy(mpv)
            emitErrorSync("Failed to initialize libmpv: \(msg)")
            return
        }

        // Attach OpenGL render context to hostView's CAOpenGLLayer
        let renderStatus = hostView.openGLLayer.attachMPV(mpv)
        if renderStatus < 0 {
            let msg = mpv_error_string(renderStatus).map { String(cString: $0) } ?? "error \(renderStatus)"
            emitErrorSync("Failed to create mpv OpenGL render context: \(msg)")
        }

        // Observe playback properties
        for prop in ObservedProperty.allCases {
            _ = mpv_observe_property(mpv, prop.rawValue, prop.mpvName, prop.mpvFormat)
        }

        // Retain callback box and register wakeup callback
        let callbackBox = EventCallbackBox(controller: self)
        let retainedPtr = Unmanaged.passRetained(callbackBox).toOpaque()
        let sendableMPV = SendableOpaquePointer(mpv)
        let sendableCallbackPtr = SendableRawPointer(retainedPtr)

        lifecycleLock.withLock { state in
            state.mpvHandle = sendableMPV
            state.eventCallbackBoxPtr = sendableCallbackPtr
            state.isShutdown = false
        }

        mpv_set_wakeup_callback(mpv, mpvWakeupCallback, retainedPtr)

        // Drain initial observed property events.
        scheduleEventDrain()
    }

    public func load(url: URL) {
        if let hardeningError = lifecycleLock.withLock({ $0.securityHardeningError }) {
            emitErrorSync(hardeningError)
            return
        }

        guard let scheme = url.scheme?.lowercased(), scheme == "http",
              let host = url.host, !host.isEmpty
        else {
            emitErrorSync("Refused to load non-HTTP URL: \(url.scheme ?? "missing scheme")")
            return
        }

        let urlString = url.absoluteString
        eventQueue.async { [weak self] in
            guard let self, let mpv = self.activeMPVHandle() else { return }
            let rc = Self.executeCommand(mpv, args: ["loadfile", urlString, "replace"])
            if rc < 0 {
                let msg = mpv_error_string(rc).map { String(cString: $0) } ?? "error \(rc)"
                self.emitErrorAsync("Failed to load stream: \(msg)")
            }
        }
    }

    public func stop() {
        eventQueue.async { [weak self] in
            guard let self, let mpv = self.activeMPVHandle() else { return }
            _ = Self.executeCommand(mpv, args: ["stop"])
        }
    }

    public func setPaused(_ paused: Bool) {
        eventQueue.async { [weak self] in
            guard let self, let mpv = self.activeMPVHandle() else { return }
            var flag: CInt = paused ? 1 : 0
            _ = mpv_set_property(mpv, "pause", MPV_FORMAT_FLAG, &flag)
        }
    }

    public func seek(relativeSeconds: Double) {
        guard relativeSeconds.isFinite else { return }
        eventQueue.async { [weak self] in
            guard let self, let mpv = self.activeMPVHandle() else { return }
            _ = Self.executeCommand(mpv, args: ["seek", String(relativeSeconds), "relative"])
        }
    }

    public func setVolume(_ volume: Double, muted: Bool) {
        let clampedVolume = max(0, min(150, volume.isFinite ? volume : 0))
        eventQueue.async { [weak self] in
            guard let self, let mpv = self.activeMPVHandle() else { return }
            var vol = clampedVolume
            var muteFlag: CInt = muted ? 1 : 0
            _ = mpv_set_property(mpv, "volume", MPV_FORMAT_DOUBLE, &vol)
            _ = mpv_set_property(mpv, "mute", MPV_FORMAT_FLAG, &muteFlag)
        }
    }

    public func selectTrack(type: TrackType, id: Int?) {
        let propertyName = (type == .audio) ? "aid" : "sid"
        let valueString = id.map(String.init) ?? "no"
        eventQueue.async { [weak self] in
            guard let self, let mpv = self.activeMPVHandle() else { return }
            _ = mpv_set_property_string(mpv, propertyName, valueString)
        }
    }

    public func setOptions(
        deinterlaceMode: DeinterlaceMode,
        audioLang: String,
        aspectRatio: String,
        videoResolution: VideoResolutionPreset
    ) {
        let deinterlaceValue = deinterlaceMode.mpvOptionValue
        let trimmedAspect = aspectRatio.trimmingCharacters(in: .whitespacesAndNewlines)
        let aspectValue = (trimmedAspect.isEmpty || trimmedAspect.lowercased() == "auto") ? "-1" : trimmedAspect
        let (alang, slang) = AceLanguageMapper.mpvTrackLanguages(for: audioLang)

        let maxH = videoResolution.maxPixelHeight.map { CGFloat($0) }
        let hostView = self.hostView
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                hostView.setMaxRenderPixelHeight(maxH)
            }
        } else {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    hostView.setMaxRenderPixelHeight(maxH)
                }
            }
        }

        // Fast preset mirrors mpv v0.41 profile=fast; default preset restores exact mpv v0.41 defaults.
        let scalerOptions: [(String, String)] = videoResolution.isFastScaler
            ? [
                ("scale", "bilinear"),
                ("cscale", ""),
                ("dscale", "bilinear"),
                ("dither", "no"),
                ("correct-downscaling", "no"),
                ("linear-downscaling", "no"),
                ("sigmoid-upscaling", "no"),
                ("hdr-compute-peak", "no"),
            ]
            : [
                ("scale", "lanczos"),
                ("cscale", ""),
                ("dscale", "hermite"),
                ("dither", "fruit"),
                ("correct-downscaling", "yes"),
                ("linear-downscaling", "yes"),
                ("sigmoid-upscaling", "yes"),
                ("hdr-compute-peak", "auto"),
            ]

        eventQueue.async { [weak self] in
            guard let self, let mpv = self.activeMPVHandle() else { return }
            _ = mpv_set_property_string(mpv, "deinterlace", deinterlaceValue)
            _ = mpv_set_property_string(mpv, "alang", alang)
            _ = mpv_set_property_string(mpv, "slang", slang)
            _ = mpv_set_property_string(mpv, "video-aspect-override", aspectValue)
            for (key, value) in scalerOptions {
                _ = mpv_set_property_string(mpv, key, value)
            }
        }
    }

    public func setOptions(deinterlaceMode: DeinterlaceMode, audioLang: String, aspectRatio: String) {
        setOptions(
            deinterlaceMode: deinterlaceMode,
            audioLang: audioLang,
            aspectRatio: aspectRatio,
            videoResolution: .original
        )
    }

    public func setOptions(deinterlace: Bool, audioLang: String, aspectRatio: String) {
        setOptions(
            deinterlaceMode: deinterlace ? .auto : .off,
            audioLang: audioLang,
            aspectRatio: aspectRatio,
            videoResolution: .original
        )
    }

    internal func readPropertyStringSync(_ name: String) -> String? {
        eventQueue.sync {
            guard let mpv = self.activeMPVHandle(),
                  let cStr = mpv_get_property_string(mpv, name)
            else {
                return nil
            }
            defer { mpv_free(cStr) }
            return String(cString: cStr)
        }
    }

    public func shutdownSync(timeoutSeconds: Double) {
        let (mpvBox, callbackPtrBox) = lifecycleLock.withLock { state -> (SendableOpaquePointer?, SendableRawPointer?) in
            guard !state.isShutdown else { return (nil, nil) }
            state.isShutdown = true
            let handle = state.mpvHandle
            let cb = state.eventCallbackBoxPtr
            state.mpvHandle = nil
            state.eventCallbackBoxPtr = nil
            return (handle, cb)
        }

        let totalBudget = max(0.1, timeoutSeconds)
        let startTime = DispatchTime.now()

        // Step 1: Disable wakeup callback so no new drain blocks are queued.
        if let mpv = mpvBox?.rawValue {
            mpv_set_wakeup_callback(mpv, nil, nil)
        }

        // Step 2: Disable update callback and free OpenGL render context under CGLLockContext.
        hostView.openGLLayer.detachAndFreeRenderContext(timeoutSeconds: totalBudget * 0.5)

        guard let mpvBox else {
            if let callbackPtrBox {
                Unmanaged<EventCallbackBox>.fromOpaque(callbackPtrBox.rawValue).release()
            }
            return
        }

        // Step 3 & 4: Stop playback, terminate/destroy mpv off-main on the serial eventQueue,
        // and release the retained wakeup callback box.
        let semaphore = DispatchSemaphore(value: 0)

        eventQueue.async {
            _ = Self.executeCommand(mpvBox.rawValue, args: ["stop"])
            mpv_terminate_destroy(mpvBox.rawValue)
            if let callbackPtrBox {
                Unmanaged<EventCallbackBox>.fromOpaque(callbackPtrBox.rawValue).release()
            }
            semaphore.signal()
        }

        let elapsedNs = DispatchTime.now().uptimeNanoseconds - startTime.uptimeNanoseconds
        let elapsedSeconds = Double(elapsedNs) / 1_000_000_000.0
        let remaining = max(0.05, totalBudget - elapsedSeconds)
        _ = semaphore.wait(timeout: .now() + remaining)
    }

    // MARK: - Event Processing

    internal func scheduleEventDrain() {
        let shouldEnqueue = lifecycleLock.withLock { state -> Bool in
            guard !state.isShutdown, state.mpvHandle != nil, !state.isDrainScheduled else {
                return false
            }
            state.isDrainScheduled = true
            return true
        }
        guard shouldEnqueue else { return }

        eventQueue.async { [weak self] in
            self?.drainEvents()
        }
    }

    private func drainEvents() {
        let mpv: OpaquePointer? = lifecycleLock.withLock { state -> SendableOpaquePointer? in
            state.isDrainScheduled = false
            guard !state.isShutdown else { return nil }
            return state.mpvHandle
        }?.rawValue
        guard let mpv else { return }

        var snapshotChanged = false

        while true {
            guard !lifecycleLock.withLock({ $0.isShutdown }) else { break }
            guard let eventPtr = mpv_wait_event(mpv, 0) else { break }
            let event = eventPtr.pointee

            if event.event_id == MPV_EVENT_NONE {
                break
            }

            switch event.event_id {
            case MPV_EVENT_PROPERTY_CHANGE:
                if handlePropertyChange(event) {
                    snapshotChanged = true
                }

            case MPV_EVENT_FILE_LOADED, MPV_EVENT_PLAYBACK_RESTART:
                accumulator.isIdle = false
                snapshotChanged = true

            case MPV_EVENT_END_FILE:
                accumulator.isBuffering = false
                accumulator.cacheBufferingPercent = nil
                accumulator.isIdle = true
                if let data = event.data {
                    let endFile = data.assumingMemoryBound(to: mpv_event_end_file.self).pointee
                    switch endFile.reason {
                    case MPV_END_FILE_REASON_ERROR:
                        let msg = mpv_error_string(endFile.error).map { String(cString: $0) }
                            ?? "mpv error \(endFile.error)"
                        emitErrorAsync("Playback error: \(msg)")
                    case MPV_END_FILE_REASON_EOF:
                        emitEndOfFileAsync()
                    default:
                        // Never emit EOF on STOP, QUIT, or REDIRECT (explicit stop/replace/shutdown).
                        break
                    }
                }
                snapshotChanged = true

            case MPV_EVENT_SHUTDOWN:
                accumulator.isIdle = true
                accumulator.isBuffering = false
                accumulator.cacheBufferingPercent = nil
                snapshotChanged = true
                break

            default:
                break
            }
        }

        if snapshotChanged {
            let snapshot = accumulator.build()
            emitSnapshotAsync(snapshot)
        }
    }

    private func handlePropertyChange(_ event: mpv_event) -> Bool {
        guard let prop = ObservedProperty(rawValue: event.reply_userdata),
              let data = event.data
        else {
            return false
        }

        let propEvent = data.assumingMemoryBound(to: mpv_event_property.self).pointee

        switch prop {
        case .idleActive:
            if propEvent.format == MPV_FORMAT_FLAG, let ptr = propEvent.data {
                let isIdle = ptr.assumingMemoryBound(to: CInt.self).pointee != 0
                accumulator.isIdle = isIdle
                if isIdle {
                    accumulator.cacheBufferingPercent = nil
                }
                return true
            }

        case .pause:
            if propEvent.format == MPV_FORMAT_FLAG, let ptr = propEvent.data {
                accumulator.isPaused = ptr.assumingMemoryBound(to: CInt.self).pointee != 0
                return true
            }

        case .pausedForCache:
            if propEvent.format == MPV_FORMAT_FLAG, let ptr = propEvent.data {
                let isBuffering = ptr.assumingMemoryBound(to: CInt.self).pointee != 0
                accumulator.isBuffering = isBuffering
                if !isBuffering {
                    accumulator.cacheBufferingPercent = nil
                }
                return true
            } else if propEvent.format == MPV_FORMAT_NONE {
                accumulator.isBuffering = false
                accumulator.cacheBufferingPercent = nil
                return true
            }

        case .volume:
            if propEvent.format == MPV_FORMAT_DOUBLE, let ptr = propEvent.data {
                accumulator.volume = ptr.assumingMemoryBound(to: Double.self).pointee
                return true
            }

        case .mute:
            if propEvent.format == MPV_FORMAT_FLAG, let ptr = propEvent.data {
                accumulator.isMuted = ptr.assumingMemoryBound(to: CInt.self).pointee != 0
                return true
            }

        case .width:
            if propEvent.format == MPV_FORMAT_INT64, let ptr = propEvent.data {
                accumulator.videoWidth = Int(ptr.assumingMemoryBound(to: Int64.self).pointee)
                return true
            } else if propEvent.format == MPV_FORMAT_NONE {
                accumulator.videoWidth = 0
                return true
            }

        case .height:
            if propEvent.format == MPV_FORMAT_INT64, let ptr = propEvent.data {
                accumulator.videoHeight = Int(ptr.assumingMemoryBound(to: Int64.self).pointee)
                return true
            } else if propEvent.format == MPV_FORMAT_NONE {
                accumulator.videoHeight = 0
                return true
            }

        case .estimatedVFFps:
            if propEvent.format == MPV_FORMAT_DOUBLE, let ptr = propEvent.data {
                return accumulator.updateFPS(ptr.assumingMemoryBound(to: Double.self).pointee)
            } else if propEvent.format == MPV_FORMAT_NONE {
                return accumulator.updateFPS(nil)
            }

        case .videoCodec:
            if propEvent.format == MPV_FORMAT_STRING,
               let ptr = propEvent.data,
               let cStr = ptr.assumingMemoryBound(to: UnsafePointer<CChar>?.self).pointee
            {
                let codec = String(cString: cStr)
                accumulator.videoCodec = codec.isEmpty ? nil : codec
                return true
            } else if propEvent.format == MPV_FORMAT_NONE {
                accumulator.videoCodec = nil
                return true
            }

        case .trackList:
            if propEvent.format == MPV_FORMAT_NODE, let ptr = propEvent.data {
                let node = ptr.assumingMemoryBound(to: mpv_node.self).pointee
                let (audio, subtitle) = Self.parseTrackList(node)
                accumulator.audioTracks = audio
                accumulator.subtitleTracks = subtitle
                return true
            } else if propEvent.format == MPV_FORMAT_NONE {
                accumulator.audioTracks = []
                accumulator.subtitleTracks = []
                return true
            }

        case .videoAspectOverride:
            if propEvent.format == MPV_FORMAT_STRING,
               let ptr = propEvent.data,
               let cStr = ptr.assumingMemoryBound(to: UnsafePointer<CChar>?.self).pointee
            {
                accumulator.aspectRatio = Self.normalizeAspectRatio(String(cString: cStr))
                return true
            } else if propEvent.format == MPV_FORMAT_NONE {
                accumulator.aspectRatio = "auto"
                return true
            }

        case .demuxerCacheDuration:
            if propEvent.format == MPV_FORMAT_DOUBLE, let ptr = propEvent.data {
                let raw = ptr.assumingMemoryBound(to: Double.self).pointee
                let sanitized = raw.isFinite && raw >= 0 ? raw : 0
                let changed = abs(accumulator.demuxerCacheDuration - sanitized) >= 1.0
                    || (sanitized == 0 && accumulator.demuxerCacheDuration != 0)
                    || (sanitized > 0 && accumulator.demuxerCacheDuration == 0)
                if changed {
                    accumulator.demuxerCacheDuration = sanitized
                    return true
                }
            } else if propEvent.format == MPV_FORMAT_NONE, accumulator.demuxerCacheDuration != 0 {
                accumulator.demuxerCacheDuration = 0
                return true
            }

        case .duration:
            if propEvent.format == MPV_FORMAT_DOUBLE, let ptr = propEvent.data {
                let raw = ptr.assumingMemoryBound(to: Double.self).pointee
                let sanitized = raw.isFinite && raw > 0 ? raw : 0
                if abs(accumulator.duration - sanitized) >= 0.5
                    || (sanitized == 0 && accumulator.duration != 0)
                    || (sanitized > 0 && accumulator.duration == 0)
                {
                    accumulator.duration = sanitized
                    return true
                }
            } else if propEvent.format == MPV_FORMAT_NONE, accumulator.duration != 0 {
                accumulator.duration = 0
                return true
            }

        case .cacheBufferingState:
            if propEvent.format == MPV_FORMAT_INT64, let ptr = propEvent.data {
                let percent = Int(ptr.assumingMemoryBound(to: Int64.self).pointee)
                return accumulator.updateCacheBufferingPercent(accumulator.isBuffering ? percent : nil)
            } else if propEvent.format == MPV_FORMAT_NONE {
                return accumulator.updateCacheBufferingPercent(nil)
            }
        }

        return false
    }

    private func activeMPVHandle() -> OpaquePointer? {
        lifecycleLock.withLock { state -> SendableOpaquePointer? in
            guard !state.isShutdown else { return nil }
            return state.mpvHandle
        }?.rawValue
    }

    private func emitSnapshotAsync(_ snapshot: PlaybackSnapshot) {
        let handler = callbacksLock.withLock { $0.onSnapshot }
        guard let handler else { return }
        callbackQueue.async {
            handler(snapshot)
        }
    }

    private func emitErrorAsync(_ message: String) {
        let handler = callbacksLock.withLock { $0.onError }
        guard let handler else { return }
        callbackQueue.async {
            handler(message)
        }
    }

    private func emitEndOfFileAsync() {
        let handler = callbacksLock.withLock { $0.onEndOfFile }
        guard let handler else { return }
        callbackQueue.async {
            handler()
        }
    }

    private func emitErrorSync(_ message: String) {
        let handler = callbacksLock.withLock { $0.onError }
        handler?(message)
    }

    // MARK: - Helpers

    /// Executes an mpv command strictly via `mpv_command` C-string array (never `mpv_command_string`).
    private static func executeCommand(_ mpv: OpaquePointer, args: [String]) -> Int32 {
        let mutableCopies: [UnsafeMutablePointer<CChar>?] = args.map { strdup($0) }
        defer {
            for ptr in mutableCopies {
                free(ptr)
            }
        }

        var cArgs: [UnsafePointer<CChar>?] = mutableCopies.map { $0.map { UnsafePointer($0) } }
        cArgs.append(nil)

        return cArgs.withUnsafeMutableBufferPointer { buffer in
            mpv_command(mpv, buffer.baseAddress)
        }
    }

    private static func parseTrackList(_ node: mpv_node) -> (audio: [MediaTrack], subtitle: [MediaTrack]) {
        guard node.format == MPV_FORMAT_NODE_ARRAY, let arrayList = node.u.list?.pointee else {
            return ([], [])
        }

        var audioTracks: [MediaTrack] = []
        var subtitleTracks: [MediaTrack] = []

        let count = Int(arrayList.num)
        guard let values = arrayList.values else { return ([], []) }

        for i in 0..<count {
            let entry = values[i]
            guard entry.format == MPV_FORMAT_NODE_MAP, let map = entry.u.list?.pointee else {
                continue
            }

            var id: Int?
            var typeStr: String?
            var title: String?
            var lang: String?
            var codec: String?
            var selected = false

            let fieldCount = Int(map.num)
            guard let keys = map.keys, let fieldValues = map.values else { continue }

            for j in 0..<fieldCount {
                guard let keyPtr = keys[j] else { continue }
                let key = String(cString: keyPtr)
                let val = fieldValues[j]

                switch key {
                case "id":
                    if val.format == MPV_FORMAT_INT64 {
                        id = Int(val.u.int64)
                    }
                case "type":
                    if val.format == MPV_FORMAT_STRING, let cStr = val.u.string {
                        typeStr = String(cString: cStr)
                    }
                case "title":
                    if val.format == MPV_FORMAT_STRING, let cStr = val.u.string {
                        title = String(cString: cStr)
                    }
                case "lang":
                    if val.format == MPV_FORMAT_STRING, let cStr = val.u.string {
                        lang = String(cString: cStr)
                    }
                case "codec":
                    if val.format == MPV_FORMAT_STRING, let cStr = val.u.string {
                        codec = String(cString: cStr)
                    }
                case "selected":
                    if val.format == MPV_FORMAT_FLAG {
                        selected = val.u.flag != 0
                    }
                default:
                    break
                }
            }

            guard let trackID = id, let typeStr else { continue }

            let trackType: TrackType
            switch typeStr {
            case "audio":
                trackType = .audio
            case "sub":
                trackType = .subtitle
            default:
                continue
            }

            let resolvedTitle: String
            if let title, !title.isEmpty {
                resolvedTitle = title
            } else if let lang, !lang.isEmpty {
                resolvedTitle = lang.uppercased()
            } else {
                resolvedTitle = "Track \(trackID)"
            }

            let track = MediaTrack(
                id: trackID,
                type: trackType,
                title: resolvedTitle,
                lang: lang?.isEmpty == true ? nil : lang,
                codec: codec?.isEmpty == true ? nil : codec,
                isSelected: selected
            )

            switch trackType {
            case .audio:
                audioTracks.append(track)
            case .subtitle:
                subtitleTracks.append(track)
            }
        }

        return (audioTracks, subtitleTracks)
    }

    private static func normalizeAspectRatio(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "-1" || trimmed.hasPrefix("-1.") || trimmed == "-2" || trimmed == "no" {
            return "auto"
        }
        if let numeric = Double(trimmed) {
            if numeric < 0 {
                return "auto"
            }
            if abs(numeric - (16.0 / 9.0)) < 0.01 {
                return "16:9"
            }
            if abs(numeric - (4.0 / 3.0)) < 0.01 {
                return "4:3"
            }
            if abs(numeric - (21.0 / 9.0)) < 0.01 {
                return "21:9"
            }
        }
        return trimmed
    }
}
