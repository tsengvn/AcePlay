import AVFoundation
import CoreMedia
import CoreVideo
import Foundation

private final class SleepAssertionHolder: @unchecked Sendable {
    private let lock = NSLock()
    private var token: (any NSObjectProtocol)?

    func begin(reason: String) {
        lock.lock()
        defer { lock.unlock() }
        guard token == nil else { return }
        token = ProcessInfo.processInfo.beginActivity(
            options: [.idleSystemSleepDisabled, .userInitiated],
            reason: reason
        )
    }

    func end() {
        lock.lock()
        let activeToken = token
        token = nil
        lock.unlock()
        if let activeToken {
            ProcessInfo.processInfo.endActivity(activeToken)
        }
    }

    deinit {
        end()
    }
}

@MainActor
public final class AirPlayCastController: NSObject {
    public let avPlayer: AVPlayer

    public private(set) var isExternalPlaybackActive: Bool = false
    public private(set) var isCasting: Bool = false
    public private(set) var isStandbyArmed: Bool = false
    public private(set) var standbyFileURL: URL?

    public var onExternalPlaybackActiveChanged: (@MainActor (Bool) -> Void)?
    public var onPlaybackStateChanged: (@MainActor (_ isPlaying: Bool, _ isPaused: Bool, _ isBuffering: Bool) -> Void)?
    public var onItemFailed: (@MainActor (String) -> Void)?
    public var onRequestLiveReload: (@MainActor () -> Void)?

    private let sleepAssertion = SleepAssertionHolder()
    private var desiredVolume: Double = 80
    private var desiredMuted: Bool = false

    private var externalPlaybackObservation: NSKeyValueObservation?
    private var timeControlObservation: NSKeyValueObservation?
    private var itemStatusObservation: NSKeyValueObservation?

    public override init() {
        let player = AVPlayer()
        // Only allowsExternalPlayback is available on macOS (iOS-only AirPlay properties are unavailable).
        player.allowsExternalPlayback = true
        self.avPlayer = player
        super.init()
        setupObservers()
    }

    private func setupObservers() {
        externalPlaybackObservation = avPlayer.observe(\.isExternalPlaybackActive, options: [.initial, .new]) { [weak self] player, _ in
            let active = player.isExternalPlaybackActive
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard self.isExternalPlaybackActive != active else { return }
                self.isExternalPlaybackActive = active
                self.onExternalPlaybackActiveChanged?(active)
            }
        }

        timeControlObservation = avPlayer.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            let status = player.timeControlStatus
            Task { @MainActor [weak self] in
                guard let self, self.isCasting else { return }
                self.emitPlaybackState(for: status)
            }
        }
    }

    /// Arms a paused, muted 1-frame H.264 item so AVPlayer instantiates FigPlayer and fires
    /// isExternalPlaybackActive KVO when the user selects an AirPlay receiver.
    public func armStandby() {
        guard !isCasting else { return }
        if isStandbyArmed, avPlayer.currentItem != nil {
            return
        }
        guard let url = Self.ensureStandbyVideoURL() else {
            return
        }
        standbyFileURL = url
        itemStatusObservation?.invalidate()
        itemStatusObservation = nil

        isStandbyArmed = true
        avPlayer.pause()
        avPlayer.isMuted = true
        avPlayer.replaceCurrentItem(with: AVPlayerItem(url: url))
    }

    public func disarm() {
        sleepAssertion.end()
        isCasting = false
        isStandbyArmed = false
        itemStatusObservation?.invalidate()
        itemStatusObservation = nil
        avPlayer.pause()
        // Toggle allowsExternalPlayback so FigPlayer drops any active AirPlay route before clearing currentItem.
        avPlayer.allowsExternalPlayback = false
        avPlayer.replaceCurrentItem(with: nil)
        avPlayer.allowsExternalPlayback = true
        isExternalPlaybackActive = false
    }

    public func startCasting(hlsURL: URL) {
        sleepAssertion.begin(reason: "AirPlay HLS casting")
        isStandbyArmed = false
        isCasting = true

        itemStatusObservation?.invalidate()
        itemStatusObservation = nil

        let item = AVPlayerItem(url: hlsURL)
        itemStatusObservation = item.observe(\.status, options: [.new]) { [weak self] observedItem, _ in
            let status = observedItem.status
            let errorMessage = observedItem.error?.localizedDescription
            Task { @MainActor [weak self] in
                guard let self, self.isCasting, self.avPlayer.currentItem === observedItem else {
                    return
                }
                if status == .failed {
                    self.onItemFailed?(errorMessage ?? "AirPlay playback failed")
                }
            }
        }

        avPlayer.volume = Float(max(0.0, min(100.0, desiredVolume)) / 100.0)
        avPlayer.isMuted = desiredMuted
        avPlayer.replaceCurrentItem(with: item)
        avPlayer.play()
        onPlaybackStateChanged?(false, false, true)
    }

    public func stopCasting(rearmStandby: Bool) {
        sleepAssertion.end()
        isCasting = false
        itemStatusObservation?.invalidate()
        itemStatusObservation = nil
        avPlayer.pause()

        if rearmStandby {
            isStandbyArmed = false
            armStandby()
        } else {
            isStandbyArmed = false
            avPlayer.replaceCurrentItem(with: nil)
        }
    }

    public func setPaused(_ paused: Bool) {
        guard isCasting else { return }
        if paused {
            avPlayer.pause()
        } else {
            avPlayer.play()
        }
        emitPlaybackState(for: avPlayer.timeControlStatus)
    }

    public func seek(relativeSeconds: Double) {
        guard isCasting, let item = avPlayer.currentItem else { return }
        let current = avPlayer.currentTime()
        guard current.isValid && current.isNumeric else { return }

        var target = CMTimeAdd(current, CMTime(seconds: relativeSeconds, preferredTimescale: 600))
        let ranges = item.seekableTimeRanges.map(\.timeRangeValue)
        if let first = ranges.first, let last = ranges.last {
            let minTime = first.start
            let maxTime = last.end
            if minTime.isValid && minTime.isNumeric && CMTimeCompare(target, minTime) < 0 {
                target = minTime
            }
            if maxTime.isValid && maxTime.isNumeric && CMTimeCompare(target, maxTime) > 0 {
                target = maxTime
            }
        }
        if target.isValid && target.isNumeric {
            avPlayer.seek(to: target)
        }
    }

    public func snapToLive() {
        guard isCasting, let item = avPlayer.currentItem else { return }
        if let end = item.seekableTimeRanges.last?.timeRangeValue.end,
           end.isValid && end.isNumeric && !end.isIndefinite {
            avPlayer.seek(to: end)
            avPlayer.play()
        } else {
            onRequestLiveReload?()
        }
    }

    public func setVolume(_ volume: Double, muted: Bool) {
        let clamped = max(0.0, min(100.0, volume))
        desiredVolume = clamped
        desiredMuted = muted
        avPlayer.volume = Float(clamped / 100.0)
        avPlayer.isMuted = isStandbyArmed ? true : muted
    }

    private func emitPlaybackState(for status: AVPlayer.TimeControlStatus) {
        switch status {
        case .playing:
            onPlaybackStateChanged?(true, false, false)
        case .paused:
            onPlaybackStateChanged?(false, true, false)
        case .waitingToPlayAtSpecifiedRate:
            onPlaybackStateChanged?(false, false, true)
        @unknown default:
            onPlaybackStateChanged?(false, false, false)
        }
    }

    // MARK: - 1-Frame 64x64 H.264 Standby File Generation

    nonisolated internal static func ensureStandbyVideoURL() -> URL? {
        let fm = FileManager.default
        let finalURL = fm.temporaryDirectory.appendingPathComponent("aceplay-airplay-standby.mp4")
        if fm.fileExists(atPath: finalURL.path),
           let attrs = try? fm.attributesOfItem(atPath: finalURL.path),
           let size = attrs[.size] as? Int,
           size > 0 {
            return finalURL
        }

        let tempURL = fm.temporaryDirectory.appendingPathComponent("aceplay-airplay-standby-\(UUID().uuidString).mp4")
        defer { try? fm.removeItem(at: tempURL) }

        guard generateStandbyMP4(at: tempURL) else {
            return nil
        }

        do {
            try fm.moveItem(at: tempURL, to: finalURL)
            return finalURL
        } catch {
            if fm.fileExists(atPath: finalURL.path) {
                return finalURL
            }
            return nil
        }
    }

    nonisolated private static func generateStandbyMP4(at url: URL) -> Bool {
        let width = 64
        let height = 64

        guard let writer = try? AVAssetWriter(outputURL: url, fileType: .mp4) else {
            return false
        }

        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        input.expectsMediaDataInRealTime = false

        let pixelBufferAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: pixelBufferAttrs
        )

        guard writer.canAdd(input) else { return false }
        writer.add(input)

        guard writer.startWriting() else { return false }
        writer.startSession(atSourceTime: .zero)

        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            pixelBufferAttrs as CFDictionary,
            &pixelBuffer
        )
        guard status == kCVReturnSuccess, let buffer = pixelBuffer else {
            writer.cancelWriting()
            return false
        }

        CVPixelBufferLockBaseAddress(buffer, [])
        if let baseAddress = CVPixelBufferGetBaseAddress(buffer) {
            let totalBytes = CVPixelBufferGetBytesPerRow(buffer) * height
            memset(baseAddress, 0, totalBytes)
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])

        guard adaptor.append(buffer, withPresentationTime: .zero) else {
            writer.cancelWriting()
            return false
        }

        writer.endSession(atSourceTime: CMTime(value: 1, timescale: 30))
        input.markAsFinished()

        let semaphore = DispatchSemaphore(value: 0)
        writer.finishWriting {
            semaphore.signal()
        }
        semaphore.wait()

        return writer.status == .completed
    }
}
