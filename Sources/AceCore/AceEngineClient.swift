import Foundation

public final class AceEngineClient: Sendable {
    private let baseURL: URL
    private let transport: HTTPTransport?

    public init(baseURL: URL, transport: HTTPTransport? = nil) {
        self.baseURL = baseURL
        self.transport = transport
    }

    public func version() async throws -> AceEngineVersion {
        fatalError("unimplemented")
    }

    public func startStream(source: AceStreamSource, pid: String) async throws -> AceStreamSession {
        fatalError("unimplemented")
    }

    public func startStream(transportFileData: Data, filename: String, pid: String) async throws -> AceStreamSession {
        fatalError("unimplemented")
    }

    public func fetchStats(statURL: URL) async throws -> AceStreamStats {
        fatalError("unimplemented")
    }

    public func stopStream(commandURL: URL) async {
        fatalError("unimplemented")
    }

    public static func rebase(_ url: URL, onto baseURL: URL) -> URL? {
        fatalError("unimplemented")
    }
}
