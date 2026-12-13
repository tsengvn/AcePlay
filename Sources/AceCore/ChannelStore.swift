import Foundation

public struct ChannelRecord: Identifiable, Codable, Sendable, Equatable {
    public let id: UUID
    public var title: String
    public var source: AceStreamSource
    public var rawInput: String
    public var isFavorite: Bool
    public var lastPlayedAt: Date
    public var hasCustomTitle: Bool

    private enum CodingKeys: String, CodingKey {
        case id
        case title
        case source
        case rawInput
        case isFavorite
        case lastPlayedAt
        case hasCustomTitle
    }

    public init(
        id: UUID = UUID(),
        title: String,
        source: AceStreamSource,
        rawInput: String,
        isFavorite: Bool = false,
        lastPlayedAt: Date = Date(),
        hasCustomTitle: Bool = false
    ) {
        self.id = id
        self.title = title
        self.source = source
        self.rawInput = rawInput
        self.isFavorite = isFavorite
        self.lastPlayedAt = lastPlayedAt
        self.hasCustomTitle = hasCustomTitle
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(UUID.self, forKey: .id)
        self.title = try container.decode(String.self, forKey: .title)
        self.source = try container.decode(AceStreamSource.self, forKey: .source)
        self.rawInput = try container.decode(String.self, forKey: .rawInput)
        self.isFavorite = try container.decode(Bool.self, forKey: .isFavorite)
        self.lastPlayedAt = try container.decode(Date.self, forKey: .lastPlayedAt)
        self.hasCustomTitle = (try? container.decodeIfPresent(Bool.self, forKey: .hasCustomTitle)) ?? false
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

    public func recordPlay(
        title: String,
        source: AceStreamSource,
        rawInput: String,
        isCustomTitle: Bool = false
    ) async throws {
        let now = Date()
        let key = source.canonicalKey
        if let existingIndex = records.firstIndex(where: { $0.source.canonicalKey == key }) {
            var updated = records.remove(at: existingIndex)
            if !(updated.hasCustomTitle && !isCustomTitle) {
                updated.title = title
                updated.hasCustomTitle = isCustomTitle
            }
            updated.source = source
            updated.rawInput = rawInput
            updated.lastPlayedAt = now
            records.insert(updated, at: 0)
        } else {
            let record = ChannelRecord(
                title: title,
                source: source,
                rawInput: rawInput,
                isFavorite: false,
                lastPlayedAt: now,
                hasCustomTitle: isCustomTitle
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
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard let index = records.firstIndex(where: { $0.id == id }) else { return }
        records[index].title = trimmed
        records[index].hasCustomTitle = true
        try persist()
    }

    public func upsertCustomTitle(title: String, source: AceStreamSource, rawInput: String) async throws {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let key = source.canonicalKey
        if let index = records.firstIndex(where: { $0.source.canonicalKey == key }) {
            records[index].title = trimmed
            records[index].hasCustomTitle = true
        } else {
            let record = ChannelRecord(
                title: trimmed,
                source: source,
                rawInput: rawInput,
                isFavorite: false,
                lastPlayedAt: Date(),
                hasCustomTitle: true
            )
            records.insert(record, at: 0)
            pruneNonFavorites()
        }
        try persist()
    }

    public func delete(id: UUID) async throws {
        try removeRecords { $0.id == id }
    }

    public func clearRecents() async throws {
        try removeRecords { !$0.isFavorite }
    }

    // MARK: - Private Helpers

    private func removeRecords(where shouldBeRemoved: (ChannelRecord) -> Bool) throws {
        let originalCount = records.count
        records.removeAll(where: shouldBeRemoved)
        if records.count != originalCount {
            try persist()
        }
    }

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
