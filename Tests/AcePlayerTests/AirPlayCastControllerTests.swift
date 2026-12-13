@testable import AcePlayer
import AVFoundation
import Foundation
import Testing

@Suite("AirPlayCastController Tests")
struct AirPlayCastControllerTests {
    @Test("armStandby generates tiny H.264 mp4, equips AVPlayer with allowsExternalPlayback, and reaches readyToPlay")
    @MainActor
    func armStandbyAndDisarm() async throws {
        let controller = AirPlayCastController()
        #expect(controller.avPlayer.allowsExternalPlayback == true)
        #expect(controller.avPlayer.currentItem == nil)
        #expect(controller.isStandbyArmed == false)

        controller.armStandby()
        #expect(controller.isStandbyArmed == true)
        #expect(controller.avPlayer.currentItem != nil)
        #expect(controller.avPlayer.isMuted == true)
        #expect(controller.avPlayer.rate == 0)

        let standbyURL = try #require(controller.standbyFileURL)
        #expect(FileManager.default.fileExists(atPath: standbyURL.path))
        let attrs = try FileManager.default.attributesOfItem(atPath: standbyURL.path)
        let fileSize = try #require(attrs[.size] as? Int)
        #expect(fileSize > 0 && fileSize < 64 * 1024)

        let item = try #require(controller.avPlayer.currentItem)
        let deadline = Date().addingTimeInterval(3.0)
        while item.status == .unknown && Date() < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(item.status == .readyToPlay)

        controller.armStandby()
        #expect(controller.avPlayer.currentItem === item)

        controller.setVolume(40, muted: false)
        #expect(abs(controller.avPlayer.volume - 0.4) < 0.001)
        #expect(controller.avPlayer.isMuted == true)

        controller.disarm()
        #expect(controller.avPlayer.currentItem == nil)
        #expect(controller.isStandbyArmed == false)
        #expect(controller.isCasting == false)
    }

    @Test("Scales volume 0...100 to 0.0...1.0 and handles clean stopCasting transitions")
    @MainActor
    func scalesVolumeAndStopsCleanly() async throws {
        let controller = AirPlayCastController()

        controller.setVolume(50, muted: false)
        #expect(abs(controller.avPlayer.volume - 0.5) < 0.001)
        #expect(controller.avPlayer.isMuted == false)

        controller.setVolume(150, muted: true)
        #expect(abs(controller.avPlayer.volume - 1.0) < 0.001)
        #expect(controller.avPlayer.isMuted == true)

        controller.setVolume(-10, muted: false)
        #expect(abs(controller.avPlayer.volume - 0.0) < 0.001)

        controller.armStandby()
        let url = try #require(controller.standbyFileURL)
        controller.setVolume(75, muted: false)
        #expect(controller.avPlayer.isMuted == true)

        controller.startCasting(hlsURL: url)
        #expect(controller.isCasting == true)
        #expect(controller.isStandbyArmed == false)
        #expect(abs(controller.avPlayer.volume - 0.75) < 0.001)
        #expect(controller.avPlayer.isMuted == false)

        let castItem = try #require(controller.avPlayer.currentItem)
        controller.armStandby()
        #expect(controller.isCasting == true)
        #expect(controller.isStandbyArmed == false)
        #expect(controller.avPlayer.currentItem === castItem)

        controller.stopCasting(rearmStandby: true)
        #expect(controller.isCasting == false)
        #expect(controller.isStandbyArmed == true)
        #expect(controller.avPlayer.currentItem != nil)
        #expect(controller.avPlayer.isMuted == true)

        controller.stopCasting(rearmStandby: false)
        #expect(controller.isCasting == false)
        #expect(controller.isStandbyArmed == false)
        #expect(controller.avPlayer.currentItem == nil)
    }

    @Test("snapToLive seeks seekableTimeRanges without reload on ready media and falls back to reload when empty")
    @MainActor
    func snapToLiveSeekAndReloadFallback() async throws {
        let controller = AirPlayCastController()
        var reloadCount = 0
        controller.onRequestLiveReload = {
            reloadCount += 1
        }

        controller.startCasting(hlsURL: URL(string: "http://127.0.0.1:9/nonexistent.m3u8")!)
        controller.snapToLive()
        #expect(reloadCount == 1)

        controller.stopCasting(rearmStandby: true)
        let validURL = try #require(controller.standbyFileURL)
        controller.startCasting(hlsURL: validURL)

        let item = try #require(controller.avPlayer.currentItem)
        let deadline = Date().addingTimeInterval(3.0)
        while item.status == .unknown && Date() < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(item.status == .readyToPlay)
        #expect(!item.seekableTimeRanges.isEmpty)

        var emittedStates: [(Bool, Bool, Bool)] = []
        controller.onPlaybackStateChanged = { isPlaying, isPaused, isBuffering in
            emittedStates.append((isPlaying, isPaused, isBuffering))
        }
        controller.setPaused(true)
        #expect(controller.avPlayer.timeControlStatus == .paused)
        #expect(emittedStates.contains(where: { $0.1 == true }))

        controller.seek(relativeSeconds: -10)
        controller.seek(relativeSeconds: 10)
        controller.snapToLive()
        #expect(reloadCount == 1)

        controller.disarm()
        let countBefore = emittedStates.count
        controller.setPaused(true)
        #expect(emittedStates.count == countBefore)
    }

    @Test("onItemFailed fires when casting fails to load a corrupt media asset")
    @MainActor
    func firesOnItemFailedForCorruptMedia() async throws {
        let corruptURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("airplay-corrupt-\(UUID().uuidString).mp4")
        try Data("not-a-valid-mp4-stream".utf8).write(to: corruptURL)
        defer { try? FileManager.default.removeItem(at: corruptURL) }

        let controller = AirPlayCastController()
        var failureMessage: String?
        controller.onItemFailed = { message in
            failureMessage = message
        }

        controller.startCasting(hlsURL: corruptURL)
        let deadline = Date().addingTimeInterval(3.0)
        while failureMessage == nil && Date() < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }

        let message = try #require(failureMessage)
        #expect(!message.isEmpty)
        controller.disarm()
    }

    @Test("disarm clears currentItem, keeps allowsExternalPlayback enabled, and resets isExternalPlaybackActive")
    @MainActor
    func disarmClearsItemAndResetsExternalPlaybackState() throws {
        let controller = AirPlayCastController()
        controller.armStandby()
        let standbyURL = try #require(controller.standbyFileURL)
        controller.startCasting(hlsURL: standbyURL)
        #expect(controller.avPlayer.currentItem != nil)
        #expect(controller.isCasting == true)

        controller.disarm()
        #expect(controller.avPlayer.currentItem == nil)
        #expect(controller.avPlayer.allowsExternalPlayback == true)
        #expect(controller.isExternalPlaybackActive == false)
        #expect(controller.isCasting == false)
        #expect(controller.isStandbyArmed == false)
    }
}
