import Foundation

public enum AceStreamSource: Sendable, Equatable, Codable {
    case contentID(String)
    case infohash(String)
    case transportURL(URL)
    case magnet(String)
    case localFile(URL)
}

public enum AceParseError: Error, LocalizedError, Sendable, Equatable {
    case emptyInput
    case invalidContentID(String)
    case invalidMagnet(String)
    case unsupportedScheme(String)
    case invalidRemoteHost(String)
    case invalidTransportData(String)
}

public struct AceEngineVersion: Sendable, Equatable, Codable {
    public let version: String
    public let platform: String
    public let code: Int

    public init(version: String, platform: String, code: Int) {
        self.version = version
        self.platform = platform
        self.code = code
    }
}

public struct AceStreamSession: Sendable, Equatable, Codable {
    public let playbackURL: URL
    public let statURL: URL
    public let commandURL: URL
    public let infohash: String
    public let playbackSessionID: String
    public let isLive: Bool

    public init(
        playbackURL: URL,
        statURL: URL,
        commandURL: URL,
        infohash: String,
        playbackSessionID: String,
        isLive: Bool
    ) {
        self.playbackURL = playbackURL
        self.statURL = statURL
        self.commandURL = commandURL
        self.infohash = infohash
        self.playbackSessionID = playbackSessionID
        self.isLive = isLive
    }
}

public enum AceStreamStatus: String, Sendable, Equatable, Codable {
    case prebuf
    case dl
    case buf
    case idle
    case unknown
}

public struct AceStreamStats: Sendable, Equatable, Codable {
    public let status: AceStreamStatus
    public let peers: Int
    public let speedDownKBps: Int
    public let speedUpKBps: Int
    public let downloadedBytes: Int64
    public let uploadedBytes: Int64
    public let progress: Int

    public init(
        status: AceStreamStatus,
        peers: Int,
        speedDownKBps: Int,
        speedUpKBps: Int,
        downloadedBytes: Int64,
        uploadedBytes: Int64,
        progress: Int
    ) {
        self.status = status
        self.peers = peers
        self.speedDownKBps = speedDownKBps
        self.speedUpKBps = speedUpKBps
        self.downloadedBytes = downloadedBytes
        self.uploadedBytes = uploadedBytes
        self.progress = progress
    }
}

public enum AceEngineError: Error, LocalizedError, Sendable, Equatable {
    case invalidURL
    case networkError(String)
    case httpStatus(Int, String)
    case engineError(String)
    case decodingError(String)
    case staleSession
}

public typealias HTTPTransport = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)
