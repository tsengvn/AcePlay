import Foundation

public struct ChannelRecord: Identifiable, Codable, Sendable, Equatable {
    public let id: UUID
    public var title: String
    public var source: AceStreamSource
    public var rawInput: String
    public var isFavorite: Bool
    public var lastPlayedAt: Date

    public init(
        id: UUID = UUID(),
        title: String,
        source: AceStreamSource,
        rawInput: String,
        isFavorite: Bool = false,
        lastPlayedAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.source = source
        self.rawInput = rawInput
        self.isFavorite = isFavorite
        self.lastPlayedAt = lastPlayedAt
    }
}

public actor ChannelStore {
    private static let maxRecentCount = 50

    private let storageURL: URL
    private var records: [ChannelRecord]

    public init(fileURL: URL? = nil) {
        let resolvedURL = fileURL ?? Self.defaultFileURL()
        self.storageURL = resolvedURL
        self.records = Self.loadRecords(from: resolvedURL)
    }

    public func allChannels() -> [ChannelRecord] {
        records
    }

    public func favorites() -> [ChannelRecord] {
        records.filter(\.isFavorite)
    }

    public func recents() -> [ChannelRecord] {
        records.filter { !$0.isFavorite }
    }

    public func recordPlay(title: String, source: AceStreamSource, rawInput: String) async throws {
        let now = Date()
        if let existingIndex = records.firstIndex(where: { $0.source == source }) {
            var updated = records.remove(at: existingIndex)
            updated.title = title
            updated.rawInput = rawInput
            updated.lastPlayedAt = now
            records.insert(updated, at: 0)
        } else {
            let record = ChannelRecord(
                title: title,
                source: source,
                rawInput: rawInput,
                isFavorite: false,
                lastPlayedAt: now
            )
            records.insert(record, at: 0)
        }

        pruneNonFavorites()
        try persist()
    }

    public func toggleFavorite(id: UUID) async throws {
        guard let index = records.firstIndex(where: { $0.id == id }) else { return }
        records[index].isFavorite.toggle()
        pruneNonFavorites()
        try persist()
    }

    public func rename(id: UUID, title: String) async throws {
        guard let index = records.firstIndex(where: { $0.id == id }) else { return }
        records[index].title = title
        try persist()
    }

    public func delete(id: UUID) async throws {
        let originalCount = records.count
        records.removeAll { $0.id == id }
        if records.count != originalCount {
            try persist()
        }
    }

    // MARK: - Private Helpers

    private func pruneNonFavorites() {
        var recentCount = 0
        records.removeAll { record in
            if record.isFavorite {
                return false
            }
            recentCount += 1
            return recentCount > Self.maxRecentCount
        }
    }

    private func persist() throws {
        let directory = storageURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(records)
        try data.write(to: storageURL, options: .atomic)
    }

    private static func loadRecords(from url: URL) -> [ChannelRecord] {
        guard let data = try? Data(contentsOf: url),
              var decoded = try? JSONDecoder().decode([ChannelRecord].self, from: data)
        else {
            return []
        }
        decoded.sort { $0.lastPlayedAt > $1.lastPlayedAt }
        return decoded
    }

    private static func defaultFileURL() -> URL {
        let appSupport = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first
            ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent("AcePlay", isDirectory: true)
            .appendingPathComponent("channels.json", isDirectory: false)
    }
}
