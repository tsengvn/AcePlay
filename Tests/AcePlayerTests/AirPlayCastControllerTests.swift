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

        // Wait up to 3 s for AVPlayerItem to instantiate FigPlayer and become readyToPlay
        let item = try #require(controller.avPlayer.currentItem)
        let deadline = Date().addingTimeInterval(3.0)
        while item.status == .unknown && Date() < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(item.status == .readyToPlay)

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

        // Start casting with standby URL to verify stopCasting(rearmStandby:) and snapToLive fallback
        controller.armStandby()
        let url = try #require(controller.standbyFileURL)
        controller.setVolume(75, muted: false)
        controller.startCasting(hlsURL: url)
        #expect(controller.isCasting == true)
        #expect(controller.isStandbyArmed == false)
        #expect(abs(controller.avPlayer.volume - 0.75) < 0.001)
        #expect(controller.avPlayer.isMuted == false)

        // Re-arm standby on stopCasting(rearmStandby: true)
        controller.stopCasting(rearmStandby: true)
        #expect(controller.isCasting == false)
        #expect(controller.isStandbyArmed == true)
        #expect(controller.avPlayer.currentItem != nil)
        #expect(controller.avPlayer.isMuted == true)

        // Full stop without re-arming clears currentItem
        controller.stopCasting(rearmStandby: false)
        #expect(controller.isCasting == false)
        #expect(controller.isStandbyArmed == false)
        #expect(controller.avPlayer.currentItem == nil)
    }

    @Test("snapToLive invokes reload callback when seekableTimeRanges is empty")
    @MainActor
    func snapToLiveReloadFallback() {
        let controller = AirPlayCastController()
        var didRequestReload = false
        controller.onRequestLiveReload = {
            didRequestReload = true
        }

        controller.startCasting(hlsURL: URL(string: "http://127.0.0.1:9/nonexistent.m3u8")!)
        controller.snapToLive()
        #expect(didRequestReload == true)

        controller.disarm()
    }
}
