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
}

public protocol AceEngineProvider: Sendable {
    func start(onProgress: (@Sendable (EngineBootProgress) -> Void)?) async throws -> URL
    func stop() async
}
