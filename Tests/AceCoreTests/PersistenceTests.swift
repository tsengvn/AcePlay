import AceCore
import Foundation
import Testing

@Suite("ChannelStore & AppSettings Persistence Tests")
struct PersistenceTests {
    private func makeTempDir() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("AceCoreTests-\(UUID().uuidString)", isDirectory: true)
    }

    @Test("ChannelStore deduplicates by source, preserves favorite/id, caps recents at 50, and round-trips")
    func channelStoreDeduplicationCapAndPersistence() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appendingPathComponent("nested/channels.json")

        let store = ChannelStore(fileURL: fileURL)
        let sourceA = AceStreamSource.contentID("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
        try await store.recordPlay(title: "Channel A", source: sourceA, rawInput: "acestream://aaaa")

        let initial = try #require(await store.allChannels().first)
        #expect(initial.isFavorite == false)
        try await store.toggleFavorite(id: initial.id)

        // Replay same source with a new title: preserves id & isFavorite, updates title and lastPlayedAt
        try await store.recordPlay(title: "Channel A HD", source: sourceA, rawInput: "acestream://aaaa-hd")
        let afterReplay = await store.allChannels()
        #expect(afterReplay.count == 1)
        #expect(afterReplay[0].id == initial.id)
        #expect(afterReplay[0].isFavorite == true)
        #expect(afterReplay[0].title == "Channel A HD")
        #expect(afterReplay[0].lastPlayedAt >= initial.lastPlayedAt)

        // Add 60 non-favorite channels + 2 more favorites
        for idx in 1...60 {
            let hex = String(format: "%040x", idx)
            try await store.recordPlay(
                title: "Recent \(idx)",
                source: .contentID(hex),
                rawInput: hex
            )
        }
        let recentsAfter60 = await store.recents()
        #expect(recentsAfter60.count == 50)
        #expect(recentsAfter60.first?.title == "Recent 60")
        #expect(recentsAfter60.last?.title == "Recent 11")

        let favorites = await store.favorites()
        #expect(favorites.count == 1)
        #expect(favorites[0].id == initial.id)
        #expect(await store.allChannels().count == 51)

        // Rename and delete
        try await store.rename(id: initial.id, title: "My Favorite Channel")
        #expect(await store.favorites().first?.title == "My Favorite Channel")

        let toDelete = try #require(recentsAfter60.last)
        try await store.delete(id: toDelete.id)
        #expect(await store.recents().count == 49)

        // Reload from disk in a fresh actor instance
        let reloaded = ChannelStore(fileURL: fileURL)
        let reloadedAll = await reloaded.allChannels()
        #expect(reloadedAll.count == 50)
        #expect(await reloaded.favorites().count == 1)
        #expect(await reloaded.favorites().first?.id == initial.id)
        #expect(await reloaded.favorites().first?.title == "My Favorite Channel")
        #expect(await reloaded.recents().count == 49)
    }

    @Test("AppSettings saves and loads round-trip and falls back to defaults")
    func appSettingsRoundTrip() throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appendingPathComponent("nested/settings.json")

        // Missing file -> defaults
        let defaults = AppSettings.load(from: fileURL)
        #expect(defaults == AppSettings())

        // Save custom settings & reload
        let custom = AppSettings(
            engineMode: .remote(host: "192.168.1.40", port: 6878),
            autoStartVM: false,
            deinterlace: false,
            defaultAudioLang: "es"
        )
        try custom.save(to: fileURL)
        let loaded = AppSettings.load(from: fileURL)
        #expect(loaded == custom)

        // Corrupted file -> defaults
        try Data("not valid json".utf8).write(to: fileURL, options: .atomic)
        #expect(AppSettings.load(from: fileURL) == AppSettings())
    }
}
