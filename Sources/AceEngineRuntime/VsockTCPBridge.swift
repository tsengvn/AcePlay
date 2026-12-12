import Darwin
import Foundation

public final class VsockTCPBridge: @unchecked Sendable {
    private let connectUpstream: @Sendable () throws -> Int32

    public var localPort: UInt16 {
        0
    }

    public init(connectUpstream: @escaping @Sendable () throws -> Int32) throws {
        self.connectUpstream = connectUpstream
    }

    public func startAccepting() {
        fatalError("unimplemented")
    }

    public func stop() {
        fatalError("unimplemented")
    }
}
