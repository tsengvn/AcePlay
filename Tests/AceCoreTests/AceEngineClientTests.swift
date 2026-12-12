import AceCore
import Foundation
import Testing

@Suite("AceEngineClient Tests")
struct AceEngineClientTests {
    private static func makeHTTPResponse(url: URL, statusCode: Int = 200) -> HTTPURLResponse {
        HTTPURLResponse(
            url: url,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
    }

    @Test("Fetches engine version and surfaces non-null error envelope")
    func fetchesVersionAndHandlesErrors() async throws {
        let baseURL = URL(string: "http://127.0.0.1:51234")!
        let captured = LockedBox<URLRequest?>(nil)

        let client = AceEngineClient(baseURL: baseURL) { request in
            captured.set(request)
            let json = #"{"result":{"version":"3.2.11","platform":"linux","code":3021100},"error":null}"#
            return (Data(json.utf8), Self.makeHTTPResponse(url: request.url!))
        }

        let version = try await client.version()
        #expect(version == AceEngineVersion(version: "3.2.11", platform: "linux", code: 3021100))
        #expect(captured.get()?.httpMethod == "GET")
        #expect(captured.get()?.url?.absoluteString == "http://127.0.0.1:51234/webui/api/service?method=get_version")

        // HTTP 200 with non-null error envelope
        let errorClient = AceEngineClient(baseURL: baseURL) { request in
            let json = #"{"result":null,"error":"engine initializing"}"#
            return (Data(json.utf8), Self.makeHTTPResponse(url: request.url!))
        }

        await #expect(throws: AceEngineError.engineError("engine initializing")) {
            try await errorClient.version()
        }

        // Non-2xx HTTP status
        let statusClient = AceEngineClient(baseURL: baseURL) { request in
            return (Data("Internal error".utf8), Self.makeHTTPResponse(url: request.url!, statusCode: 503))
        }

        await #expect(throws: AceEngineError.httpStatus(503, "Internal error")) {
            try await statusClient.version()
        }
    }

    @Test("Rebases stream session URLs onto ephemeral local port and remote LAN host")
    func rebasesSessionURLsOntoClientBaseURL() async throws {
        let sessionJSON = #"""
        {
          "response": {
            "playback_url": "http://127.0.0.1:6878/ace/r/abc123/0?token=a%2Bb#live",
            "stat_url": "http://127.0.0.1:6878/ace/stat/abc123",
            "command_url": "http://127.0.0.1:6878/ace/cmd/abc123",
            "infohash": "0123456789abcdef0123456789abcdef01234567",
            "playback_session_id": "sess-42",
            "is_live": 1
          },
          "error": null
        }
        """#

        // 1. Local ephemeral bridge port :51234 (engine answered :6878)
        let localClient = AceEngineClient(baseURL: URL(string: "http://127.0.0.1:51234")!) { request in
            (Data(sessionJSON.utf8), Self.makeHTTPResponse(url: request.url!))
        }
        let localSession = try await localClient.startStream(
            source: .contentID("0123456789abcdef0123456789abcdef01234567"),
            pid: "pid-1"
        )
        #expect(localSession.playbackURL.absoluteString == "http://127.0.0.1:51234/ace/r/abc123/0?token=a%2Bb#live")
        #expect(localSession.statURL.absoluteString == "http://127.0.0.1:51234/ace/stat/abc123")
        #expect(localSession.commandURL.absoluteString == "http://127.0.0.1:51234/ace/cmd/abc123")
        #expect(localSession.isLive == true)
        #expect(localSession.playbackSessionID == "sess-42")

        // 2. Remote LAN host 192.168.1.40:6878 (engine answered 127.0.0.1:6878)
        let remoteClient = AceEngineClient(baseURL: URL(string: "http://192.168.1.40:6878")!) { request in
            (Data(sessionJSON.utf8), Self.makeHTTPResponse(url: request.url!))
        }
        let remoteSession = try await remoteClient.startStream(
            source: .infohash("0123456789abcdef0123456789abcdef01234567"),
            pid: "pid-2"
        )
        #expect(remoteSession.playbackURL.absoluteString == "http://192.168.1.40:6878/ace/r/abc123/0?token=a%2Bb#live")
        #expect(remoteSession.statURL.absoluteString == "http://192.168.1.40:6878/ace/stat/abc123")
        #expect(remoteSession.commandURL.absoluteString == "http://192.168.1.40:6878/ace/cmd/abc123")

        // 3. Rebase neutralizes non-http schemes and userinfo
        let malicious = URL(string: "https://evil:pw@attacker.com:9999/ace/r/1?x=1")!
        let rebased = AceEngineClient.rebase(malicious, onto: URL(string: "http://127.0.0.1:51234")!)
        #expect(rebased?.absoluteString == "http://127.0.0.1:51234/ace/r/1?x=1")
    }

    @Test("Manually percent-encodes magnet query values without leaving + unencoded")
    func encodesMagnetQueryManually() async throws {
        let captured = LockedBox<URLRequest?>(nil)
        let sessionJSON = #"""
        {
          "response": {
            "playback_url": "http://127.0.0.1:6878/ace/r/1",
            "stat_url": "http://127.0.0.1:6878/ace/stat/1",
            "command_url": "http://127.0.0.1:6878/ace/cmd/1",
            "infohash": "0123456789abcdef0123456789abcdef01234567",
            "playback_session_id": "s1",
            "is_live": false
          },
          "error": null
        }
        """#

        let client = AceEngineClient(baseURL: URL(string: "http://127.0.0.1:51234")!) { request in
            captured.set(request)
            return (Data(sessionJSON.utf8), Self.makeHTTPResponse(url: request.url!))
        }

        let magnet = "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&dn=A+B#1&tr=http://t.co/x%20y"
        _ = try await client.startStream(source: .magnet(magnet), pid: "p+1")

        let requestURL = try #require(captured.get()?.url)
        let query = try #require(URLComponents(url: requestURL, resolvingAgainstBaseURL: false)?.percentEncodedQuery)
        let expectedMagnet = AceLinkParser.percentEncodeQueryValue(magnet)
        #expect(query == "magnet=\(expectedMagnet)&format=json&pid=p%2B1")

        let transportURL = URL(string: "https://streams.example.com/ch1.acelive?a=1&b=c+d")!
        _ = try await client.startStream(source: .transportURL(transportURL), pid: "p2")
        let urlRequest = try #require(captured.get()?.url)
        let urlQuery = try #require(URLComponents(url: urlRequest, resolvingAgainstBaseURL: false)?.percentEncodedQuery)
        let expectedTransport = AceLinkParser.percentEncodeQueryValue(transportURL.absoluteString)
        #expect(urlQuery == "url=\(expectedTransport)&format=json&pid=p2")
    }

    @Test("POSTs raw bytes for transportFileData and localFile sources")
    func postsRawTransportFileData() async throws {
        let captured = LockedBox<URLRequest?>(nil)
        let payload = Data("d4:infod4:name4:testee".utf8)
        let sessionJSON = #"""
        {
          "response": {
            "playback_url": "http://127.0.0.1:6878/ace/r/post1",
            "stat_url": "http://127.0.0.1:6878/ace/stat/post1",
            "command_url": "http://127.0.0.1:6878/ace/cmd/post1",
            "infohash": "0123456789abcdef0123456789abcdef01234567",
            "playback_session_id": "post-sess",
            "is_live": 1
          },
          "error": null
        }
        """#

        let client = AceEngineClient(baseURL: URL(string: "http://127.0.0.1:51234")!) { request in
            captured.set(request)
            return (Data(sessionJSON.utf8), Self.makeHTTPResponse(url: request.url!))
        }

        let tempFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("test-\(UUID().uuidString).acelive")
        try payload.write(to: tempFile)
        defer { try? FileManager.default.removeItem(at: tempFile) }

        let session = try await client.startStream(source: .localFile(tempFile), pid: "pid-file")
        #expect(session.playbackURL.absoluteString == "http://127.0.0.1:51234/ace/r/post1")
        #expect(captured.get()?.httpMethod == "POST")
        #expect(captured.get()?.value(forHTTPHeaderField: "Content-Type") == "application/octet-stream")
        #expect(captured.get()?.httpBody == payload)
        #expect(captured.get()?.url?.absoluteString == "http://127.0.0.1:51234/ace/getstream?format=json&pid=pid-file")

        // Missing local file fails cleanly
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("missing-\(UUID().uuidString).acelive")
        await #expect(throws: AceEngineError.self) {
            try await client.startStream(source: .localFile(missing), pid: "pid-missing")
        }
    }

    @Test("Maps HTTP 200 error envelopes to staleSession or engineError and handles unknown status")
    func handlesStatEnvelopesAndErrors() async throws {
        let baseURL = URL(string: "http://127.0.0.1:51234")!
        let captured = LockedBox<URLRequest?>(nil)

        // Normal stats with unknown status string + rebasing check
        let statsClient = AceEngineClient(baseURL: baseURL) { request in
            captured.set(request)
            let json = #"""
            {
              "response": {
                "status": "checking_new_state",
                "peers": 17,
                "speed_down": 2400,
                "speed_up": 150,
                "downloaded": 10485760,
                "uploaded": 262144,
                "total_progress": 82
              },
              "error": null
            }
            """#
            return (Data(json.utf8), Self.makeHTTPResponse(url: request.url!))
        }

        let stats = try await statsClient.fetchStats(
            statURL: URL(string: "http://127.0.0.1:6878/ace/stat/sess-1")!
        )
        #expect(captured.get()?.url?.absoluteString == "http://127.0.0.1:51234/ace/stat/sess-1")
        #expect(stats == AceStreamStats(
            status: .unknown,
            peers: 17,
            speedDownKBps: 2400,
            speedUpKBps: 150,
            downloadedBytes: 10_485_760,
            uploadedBytes: 262_144,
            progress: 82
        ))

        // 200 OK + "unknown session" -> .staleSession
        let staleClient = AceEngineClient(baseURL: baseURL) { request in
            let json = #"{"response":null,"error":"unknown session"}"#
            return (Data(json.utf8), Self.makeHTTPResponse(url: request.url!))
        }
        await #expect(throws: AceEngineError.staleSession) {
            try await staleClient.fetchStats(statURL: URL(string: "http://127.0.0.1:6878/ace/stat/old")!)
        }

        // 200 OK + "session not found" -> .staleSession
        let notFoundClient = AceEngineClient(baseURL: baseURL) { request in
            let json = #"{"response":null,"error":"Session not found"}"#
            return (Data(json.utf8), Self.makeHTTPResponse(url: request.url!))
        }
        await #expect(throws: AceEngineError.staleSession) {
            try await notFoundClient.fetchStats(statURL: URL(string: "http://127.0.0.1:6878/ace/stat/old2")!)
        }

        // 200 OK + other error -> .engineError
        let genericErrClient = AceEngineClient(baseURL: baseURL) { request in
            let json = #"{"response":null,"error":"failed to load content"}"#
            return (Data(json.utf8), Self.makeHTTPResponse(url: request.url!))
        }
        await #expect(throws: AceEngineError.engineError("failed to load content")) {
            try await genericErrClient.startStream(
                source: .contentID("0123456789abcdef0123456789abcdef01234567"),
                pid: "pid-err"
            )
        }
    }

    @Test("Rebases commandURL and appends ?method=stop or &method=stop cleanly")
    func stopsStreamWithCleanQuerySeparator() async {
        let requests = LockedBox<[URLRequest]>([])
        let client = AceEngineClient(baseURL: URL(string: "http://127.0.0.1:51234")!) { request in
            requests.mutate { $0.append(request) }
            return (Data(#"{"response":"ok","error":null}"#.utf8), Self.makeHTTPResponse(url: request.url!))
        }

        await client.stopStream(commandURL: URL(string: "http://127.0.0.1:6878/ace/cmd/abc")!)
        await client.stopStream(commandURL: URL(string: "http://127.0.0.1:6878/ace/cmd/abc?token=xyz")!)

        let recorded = requests.get()
        #expect(recorded.count == 2)
        #expect(recorded[0].httpMethod == "GET")
        #expect(recorded[0].url?.absoluteString == "http://127.0.0.1:51234/ace/cmd/abc?method=stop")
        #expect(recorded[1].url?.absoluteString == "http://127.0.0.1:51234/ace/cmd/abc?token=xyz&method=stop")
    }
}

private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) {
        self.value = value
    }

    func get() -> Value {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ newValue: Value) {
        lock.lock()
        defer { lock.unlock() }
        value = newValue
    }

    func mutate(_ body: (inout Value) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        body(&value)
    }
}
