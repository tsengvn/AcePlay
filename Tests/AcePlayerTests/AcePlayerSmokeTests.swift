import AceCore
@testable import AcePlayer
import Foundation
import Testing

@Suite("AcePlayer Smoke Tests")
struct AcePlayerSmokeTests {
    @Test("PlaybackSnapshot defaults, Libmpv linkage, and fixtures bundle exist")
    func playbackSnapshotInitializes() {
        let snapshot = PlaybackSnapshot()
        #expect(snapshot.isPlaying == false)
        #expect(snapshot.volume == 80)
        #expect(snapshot.aspectRatio == "auto")
        #expect(MPVPlayerController.clientAPIVersion() > 0)
        #expect(Bundle.module.url(forResource: "Fixtures", withExtension: nil) != nil)
    }
}
