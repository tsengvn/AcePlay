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

    @Test("AppLanguage and VideoResolutionPreset round-trip, localize cleanly, and decode unknown values without losing Remote settings")
    func v03SettingsRoundTripAndTolerantDecoding() throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fileURL = dir.appendingPathComponent("v03-settings.json")

        #expect(AppLanguage.allCases == [.english, .vietnamese])
        #expect(AppLanguage.english.displayName == "English")
        #expect(AppLanguage.vietnamese.displayName == "Tiếng Việt")

        #expect(VideoResolutionPreset.allCases == [.original, .p1080, .p720, .p480])
        #expect(VideoResolutionPreset.original.maxPixelHeight == nil)
        #expect(VideoResolutionPreset.p1080.maxPixelHeight == 1080)
        #expect(VideoResolutionPreset.p720.maxPixelHeight == 720)
        #expect(VideoResolutionPreset.p480.maxPixelHeight == 480)
        #expect(VideoResolutionPreset.original.isFastScaler == false)
        #expect(VideoResolutionPreset.p1080.isFastScaler == false)
        #expect(VideoResolutionPreset.p720.isFastScaler == true)
        #expect(VideoResolutionPreset.p480.isFastScaler == true)
        #expect(VideoResolutionPreset.original.displayTitle == "Original")
        #expect(VideoResolutionPreset.p1080.displayTitle == "1080p")
        #expect(VideoResolutionPreset.p720.displayTitle == "720p")
        #expect(VideoResolutionPreset.p480.displayTitle == "480p")
        #expect(VideoResolutionPreset.original.localizedTitle(.english) == "Original")
        #expect(VideoResolutionPreset.original.localizedTitle(.vietnamese) == "Gốc")
        #expect(VideoResolutionPreset.p1080.localizedTitle(.vietnamese) == "1080p")
        #expect(VideoResolutionPreset.p720.localizedTitle(.vietnamese) == "720p")
        #expect(VideoResolutionPreset.p480.localizedTitle(.vietnamese) == "480p")

        #expect(DeinterlaceMode.off.localizedTitle(.english) == "Off")
        #expect(DeinterlaceMode.auto.localizedTitle(.english) == "Auto")
        #expect(DeinterlaceMode.force.localizedTitle(.english) == "Force")
        #expect(DeinterlaceMode.off.localizedTitle(.vietnamese) == "Tắt")
        #expect(DeinterlaceMode.auto.localizedTitle(.vietnamese) == "Tự động")
        #expect(DeinterlaceMode.force.localizedTitle(.vietnamese) == "Bắt buộc")

        #expect(UploadCapPreset.unlimited.localizedTitle(.vietnamese) == "Không giới hạn")
        #expect(UploadCapPreset.kb256.localizedTitle(.vietnamese) == "256 KB/s")
        #expect(UploadCapPreset.kb64.localizedTitle(.vietnamese) == "64 KB/s")
        #expect(UploadCapPreset.downloadOnly.localizedTitle(.vietnamese) == "Chỉ tải xuống (≤16 KB/s)")
        #expect(UploadCapPreset.unlimited.localizedShortLabel(.vietnamese) == nil)
        #expect(UploadCapPreset.kb256.localizedShortLabel(.vietnamese) == "↑≤256 KB/s")
        #expect(UploadCapPreset.kb64.localizedShortLabel(.vietnamese) == "↑≤64 KB/s")
        #expect(UploadCapPreset.downloadOnly.localizedShortLabel(.vietnamese) == "Chỉ tải xuống")

        for lang in AppLanguage.allCases {
            for res in VideoResolutionPreset.allCases {
                let settings = AppSettings(
                    engineMode: .remote(host: "10.1.2.3", port: 6878),
                    autoStartVM: false,
                    deinterlaceMode: .force,
                    defaultAudioLang: "vi",
                    uploadCap: .kb256,
                    appLanguage: lang,
                    videoResolution: res
                )
                try settings.save(to: fileURL)
                let loaded = AppSettings.load(from: fileURL)
                #expect(loaded == settings)
                #expect(loaded.appLanguage == lang)
                #expect(loaded.videoResolution == res)
            }
        }

        // Unknown future appLanguage + videoResolution must fall back to defaults while preserving Remote Engine settings
        let unknownJSON = """
        {
          "appLanguage": "ko",
          "autoStartVM": false,
          "defaultAudioLang": "vi",
          "deinterlaceMode": "auto",
          "engineMode": {
            "remote": {
              "host": "192.168.10.20",
              "port": 6880
            }
          },
          "uploadCap": "kb64",
          "videoResolution": "p2160"
        }
        """
        try Data(unknownJSON.utf8).write(to: fileURL, options: .atomic)
        let decoded = AppSettings.load(from: fileURL)
        #expect(decoded == AppSettings(
            engineMode: .remote(host: "192.168.10.20", port: 6880),
            autoStartVM: false,
            deinterlaceMode: .auto,
            defaultAudioLang: "vi",
            uploadCap: .kb64,
            appLanguage: .english,
            videoResolution: .original
        ))

        let wrongTypeJSON = """
        {
          "appLanguage": 42,
          "autoStartVM": false,
          "defaultAudioLang": "en",
          "deinterlaceMode": "force",
          "engineMode": {
            "remote": {
              "host": "10.20.30.40",
              "port": 6878
            }
          },
          "uploadCap": "kb256",
          "videoResolution": null
        }
        """
        try Data(wrongTypeJSON.utf8).write(to: fileURL, options: .atomic)
        let wrongTypeDecoded = AppSettings.load(from: fileURL)
        #expect(wrongTypeDecoded == AppSettings(
            engineMode: .remote(host: "10.20.30.40", port: 6878),
            autoStartVM: false,
            deinterlaceMode: .force,
            defaultAudioLang: "en",
            uploadCap: .kb256,
            appLanguage: .english,
            videoResolution: .original
        ))
    }

    @Test("AceLanguageMapper maps ISO 639 codes to mpv alang/slang pairs")
    func mpvLanguageMapping() {
        #expect(AceLanguageMapper.mpvTrackLanguages(for: "vi") == (alang: "vi,vie,en,eng", slang: "vi,vie"))
        #expect(AceLanguageMapper.mpvTrackLanguages(for: "vie") == (alang: "vi,vie,en,eng", slang: "vi,vie"))
        #expect(AceLanguageMapper.mpvTrackLanguages(for: "VI-VN") == (alang: "vi,vie,en,eng", slang: "vi,vie"))
        #expect(AceLanguageMapper.mpvTrackLanguages(for: "en") == (alang: "en,eng", slang: "en,eng"))
        #expect(AceLanguageMapper.mpvTrackLanguages(for: "eng") == (alang: "en,eng", slang: "en,eng"))
        #expect(AceLanguageMapper.mpvTrackLanguages(for: " en_US ") == (alang: "en,eng", slang: "en,eng"))
        #expect(AceLanguageMapper.mpvTrackLanguages(for: "es") == (alang: "es,spa", slang: "es,spa"))
        #expect(AceLanguageMapper.mpvTrackLanguages(for: "fr") == (alang: "fr,fra,fre", slang: "fr,fra,fre"))
        #expect(AceLanguageMapper.mpvTrackLanguages(for: "fre") == (alang: "fr,fra,fre", slang: "fr,fra,fre"))
        #expect(AceLanguageMapper.mpvTrackLanguages(for: "de") == (alang: "de,deu,ger", slang: "de,deu,ger"))
        #expect(AceLanguageMapper.mpvTrackLanguages(for: "ger") == (alang: "de,deu,ger", slang: "de,deu,ger"))
        #expect(AceLanguageMapper.mpvTrackLanguages(for: "ja") == (alang: "ja,jpn", slang: "ja,jpn"))
        #expect(AceLanguageMapper.mpvTrackLanguages(for: "zh") == (alang: "zh,zho,chi", slang: "zh,zho,chi"))
        #expect(AceLanguageMapper.mpvTrackLanguages(for: "und") == (alang: "", slang: ""))
        #expect(AceLanguageMapper.mpvTrackLanguages(for: "auto") == (alang: "", slang: ""))
        #expect(AceLanguageMapper.mpvTrackLanguages(for: "none") == (alang: "", slang: ""))
        #expect(AceLanguageMapper.mpvTrackLanguages(for: "") == (alang: "", slang: ""))
        #expect(AceLanguageMapper.mpvTrackLanguages(for: nil) == (alang: "", slang: ""))
        #expect(AceLanguageMapper.mpvTrackLanguages(for: "xyz") == (alang: "xyz", slang: "xyz"))

        #expect(AceLanguageMapper.normalizeToISO639_2("vi") == "vie")
        #expect(AceLanguageMapper.normalizeToISO639_2("en-US") == "eng")
        #expect(AceLanguageMapper.normalizeToISO639_2("und") == nil)
        #expect(AceLanguageMapper.normalizeToISO639_2("auto") == nil)
        #expect(AceLanguageMapper.normalizeToISO639_2("none") == nil)
        #expect(AceLanguageMapper.normalizeToISO639_2(nil) == nil)
    }

    @Test("ChannelStore preserves custom titles across replays, supports pre-dl upsertCustomTitle, canonical deduplication, and rejects blank renames")
    func channelStoreCustomTitlesCanonicalDedupAndBlankGuard() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fileURL = dir.appendingPathComponent("custom-channels.json")

        let store = ChannelStore(fileURL: fileURL)
        let cidHex = "0123456789abcdef0123456789abcdef01234567"
        let cidSource = AceStreamSource.contentID(cidHex)

        // 1. Pre-.dl rename via upsertCustomTitle persists immediately and survives subsequent non-custom recordPlay
        try await store.upsertCustomTitle(title: "  VTV1 HD  ", source: cidSource, rawInput: "acestream://\(cidHex)")
        let afterUpsert = try #require(await store.allChannels().first)
        #expect(afterUpsert.title == "VTV1 HD")
        #expect(afterUpsert.hasCustomTitle == true)

        try await store.recordPlay(title: "Stream 01234567…", source: cidSource, rawInput: cidHex, isCustomTitle: false)
        let afterNonCustomReplay = try #require(await store.allChannels().first)
        #expect(afterNonCustomReplay.id == afterUpsert.id)
        #expect(afterNonCustomReplay.title == "VTV1 HD")
        #expect(afterNonCustomReplay.hasCustomTitle == true)

        // Explicit custom title on replay replaces previous custom title
        try await store.recordPlay(title: "VTV1 Sports", source: cidSource, rawInput: cidHex, isCustomTitle: true)
        #expect(await store.allChannels().first?.title == "VTV1 Sports")

        // 2. Whitespace-only rename and upsertCustomTitle are ignored
        try await store.rename(id: afterUpsert.id, title: "   \n\t  ")
        #expect(await store.allChannels().first?.title == "VTV1 Sports")
        try await store.upsertCustomTitle(title: "   ", source: cidSource, rawInput: cidHex)
        #expect(await store.allChannels().first?.title == "VTV1 Sports")

        // Valid rename trims whitespace and sets hasCustomTitle
        try await store.rename(id: afterUpsert.id, title: "  VTV1 Live  ")
        #expect(await store.allChannels().first?.title == "VTV1 Live")

        try await store.toggleFavorite(id: afterUpsert.id)
        try await store.upsertCustomTitle(
            title: "  VTV1 Prime  ",
            source: .contentID(cidHex.uppercased()),
            rawInput: cidHex.uppercased()
        )
        let updatedFavorite = try #require(await store.allChannels().first(where: { $0.id == afterUpsert.id }))
        #expect(updatedFavorite.title == "VTV1 Prime")
        #expect(updatedFavorite.isFavorite == true)
        #expect(updatedFavorite.hasCustomTitle == true)

        let autoHex = "fedcba9876543210fedcba9876543210fedcba98"
        let infohashSrcLower = AceStreamSource.infohash(autoHex)
        let infohashSrcUpper = AceStreamSource.infohash(autoHex.uppercased())
        #expect(infohashSrcLower.canonicalKey == infohashSrcUpper.canonicalKey)
        #expect(infohashSrcLower.canonicalKey != AceStreamSource.contentID(autoHex).canonicalKey)
        try await store.recordPlay(title: "Stream fedcba98…", source: infohashSrcLower, rawInput: "infohash:\(autoHex)", isCustomTitle: false)
        let autoRecord = try #require(await store.allChannels().first(where: { $0.source.canonicalKey == infohashSrcLower.canonicalKey }))
        #expect(autoRecord.hasCustomTitle == false)
        try await store.rename(id: autoRecord.id, title: "ESPN HD")
        try await store.recordPlay(title: "Stream fedcba98…", source: infohashSrcUpper, rawInput: "infohash:\(autoHex.uppercased())", isCustomTitle: false)
        let afterRenameReplay = try #require(await store.allChannels().first(where: { $0.id == autoRecord.id }))
        #expect(afterRenameReplay.title == "ESPN HD")
        #expect(afterRenameReplay.hasCustomTitle == true)

        // 3. Canonical deduplication for magnet URIs (case-insensitive BTIH + different trackers)
        let magnetA = AceStreamSource.magnet("magnet:?xt=urn:btih:ABCDEF0123456789ABCDEF0123456789ABCDEF01&tr=http://a.example")
        let magnetB = AceStreamSource.magnet("magnet:?xt=urn:btih:abcdef0123456789abcdef0123456789abcdef01&dn=Show&tr=http://b.example")
        let magnetEncoded = AceStreamSource.magnet("magnet:?dn=Encoded&xt=urn%3Abtih%3AABCDEF0123456789abcdef0123456789ABCDEF01")
        let magnetNoBTIH = AceStreamSource.magnet("magnet:?dn=NoHash")
        #expect(magnetA.canonicalKey == magnetB.canonicalKey)
        #expect(magnetA.canonicalKey == magnetEncoded.canonicalKey)
        #expect(magnetNoBTIH.canonicalKey == "magnet:magnet:?dn=nohash")
        #expect(AceStreamSource.transportURL(URL(string: "https://example.com/live.acelive")!).canonicalKey == "url:https://example.com/live.acelive")
        try await store.recordPlay(title: "My Magnet", source: magnetA, rawInput: "magnetA", isCustomTitle: true)
        try await store.recordPlay(title: "Show", source: magnetB, rawInput: "magnetB", isCustomTitle: false)
        let magnetMatches = await store.allChannels().filter { $0.source.canonicalKey == magnetA.canonicalKey }
        #expect(magnetMatches.count == 1)
        #expect(magnetMatches[0].title == "My Magnet")

        // 4. Canonical deduplication for .acelive local file paths (symlinks & relative segments)
        let realAcelive = dir.appendingPathComponent("match.acelive")
        try Data("acelive".utf8).write(to: realAcelive)
        let symlinkAcelive = dir.appendingPathComponent("alias.acelive")
        try FileManager.default.createSymbolicLink(at: symlinkAcelive, withDestinationURL: realAcelive)
        let dotDotURL = URL(fileURLWithPath: "\(dir.path)/sub/../match.acelive")
        let localhostFileURL = try #require(URL(string: "file://localhost\(realAcelive.path)"))

        let fileSrc1 = AceStreamSource.localFile(realAcelive)
        let fileSrc2 = AceStreamSource.localFile(symlinkAcelive)
        let fileSrc3 = AceStreamSource.localFile(dotDotURL)
        let fileSrc4 = AceStreamSource.localFile(localhostFileURL)
        #expect(fileSrc1.canonicalKey == fileSrc2.canonicalKey)
        #expect(fileSrc1.canonicalKey == fileSrc3.canonicalKey)
        #expect(fileSrc1.canonicalKey == fileSrc4.canonicalKey)

        try await store.recordPlay(title: "Champions League", source: fileSrc1, rawInput: realAcelive.path, isCustomTitle: true)
        try await store.recordPlay(title: "alias", source: fileSrc2, rawInput: symlinkAcelive.path, isCustomTitle: false)
        let fileMatches = await store.allChannels().filter { $0.source.canonicalKey == fileSrc1.canonicalKey }
        #expect(fileMatches.count == 1)
        #expect(fileMatches[0].title == "Champions League")

        // 5. Reload persisted records and verify legacy channels.json missing hasCustomTitle decodes to false
        let reloaded = ChannelStore(fileURL: fileURL)
        let persisted = await reloaded.allChannels()
        #expect(persisted.count == 4)
        #expect(persisted.first(where: { $0.id == afterUpsert.id })?.hasCustomTitle == true)
        #expect(persisted.first(where: { $0.id == afterUpsert.id })?.title == "VTV1 Prime")
        #expect(persisted.first(where: { $0.id == afterUpsert.id })?.isFavorite == true)
        #expect(persisted.first(where: { $0.id == autoRecord.id })?.title == "ESPN HD")
        #expect(persisted.first(where: { $0.id == autoRecord.id })?.hasCustomTitle == true)

        let legacyChannelsURL = dir.appendingPathComponent("legacy-channels.json")
        let legacyChannelsJSON = """
        [
          {
            "id": "\(UUID().uuidString)",
            "isFavorite": false,
            "lastPlayedAt": 750000000,
            "rawInput": "acestream://\(cidHex)",
            "source": { "contentID": { "_0": "\(cidHex)" } },
            "title": "Legacy Channel"
          }
        ]
        """
        try Data(legacyChannelsJSON.utf8).write(to: legacyChannelsURL, options: .atomic)
        let legacyStore = ChannelStore(fileURL: legacyChannelsURL)
        let legacyRecord = try #require(await legacyStore.allChannels().first)
        #expect(legacyRecord.title == "Legacy Channel")
        #expect(legacyRecord.hasCustomTitle == false)
    }

    @Test("ChannelStore delete(id:) with unknown UUID is a no-op and leaves records and disk JSON intact")
    func channelStoreDeleteUnknownIDIsNoOp() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appendingPathComponent("delete-unknown.json")

        let store = ChannelStore(fileURL: fileURL)
        try await store.delete(id: UUID())
        #expect(await store.allChannels().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))

        let favHex = String(format: "%040x", 1)
        let recHex = String(format: "%040x", 2)
        try await store.recordPlay(title: "Fav One", source: .contentID(favHex), rawInput: favHex)
        let fav = try #require(await store.allChannels().first)
        try await store.toggleFavorite(id: fav.id)
        try await store.recordPlay(title: "Recent One", source: .contentID(recHex), rawInput: recHex)

        let beforeRecords = await store.allChannels()
        let beforeData = try Data(contentsOf: fileURL)

        try await store.delete(id: UUID())

        #expect(await store.allChannels() == beforeRecords)
        #expect(try Data(contentsOf: fileURL) == beforeData)

        let reloaded = ChannelStore(fileURL: fileURL)
        #expect(await reloaded.allChannels() == beforeRecords)
    }

    @Test("Deleting last recent empties recents, preserves favorites across reload, and resets custom title on replay")
    func channelStoreDeleteLastRecentAndReplayResetsCustomTitle() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appendingPathComponent("delete-last-recent.json")

        let store = ChannelStore(fileURL: fileURL)
        let favSource = AceStreamSource.contentID(String(format: "%040x", 10))
        let recSource = AceStreamSource.contentID(String(format: "%040x", 20))

        try await store.recordPlay(title: "Fav Stream", source: favSource, rawInput: "fav-raw")
        let favRecord = try #require(await store.allChannels().first)
        try await store.rename(id: favRecord.id, title: "Pinned Sports")
        try await store.toggleFavorite(id: favRecord.id)

        try await store.recordPlay(title: "Stream 00000014…", source: recSource, rawInput: "rec-raw")
        let recRecord = try #require(await store.recents().first)
        try await store.rename(id: recRecord.id, title: "Custom Match Title")
        #expect(await store.recents().first?.hasCustomTitle == true)

        try await store.delete(id: recRecord.id)

        #expect(await store.recents().isEmpty)
        let remainingFavs = await store.favorites()
        #expect(remainingFavs.count == 1)
        #expect(remainingFavs[0].id == favRecord.id)
        #expect(remainingFavs[0].title == "Pinned Sports")

        let reloaded = ChannelStore(fileURL: fileURL)
        #expect(await reloaded.recents().isEmpty)
        #expect(await reloaded.favorites().count == 1)
        #expect(await reloaded.favorites().first?.id == favRecord.id)
        #expect(await reloaded.favorites().first?.title == "Pinned Sports")

        try await reloaded.recordPlay(title: "Stream 00000014…", source: recSource, rawInput: "rec-raw", isCustomTitle: false)
        let replayed = try #require(await reloaded.recents().first)
        #expect(replayed.id != recRecord.id)
        #expect(replayed.hasCustomTitle == false)
        #expect(replayed.title == "Stream 00000014…")
    }

    @Test("ChannelStore clearRecents removes only non-favorites, preserves favorite order and titles, and is safe when empty or favorites-only")
    func channelStoreClearRecentsPreservesFavoritesAndNoOpsSafely() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appendingPathComponent("clear-recents.json")

        let store = ChannelStore(fileURL: fileURL)
        try await store.clearRecents()
        #expect(await store.allChannels().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))

        for idx in 1...3 {
            let favHex = String(format: "a%039x", idx)
            try await store.recordPlay(title: "FavRaw \(idx)", source: .contentID(favHex), rawInput: favHex)
            let createdFav = try #require(await store.allChannels().first)
            try await store.rename(id: createdFav.id, title: "Custom Fav \(idx)")
            try await store.toggleFavorite(id: createdFav.id)

            let recHex = String(format: "b%039x", idx)
            try await store.recordPlay(title: "Recent \(idx)", source: .contentID(recHex), rawInput: recHex)
            try await Task.sleep(for: .milliseconds(5))
        }

        let expectedFavorites = await store.favorites()
        #expect(expectedFavorites.count == 3)
        #expect(await store.recents().count == 3)

        try await store.clearRecents()

        #expect(await store.recents().isEmpty)
        let inMemoryFavorites = await store.favorites()
        #expect(inMemoryFavorites.map(\.id) == expectedFavorites.map(\.id))
        #expect(inMemoryFavorites.map(\.title) == expectedFavorites.map(\.title))
        #expect(inMemoryFavorites.allSatisfy { $0.hasCustomTitle })

        let reloaded = ChannelStore(fileURL: fileURL)
        #expect(await reloaded.recents().isEmpty)
        let reloadedFavorites = await reloaded.favorites()
        #expect(reloadedFavorites.map(\.id) == expectedFavorites.map(\.id))
        #expect(reloadedFavorites.map(\.title) == expectedFavorites.map(\.title))
        #expect(reloadedFavorites.allSatisfy { $0.hasCustomTitle })

        let favoritesOnlyDiskData = try Data(contentsOf: fileURL)
        try await reloaded.clearRecents()
        #expect(try Data(contentsOf: fileURL) == favoritesOnlyDiskData)

        let reloadedAgain = ChannelStore(fileURL: fileURL)
        #expect(await reloadedAgain.recents().isEmpty)
        #expect(await reloadedAgain.favorites().map(\.id) == expectedFavorites.map(\.id))
        #expect(await reloadedAgain.favorites().map(\.title) == expectedFavorites.map(\.title))
    }

    @Test("ChannelStore handles concurrent delete and clearRecents alongside recordPlay and toggleFavorite matching disk reload")
    func channelStoreConcurrentDeleteAndClearRecentsMatchesDiskReload() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appendingPathComponent("concurrent-delete-clear.json")

        let store = ChannelStore(fileURL: fileURL)
        var seededIDs: [UUID] = []
        for idx in 1...10 {
            let hex = String(format: "c%039x", idx)
            try await store.recordPlay(title: "Seed \(idx)", source: .contentID(hex), rawInput: hex)
            if let created = await store.allChannels().first {
                seededIDs.append(created.id)
                if idx <= 3 {
                    try await store.toggleFavorite(id: created.id)
                }
            }
        }

        let targetIDs = seededIDs
        try await withThrowingTaskGroup(of: Void.self) { group in
            for idx in 1...16 {
                group.addTask {
                    let hex = String(format: "d%039x", idx)
                    try await store.recordPlay(
                        title: "Concurrent \(idx)",
                        source: .contentID(hex),
                        rawInput: "acestream://\(hex)"
                    )
                }
            }

            for id in targetIDs.dropFirst(3) {
                group.addTask {
                    try await store.delete(id: id)
                }
            }

            for _ in 0..<3 {
                group.addTask {
                    try await store.delete(id: UUID())
                }
                group.addTask {
                    try await store.clearRecents()
                }
            }

            for idx in 0..<3 {
                let id = targetIDs[idx]
                group.addTask {
                    try await store.toggleFavorite(id: id)
                }
                group.addTask {
                    try await store.toggleFavorite(id: id)
                }
            }

            try await group.waitForAll()
        }

        let inMemoryAll = await store.allChannels()
        let reloaded = ChannelStore(fileURL: fileURL)
        let reloadedAll = await reloaded.allChannels()

        #expect(reloadedAll.count == inMemoryAll.count)
        #expect(Set(reloadedAll.map(\.id)) == Set(inMemoryAll.map(\.id)))

        let inMemoryByID = Dictionary(uniqueKeysWithValues: inMemoryAll.map { ($0.id, $0) })
        let reloadedByID = Dictionary(uniqueKeysWithValues: reloadedAll.map { ($0.id, $0) })
        for (id, memRecord) in inMemoryByID {
            let diskRecord = try #require(reloadedByID[id])
            #expect(diskRecord.title == memRecord.title)
            #expect(diskRecord.source == memRecord.source)
            #expect(diskRecord.rawInput == memRecord.rawInput)
            #expect(diskRecord.isFavorite == memRecord.isFavorite)
            #expect(diskRecord.hasCustomTitle == memRecord.hasCustomTitle)
        }
        #expect(Set(await reloaded.favorites().map(\.id)) == Set(await store.favorites().map(\.id)))
        #expect(Set(await reloaded.recents().map(\.id)) == Set(await store.recents().map(\.id)))
    }
}
