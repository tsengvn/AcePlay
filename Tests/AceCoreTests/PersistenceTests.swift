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

    @Test("UploadCapPreset properties and AppSettings round-trip across all 4 presets")
    func uploadCapPresetsRoundTrip() throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appendingPathComponent("upload-cap-settings.json")

        #expect(UploadCapPreset.allCases == [.unlimited, .kb256, .kb64, .downloadOnly])
        #expect(UploadCapPreset.unlimited.capKBps == nil)
        #expect(UploadCapPreset.unlimited.displayTitle == "Unlimited")
        #expect(UploadCapPreset.unlimited.shortLabel == nil)

        #expect(UploadCapPreset.kb256.capKBps == 256)
        #expect(UploadCapPreset.kb256.displayTitle == "256 KB/s")
        #expect(UploadCapPreset.kb256.shortLabel == "↑≤256 KB/s")

        #expect(UploadCapPreset.kb64.capKBps == 64)
        #expect(UploadCapPreset.kb64.displayTitle == "64 KB/s")
        #expect(UploadCapPreset.kb64.shortLabel == "↑≤64 KB/s")

        #expect(UploadCapPreset.downloadOnly.capKBps == 16)
        #expect(UploadCapPreset.downloadOnly.displayTitle == "Download-Only (≤16 KB/s)")
        #expect(UploadCapPreset.downloadOnly.shortLabel == "Download-Only")

        for preset in UploadCapPreset.allCases {
            let settings = AppSettings(
                engineMode: .bundledVM,
                autoStartVM: true,
                deinterlace: false,
                defaultAudioLang: "fr",
                uploadCap: preset
            )
            try settings.save(to: fileURL)
            let loaded = AppSettings.load(from: fileURL)
            #expect(loaded == settings)
            #expect(loaded.uploadCap == preset)
        }
    }

    @Test("AppSettings tolerates legacy JSON missing uploadCap and unknown future uploadCap raw values without losing Remote settings")
    func uploadCapTolerantDecoding() throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fileURL = dir.appendingPathComponent("settings.json")

        // 1. Legacy JSON missing `uploadCap` entirely
        let legacyJSON = """
        {
          "autoStartVM": false,
          "defaultAudioLang": "de",
          "deinterlace": false,
          "engineMode": {
            "remote": {
              "host": "192.168.1.55",
              "port": 6878
            }
          }
        }
        """
        try Data(legacyJSON.utf8).write(to: fileURL, options: .atomic)
        let legacyDecoded = AppSettings.load(from: fileURL)
        #expect(legacyDecoded == AppSettings(
            engineMode: .remote(host: "192.168.1.55", port: 6878),
            autoStartVM: false,
            deinterlace: false,
            defaultAudioLang: "de",
            uploadCap: .unlimited
        ))

        // 2. Future unknown raw value `"kb128"` must default uploadCap to `.unlimited` while preserving Remote settings
        let futureUnknownJSON = """
        {
          "autoStartVM": false,
          "defaultAudioLang": "ja",
          "deinterlace": true,
          "engineMode": {
            "remote": {
              "host": "10.0.0.42",
              "port": 6879
            }
          },
          "uploadCap": "kb128"
        }
        """
        try Data(futureUnknownJSON.utf8).write(to: fileURL, options: .atomic)
        let futureDecoded = AppSettings.load(from: fileURL)
        #expect(futureDecoded == AppSettings(
            engineMode: .remote(host: "10.0.0.42", port: 6879),
            autoStartVM: false,
            deinterlace: true,
            defaultAudioLang: "ja",
            uploadCap: .unlimited
        ))
    }

    @Test("DeinterlaceMode round-trips across all modes and falls back to legacy deinterlace Bool")
    func deinterlaceModeRoundTripAndLegacyFallback() throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fileURL = dir.appendingPathComponent("deinterlace-settings.json")

        #expect(DeinterlaceMode.allCases == [.off, .auto, .force])
        #expect(DeinterlaceMode.off.mpvOptionValue == "no")
        #expect(DeinterlaceMode.auto.mpvOptionValue == "auto")
        #expect(DeinterlaceMode.force.mpvOptionValue == "yes")
        #expect(DeinterlaceMode.off.displayTitle == "Off")
        #expect(DeinterlaceMode.auto.displayTitle == "Auto")
        #expect(DeinterlaceMode.force.displayTitle == "Force")

        for mode in DeinterlaceMode.allCases {
            let settings = AppSettings(
                engineMode: .bundledVM,
                autoStartVM: true,
                deinterlaceMode: mode,
                defaultAudioLang: "en",
                uploadCap: .unlimited
            )
            #expect(settings.deinterlace == (mode != .off))
            try settings.save(to: fileURL)
            let loaded = AppSettings.load(from: fileURL)
            #expect(loaded == settings)
            #expect(loaded.deinterlaceMode == mode)
        }

        var bridged = AppSettings(deinterlaceMode: .force)
        #expect(bridged.deinterlace == true)
        bridged.deinterlace = false
        #expect(bridged.deinterlaceMode == .off)
        bridged.deinterlace = true
        #expect(bridged.deinterlaceMode == .auto)

        let legacyTrueJSON = """
        {
          "autoStartVM": true,
          "defaultAudioLang": "en",
          "deinterlace": true,
          "engineMode": { "bundledVM": {} }
        }
        """
        try Data(legacyTrueJSON.utf8).write(to: fileURL, options: .atomic)
        #expect(AppSettings.load(from: fileURL).deinterlaceMode == .auto)

        let legacyFalseJSON = """
        {
          "autoStartVM": true,
          "defaultAudioLang": "en",
          "deinterlace": false,
          "engineMode": { "bundledVM": {} }
        }
        """
        try Data(legacyFalseJSON.utf8).write(to: fileURL, options: .atomic)
        #expect(AppSettings.load(from: fileURL).deinterlaceMode == .off)

        let unknownModeJSON = """
        {
          "autoStartVM": false,
          "defaultAudioLang": "es",
          "deinterlaceMode": "yadif",
          "engineMode": { "bundledVM": {} }
        }
        """
        try Data(unknownModeJSON.utf8).write(to: fileURL, options: .atomic)
        let unknownDecoded = AppSettings.load(from: fileURL)
        #expect(unknownDecoded.deinterlaceMode == .auto)
        #expect(unknownDecoded.defaultAudioLang == "es")
    }

    @Test("ChannelStore handles concurrent TaskGroup recordPlay, toggleFavorite, and rename safely")
    func channelStoreParallelTaskGroupConcurrency() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appendingPathComponent("concurrent-channels.json")

        let store = ChannelStore(fileURL: fileURL)

        // Seed 6 baseline channels so toggleFavorite and rename have real target IDs to race against recordPlay
        var seededIDs: [UUID] = []
        for idx in 1...6 {
            let hex = String(format: "%040x", idx)
            try await store.recordPlay(title: "Seed \(idx)", source: .contentID(hex), rawInput: hex)
        }
        seededIDs = await store.allChannels().map(\.id)
        #expect(seededIDs.count == 6)

        let targetIDs = seededIDs
        try await withThrowingTaskGroup(of: Void.self) { group in
            // Concurrent new plays (24 distinct channels)
            for idx in 101...124 {
                group.addTask {
                    let hex = String(format: "%040x", idx)
                    try await store.recordPlay(
                        title: "Parallel \(idx)",
                        source: .contentID(hex),
                        rawInput: "acestream://\(hex)"
                    )
                }
            }

            // Concurrent replays of seeded channels
            for idx in 1...6 {
                group.addTask {
                    let hex = String(format: "%040x", idx)
                    try await store.recordPlay(
                        title: "Replayed \(idx)",
                        source: .contentID(hex),
                        rawInput: hex
                    )
                }
            }

            // Concurrent toggleFavorite (even number of toggles on id[0], odd on id[1] & id[2])
            for _ in 0..<4 {
                let id0 = targetIDs[0]
                group.addTask {
                    try await store.toggleFavorite(id: id0)
                }
            }
            for _ in 0..<3 {
                let id1 = targetIDs[1]
                group.addTask {
                    try await store.toggleFavorite(id: id1)
                }
            }
            let id2 = targetIDs[2]
            group.addTask {
                try await store.toggleFavorite(id: id2)
            }

            // Concurrent renames
            for step in 1...8 {
                let targetID = targetIDs[step % targetIDs.count]
                group.addTask {
                    try await store.rename(id: targetID, title: "Renamed-\(step)")
                }
            }

            try await group.waitForAll()
        }

        let inMemoryAll = await store.allChannels()
        // 6 seeded (deduplicated) + 24 new = 30 total channels
        #expect(inMemoryAll.count == 30)
        #expect(Set(inMemoryAll.map(\.id)).count == 30)

        let byID = Dictionary(uniqueKeysWithValues: inMemoryAll.map { ($0.id, $0) })
        #expect(byID[targetIDs[0]]?.isFavorite == false) // 4 toggles -> false
        #expect(byID[targetIDs[1]]?.isFavorite == true)  // 3 toggles -> true
        #expect(byID[targetIDs[2]]?.isFavorite == true)  // 1 toggle  -> true

        // Fresh actor reloaded from disk must match persisted state without JSON corruption
        let reloaded = ChannelStore(fileURL: fileURL)
        let reloadedAll = await reloaded.allChannels()
        #expect(reloadedAll.count == 30)
        #expect(Set(reloadedAll.map(\.id)) == Set(inMemoryAll.map(\.id)))
        #expect(Set(await reloaded.favorites().map(\.id)) == Set([targetIDs[1], targetIDs[2]]))
    }

    @Test("ChannelStore preserves multiple favorites while capping 60 non-favorite recents at 50 across disk reload")
    func channelStorePreservesAllFavoritesAcross60RecentInsertionsAndReload() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appendingPathComponent("cap-reload-channels.json")

        let store = ChannelStore(fileURL: fileURL)

        // Create 5 favorites before & interleaved with 60 non-favorites
        var expectedFavoriteIDs: Set<UUID> = []
        for favIdx in 1...3 {
            let hex = String(format: "f%039x", favIdx)
            try await store.recordPlay(title: "Fav \(favIdx)", source: .contentID(hex), rawInput: hex)
            let created = try #require(await store.allChannels().first)
            try await store.toggleFavorite(id: created.id)
            expectedFavoriteIDs.insert(created.id)
        }

        for idx in 1...30 {
            let hex = String(format: "%040x", idx)
            try await store.recordPlay(title: "NonFav \(idx)", source: .contentID(hex), rawInput: hex)
        }

        for favIdx in 4...5 {
            let hex = String(format: "f%039x", favIdx)
            try await store.recordPlay(title: "Fav \(favIdx)", source: .contentID(hex), rawInput: hex)
            let created = try #require(await store.allChannels().first)
            try await store.toggleFavorite(id: created.id)
            expectedFavoriteIDs.insert(created.id)
        }

        for idx in 31...60 {
            let hex = String(format: "%040x", idx)
            try await store.recordPlay(title: "NonFav \(idx)", source: .contentID(hex), rawInput: hex)
        }

        #expect(await store.favorites().count == 5)
        #expect(Set(await store.favorites().map(\.id)) == expectedFavoriteIDs)
        let recentsInMemory = await store.recents()
        #expect(recentsInMemory.count == 50)
        #expect(recentsInMemory.first?.title == "NonFav 60")
        #expect(recentsInMemory.last?.title == "NonFav 11")
        #expect(await store.allChannels().count == 55)

        // Reload from disk and verify cap + favorite preservation survived serialization
        let reloaded = ChannelStore(fileURL: fileURL)
        #expect(await reloaded.favorites().count == 5)
        #expect(Set(await reloaded.favorites().map(\.id)) == expectedFavoriteIDs)
        let recentsReloaded = await reloaded.recents()
        #expect(recentsReloaded.count == 50)
        #expect(Set(recentsReloaded.map(\.title)) == Set((11...60).map { "NonFav \($0)" }))
        #expect(await reloaded.allChannels().count == 55)
    }

    @Test("AppSettings and ChannelStore fall back gracefully on diverse corrupt JSON payloads")
    func corruptFilesGracefullyFallbackToDefaults() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let settingsURL = dir.appendingPathComponent("settings.json")
        let channelsURL = dir.appendingPathComponent("channels.json")

        let corruptPayloads: [Data] = [
            Data(),
            Data("{\"engineMode\":".utf8),
            Data("{\"autoStartVM\":\"not-a-bool\"}".utf8),
            Data("{\"engineMode\":{\"unknownCase\":{}},\"autoStartVM\":true,\"deinterlace\":true,\"defaultAudioLang\":\"en\"}".utf8),
            Data([0x00, 0xFF, 0xFE, 0x01, 0x7B]),
            Data("[]".utf8),
        ]

        for payload in corruptPayloads {
            try payload.write(to: settingsURL, options: .atomic)
            #expect(AppSettings.load(from: settingsURL) == AppSettings())
        }

        // Corrupt channels.json (object instead of array, truncated JSON, binary garbage)
        for payload in [Data("{}".utf8), Data("[{\"id\":".utf8), Data([0xFF, 0x00, 0xAA])] {
            try payload.write(to: channelsURL, options: .atomic)
            let store = ChannelStore(fileURL: channelsURL)
            #expect(await store.allChannels().isEmpty)
        }
    }
}
