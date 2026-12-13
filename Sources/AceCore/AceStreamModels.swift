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

    public var errorDescription: String? {
        switch self {
        case .emptyInput:
            return "Stream input is empty."
        case .invalidContentID(let detail):
            return "Invalid Ace Stream content ID or infohash: \(detail)"
        case .invalidMagnet(let detail):
            return "Invalid magnet URI: \(detail)"
        case .unsupportedScheme(let scheme):
            return "Unsupported URL scheme: \(scheme)"
        case .invalidRemoteHost(let host):
            return "Invalid remote host: \(host)"
        case .invalidTransportData(let detail):
            return "Invalid transport data: \(detail)"
        }
    }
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
    public var isLive: Bool?

    public init(
        status: AceStreamStatus,
        peers: Int,
        speedDownKBps: Int,
        speedUpKBps: Int,
        downloadedBytes: Int64,
        uploadedBytes: Int64,
        progress: Int,
        isLive: Bool? = nil
    ) {
        self.status = status
        self.peers = peers
        self.speedDownKBps = speedDownKBps
        self.speedUpKBps = speedUpKBps
        self.downloadedBytes = downloadedBytes
        self.uploadedBytes = uploadedBytes
        self.progress = progress
        self.isLive = isLive
    }
}

public enum AceEngineError: Error, LocalizedError, Sendable, Equatable {
    case invalidURL
    case networkError(String)
    case httpStatus(Int, String)
    case engineError(String)
    case decodingError(String)
    case staleSession

    public var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Invalid Ace Stream engine URL."
        case .networkError(let message):
            return "Network error communicating with Ace Stream engine: \(message)"
        case .httpStatus(let code, let body):
            if body.isEmpty {
                return "Ace Stream engine returned HTTP \(code)."
            }
            return "Ace Stream engine returned HTTP \(code): \(body)"
        case .engineError(let message):
            return "Ace Stream engine error: \(message)"
        case .decodingError(let message):
            return "Failed to decode Ace Stream engine response: \(message)"
        case .staleSession:
            return "Playback session is no longer active."
        }
    }
}

public typealias HTTPTransport = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)
