import AceCore
import Foundation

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
        fatalError("unimplemented")
    }

    public func stop() async {
        fatalError("unimplemented")
    }
}
