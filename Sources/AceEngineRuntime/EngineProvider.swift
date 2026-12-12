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

    /// Probes `/webui/api/service?method=get_version` via `AceCore.AceEngineClient`.
    static func fetchVersion(
        baseURL: URL,
        transport: HTTPTransport?,
        session: URLSession? = nil
    ) async throws -> AceEngineVersion {
        let effectiveTransport: HTTPTransport?
        if let transport {
            effectiveTransport = transport
        } else if let session {
            effectiveTransport = { request in
                let (data, rawResponse) = try await session.data(for: request)
                guard let httpResponse = rawResponse as? HTTPURLResponse else {
                    throw EngineProviderError.healthCheckFailed("non-HTTP response from get_version")
                }
                return (data, httpResponse)
            }
        } else {
            effectiveTransport = nil
        }

        let client = AceEngineClient(baseURL: baseURL, transport: effectiveTransport)
        do {
            return try await client.version()
        } catch let error as EngineProviderError {
            throw error
        } catch {
            throw EngineProviderError.healthCheckFailed(error.localizedDescription)
        }
    }
}
