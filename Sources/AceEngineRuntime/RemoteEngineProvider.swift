import AceCore
import Darwin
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
        let validatedHost = try Self.validateHost(host)
        guard port > 0 else {
            throw EngineProviderError.invalidRemoteHost("\(host):\(port)")
        }

        var components = URLComponents()
        components.scheme = "http"
        if validatedHost.contains(":") {
            components.percentEncodedHost = "[\(validatedHost)]"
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

    /// Strict hostname / IPv4 / IPv6 validator preventing URL injection (E27).
    internal static func validateHost(_ rawHost: String) throws -> String {
        let trimmed = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 253 else {
            throw EngineProviderError.invalidRemoteHost(rawHost)
        }

        // Reject characters that could inject credentials, paths, queries, fragments, or control sequences.
        for scalar in trimmed.unicodeScalars {
            if scalar.value < 0x21 || scalar.value > 0x7E {
                throw EngineProviderError.invalidRemoteHost(rawHost)
            }
            if "@/?#\\;%".unicodeScalars.contains(scalar) {
                throw EngineProviderError.invalidRemoteHost(rawHost)
            }
        }

        // Handle bracketed IPv6 like "[::1]"
        if trimmed.hasPrefix("[") || trimmed.hasSuffix("]") {
            guard trimmed.hasPrefix("[") && trimmed.hasSuffix("]") else {
                throw EngineProviderError.invalidRemoteHost(rawHost)
            }
            let inner = String(trimmed.dropFirst().dropLast())
            guard isValidIPv6(inner) else {
                throw EngineProviderError.invalidRemoteHost(rawHost)
            }
            return inner
        }

        // Unbracketed IPv6 (contains ':')
        if trimmed.contains(":") {
            guard isValidIPv6(trimmed) else {
                throw EngineProviderError.invalidRemoteHost(rawHost)
            }
            return trimmed
        }

        // IPv4 literal
        if isValidIPv4(trimmed) {
            return trimmed
        }

        // Strict RFC-1123 DNS hostname (no trailing/leading dots or empty labels; cannot be all-numeric)
        let labels = trimmed.split(separator: ".", omittingEmptySubsequences: false)
        guard !labels.isEmpty else {
            throw EngineProviderError.invalidRemoteHost(rawHost)
        }
        var allNumeric = true
        for label in labels {
            guard !label.isEmpty, label.count <= 63 else {
                throw EngineProviderError.invalidRemoteHost(rawHost)
            }
            guard let first = label.first, let last = label.last,
                  first.isASCII && (first.isLetter || first.isNumber),
                  last.isASCII && (last.isLetter || last.isNumber) else {
                throw EngineProviderError.invalidRemoteHost(rawHost)
            }
            for ch in label {
                guard ch.isASCII && (ch.isLetter || ch.isNumber || ch == "-") else {
                    throw EngineProviderError.invalidRemoteHost(rawHost)
                }
                if !ch.isNumber {
                    allNumeric = false
                }
            }
        }
        if allNumeric {
            // Looks like a malformed IPv4 (e.g. "12345" or "999.999.999.999")
            throw EngineProviderError.invalidRemoteHost(rawHost)
        }

        return trimmed
    }

    private static func isValidIPv4(_ str: String) -> Bool {
        var addr = in_addr()
        return str.withCString { cstr in
            Darwin.inet_pton(AF_INET, cstr, &addr) == 1
        }
    }

    private static func isValidIPv6(_ str: String) -> Bool {
        var addr = in6_addr()
        return str.withCString { cstr in
            Darwin.inet_pton(AF_INET6, cstr, &addr) == 1
        }
    }
}
