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
    private let fileURL: URL?

    public init(fileURL: URL? = nil) {
        self.fileURL = fileURL
    }

    public func allChannels() -> [ChannelRecord] {
        []
    }

    public func favorites() -> [ChannelRecord] {
        []
    }

    public func recents() -> [ChannelRecord] {
        []
    }

    public func recordPlay(title: String, source: AceStreamSource, rawInput: String) async throws {
        fatalError("unimplemented")
    }

    public func toggleFavorite(id: UUID) async throws {
        fatalError("unimplemented")
    }

    public func rename(id: UUID, title: String) async throws {
        fatalError("unimplemented")
    }

    public func delete(id: UUID) async throws {
        fatalError("unimplemented")
    }
}
