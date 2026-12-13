import AceCore
@testable import AceEngineRuntime
import Darwin
import Foundation
import Testing

private struct MockHTTPRequest: Sendable {
    let method: String
    let target: String
    let headers: [String: String]
}

private struct MockHTTPResponse: Sendable {
    let status: Int
    let reason: String
    let headers: [(String, String)]
    let body: Data
}

private final class MockUpstreamHTTPServer: @unchecked Sendable {
    private let listenFD: Int32
    let port: UInt16
    private let handler: @Sendable (MockHTTPRequest) -> MockHTTPResponse
    private let lock = NSLock()
    private var stopped = false
    private var requests: [MockHTTPRequest] = []
    private var acceptThread: Thread?

    init(handler: @escaping @Sendable (MockHTTPRequest) -> MockHTTPResponse) throws {
        self.handler = handler
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        var one: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)

        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0, Darwin.listen(fd, 16) == 0 else {
            let err = errno
            _ = Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }

        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &len)
            }
        }

        self.listenFD = fd
        self.port = UInt16(bigEndian: bound.sin_port)

        let thread = Thread { [weak self] in
            self?.serve()
        }
        self.acceptThread = thread
        thread.start()
    }

    var receivedRequests: [MockHTTPRequest] {
        lock.withLock { requests }
    }

    func stop() {
        lock.withLock {
            if stopped { return }
            stopped = true
            _ = Darwin.shutdown(listenFD, SHUT_RDWR)
            _ = Darwin.close(listenFD)
        }
    }

    deinit {
        stop()
    }

    private func serve() {
        while !lock.withLock({ stopped }) {
            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(listenFD, $0, &clientLen)
                }
            }
            if clientFD < 0 {
                if errno == EINTR { continue }
                break
            }
            var one: Int32 = 1
            _ = Darwin.setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            DispatchQueue.global().async { [weak self] in
                self?.handle(fd: clientFD)
            }
        }
    }

    private func handle(fd: Int32) {
        defer {
            _ = Darwin.shutdown(fd, SHUT_RDWR)
            _ = Darwin.close(fd)
        }
        var tv = timeval(tv_sec: 15, tv_usec: 0)
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var data = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        let terminator = Data("\r\n\r\n".utf8)
        while data.count < 16384 {
            let n = Darwin.read(fd, &buf, buf.count)
            if n < 0 {
                if errno == EINTR { continue }
                break
            }
            if n == 0 { break }
            data.append(buf, count: n)
            if data.range(of: terminator) != nil { break }
        }
        guard let text = String(data: data, encoding: .utf8) else { return }
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n")
        guard let first = lines.first else { return }
        let parts = first.split(separator: " ")
        guard parts.count >= 2 else { return }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[name] = val
        }

        let req = MockHTTPRequest(method: String(parts[0]), target: String(parts[1]), headers: headers)
        lock.withLock { requests.append(req) }

        let resp = handler(req)
        var raw = "HTTP/1.1 \(resp.status) \(resp.reason)\r\n"
        for (k, v) in resp.headers {
            raw += "\(k): \(v)\r\n"
        }
        if !resp.headers.contains(where: { $0.0.lowercased() == "content-length" }) {
            raw += "Content-Length: \(resp.body.count)\r\n"
        }
        raw += "Connection: close\r\n\r\n"
        var out = Data(raw.utf8)
        out.append(resp.body)

        out.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var sent = 0
            while sent < rawBuf.count {
                let n = Darwin.write(fd, base.advanced(by: sent), rawBuf.count - sent)
                if n < 0 {
                    if errno == EINTR { continue }
                    break
                }
                if n == 0 { break }
                sent += n
            }
        }
    }
}

private enum RawProxyHTTPClient {
    struct RawResponse: Sendable {
        let statusCode: Int
        let headers: [String: String]
        let body: Data
    }

    static func send(port: UInt16, rawRequest: String) async throws -> RawResponse {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    continuation.resume(returning: try sendSync(port: port, rawRequest: rawRequest))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private static func sendSync(port: UInt16, rawRequest: String) throws -> RawResponse {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { _ = Darwin.close(fd) }

        var one: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 15, tv_usec: 0)
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)

        let res = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard res == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }

        let reqData = Data(rawRequest.utf8)
        reqData.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var sent = 0
            while sent < rawBuf.count {
                let n = Darwin.write(fd, base.advanced(by: sent), rawBuf.count - sent)
                if n < 0 {
                    if errno == EINTR { continue }
                    break
                }
                if n == 0 { break }
                sent += n
            }
        }

        var responseData = Data()
        var buf = [UInt8](repeating: 0, count: 16384)
        while true {
            let n = Darwin.read(fd, &buf, buf.count)
            if n < 0 {
                if errno == EINTR { continue }
                break
            }
            if n == 0 { break }
            responseData.append(buf, count: n)
        }

        let sep = Data("\r\n\r\n".utf8)
        guard let splitRange = responseData.range(of: sep) else {
            return RawResponse(statusCode: 0, headers: [:], body: responseData)
        }
        let headerData = responseData.subdata(in: responseData.startIndex..<splitRange.lowerBound)
        let body = responseData.subdata(in: splitRange.upperBound..<responseData.endIndex)
        let headerText = String(data: headerData, encoding: .utf8) ?? ""
        let lines = headerText.split(separator: "\r\n", omittingEmptySubsequences: false)
        let statusLine = lines.first.map(String.init) ?? ""
        let statusParts = statusLine.split(separator: " ")
        let statusCode = statusParts.count >= 2 ? (Int(statusParts[1]) ?? 0) : 0

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[name] = val
        }
        return RawResponse(statusCode: statusCode, headers: headers, body: body)
    }
}

@Suite("AirPlayLANProxy Tests", .serialized)
struct AirPlayLANProxyTests {
    @Test("Rejects wrong tokens (403), path traversal (400), non-whitelisted paths (404), and disallowed methods (405) without hitting upstream")
    func rejectsUnauthorizedAndTraversalRequests() async throws {
        let upstream = try MockUpstreamHTTPServer { _ in
            MockHTTPResponse(status: 200, reason: "OK", headers: [], body: Data("secret".utf8))
        }
        defer { upstream.stop() }

        let token = "0123456789abcdef0123456789abcdef"
        let proxy = try AirPlayLANProxy(
            engineBaseURL: URL(string: "http://127.0.0.1:\(upstream.port)")!,
            token: token,
            lanIPOverride: "192.168.1.50"
        )
        proxy.start()
        defer { proxy.stop() }

        for badTokenTarget in [
            "/deadbeefdeadbeefdeadbeefdeadbeef/ace/r/abc/def.m3u8",
            "/\(token.dropLast())/ace/r/abc/def.m3u8",
            "/",
        ] {
            let res = try await RawProxyHTTPClient.send(
                port: proxy.port,
                rawRequest: "GET \(badTokenTarget) HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"
            )
            #expect(res.statusCode == 403, "Expected 403 for \(badTokenTarget)")
        }

        let traversalTargets = [
            "/\(token)/ace/m/../../webui/api/service",
            "/\(token)/ace/m/%2e%2e/%2e%2e/webui/api/service",
            "/\(token)/ace/m/%2E%2E/webui/api/service",
            "/\(token)/ace/m/..\\webui/api/service",
            "/\(token)/ace/m/%5c..%5cwebui/api/service",
            "/\(token)/ace/m/%5C..%5Cwebui/api/service",
            "/\(token)/ace/m/%2f..%2fwebui/api/service",
            "/\(token)/ace/m/./index.m3u8",
            "/\(token)//ace/m/index.m3u8",
            "/\(token)/ace/m//index.m3u8",
            "/../webui/api/service",
            "/\(token)/ace/m/index\u{0007}.m3u8",
            "/\(token)/ace/m/index\u{007f}.m3u8",
        ]
        for target in traversalTargets {
            let res = try await RawProxyHTTPClient.send(
                port: proxy.port,
                rawRequest: "GET \(target) HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"
            )
            #expect(res.statusCode == 400, "Expected 400 for traversal target \(target)")
        }

        let disallowedPaths = [
            "/\(token)/webui/api/service?method=get_version",
            "/\(token)/ace/stat/hash1/sid1",
            "/\(token)/ace/cmd/hash1/sid1?method=stop",
            "/\(token)/ace/getstream?id=abc",
            "/\(token)/ace/manifest.m3u8/extra",
        ]
        for path in disallowedPaths {
            let res = try await RawProxyHTTPClient.send(
                port: proxy.port,
                rawRequest: "GET \(path) HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"
            )
            #expect(res.statusCode == 404, "Expected 404 for disallowed path \(path)")
        }

        for method in ["POST", "PUT", "DELETE", "OPTIONS"] {
            let res = try await RawProxyHTTPClient.send(
                port: proxy.port,
                rawRequest: "\(method) /\(token)/ace/manifest.m3u8 HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"
            )
            #expect(res.statusCode == 405, "Expected 405 for method \(method)")
            #expect(res.headers["allow"] == "GET, HEAD")
        }

        #expect(upstream.receivedRequests.isEmpty)
    }

    @Test("proxyURL builds tokenized LAN URLs for whitelisted paths and rejects disallowed paths or invalid engine URLs")
    func proxyURLWhitelistAndInitValidation() throws {
        #expect(throws: AirPlayLANProxyError.invalidEngineURL) {
            _ = try AirPlayLANProxy(engineBaseURL: URL(string: "file:///tmp")!, lanIPOverride: "192.168.1.50")
        }

        let token = "fedcba9876543210fedcba9876543210"
        let proxy = try AirPlayLANProxy(
            engineBaseURL: URL(string: "http://127.0.0.1:50081")!,
            token: token,
            lanIPOverride: "192.168.1.50"
        )
        defer { proxy.stop() }

        let allowed: [(String, String)] = [
            (
                "http://127.0.0.1:50081/ace/manifest.m3u8?infohash=abc&transcode_audio=1",
                "http://192.168.1.50:\(proxy.port)/\(token)/ace/manifest.m3u8?infohash=abc&transcode_audio=1"
            ),
            (
                "http://127.0.0.1:50081/ace/r/abc/def.m3u8",
                "http://192.168.1.50:\(proxy.port)/\(token)/ace/r/abc/def.m3u8"
            ),
            (
                "http://127.0.0.1:50081/ace/m/abc/index.m3u8",
                "http://192.168.1.50:\(proxy.port)/\(token)/ace/m/abc/index.m3u8"
            ),
            (
                "http://127.0.0.1:50081/ace/c/abc/0.ts",
                "http://192.168.1.50:\(proxy.port)/\(token)/ace/c/abc/0.ts"
            ),
            (
                "http://127.0.0.1:50081/hls/m/abc/sess/0/index.m3u8",
                "http://192.168.1.50:\(proxy.port)/\(token)/hls/m/abc/sess/0/index.m3u8"
            ),
        ]
        for (input, expected) in allowed {
            let built = try #require(proxy.proxyURL(for: URL(string: input)!))
            #expect(built.absoluteString == expected)
        }

        for blocked in [
            "http://127.0.0.1:50081/webui/api/service?method=get_version",
            "http://127.0.0.1:50081/ace/stat/abc/def",
            "http://127.0.0.1:50081/ace/cmd/abc/def?method=stop",
            "http://127.0.0.1:50081/ace/getstream?id=abc",
        ] {
            #expect(proxy.proxyURL(for: URL(string: blocked)!) == nil)
        }
    }

    @Test("Translates HEAD to upstream GET across playlists, redirects, and binary segments without returning body bytes")
    func translatesHeadToUpstreamGet() async throws {
        let binaryPayload = Data(repeating: 0x47, count: 128 * 1024)
        let upstream = try MockUpstreamHTTPServer { req in
            if req.method == "HEAD" {
                return MockHTTPResponse(status: 501, reason: "Not Implemented", headers: [], body: Data())
            }
            if req.target.hasPrefix("/ace/r/") {
                return MockHTTPResponse(
                    status: 302,
                    reason: "Found",
                    headers: [("Location", "http://127.0.0.1:6878/ace/m/abc/index.m3u8")],
                    body: Data("Redirecting".utf8)
                )
            }
            if req.target.hasSuffix(".m3u8") {
                let m3u8 = "#EXTM3U\n#EXTINF:4.0,\n/ace/c/abc/seg0.ts\n"
                return MockHTTPResponse(
                    status: 200,
                    reason: "OK",
                    headers: [("Content-Type", "application/vnd.apple.mpegurl")],
                    body: Data(m3u8.utf8)
                )
            }
            return MockHTTPResponse(
                status: 200,
                reason: "OK",
                headers: [("Content-Type", "video/mp2t"), ("Accept-Ranges", "bytes")],
                body: binaryPayload
            )
        }
        defer { upstream.stop() }

        let token = "abcdef0123456789abcdef0123456789"
        let proxy = try AirPlayLANProxy(
            engineBaseURL: URL(string: "http://127.0.0.1:\(upstream.port)")!,
            token: token,
            lanIPOverride: "192.168.1.50"
        )
        proxy.start()
        defer { proxy.stop() }

        let headRedirect = try await RawProxyHTTPClient.send(
            port: proxy.port,
            rawRequest: "HEAD /\(token)/ace/r/abc/sid.m3u8 HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"
        )
        #expect(headRedirect.statusCode == 302)
        #expect(headRedirect.body.isEmpty)
        #expect(headRedirect.headers["location"] == "http://127.0.0.1:\(proxy.port)/\(token)/ace/m/abc/index.m3u8")

        let headPlaylist = try await RawProxyHTTPClient.send(
            port: proxy.port,
            rawRequest: "HEAD /\(token)/ace/m/abc/index.m3u8 HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"
        )
        #expect(headPlaylist.statusCode == 200)
        #expect(headPlaylist.body.isEmpty)
        let expectedRewritten = "#EXTM3U\n#EXTINF:4.0,\nhttp://127.0.0.1:\(proxy.port)/\(token)/ace/c/abc/seg0.ts\n"
        #expect(headPlaylist.headers["content-length"] == "\(expectedRewritten.utf8.count)")

        let headSegment = try await RawProxyHTTPClient.send(
            port: proxy.port,
            rawRequest: "HEAD /\(token)/ace/c/abc/seg0.ts HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"
        )
        #expect(headSegment.statusCode == 200)
        #expect(headSegment.body.isEmpty)
        #expect(headSegment.headers["content-length"] == "\(binaryPayload.count)")

        let requests = upstream.receivedRequests
        #expect(requests.count == 3)
        #expect(requests.allSatisfy { $0.method == "GET" })
        #expect(requests.allSatisfy { $0.headers["host"] == "127.0.0.1:\(upstream.port)" })
        #expect(requests.allSatisfy { $0.headers["accept-encoding"] == "identity" })
    }

    @Test("Rewrites 301/302/307 Location headers and .m3u8 plain and #EXT-X-* URI attributes across local and remote hosts")
    func rewritesRedirectLocationAndM3U8URIs() async throws {
        let upstream = try MockUpstreamHTTPServer { req in
            if req.target == "/ace/r/hash1/sid1.m3u8" {
                return MockHTTPResponse(
                    status: 302,
                    reason: "Found",
                    headers: [("Location", "http://127.0.0.1:6878/ace/m/hash1/index.m3u8?s=1")],
                    body: Data("Redirecting".utf8)
                )
            }
            if req.target == "/ace/r/hash1/rootrel.m3u8" {
                return MockHTTPResponse(
                    status: 307,
                    reason: "Temporary Redirect",
                    headers: [("Location", "/hls/m/hash1/sess/0/index.m3u8?v=2")],
                    body: Data()
                )
            }
            if req.target == "/ace/m/hash1/missing.m3u8" {
                return MockHTTPResponse(status: 404, reason: "Not Found", headers: [], body: Data("missing".utf8))
            }
            let playlist = """
            #EXTM3U
            #EXT-X-VERSION:3
            #EXT-X-KEY:METHOD=AES-128,URI="http://127.0.0.1:6878/ace/c/hash1/key.bin?k=1"
            #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="English",URI="/hls/m/hash1/audio.m3u8"
            #EXTINF:4.0,
            http://localhost:6878/ace/c/hash1/0.ts
            #EXTINF:4.0,
            /ace/c/hash1/1.ts
            #EXTINF:4.0,
            seg2.ts
            """
            return MockHTTPResponse(
                status: 200,
                reason: "OK",
                headers: [("Content-Type", "application/vnd.apple.mpegurl")],
                body: Data(playlist.utf8)
            )
        }
        defer { upstream.stop() }

        let token = "11112222333344445555666677778888"
        let proxy = try AirPlayLANProxy(
            engineBaseURL: URL(string: "http://127.0.0.1:\(upstream.port)")!,
            token: token,
            lanIPOverride: "192.168.1.50"
        )
        proxy.start()
        defer { proxy.stop() }

        let redirectRes = try await RawProxyHTTPClient.send(
            port: proxy.port,
            rawRequest: "GET /\(token)/ace/r/hash1/sid1.m3u8 HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"
        )
        #expect(redirectRes.statusCode == 302)
        #expect(redirectRes.headers["location"] == "http://127.0.0.1:\(proxy.port)/\(token)/ace/m/hash1/index.m3u8?s=1")

        let rootRelRedirect = try await RawProxyHTTPClient.send(
            port: proxy.port,
            rawRequest: "GET /\(token)/ace/r/hash1/rootrel.m3u8 HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"
        )
        #expect(rootRelRedirect.statusCode == 307)
        #expect(rootRelRedirect.headers["location"] == "http://127.0.0.1:\(proxy.port)/\(token)/hls/m/hash1/sess/0/index.m3u8?v=2")

        let manifestRes = try await RawProxyHTTPClient.send(
            port: proxy.port,
            rawRequest: "GET /\(token)/ace/manifest.m3u8?infohash=hash1&transcode_audio=1 HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"
        )
        #expect(manifestRes.statusCode == 200)
        #expect(upstream.receivedRequests.last?.target == "/ace/manifest.m3u8?infohash=hash1&transcode_audio=1")

        let playlistRes = try await RawProxyHTTPClient.send(
            port: proxy.port,
            rawRequest: "GET /\(token)/ace/m/hash1/index.m3u8 HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"
        )
        #expect(playlistRes.statusCode == 200)
        let bodyText = try #require(String(data: playlistRes.body, encoding: .utf8))
        #expect(playlistRes.headers["content-length"] == "\(playlistRes.body.count)")
        #expect(bodyText.contains("URI=\"http://127.0.0.1:\(proxy.port)/\(token)/ace/c/hash1/key.bin?k=1\""))
        #expect(bodyText.contains("URI=\"http://127.0.0.1:\(proxy.port)/\(token)/hls/m/hash1/audio.m3u8\""))
        #expect(bodyText.contains("\nhttp://127.0.0.1:\(proxy.port)/\(token)/ace/c/hash1/0.ts\n"))
        #expect(bodyText.contains("\nhttp://127.0.0.1:\(proxy.port)/\(token)/ace/c/hash1/1.ts\n"))
        #expect(bodyText.contains("\nseg2.ts"))

        let missingRes = try await RawProxyHTTPClient.send(
            port: proxy.port,
            rawRequest: "GET /\(token)/ace/m/hash1/missing.m3u8 HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"
        )
        #expect(missingRes.statusCode == 404)

        let remotePlaylist = "#EXTM3U\r\n#EXT-X-MAP:URI=\"http://192.168.1.40:6878/hls/c/h/init.mp4\"\r\nhttp://192.168.1.40:6878/hls/c/h/0.m4s?t=1\r\nhttps://cdn.example.com/ace/c/external.ts\r\nhttp://127.0.0.1:9999/ace/c/wrongport.ts\r\nhttp://192.168.1.40:6878/webui/api/service\r\n"
        let rewrittenRemote = AirPlayLANProxy.rewriteM3U8Playlist(
            remotePlaylist,
            advertisedIP: "192.168.1.99",
            proxyPort: 54321,
            token: token,
            engineHost: "192.168.1.40",
            enginePort: 6878
        )
        #expect(rewrittenRemote.contains("\r\n"))
        #expect(rewrittenRemote.contains("URI=\"http://192.168.1.99:54321/\(token)/hls/c/h/init.mp4\""))
        #expect(rewrittenRemote.contains("\r\nhttp://192.168.1.99:54321/\(token)/hls/c/h/0.m4s?t=1\r\n"))
        #expect(rewrittenRemote.contains("https://cdn.example.com/ace/c/external.ts"))
        #expect(rewrittenRemote.contains("http://127.0.0.1:9999/ace/c/wrongport.ts"))
        #expect(rewrittenRemote.contains("http://192.168.1.40:6878/webui/api/service"))

        let rewrittenLocation = AirPlayLANProxy.rewriteURI(
            "http://192.168.1.40:6878/ace/m/hash/index.m3u8?sid=7",
            advertisedIP: "192.168.1.99",
            proxyPort: 54321,
            token: token,
            engineHost: "192.168.1.40",
            enginePort: 6878
        )
        #expect(rewrittenLocation == "http://192.168.1.99:54321/\(token)/ace/m/hash/index.m3u8?sid=7")
    }

    @Test("Streams multi-chunk binary .ts segments and forwards Range / 206 Partial Content")
    func streamsBinarySegmentsAndRange206() async throws {
        // 192 KB deterministic pattern (3x 64 KB chunks)
        let fullSegment = Data((0..<(192 * 1024)).map { UInt8($0 & 0xFF) })

        let upstream = try MockUpstreamHTTPServer { req in
            if let range = req.headers["range"], range == "bytes=0-65535" {
                let slice = fullSegment.subdata(in: 0..<65536)
                return MockHTTPResponse(
                    status: 206,
                    reason: "Partial Content",
                    headers: [
                        ("Content-Type", "video/mp2t"),
                        ("Accept-Ranges", "bytes"),
                        ("Content-Range", "bytes 0-65535/\(fullSegment.count)"),
                        ("Content-Length", "\(slice.count)"),
                    ],
                    body: slice
                )
            }
            return MockHTTPResponse(
                status: 200,
                reason: "OK",
                headers: [
                    ("Content-Type", "video/mp2t"),
                    ("Accept-Ranges", "bytes"),
                    ("Content-Length", "\(fullSegment.count)"),
                ],
                body: fullSegment
            )
        }
        defer { upstream.stop() }

        let token = "99998888777766665555444433332222"
        let proxy = try AirPlayLANProxy(
            engineBaseURL: URL(string: "http://127.0.0.1:\(upstream.port)")!,
            token: token,
            lanIPOverride: "192.168.1.50"
        )
        proxy.start()
        defer { proxy.stop() }

        let fullRes = try await RawProxyHTTPClient.send(
            port: proxy.port,
            rawRequest: "GET /\(token)/ace/c/hash/seg0.ts HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"
        )
        #expect(fullRes.statusCode == 200)
        #expect(fullRes.body == fullSegment)

        let rangeRes = try await RawProxyHTTPClient.send(
            port: proxy.port,
            rawRequest: "GET /\(token)/ace/c/hash/seg0.ts HTTP/1.1\r\nHost: 127.0.0.1\r\nRange: bytes=0-65535\r\n\r\n"
        )
        #expect(rangeRes.statusCode == 206)
        #expect(rangeRes.headers["content-range"] == "bytes 0-65535/\(fullSegment.count)")
        #expect(rangeRes.headers["accept-ranges"] == "bytes")
        #expect(rangeRes.body == fullSegment.subdata(in: 0..<65536))
    }

    @Test("LAN IPv4 selection excludes bridge100, utun, awdl, loopback, and 169.254.* link-local addresses")
    func selectsValidPhysicalLANIPv4() {
        let upRunning = UInt32(IFF_UP | IFF_RUNNING)
        let loopbackFlags = upRunning | UInt32(IFF_LOOPBACK)

        let candidates: [NetworkInterfaceCandidate] = [
            NetworkInterfaceCandidate(name: "lo0", ipv4: "127.0.0.1", flags: loopbackFlags),
            NetworkInterfaceCandidate(name: "bridge100", ipv4: "192.168.64.1", flags: upRunning),
            NetworkInterfaceCandidate(name: "utun3", ipv4: "100.64.0.10", flags: upRunning),
            NetworkInterfaceCandidate(name: "awdl0", ipv4: "169.254.10.2", flags: upRunning),
            NetworkInterfaceCandidate(name: "llw0", ipv4: "169.254.20.2", flags: upRunning),
            NetworkInterfaceCandidate(name: "en0", ipv4: "169.254.55.1", flags: upRunning),
            NetworkInterfaceCandidate(name: "en5", ipv4: "192.168.1.77", flags: upRunning),
            NetworkInterfaceCandidate(name: "en7", ipv4: "10.0.0.12", flags: upRunning),
        ]

        // UDP route matches en7 (USB-C Ethernet) -> prefers en7
        #expect(AirPlayLANProxy.selectLANIPv4(udpRouteIP: "10.0.0.12", candidates: candidates) == "10.0.0.12")

        // Full-tunnel VPN UDP route on utun3 -> ignores utun3/bridge100/169.254.* and falls back to en5
        #expect(AirPlayLANProxy.selectLANIPv4(udpRouteIP: "100.64.0.10", candidates: candidates) == "192.168.1.77")

        let onlyExcluded = [
            NetworkInterfaceCandidate(name: "lo0", ipv4: "127.0.0.1", flags: loopbackFlags),
            NetworkInterfaceCandidate(name: "bridge100", ipv4: "192.168.64.1", flags: upRunning),
            NetworkInterfaceCandidate(name: "en0", ipv4: "169.254.1.2", flags: upRunning),
            NetworkInterfaceCandidate(name: "en0", ipv4: "127.0.0.2", flags: upRunning),
            NetworkInterfaceCandidate(name: "en0", ipv4: "0.0.0.0", flags: upRunning),
            NetworkInterfaceCandidate(name: "enX", ipv4: "192.168.1.9", flags: upRunning),
            NetworkInterfaceCandidate(name: "en", ipv4: "192.168.1.8", flags: upRunning),
            NetworkInterfaceCandidate(name: "en1", ipv4: "192.168.1.5", flags: UInt32(IFF_UP)),
        ]
        #expect(AirPlayLANProxy.selectLANIPv4(udpRouteIP: "192.168.64.1", candidates: onlyExcluded) == nil)

        let rfc1918Candidates = [
            NetworkInterfaceCandidate(name: "en0", ipv4: "172.32.0.1", flags: upRunning),
            NetworkInterfaceCandidate(name: "en1", ipv4: "172.15.0.1", flags: upRunning),
            NetworkInterfaceCandidate(name: "en10", ipv4: "172.16.4.2", flags: upRunning),
            NetworkInterfaceCandidate(name: "en2", ipv4: "172.31.8.3", flags: upRunning),
        ]
        #expect(AirPlayLANProxy.selectLANIPv4(udpRouteIP: nil, candidates: rfc1918Candidates) == "172.31.8.3")
    }

    @Test("Caps concurrent clients at 16 with 503, returns 502 on closed upstream, and stops cleanly with idle clients")
    func enforcesConcurrencyCapAndDeadUpstream502() async throws {
        let upstream = try MockUpstreamHTTPServer { _ in
            MockHTTPResponse(status: 200, reason: "OK", headers: [], body: Data("ok".utf8))
        }
        let upstreamPort = upstream.port
        upstream.stop()

        let token = "aaaa1111bbbb2222cccc3333dddd4444"
        let proxy = try AirPlayLANProxy(
            engineBaseURL: URL(string: "http://127.0.0.1:\(upstreamPort)")!,
            token: token,
            lanIPOverride: "192.168.1.50"
        )
        proxy.start()
        defer { proxy.stop() }

        let badGateway = try await RawProxyHTTPClient.send(
            port: proxy.port,
            rawRequest: "GET /\(token)/ace/c/hash/seg0.ts HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"
        )
        #expect(badGateway.statusCode == 502)

        var heldFDs: [Int32] = []
        defer {
            for fd in heldFDs {
                _ = Darwin.close(fd)
            }
        }

        for _ in 0..<16 {
            let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            #expect(fd >= 0)
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = proxy.port.bigEndian
            addr.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)
            let connected = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            #expect(connected == 0)
            heldFDs.append(fd)
        }

        let deadline = Date().addingTimeInterval(3.0)
        while proxy.activeConnectionCountForTesting < 16 && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(proxy.activeConnectionCountForTesting == 16)

        let overflowRes = try await RawProxyHTTPClient.send(
            port: proxy.port,
            rawRequest: "GET /\(token)/ace/c/hash/seg0.ts HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"
        )
        #expect(overflowRes.statusCode == 503)

        proxy.stop()
        proxy.stop()
    }
}
