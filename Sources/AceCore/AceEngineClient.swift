import Foundation

public final class AceEngineClient: Sendable {
    private let baseURL: URL
    private let transport: HTTPTransport?
    private let ownedSession: URLSession?

    public init(baseURL: URL, transport: HTTPTransport? = nil) {
        self.baseURL = baseURL
        self.transport = transport
        if transport == nil {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.connectionProxyDictionary = [:]
            configuration.timeoutIntervalForRequest = 15
            configuration.timeoutIntervalForResource = 30
            configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
            configuration.urlCache = nil
            self.ownedSession = URLSession(configuration: configuration)
        } else {
            self.ownedSession = nil
        }
    }

    deinit {
        ownedSession?.finishTasksAndInvalidate()
    }

    public func version() async throws -> AceEngineVersion {
        let url = try makeEndpointURL(
            path: "/webui/api/service",
            percentEncodedQuery: "method=get_version"
        )
        var request = URLRequest(url: url)
        request.httpMethod = "GET"

        let data = try await performRequest(request)
        let envelope: ResultEnvelope<AceEngineVersion> = try decodeEnvelope(data)

        if let errorMessage = envelope.error, !errorMessage.isEmpty {
            throw Self.mapEngineError(errorMessage)
        }
        guard let result = envelope.result, !result.version.isEmpty else {
            throw AceEngineError.decodingError("Missing 'result' or empty 'version' in get_version response")
        }
        return result
    }

    public func startStream(source: AceStreamSource, pid: String) async throws -> AceStreamSession {
        try await startSession(
            path: "/ace/getstream",
            extraQueryItems: [],
            source: source,
            pid: pid
        )
    }

    public func startHLSStream(
        source: AceStreamSource,
        pid: String,
        preferredAudioLanguage: String? = nil
    ) async throws -> AceStreamSession {
        var extraQueryItems = [URLQueryItem(name: "transcode_audio", value: "1")]
        if let normalizedLang = Self.normalizeAudioLanguageToISO639_2(preferredAudioLanguage) {
            extraQueryItems.append(URLQueryItem(name: "preferred_audio_language", value: normalizedLang))
        }
        return try await startSession(
            path: "/ace/manifest.m3u8",
            extraQueryItems: extraQueryItems,
            source: source,
            pid: pid
        )
    }

    public func startStream(
        transportFileData: Data,
        filename: String,
        pid: String
    ) async throws -> AceStreamSession {
        try await startSession(
            path: "/ace/getstream",
            extraQueryItems: [],
            transportFileData: transportFileData,
            pid: pid
        )
    }

    /// Maps ISO 639-1 (2-letter) codes to 3-letter ISO 639-2 tags expected by pysegmenter.so.
    public static func normalizeAudioLanguageToISO639_2(_ rawCode: String?) -> String? {
        guard let rawCode else { return nil }
        let trimmed = rawCode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return nil }

        let primary = trimmed.split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? trimmed
        guard !primary.isEmpty, primary != "und", primary != "auto", primary != "none" else {
            return nil
        }

        if let mapped = iso639_1ToISO639_2[primary] {
            return mapped
        }
        if primary.count == 3, primary.allSatisfy({ $0 >= "a" && $0 <= "z" }) {
            return primary
        }
        return nil
    }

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

    private func startSession(
        path: String,
        extraQueryItems: [URLQueryItem],
        source: AceStreamSource,
        pid: String
    ) async throws -> AceStreamSession {
        let queryParam: String
        switch source {
        case .contentID(let id):
            queryParam = "id=\(AceLinkParser.percentEncodeQueryValue(id))"
        case .infohash(let hash):
            queryParam = "infohash=\(AceLinkParser.percentEncodeQueryValue(hash))"
        case .transportURL(let url):
            queryParam = "url=\(AceLinkParser.percentEncodeQueryValue(url.absoluteString))"
        case .magnet(let magnet):
            queryParam = "magnet=\(AceLinkParser.percentEncodeQueryValue(magnet))"
        case .localFile(let fileURL):
            let data: Data
            do {
                data = try Data(contentsOf: fileURL)
            } catch {
                throw AceEngineError.networkError(
                    "Failed to read local transport file '\(fileURL.lastPathComponent)': \(error.localizedDescription)"
                )
            }
            return try await startSession(
                path: path,
                extraQueryItems: extraQueryItems,
                transportFileData: data,
                pid: pid
            )
        }

        var parts = [queryParam]
        parts.append(contentsOf: Self.encodeQueryItems(extraQueryItems))
        parts.append("format=json")
        parts.append("pid=\(AceLinkParser.percentEncodeQueryValue(pid))")

        let url = try makeEndpointURL(
            path: path,
            percentEncodedQuery: parts.joined(separator: "&")
        )
        var request = URLRequest(url: url)
        request.httpMethod = "GET"

        let data = try await performRequest(request)
        return try decodeStreamSession(from: data)
    }

    private func startSession(
        path: String,
        extraQueryItems: [URLQueryItem],
        transportFileData: Data,
        pid: String
    ) async throws -> AceStreamSession {
        var parts = Self.encodeQueryItems(extraQueryItems)
        parts.append("format=json")
        parts.append("pid=\(AceLinkParser.percentEncodeQueryValue(pid))")

        let url = try makeEndpointURL(
            path: path,
            percentEncodedQuery: parts.joined(separator: "&")
        )
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = transportFileData
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")

        let data = try await performRequest(request)
        return try decodeStreamSession(from: data)
    }

    private static func encodeQueryItems(_ items: [URLQueryItem]) -> [String] {
        items.map { item in
            let name = AceLinkParser.percentEncodeQueryValue(item.name)
            if let value = item.value {
                return "\(name)=\(AceLinkParser.percentEncodeQueryValue(value))"
            }
            return name
        }
    }

    public func fetchStats(statURL: URL) async throws -> AceStreamStats {
        guard let rebasedURL = Self.rebase(statURL, onto: baseURL) else {
            throw AceEngineError.invalidURL
        }
        var request = URLRequest(url: rebasedURL)
        request.httpMethod = "GET"

        let data = try await performRequest(request)
        let envelope: ResponseEnvelope<RawStreamStats> = try decodeEnvelope(data)

        if let errorMessage = envelope.error, !errorMessage.isEmpty {
            throw Self.mapEngineError(errorMessage)
        }
        guard let raw = envelope.response else {
            throw AceEngineError.decodingError("Missing 'response' in stats payload")
        }

        let status = raw.status.flatMap { AceStreamStatus(rawValue: $0.lowercased()) } ?? .unknown
        return AceStreamStats(
            status: status,
            peers: raw.peers ?? 0,
            speedDownKBps: raw.speedDown ?? 0,
            speedUpKBps: raw.speedUp ?? 0,
            downloadedBytes: raw.downloaded ?? 0,
            uploadedBytes: raw.uploaded ?? 0,
            progress: raw.totalProgress ?? raw.progress ?? 0,
            isLive: raw.isLive
        )
    }

    public func stopStream(commandURL: URL) async {
        guard let rebased = Self.rebase(commandURL, onto: baseURL),
              var components = URLComponents(url: rebased, resolvingAgainstBaseURL: false)
        else {
            return
        }

        if let existingQuery = components.percentEncodedQuery, !existingQuery.isEmpty {
            components.percentEncodedQuery = "\(existingQuery)&method=stop"
        } else {
            components.percentEncodedQuery = "method=stop"
        }

        guard let stopURL = components.url else { return }
        var request = URLRequest(url: stopURL)
        request.httpMethod = "GET"
        _ = try? await performRequest(request)
    }

    public static func rebase(_ url: URL, onto baseURL: URL) -> URL? {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let baseComponents = URLComponents(url: baseURL, resolvingAgainstBaseURL: false),
              let baseEncodedHost = baseComponents.percentEncodedHost,
              !baseEncodedHost.isEmpty
        else {
            return nil
        }

        components.scheme = "http"
        components.user = nil
        components.password = nil
        components.percentEncodedHost = baseEncodedHost
        components.port = baseComponents.port
        return components.url
    }

    // MARK: - Private Helpers

    private func makeEndpointURL(path: String, percentEncodedQuery: String) throws -> URL {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false),
              let encodedHost = components.percentEncodedHost,
              !encodedHost.isEmpty
        else {
            throw AceEngineError.invalidURL
        }
        components.scheme = "http"
        components.user = nil
        components.password = nil
        components.percentEncodedHost = encodedHost
        components.path = path
        components.percentEncodedQuery = percentEncodedQuery
        components.fragment = nil

        guard let url = components.url else {
            throw AceEngineError.invalidURL
        }
        return url
    }

    private func performRequest(_ request: URLRequest) async throws -> Data {
        let data: Data
        let response: HTTPURLResponse

        do {
            if let transport {
                (data, response) = try await transport(request)
            } else if let ownedSession {
                let (rawData, rawResponse) = try await ownedSession.data(for: request)
                guard let httpResponse = rawResponse as? HTTPURLResponse else {
                    throw AceEngineError.networkError("Non-HTTP response received")
                }
                data = rawData
                response = httpResponse
            } else {
                throw AceEngineError.networkError("No HTTP transport configured")
            }
        } catch let error as AceEngineError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw AceEngineError.networkError(error.localizedDescription)
        }

        guard (200..<300).contains(response.statusCode) else {
            let body = String(data: data.prefix(512), encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw AceEngineError.httpStatus(response.statusCode, body)
        }

        return data
    }

    private func decodeEnvelope<T: Decodable>(_ data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw AceEngineError.decodingError(error.localizedDescription)
        }
    }

    private func decodeStreamSession(from data: Data) throws -> AceStreamSession {
        let envelope: ResponseEnvelope<RawStreamSession> = try decodeEnvelope(data)

        if let errorMessage = envelope.error, !errorMessage.isEmpty {
            throw Self.mapEngineError(errorMessage)
        }
        guard let raw = envelope.response else {
            throw AceEngineError.decodingError("Missing 'response' in getstream payload")
        }

        guard let rawPlaybackURL = URL(string: raw.playbackURL),
              let playbackURL = Self.rebase(rawPlaybackURL, onto: baseURL)
        else {
            throw AceEngineError.decodingError("Invalid or unrebaseable 'playback_url'")
        }

        guard let rawStatURL = URL(string: raw.statURL),
              let statURL = Self.rebase(rawStatURL, onto: baseURL)
        else {
            throw AceEngineError.decodingError("Invalid or unrebaseable 'stat_url'")
        }

        guard let rawCommandURL = URL(string: raw.commandURL),
              let commandURL = Self.rebase(rawCommandURL, onto: baseURL)
        else {
            throw AceEngineError.decodingError("Invalid or unrebaseable 'command_url'")
        }

        return AceStreamSession(
            playbackURL: playbackURL,
            statURL: statURL,
            commandURL: commandURL,
            infohash: raw.infohash ?? "",
            playbackSessionID: raw.playbackSessionID ?? "",
            isLive: raw.isLive ?? false
        )
    }

    private static func mapEngineError(_ message: String) -> AceEngineError {
        let lower = message.lowercased()
        if lower.contains("unknown session")
            || lower.contains("session not found")
            || lower.contains("unknown playback session")
            || lower.contains("invalid session")
        {
            return .staleSession
        }
        return .engineError(message)
    }
}

// MARK: - Wire Envelopes

private struct ResultEnvelope<T: Decodable>: Decodable {
    let result: T?
    let error: String?
}

private struct ResponseEnvelope<T: Decodable>: Decodable {
    let response: T?
    let error: String?
}

private struct RawStreamSession: Decodable {
    let playbackURL: String
    let statURL: String
    let commandURL: String
    let infohash: String?
    let playbackSessionID: String?
    let isLive: Bool?

    enum CodingKeys: String, CodingKey {
        case playbackURL = "playback_url"
        case statURL = "stat_url"
        case commandURL = "command_url"
        case infohash
        case playbackSessionID = "playback_session_id"
        case isLive = "is_live"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        playbackURL = try container.decode(String.self, forKey: .playbackURL)
        statURL = try container.decode(String.self, forKey: .statURL)
        commandURL = try container.decode(String.self, forKey: .commandURL)
        infohash = try container.decodeIfPresent(String.self, forKey: .infohash)
        playbackSessionID = try container.decodeIfPresent(String.self, forKey: .playbackSessionID)

        if let boolVal = try? container.decodeIfPresent(Bool.self, forKey: .isLive) {
            isLive = boolVal
        } else if let intVal = try? container.decodeIfPresent(Int.self, forKey: .isLive) {
            isLive = (intVal != 0)
        } else {
            isLive = nil
        }
    }
}

private struct RawStreamStats: Decodable {
    let status: String?
    let peers: Int?
    let speedDown: Int?
    let speedUp: Int?
    let downloaded: Int64?
    let uploaded: Int64?
    let totalProgress: Int?
    let progress: Int?
    let isLive: Bool?

    enum CodingKeys: String, CodingKey {
        case status
        case peers
        case speedDown = "speed_down"
        case speedUp = "speed_up"
        case downloaded
        case uploaded
        case totalProgress = "total_progress"
        case progress
        case isLive = "is_live"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        status = try container.decodeIfPresent(String.self, forKey: .status)
        peers = Self.decodeInt(from: container, forKey: .peers)
        speedDown = Self.decodeInt(from: container, forKey: .speedDown)
        speedUp = Self.decodeInt(from: container, forKey: .speedUp)
        downloaded = Self.decodeInt64(from: container, forKey: .downloaded)
        uploaded = Self.decodeInt64(from: container, forKey: .uploaded)
        totalProgress = Self.decodeInt(from: container, forKey: .totalProgress)
        progress = Self.decodeInt(from: container, forKey: .progress)

        if let boolVal = try? container.decode(Bool.self, forKey: .isLive) {
            isLive = boolVal
        } else if let intVal = try? container.decode(Int.self, forKey: .isLive) {
            isLive = (intVal != 0)
        } else {
            isLive = nil
        }
    }

    private static func decodeInt(
        from container: KeyedDecodingContainer<CodingKeys>,
        forKey key: CodingKeys
    ) -> Int? {
        if let intVal = try? container.decodeIfPresent(Int.self, forKey: key) {
            return intVal
        }
        if let doubleVal = try? container.decodeIfPresent(Double.self, forKey: key) {
            return Int(doubleVal)
        }
        return nil
    }

    private static func decodeInt64(
        from container: KeyedDecodingContainer<CodingKeys>,
        forKey key: CodingKeys
    ) -> Int64? {
        if let intVal = try? container.decodeIfPresent(Int64.self, forKey: key) {
            return intVal
        }
        if let doubleVal = try? container.decodeIfPresent(Double.self, forKey: key) {
            return Int64(doubleVal)
        }
        return nil
    }
}
