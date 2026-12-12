import AceCore
import Foundation

public enum RosettaStatus: Sendable, Equatable {
    case installed
    case notInstalled
    case unsupported
}

public struct EngineBootProgress: Sendable, Equatable {
    public let step: String
    public let detail: String
    public let logTail: String

    public init(step: String, detail: String, logTail: String = "") {
        self.step = step
        self.detail = detail
        self.logTail = logTail
    }
}

public enum EngineProviderError: Error, LocalizedError, Sendable, Equatable {
    case rosettaNotInstalled
    case rosettaUnsupported
    case assetsMissing(String)
    case bootTimeout(logTail: String)
    case healthCheckFailed(String)
    case invalidRemoteHost(String)
    case bridgeFailed(String)

    public var errorDescription: String? {
        switch self {
        case .rosettaNotInstalled:
            return "Rosetta for Linux is not installed. Install Rosetta to run the bundled Ace Stream VM."
        case .rosettaUnsupported:
            return "Rosetta for Linux is not supported on this Mac. Configure a remote Ace Stream engine instead."
        case .assetsMissing(let detail):
            return "Bundled VM assets are missing: \(detail)"
        case .bootTimeout(let logTail):
            let suffix = logTail.isEmpty ? "" : "\n\nRecent VM log:\n\(logTail)"
            return "Timed out waiting for the Ace Stream microVM to become ready.\(suffix)"
        case .healthCheckFailed(let reason):
            return "Ace Stream engine health check failed: \(reason)"
        case .invalidRemoteHost(let host):
            return "Invalid remote Ace Stream host: \(host)"
        case .bridgeFailed(let reason):
            return "Localhost-to-vsock bridge failed: \(reason)"
        }
    }
}

public protocol AceEngineProvider: Sendable {
    func start(onProgress: (@Sendable (EngineBootProgress) -> Void)?) async throws -> URL
    func stop() async
}

// MARK: - Internal Engine Health Probe Helpers

internal enum EngineHealthProbe {
    /// Ephemeral URLSession bypassing all system/VPN HTTP proxies so localhost traffic is never intercepted (F8).
    static func makeDirectEphemeralSession(timeoutSeconds: TimeInterval = 5.0) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.timeoutIntervalForRequest = timeoutSeconds
        config.timeoutIntervalForResource = timeoutSeconds * 2
        return URLSession(configuration: config)
    }

    /// Parses the Ace Stream `get_version` JSON response envelope (`result` or `response`).
    /// Rejects non-null `"error"` fields and verifies a version string is present.
    static func parseVersionResponse(_ data: Data) throws -> AceEngineVersion {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw EngineProviderError.healthCheckFailed("get_version returned invalid JSON")
        }

        if let errorObj = object["error"], !(errorObj is NSNull) {
            throw EngineProviderError.healthCheckFailed("engine reported error: \(errorObj)")
        }

        guard let payload = (object["result"] as? [String: Any]) ?? (object["response"] as? [String: Any]) else {
            throw EngineProviderError.healthCheckFailed("get_version missing result/response payload")
        }

        guard let version = payload["version"] as? String, !version.isEmpty else {
            throw EngineProviderError.healthCheckFailed("get_version missing version string")
        }

        let platform = (payload["platform"] as? String) ?? "unknown"
        let code: Int
        if let intCode = payload["code"] as? Int {
            code = intCode
        } else if let strCode = payload["code"] as? String, let parsed = Int(strCode) {
            code = parsed
        } else {
            code = 0
        }

        return AceEngineVersion(version: version, platform: platform, code: code)
    }

    static func fetchVersion(
        baseURL: URL,
        transport: HTTPTransport?,
        session: URLSession? = nil
    ) async throws -> AceEngineVersion {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw EngineProviderError.healthCheckFailed("invalid base URL: \(baseURL.absoluteString)")
        }
        components.path = "/webui/api/service"
        components.query = "method=get_version"
        guard let url = components.url else {
            throw EngineProviderError.healthCheckFailed("failed to construct get_version URL")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 5.0
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let data: Data
        let response: HTTPURLResponse
        if let transport {
            (data, response) = try await transport(request)
        } else {
            let activeSession = session ?? makeDirectEphemeralSession(timeoutSeconds: 5.0)
            defer {
                if session == nil {
                    activeSession.invalidateAndCancel()
                }
            }
            let (rawData, rawResponse) = try await activeSession.data(for: request)
            guard let httpResponse = rawResponse as? HTTPURLResponse else {
                throw EngineProviderError.healthCheckFailed("non-HTTP response from get_version")
            }
            data = rawData
            response = httpResponse
        }

        guard response.statusCode == 200 else {
            let preview = String(data: data.prefix(256), encoding: .utf8) ?? ""
            throw EngineProviderError.healthCheckFailed("HTTP \(response.statusCode): \(preview)")
        }

        return try parseVersionResponse(data)
    }
}
