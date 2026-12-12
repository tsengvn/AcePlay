import AceCore
import Foundation
import Virtualization

public final class BundledVMEngineProvider: AceEngineProvider, Sendable {
    private let assetsDirectory: URL
    private let memoryMB: Int

    public init(assetsDirectory: URL, memoryMB: Int = 1024) {
        self.assetsDirectory = assetsDirectory
        self.memoryMB = memoryMB
    }

    public static func rosettaStatus() -> RosettaStatus {
        fatalError("unimplemented")
    }

    public static func installRosetta() async throws {
        fatalError("unimplemented")
    }

    public var activePort: UInt16? {
        get async {
            nil
        }
    }

    public func start(onProgress: (@Sendable (EngineBootProgress) -> Void)?) async throws -> URL {
        fatalError("unimplemented")
    }

    public func stop() async {
        fatalError("unimplemented")
    }
}
