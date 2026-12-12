import AceCore
import Foundation

/// Connects to an external Ace Stream HTTP engine on a user-specified LAN/localhost address.
public final class RemoteEngineProvider: AceEngineProvider, Sendable {
    private let host: String
    private let port: UInt16
    private let transport: HTTPTransport?

    public init(host: String, port: UInt16, transport: HTTPTransport? = nil) {
        self.host = host
        self.port = port
        self.transport = transport
    }

    public func start(onProgress: (@Sendable (EngineBootProgress) -> Void)?) async throws -> URL {
        let validatedHost: String
        do {
            validatedHost = try AceLinkParser.validateRemoteHost(host)
        } catch {
            throw EngineProviderError.invalidRemoteHost(host)
        }

        guard port > 0 else {
            throw EngineProviderError.invalidRemoteHost("\(host):\(port)")
        }

        var components = URLComponents()
        components.scheme = "http"
        if validatedHost.hasPrefix("[") && validatedHost.hasSuffix("]") {
            components.percentEncodedHost = validatedHost
        } else {
            components.host = validatedHost
        }
        components.port = Int(port)
        guard let baseURL = components.url else {
            throw EngineProviderError.invalidRemoteHost(host)
        }

        onProgress?(EngineBootProgress(
            step: "connecting_remote",
            detail: "Checking Ace Stream engine at \(baseURL.absoluteString)"
        ))

        let version: AceEngineVersion
        do {
            version = try await EngineHealthProbe.fetchVersion(baseURL: baseURL, transport: transport)
        } catch let error as EngineProviderError {
            throw error
        } catch {
            throw EngineProviderError.healthCheckFailed(error.localizedDescription)
        }

        onProgress?(EngineBootProgress(
            step: "ready",
            detail: "Connected to remote Ace Stream \(version.version) (\(version.platform))"
        ))
        return baseURL
    }

    public func stop() async {
        // External engine lifecycle is not owned by AcePlay.
    }
}
