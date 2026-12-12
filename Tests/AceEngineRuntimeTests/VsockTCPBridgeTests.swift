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

    @Test("Forwards valid local Host requests without Origin/Sec-Fetch headers to upstream")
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
            "GET /webui/api/service?method=get_version HTTP/1.1\r\nHost: LOCALHOST:\(port)\r\nConnection: close\r\n\r\n",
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

    @Test("Rejects CSRF Host mismatch, any Origin (including null), and Sec-Fetch-* with 403 without touching upstream")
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
            // Sandboxed iframe / data: URL null Origin bypass (P1-1)
            "GET /webui/api/service?method=get_version HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nOrigin: null\r\n\r\n",
            "GET /webui/api/service?method=get_version HTTP/1.1\r\nHost: LOCALHOST:\(port)\r\nOrigin: NULL\r\n\r\n",
            // Browser Fetch Metadata headers (P1-1)
            "GET /ace/getstream?id=abc HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nSec-Fetch-Site: cross-site\r\n\r\n",
            "GET /ace/getstream?id=abc HTTP/1.1\r\nHost: localhost:\(port)\r\nSec-Fetch-Mode: no-cors\r\n\r\n",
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

    // MARK: - Adversarial Trickled Headers, Case-Insensitive CSRF, Concurrency & Idle Teardown (E6, E25, S9)

    private static func sendTrickled(fd: Int32, data: Data, chunkPattern: [Int] = [1, 2, 3, 1, 3, 2], delayUsecs: useconds_t = 2_000) throws {
        var offset = 0
        var patternIndex = 0
        while offset < data.count {
            let chunkLen = min(chunkPattern[patternIndex % chunkPattern.count], data.count - offset)
            let chunk = data.subdata(in: offset..<(offset + chunkLen))
            try RawTCPClient.sendAll(fd: fd, chunk)
            offset += chunkLen
            patternIndex += 1
            if offset < data.count {
                usleep(delayUsecs)
            }
        }
    }

    @Test("Accepts trickled 1-3 byte fragmented HTTP headers and rejects trickled CSRF payloads (E25)")
    func handlesTrickledFragmentedHTTPHeaders() throws {
        let receivedRequests = LockedList<Data>()
        let goldenBody = #"{"result": {"platform": "linux", "version": "3.2.11", "code": 3021100}, "error": null}"#

        let bridge = try VsockTCPBridge {
            let (bridgeEnd, serverEnd) = try RawTCPClient.makeSocketPair()
            let t = Thread {
                defer { _ = Darwin.close(serverEnd) }
                let incoming = RawTCPClient.readAll(fd: serverEnd)
                receivedRequests.append(incoming)
                let resp = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(goldenBody.utf8.count)\r\nConnection: close\r\n\r\n\(goldenBody)"
                try? RawTCPClient.sendAll(fd: serverEnd, Data(resp.utf8))
                _ = Darwin.shutdown(serverEnd, SHUT_WR)
            }
            t.start()
            return bridgeEnd
        }
        bridge.startAccepting()
        defer { bridge.stop() }

        let port = bridge.localPort

        // 1. Trickled GET request (1-3 bytes at a time across separate write/usleep bursts)
        let getRequest = "GET /webui/api/service HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\n"
        do {
            let clientFD = try RawTCPClient.connect(port: port)
            defer { _ = Darwin.close(clientFD) }
            try Self.sendTrickled(fd: clientFD, data: Data(getRequest.utf8))
            _ = Darwin.shutdown(clientFD, SHUT_WR)

            let resp = String(data: RawTCPClient.readAll(fd: clientFD), encoding: .utf8) ?? ""
            #expect(resp.hasPrefix("HTTP/1.1 200 OK"), "Bridge rejected valid trickled GET headers: \(resp)")
            #expect(resp.contains("\"version\": \"3.2.11\""))
        }

        // 2. Trickled POST request spanning header terminator + body bytes
        let postBody = "ACELIVE_PAYLOAD!"
        let postRequest = "POST /ace/getstream?format=json&pid=trickle HTTP/1.1\r\nhost: localhost:\(port)\r\nContent-Type: application/octet-stream\r\nContent-Length: \(postBody.utf8.count)\r\n\r\n\(postBody)"
        do {
            let clientFD = try RawTCPClient.connect(port: port)
            defer { _ = Darwin.close(clientFD) }
            try Self.sendTrickled(fd: clientFD, data: Data(postRequest.utf8))
            _ = Darwin.shutdown(clientFD, SHUT_WR)

            let resp = String(data: RawTCPClient.readAll(fd: clientFD), encoding: .utf8) ?? ""
            #expect(resp.hasPrefix("HTTP/1.1 200 OK"), "Bridge rejected valid trickled POST headers: \(resp)")
        }

        // Verify upstream received both exact requests verbatim
        let recorded = receivedRequests.snapshot()
        #expect(recorded.count == 2)
        #expect(String(data: recorded[0], encoding: .utf8) == getRequest)
        #expect(String(data: recorded[1], encoding: .utf8) == postRequest)

        // 3. Trickled CSRF requests (including Origin: null and Sec-Fetch-*) must still be blocked with 403
        let trickledForbidden = [
            "GET /webui/api/service HTTP/1.1\r\nHost: evil.com:6878\r\n\r\n",
            "GET /webui/api/service HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nORIGIN: https://evil.com\r\n\r\n",
            "GET /webui/api/service HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nOrigin: null\r\n\r\n",
            "GET /webui/api/service HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nSec-Fetch-Site: cross-site\r\n\r\n",
        ]
        for badReq in trickledForbidden {
            let clientFD = try RawTCPClient.connect(port: port)
            defer { _ = Darwin.close(clientFD) }
            try Self.sendTrickled(fd: clientFD, data: Data(badReq.utf8), chunkPattern: [1, 2, 1, 3], delayUsecs: 1_500)
            let resp = String(data: RawTCPClient.readAll(fd: clientFD), encoding: .utf8) ?? ""
            #expect(resp.hasPrefix("HTTP/1.1 403 Forbidden"), "Expected 403 for trickled CSRF request, got: \(resp)")
        }

        #expect(receivedRequests.snapshot().count == 2)
    }

    @Test("Enforces case-insensitive host:/ORIGIN: policy and fails closed on oversized/mixed CSRF headers (E25)")
    func enforcesCaseInsensitiveCSRFAndOversizedHeaders() throws {
        let upstreamCalls = AtomicCounter()
        let bridge = try VsockTCPBridge {
            upstreamCalls.increment()
            let (bridgeEnd, serverEnd) = try RawTCPClient.makeSocketPair()
            let t = Thread {
                defer { _ = Darwin.close(serverEnd) }
                var buf = [UInt8](repeating: 0, count: 4096)
                _ = Darwin.read(serverEnd, &buf, buf.count)
                let ok = Data("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nOK".utf8)
                try? RawTCPClient.sendAll(fd: serverEnd, ok)
                _ = Darwin.shutdown(serverEnd, SHUT_WR)
            }
            t.start()
            return bridgeEnd
        }
        bridge.startAccepting()
        defer { bridge.stop() }

        let port = bridge.localPort

        // Case-insensitive valid host: combinations (no Origin / no Sec-Fetch-*)
        let allowed = [
            "GET /webui/api/service HTTP/1.1\r\nhost: 127.0.0.1:\(port)\r\n\r\n",
            "GET /webui/api/service HTTP/1.1\r\nHOST: LOCALHOST:\(port)\r\n\r\n",
            "GET /webui/api/service HTTP/1.1\r\nHoSt: 127.0.0.1:\(port)\r\n\r\n",
        ]
        for req in allowed {
            let fd = try RawTCPClient.connect(port: port)
            defer { _ = Darwin.close(fd) }
            try RawTCPClient.sendAll(fd: fd, Data(req.utf8))
            let resp = String(data: RawTCPClient.readAll(fd: fd), encoding: .utf8) ?? ""
            #expect(resp.hasPrefix("HTTP/1.1 200 OK"), "Expected 200 for allowed request: \(req), got: \(resp)")
        }
        #expect(upstreamCalls.value() == allowed.count)

        // Case-insensitive blocked combinations + spoofed Host + any Origin (including null) + Sec-Fetch-* + oversized header
        let oversizedPadding = String(repeating: "X-Pad: AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA\r\n", count: 400)
        let blocked = [
            "GET /webui/api/service HTTP/1.1\r\nUser-Agent: no-host\r\n\r\n",
            "GET /webui/api/service HTTP/1.1\r\nhost: evil.com:6878\r\n\r\n",
            "GET /webui/api/service HTTP/1.1\r\nhost: 127.0.0.1:\(port)\r\nORIGIN: https://evil.com\r\n\r\n",
            "GET /webui/api/service HTTP/1.1\r\nHOST: LOCALHOST:\(port)\r\nORIGIN: null\r\n\r\n",
            "GET /webui/api/service HTTP/1.1\r\nHoSt: 127.0.0.1:\(port)\r\noRiGiN: NuLl\r\n\r\n",
            "GET /webui/api/service HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nOrigin: null\r\nORIGIN: https://evil.com\r\n\r\n",
            "GET /webui/api/service HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nsec-fetch-site: cross-site\r\n\r\n",
            "GET /webui/api/service HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nSec-Fetch-Dest: empty\r\n\r\n",
            "GET /webui/api/service HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\(oversizedPadding)\r\n",
        ]
        for req in blocked {
            let fd = try RawTCPClient.connect(port: port)
            defer { _ = Darwin.close(fd) }
            try RawTCPClient.sendAll(fd: fd, Data(req.utf8))
            let resp = String(data: RawTCPClient.readAll(fd: fd), encoding: .utf8) ?? ""
            #expect(resp.hasPrefix("HTTP/1.1 403 Forbidden"), "Expected 403 for blocked request, got: \(resp)")
        }
        // Upstream must not have been invoked for any blocked request
        #expect(upstreamCalls.value() == allowed.count)
    }

    @Test("Handles simultaneous concurrent connections while surviving abrupt mid-stream SIGPIPE closes (E6, S9)")
    func handlesConcurrentConnectionsAndMidStreamSIGPIPE() throws {
        let bridge = try VsockTCPBridge {
            let (bridgeEnd, serverEnd) = try RawTCPClient.makeSocketPair()
            let t = Thread {
                defer { _ = Darwin.close(serverEnd) }
                var reqBuf = [UInt8](repeating: 0, count: 4096)
                let n = Darwin.read(serverEnd, &reqBuf, reqBuf.count)
                guard n > 0 else { return }
                let reqText = String(decoding: reqBuf[0..<n], as: UTF8.self)

                if reqText.contains("/abrupt/") {
                    let hdr = Data("HTTP/1.1 200 OK\r\nContent-Type: video/mp2t\r\n\r\n".utf8)
                    try? RawTCPClient.sendAll(fd: serverEnd, hdr)
                    let chunk = Data(repeating: 0x47, count: 32 * 1024)
                    for _ in 0..<32 {
                        do {
                            try RawTCPClient.sendAll(fd: serverEnd, chunk)
                        } catch {
                            break
                        }
                    }
                } else if let range = reqText.range(of: "/healthy/"),
                          let end = reqText[range.upperBound...].firstIndex(of: " ")
                {
                    let tag = String(reqText[range.upperBound..<end])
                    let body = String(repeating: "TAG[\(tag)]", count: 8192)
                    let resp = "HTTP/1.1 200 OK\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
                    try? RawTCPClient.sendAll(fd: serverEnd, Data(resp.utf8))
                    _ = Darwin.shutdown(serverEnd, SHUT_WR)
                }
            }
            t.start()
            return bridgeEnd
        }
        bridge.startAccepting()
        defer { bridge.stop() }

        let port = bridge.localPort
        let group = DispatchGroup()
        let failures = LockedList<String>()

        // 6 concurrent abrupt-close clients triggering SIGPIPE mid-stream
        for idx in 0..<6 {
            group.enter()
            let t = Thread {
                defer { group.leave() }
                do {
                    let fd = try RawTCPClient.connect(port: port)
                    let req = "GET /abrupt/\(idx) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\n"
                    try RawTCPClient.sendAll(fd: fd, Data(req.utf8))
                    var firstByte: UInt8 = 0
                    let r = Darwin.read(fd, &firstByte, 1)
                    if r != 1 {
                        failures.append("abrupt-\(idx): expected 1 byte, read \(r)")
                    }
                    _ = Darwin.close(fd)
                } catch {
                    failures.append("abrupt-\(idx): \(error)")
                }
            }
            t.start()
        }

        // 6 concurrent healthy clients transferring large tagged payloads simultaneously
        for idx in 0..<6 {
            group.enter()
            let t = Thread {
                defer { group.leave() }
                do {
                    let fd = try RawTCPClient.connect(port: port)
                    defer { _ = Darwin.close(fd) }
                    let tag = "client-\(idx)"
                    let req = "GET /healthy/\(tag) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\n"
                    try RawTCPClient.sendAll(fd: fd, Data(req.utf8))
                    let respData = RawTCPClient.readAll(fd: fd)
                    let expectedBody = String(repeating: "TAG[\(tag)]", count: 8192)
                    let expected = "HTTP/1.1 200 OK\r\nContent-Length: \(expectedBody.utf8.count)\r\nConnection: close\r\n\r\n\(expectedBody)"
                    if String(data: respData, encoding: .utf8) != expected {
                        failures.append("healthy-\(idx): response mismatch (got \(respData.count) bytes, expected \(expected.utf8.count))")
                    }
                } catch {
                    failures.append("healthy-\(idx): \(error)")
                }
            }
            t.start()
        }

        #expect(group.wait(timeout: .now() + .seconds(10)) == .success)
        #expect(failures.snapshot().isEmpty, "Concurrent SIGPIPE/data failures: \(failures.snapshot())")
    }

    @Test("stop() immediately unblocks an idle connected socket even before HTTP headers are sent (S9)")
    func stopImmediatelyUnblocksIdleConnectedSocket() throws {
        let bridge = try VsockTCPBridge {
            throw EngineProviderError.bridgeFailed("should not reach upstream for idle client")
        }
        bridge.startAccepting()

        let port = bridge.localPort
        // Connect and send NOTHING — bridge worker is blocked in readInitialHTTPHeaders() (5s SO_RCVTIMEO)
        let idleClientFD = try RawTCPClient.connect(port: port)
        defer { _ = Darwin.close(idleClientFD) }

        // Give accept loop a moment to register idleClientFD in activeFDs and enter read()
        usleep(50_000)

        let readUnblocked = DispatchSemaphore(value: 0)
        let readerThread = Thread {
            var byte: UInt8 = 0
            _ = Darwin.read(idleClientFD, &byte, 1)
            readUnblocked.signal()
        }
        readerThread.start()

        let t0 = Date()
        bridge.stop()
        let elapsed = Date().timeIntervalSince(t0)

        #expect(elapsed < 1.5, "bridge.stop() stalled on idle pre-header socket: \(elapsed)s")
        #expect(readUnblocked.wait(timeout: .now() + .seconds(2)) == .success)
    }
}

private final class LockedList<Element>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Element] = []

    func append(_ item: Element) {
        lock.lock()
        items.append(item)
        lock.unlock()
    }

    func snapshot() -> [Element] {
        lock.lock()
        let copy = items
        lock.unlock()
        return copy
    }
}
