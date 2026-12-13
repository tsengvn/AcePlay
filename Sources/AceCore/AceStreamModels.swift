import Foundation

public enum AceStreamSource: Sendable, Equatable, Codable {
    case contentID(String)
    case infohash(String)
    case transportURL(URL)
    case magnet(String)
    case localFile(URL)

    public var canonicalKey: String {
        switch self {
        case .contentID(let id):
            return "cid:\(id.lowercased())"
        case .infohash(let hash):
            return "ih:\(hash.lowercased())"
        case .transportURL(let url):
            return "url:\(url.absoluteString)"
        case .magnet(let magnet):
            if let hash = Self.extractMagnetBTIH(from: magnet) {
                return "btih:\(hash)"
            }
            return "magnet:\(magnet.lowercased())"
        case .localFile(let url):
            return "file:\(url.standardizedFileURL.resolvingSymlinksInPath().path)"
        }
    }

    private static func extractMagnetBTIH(from value: String) -> String? {
        guard value.lowercased().hasPrefix("magnet:?") else { return nil }
        let query = value.dropFirst("magnet:?".count)
        for part in query.split(separator: "&", omittingEmptySubsequences: false) {
            guard let eqIdx = part.firstIndex(of: "=") else { continue }
            guard part[..<eqIdx].lowercased() == "xt" else { continue }
            let rawVal = String(part[part.index(after: eqIdx)...])
            let decodedVal = rawVal.removingPercentEncoding ?? rawVal
            if decodedVal.lowercased().hasPrefix("urn:btih:") {
                let hash = String(decodedVal.dropFirst("urn:btih:".count)).lowercased()
                if !hash.isEmpty {
                    return hash
                }
            }
        }
        return nil
    }
}

public enum AceLanguageMapper {
    private static let iso639_1ToISO639_2: [String: String] = [
        "ar": "ara",
        "cs": "ces",
        "da": "dan",
        "de": "deu",
        "el": "ell",
        "en": "eng",
        "es": "spa",
        "fi": "fin",
        "fr": "fra",
        "he": "heb",
        "hi": "hin",
        "hu": "hun",
        "id": "ind",
        "it": "ita",
        "ja": "jpn",
        "ko": "kor",
        "nl": "nld",
        "no": "nor",
        "pl": "pol",
        "pt": "por",
        "ro": "ron",
        "ru": "rus",
        "sv": "swe",
        "th": "tha",
        "tr": "tur",
        "uk": "ukr",
        "vi": "vie",
        "zh": "zho",
    ]

    /// Bibliographic ISO 639-2/B aliases needed alongside ISO 639-2/T for libmpv track matching.
    private static let bibliographicAliases: [String: String] = [
        "cs": "cze",
        "de": "ger",
        "el": "gre",
        "fr": "fre",
        "nl": "dut",
        "ro": "rum",
        "zh": "chi",
    ]

    private static let iso639_2ToISO639_1: [String: String] = {
        var map: [String: String] = [:]
        for (code1, code2) in iso639_1ToISO639_2 {
            map[code2] = code1
        }
        for (code1, alias) in bibliographicAliases {
            map[alias] = code1
        }
        return map
    }()

    private static func primaryToken(_ rawCode: String?) -> String? {
        guard let rawCode else { return nil }
        let trimmed = rawCode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return nil }
        let primary = trimmed.split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? trimmed
        guard !primary.isEmpty, primary != "und", primary != "auto", primary != "none" else {
            return nil
        }
        return primary
    }

    /// Maps ISO 639-1 (2-letter) codes to 3-letter ISO 639-2 tags expected by pysegmenter.so.
    public static func normalizeToISO639_2(_ rawCode: String?) -> String? {
        guard let primary = primaryToken(rawCode) else { return nil }
        if let mapped = iso639_1ToISO639_2[primary] {
            return mapped
        }
        if primary.count == 3, primary.allSatisfy({ $0 >= "a" && $0 <= "z" }) {
            return primary
        }
        return nil
    }

    public static func mpvTrackLanguages(for rawCode: String?) -> (alang: String, slang: String) {
        guard let primary = primaryToken(rawCode) else { return ("", "") }

        let canonical1 = iso639_1ToISO639_2[primary] != nil
            ? primary
            : iso639_2ToISO639_1[primary]

        if let code1 = canonical1, let code2 = iso639_1ToISO639_2[code1] {
            var tokens = [code1, code2]
            if let alias = bibliographicAliases[code1] {
                tokens.append(alias)
            }
            let list = tokens.joined(separator: ",")
            if code1 == "vi" {
                return (alang: "\(list),en,eng", slang: list)
            }
            return (alang: list, slang: list)
        }

        return (alang: primary, slang: primary)
    }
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
