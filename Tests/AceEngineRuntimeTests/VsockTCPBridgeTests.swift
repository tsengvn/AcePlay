import AceCore
import AceEngineRuntime
import Darwin
import Foundation
import Testing

private final class AtomicCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }

    func value() -> Int {
        lock.lock()
        let v = count
        lock.unlock()
        return v
    }
}

private enum RawTCPClient {
    static func connect(port: UInt16) throws -> Int32 {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        var one: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 5, tv_usec: 0)
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)

        let res = withUnsafePointer(to: &addr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if res != 0 {
            let err = errno
            _ = Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }
        return fd
    }

    static func sendAll(fd: Int32, _ data: Data) throws {
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            while sent < raw.count {
                let n = Darwin.write(fd, base.advanced(by: sent), raw.count - sent)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                sent += n
            }
        }
    }

    static func readAll(fd: Int32) -> Data {
        var result = Data()
        var buf = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let n = Darwin.read(fd, &buf, buf.count)
            if n < 0 {
                if errno == EINTR { continue }
                break
            }
            if n == 0 {
                break
            }
            result.append(buf, count: n)
        }
        return result
    }

    static func makeSocketPair() throws -> (Int32, Int32) {
        var fds: [Int32] = [-1, -1]
        guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        var one: Int32 = 1
        _ = Darwin.setsockopt(fds[0], SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = Darwin.setsockopt(fds[1], SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        return (fds[0], fds[1])
    }
}

@Suite("VsockTCPBridge Tests")
struct VsockTCPBridgeTests {
    @Test("Binds strictly to distinct ephemeral localhost ports")
    func bindsEphemeralPorts() throws {
        let bridge1 = try VsockTCPBridge {
            throw EngineProviderError.bridgeFailed("unused")
        }
        defer { bridge1.stop() }

        let bridge2 = try VsockTCPBridge {
            throw EngineProviderError.bridgeFailed("unused")
        }
        defer { bridge2.stop() }

        #expect(bridge1.localPort > 0)
        #expect(bridge2.localPort > 0)
        #expect(bridge1.localPort != bridge2.localPort)
    }

    @Test("Forwards valid Host and null Origin requests to upstream")
    func forwardsValidRequests() throws {
        let goldenBody = #"{"result": {"platform": "linux", "version": "3.2.11", "code": 3021100}, "error": null}"#
        let httpResp = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(goldenBody.utf8.count)\r\nConnection: close\r\n\r\n\(goldenBody)"

        let bridge = try VsockTCPBridge {
            let (bridgeEnd, serverEnd) = try RawTCPClient.makeSocketPair()
            let t = Thread {
                defer { _ = Darwin.close(serverEnd) }
                var reqBuf = [UInt8](repeating: 0, count: 4096)
                _ = Darwin.read(serverEnd, &reqBuf, reqBuf.count)
                try? RawTCPClient.sendAll(fd: serverEnd, Data(httpResp.utf8))
                _ = Darwin.shutdown(serverEnd, SHUT_WR)
            }
            t.start()
            return bridgeEnd
        }
        bridge.startAccepting()
        defer { bridge.stop() }

        let port = bridge.localPort
        let validRequests = [
            "GET /webui/api/service?method=get_version HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nConnection: close\r\n\r\n",
            "GET /webui/api/service?method=get_version HTTP/1.1\r\nHost: localhost:\(port)\r\nConnection: close\r\n\r\n",
            "GET /webui/api/service?method=get_version HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nOrigin: null\r\nConnection: close\r\n\r\n",
            "GET /webui/api/service?method=get_version HTTP/1.1\r\nHost: LOCALHOST:\(port)\r\nOrigin: NULL\r\nConnection: close\r\n\r\n",
        ]

        for req in validRequests {
            let clientFD = try RawTCPClient.connect(port: port)
            defer { _ = Darwin.close(clientFD) }
            try RawTCPClient.sendAll(fd: clientFD, Data(req.utf8))
            let respData = RawTCPClient.readAll(fd: clientFD)
            let respText = String(data: respData, encoding: .utf8) ?? ""
            #expect(respText.hasPrefix("HTTP/1.1 200 OK"))
            #expect(respText.contains("\"version\": \"3.2.11\""))
        }
    }

    @Test("Rejects CSRF Host mismatch and non-null Origin with 403 without touching upstream")
    func rejectsCSRFWith403() throws {
        let upstreamCalls = AtomicCounter()
        let bridge = try VsockTCPBridge {
            upstreamCalls.increment()
            let (bridgeEnd, serverEnd) = try RawTCPClient.makeSocketPair()
            _ = Darwin.close(serverEnd)
            return bridgeEnd
        }
        bridge.startAccepting()
        defer { bridge.stop() }

        let port = bridge.localPort
        let forbiddenRequests = [
            // Host mismatch (DNS rebinding)
            "GET /ace/getstream?id=abc HTTP/1.1\r\nHost: evil.example.com:\(port)\r\n\r\n",
            // Wrong port in Host
            "GET /ace/getstream?id=abc HTTP/1.1\r\nHost: 127.0.0.1:6878\r\n\r\n",
            // Missing Host
            "GET /ace/getstream?id=abc HTTP/1.1\r\nUser-Agent: test\r\n\r\n",
            // Duplicate Host headers
            "GET /ace/getstream?id=abc HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nHost: evil.com\r\n\r\n",
            // Browser CSRF Origin
            "GET /ace/getstream?id=abc HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nOrigin: https://evil.com\r\n\r\n",
            // Localhost wrong-origin browser page
            "GET /ace/getstream?id=abc HTTP/1.1\r\nHost: localhost:\(port)\r\nOrigin: http://localhost:3000\r\n\r\n",
        ]

        for req in forbiddenRequests {
            let clientFD = try RawTCPClient.connect(port: port)
            defer { _ = Darwin.close(clientFD) }
            try RawTCPClient.sendAll(fd: clientFD, Data(req.utf8))
            let resp = String(data: RawTCPClient.readAll(fd: clientFD), encoding: .utf8) ?? ""
            #expect(resp.hasPrefix("HTTP/1.1 403 Forbidden"), "Expected 403 for request: \(req), got: \(resp)")
        }

        #expect(upstreamCalls.value() == 0)
    }

    @Test("Survives abrupt client close mid-stream without SIGPIPE crash (E6)")
    func survivesSIGPIPEOnAbruptClientClose() throws {
        let bridge = try VsockTCPBridge {
            let (bridgeEnd, serverEnd) = try RawTCPClient.makeSocketPair()
            let t = Thread {
                defer { _ = Darwin.close(serverEnd) }
                var reqBuf = [UInt8](repeating: 0, count: 4096)
                _ = Darwin.read(serverEnd, &reqBuf, reqBuf.count)
                let header = Data("HTTP/1.1 200 OK\r\nContent-Type: video/mp2t\r\n\r\n".utf8)
                try? RawTCPClient.sendAll(fd: serverEnd, header)
                // Stream 2 MB in 32 KB chunks to guarantee writes hit the closed client socket
                let chunk = Data(repeating: 0x47, count: 32 * 1024)
                for _ in 0..<64 {
                    do {
                        try RawTCPClient.sendAll(fd: serverEnd, chunk)
                    } catch {
                        break
                    }
                }
            }
            t.start()
            return bridgeEnd
        }
        bridge.startAccepting()
        defer { bridge.stop() }

        let port = bridge.localPort
        // Open connection, read 1 byte, and abruptly close mid-stream
        for _ in 0..<3 {
            let clientFD = try RawTCPClient.connect(port: port)
            let req = "GET /ace/r/test/stream HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\n"
            try RawTCPClient.sendAll(fd: clientFD, Data(req.utf8))
            var firstByte: UInt8 = 0
            let n = Darwin.read(clientFD, &firstByte, 1)
            #expect(n == 1)
            _ = Darwin.close(clientFD)
        }

        // Verify bridge is still alive and serving cleanly after repeated SIGPIPE conditions
        let verifyFD = try RawTCPClient.connect(port: port)
        defer { _ = Darwin.close(verifyFD) }
        let req = "GET /ace/r/test/after HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\n"
        try RawTCPClient.sendAll(fd: verifyFD, Data(req.utf8))
        var peekBuf = [UInt8](repeating: 0, count: 15)
        let n = Darwin.read(verifyFD, &peekBuf, peekBuf.count)
        #expect(n > 0)
        #expect(String(bytes: peekBuf.prefix(n), encoding: .utf8)?.hasPrefix("HTTP/1.1 200") == true)
    }

    @Test("Preserves TCP half-close so upstream finishes response after client SHUT_WR (S9)")
    func preservesTCPHalfClose() throws {
        let payload = String(repeating: "ACEPLAY_TS_CHUNK_", count: 2048)
        let expectedResponse = "HTTP/1.1 200 OK\r\nContent-Length: \(payload.utf8.count)\r\nConnection: close\r\n\r\n\(payload)"

        let bridge = try VsockTCPBridge {
            let (bridgeEnd, serverEnd) = try RawTCPClient.makeSocketPair()
            let t = Thread {
                defer { _ = Darwin.close(serverEnd) }
                // Wait until client half-closes (EOF on serverEnd read!) before replying
                let receivedRequest = RawTCPClient.readAll(fd: serverEnd)
                if !receivedRequest.isEmpty {
                    try? RawTCPClient.sendAll(fd: serverEnd, Data(expectedResponse.utf8))
                }
                _ = Darwin.shutdown(serverEnd, SHUT_WR)
            }
            t.start()
            return bridgeEnd
        }
        bridge.startAccepting()
        defer { bridge.stop() }

        let port = bridge.localPort
        let clientFD = try RawTCPClient.connect(port: port)
        defer { _ = Darwin.close(clientFD) }

        let req = "POST /ace/getstream?format=json&pid=halfclose HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nContent-Length: 4\r\n\r\nDATA"
        try RawTCPClient.sendAll(fd: clientFD, Data(req.utf8))
        // Explicitly half-close write side; bridge must forward SHUT_WR to upstream while still pumping response!
        #expect(Darwin.shutdown(clientFD, SHUT_WR) == 0)

        let respData = RawTCPClient.readAll(fd: clientFD)
        let respText = String(data: respData, encoding: .utf8) ?? ""
        #expect(respText == expectedResponse)
    }

    @Test("stop() wakes blocked connections promptly without hanging (S9)")
    func stopWakesBlockedConnectionsPromptly() throws {
        let serverConnected = DispatchSemaphore(value: 0)
        let releaseServer = DispatchSemaphore(value: 0)

        let bridge = try VsockTCPBridge {
            let (bridgeEnd, serverEnd) = try RawTCPClient.makeSocketPair()
            let t = Thread {
                serverConnected.signal()
                _ = releaseServer.wait(timeout: .now() + .seconds(10))
                _ = Darwin.close(serverEnd)
            }
            t.start()
            return bridgeEnd
        }
        bridge.startAccepting()

        let port = bridge.localPort
        let clientFD = try RawTCPClient.connect(port: port)
        defer {
            releaseServer.signal()
            _ = Darwin.close(clientFD)
        }

        let req = "GET /ace/r/stalled HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\n"
        try RawTCPClient.sendAll(fd: clientFD, Data(req.utf8))
        #expect(serverConnected.wait(timeout: .now() + .seconds(3)) == .success)

        let t0 = Date()
        bridge.stop()
        let elapsed = Date().timeIntervalSince(t0)
        #expect(elapsed < 2.5, "bridge.stop() took too long: \(elapsed)s")
    }

    @Test("Returns 502 Bad Gateway when upstream connection fails")
    func returns502OnUpstreamFailure() throws {
        let bridge = try VsockTCPBridge {
            throw EngineProviderError.bridgeFailed("simulated vsock connect failure")
        }
        bridge.startAccepting()
        defer { bridge.stop() }

        let port = bridge.localPort
        let clientFD = try RawTCPClient.connect(port: port)
        defer { _ = Darwin.close(clientFD) }

        let req = "GET /webui/api/service?method=get_version HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\n"
        try RawTCPClient.sendAll(fd: clientFD, Data(req.utf8))
        let resp = String(data: RawTCPClient.readAll(fd: clientFD), encoding: .utf8) ?? ""
        #expect(resp.hasPrefix("HTTP/1.1 502 Bad Gateway"))
    }
}
