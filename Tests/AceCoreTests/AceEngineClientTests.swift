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

        // 4. Rebase neutralizes file://, lavfi://, av:// schemes onto http://engine-host and rejects unrebaseable opaque URIs
        let localBase = URL(string: "http://127.0.0.1:51234")!
        for dangerousURL in [
            URL(string: "file:///etc/passwd")!,
            URL(string: "lavfi://testsrc")!,
            URL(string: "av://avfoundation:0")!,
        ] {
            let neutralized = try #require(AceEngineClient.rebase(dangerousURL, onto: localBase))
            #expect(neutralized.scheme == "http")
            #expect(neutralized.host == "127.0.0.1")
            #expect(neutralized.port == 51234)
        }
        #expect(AceEngineClient.rebase(URL(string: "javascript:alert(1)")!, onto: localBase) == nil)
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

        let staleClient = AceEngineClient(baseURL: baseURL) { request in
            let json = #"{"response":null,"error":"unknown session"}"#
            return (Data(json.utf8), Self.makeHTTPResponse(url: request.url!))
        }
        await #expect(throws: AceEngineError.staleSession) {
            try await staleClient.fetchStats(statURL: URL(string: "http://127.0.0.1:6878/ace/stat/old")!)
        }

        let notFoundClient = AceEngineClient(baseURL: baseURL) { request in
            let json = #"{"response":null,"error":"Session not found"}"#
            return (Data(json.utf8), Self.makeHTTPResponse(url: request.url!))
        }
        await #expect(throws: AceEngineError.staleSession) {
            try await notFoundClient.fetchStats(statURL: URL(string: "http://127.0.0.1:6878/ace/stat/old2")!)
        }

        for staleMessage in ["unknown playback session id", "Invalid session"] {
            let playbackStaleClient = AceEngineClient(baseURL: baseURL) { request in
                let json = #"{"response":null,"error":"\#(staleMessage)"}"#
                return (Data(json.utf8), Self.makeHTTPResponse(url: request.url!))
            }
            await #expect(throws: AceEngineError.staleSession) {
                try await playbackStaleClient.fetchStats(statURL: URL(string: "http://127.0.0.1:6878/ace/stat/old3")!)
            }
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

    // MARK: - Golden Ace Stream 3.2.11 Contract Tests (E5, E14, E21)

    private static func goldenFixturesDirectory(filePath: String = #filePath) -> URL {
        URL(fileURLWithPath: filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("AceEngineRuntimeTests")
            .appendingPathComponent("Fixtures")
            .appendingPathComponent("engine-3.2.11")
    }

    private static func loadGoldenFixture(_ filename: String, filePath: String = #filePath) throws -> Data {
        let url = goldenFixturesDirectory(filePath: filePath).appendingPathComponent(filename)
        return try Data(contentsOf: url)
    }

    @Test("Decodes all 7 real Ace Stream 3.2.11 golden fixtures through AceEngineClient")
    func decodesAllSevenGolden3211Fixtures() async throws {
        let baseURL = URL(string: "http://127.0.0.1:51234")!

        // 1. version.json (includes extra `websocket_port` field)
        let versionData = try Self.loadGoldenFixture("version.json")
        let versionJSON = try #require(String(data: versionData, encoding: .utf8))
        #expect(versionJSON.contains("\"websocket_port\""))

        let versionClient = AceEngineClient(baseURL: baseURL) { request in
            (versionData, Self.makeHTTPResponse(url: request.url!))
        }
        let version = try await versionClient.version()
        #expect(version == AceEngineVersion(version: "3.2.11", platform: "linux", code: 3021100))

        // 2. getstream-acelive-post.json (`is_live: 0` integer, URLs rebased onto :51234)
        let postData = try Self.loadGoldenFixture("getstream-acelive-post.json")
        let capturedPost = LockedBox<URLRequest?>(nil)
        let postClient = AceEngineClient(baseURL: baseURL) { request in
            capturedPost.set(request)
            return (postData, Self.makeHTTPResponse(url: request.url!))
        }
        let session = try await postClient.startStream(
            transportFileData: Data("d4:infod4:name4:liveee".utf8),
            filename: "broadcast.acelive",
            pid: "golden-post-1"
        )
        #expect(capturedPost.get()?.httpMethod == "POST")
        #expect(capturedPost.get()?.value(forHTTPHeaderField: "Content-Type") == "application/octet-stream")
        #expect(session.infohash == "31e32a6d3f59b968104caab59fab392971f13ef9")
        #expect(session.playbackSessionID == "2bab256916f9f0e6b4698591eba5ad4de07271cf")
        #expect(session.isLive == false)
        #expect(
            session.playbackURL.absoluteString
                == "http://127.0.0.1:51234/ace/r/31e32a6d3f59b968104caab59fab392971f13ef9/bd451536c4556891d175f4a181eef853"
        )
        #expect(
            session.statURL.absoluteString
                == "http://127.0.0.1:51234/ace/stat/31e32a6d3f59b968104caab59fab392971f13ef9/bd451536c4556891d175f4a181eef853"
        )
        #expect(
            session.commandURL.absoluteString
                == "http://127.0.0.1:51234/ace/cmd/31e32a6d3f59b968104caab59fab392971f13ef9/bd451536c4556891d175f4a181eef853"
        )

        // 2b. Verify `is_live: 1` integer variant derived from the same golden fixture shape
        let postLiveJSON = try #require(String(data: postData, encoding: .utf8))
            .replacingOccurrences(of: "\"is_live\": 0", with: "\"is_live\": 1")
            .replacingOccurrences(of: "127.0.0.1:61280", with: "127.0.0.1:6878")
        let liveClient = AceEngineClient(baseURL: baseURL) { request in
            (Data(postLiveJSON.utf8), Self.makeHTTPResponse(url: request.url!))
        }
        let liveSession = try await liveClient.startStream(
            source: .contentID("31e32a6d3f59b968104caab59fab392971f13ef9"),
            pid: "golden-live-1"
        )
        #expect(liveSession.isLive == true)
        #expect(
            liveSession.playbackURL.absoluteString
                == "http://127.0.0.1:51234/ace/r/31e32a6d3f59b968104caab59fab392971f13ef9/bd451536c4556891d175f4a181eef853"
        )
        #expect(
            liveSession.statURL.absoluteString
                == "http://127.0.0.1:51234/ace/stat/31e32a6d3f59b968104caab59fab392971f13ef9/bd451536c4556891d175f4a181eef853"
        )
        #expect(
            liveSession.commandURL.absoluteString
                == "http://127.0.0.1:51234/ace/cmd/31e32a6d3f59b968104caab59fab392971f13ef9/bd451536c4556891d175f4a181eef853"
        )

        // 3. stat-prebuf.json
        let statPrebufData = try Self.loadGoldenFixture("stat-prebuf.json")
        let capturedStat = LockedBox<URLRequest?>(nil)
        let statClient = AceEngineClient(baseURL: baseURL) { request in
            capturedStat.set(request)
            return (statPrebufData, Self.makeHTTPResponse(url: request.url!))
        }
        let prebufStats = try await statClient.fetchStats(
            statURL: URL(string: "http://127.0.0.1:6878/ace/stat/31e32a6d3f59b968104caab59fab392971f13ef9/bd451536c4556891d175f4a181eef853")!
        )
        #expect(
            capturedStat.get()?.url?.absoluteString
                == "http://127.0.0.1:51234/ace/stat/31e32a6d3f59b968104caab59fab392971f13ef9/bd451536c4556891d175f4a181eef853"
        )
        #expect(prebufStats == AceStreamStats(
            status: .prebuf,
            peers: 0,
            speedDownKBps: 0,
            speedUpKBps: 0,
            downloadedBytes: 0,
            uploadedBytes: 0,
            progress: 0,
            isLive: false
        ))

        // 4. command-stop.json
        let stopData = try Self.loadGoldenFixture("command-stop.json")
        let capturedStop = LockedBox<URLRequest?>(nil)
        let stopClient = AceEngineClient(baseURL: baseURL) { request in
            capturedStop.set(request)
            return (stopData, Self.makeHTTPResponse(url: request.url!))
        }
        await stopClient.stopStream(
            commandURL: URL(string: "http://127.0.0.1:6878/ace/cmd/31e32a6d3f59b968104caab59fab392971f13ef9/bd451536c4556891d175f4a181eef853")!
        )
        #expect(
            capturedStop.get()?.url?.absoluteString
                == "http://127.0.0.1:51234/ace/cmd/31e32a6d3f59b968104caab59fab392971f13ef9/bd451536c4556891d175f4a181eef853?method=stop"
        )

        // 5. stat-after-stop.json -> .staleSession
        let statAfterStopData = try Self.loadGoldenFixture("stat-after-stop.json")
        let staleClient = AceEngineClient(baseURL: baseURL) { request in
            (statAfterStopData, Self.makeHTTPResponse(url: request.url!))
        }
        await #expect(throws: AceEngineError.staleSession) {
            try await staleClient.fetchStats(statURL: session.statURL)
        }

        // 6. error-invalid-id.json -> .engineError("failed to load content")
        let invalidIDData = try Self.loadGoldenFixture("error-invalid-id.json")
        let invalidIDClient = AceEngineClient(baseURL: baseURL) { request in
            (invalidIDData, Self.makeHTTPResponse(url: request.url!))
        }
        await #expect(throws: AceEngineError.engineError("failed to load content")) {
            try await invalidIDClient.startStream(
                source: .contentID("0000000000000000000000000000000000000000"),
                pid: "invalid-id"
            )
        }

        // 7. error-missing-descriptor.json -> .engineError("missing content descriptor")
        let missingDescData = try Self.loadGoldenFixture("error-missing-descriptor.json")
        let missingDescClient = AceEngineClient(baseURL: baseURL) { request in
            (missingDescData, Self.makeHTTPResponse(url: request.url!))
        }
        await #expect(throws: AceEngineError.engineError("missing content descriptor")) {
            try await missingDescClient.startStream(
                transportFileData: Data(),
                filename: "empty.acelive",
                pid: "missing-desc"
            )
        }
    }

    @Test("Rebases :6878 golden URLs onto :51234, remote IPv4, and remote IPv6 hosts ([fe80::1], [2001:db8::1])")
    func rebasesGoldenURLsAcrossLocalIPv4AndIPv6Hosts() async throws {
        let rawFixture = try #require(String(data: try Self.loadGoldenFixture("getstream-acelive-post.json"), encoding: .utf8))
        let engine6878JSON = rawFixture.replacingOccurrences(of: "127.0.0.1:61280", with: "127.0.0.1:6878")
        let statPrebufData = try Self.loadGoldenFixture("stat-prebuf.json")
        let stopData = try Self.loadGoldenFixture("command-stop.json")
        let versionData = try Self.loadGoldenFixture("version.json")

        let baseTargets: [(base: String, expectedPrefix: String)] = [
            ("http://127.0.0.1:51234", "http://127.0.0.1:51234"),
            ("http://192.168.1.40:6878", "http://192.168.1.40:6878"),
            ("http://[fe80::1]:6878", "http://[fe80::1]:6878"),
            ("http://[2001:db8::1]:6878", "http://[2001:db8::1]:6878"),
        ]

        let expectedPathSuffix = "31e32a6d3f59b968104caab59fab392971f13ef9/bd451536c4556891d175f4a181eef853"

        for target in baseTargets {
            let baseURL = try #require(URL(string: target.base))
            let requests = LockedBox<[URLRequest]>([])

            let client = AceEngineClient(baseURL: baseURL) { request in
                requests.mutate { $0.append(request) }
                let path = request.url?.path ?? ""
                if path == "/webui/api/service" {
                    return (versionData, Self.makeHTTPResponse(url: request.url!))
                } else if path == "/ace/getstream" {
                    return (Data(engine6878JSON.utf8), Self.makeHTTPResponse(url: request.url!))
                } else if path.hasPrefix("/ace/stat/") {
                    return (statPrebufData, Self.makeHTTPResponse(url: request.url!))
                } else {
                    return (stopData, Self.makeHTTPResponse(url: request.url!))
                }
            }

            let version = try await client.version()
            #expect(version.version == "3.2.11")

            let session = try await client.startStream(
                source: .contentID("31e32a6d3f59b968104caab59fab392971f13ef9"),
                pid: "rebase-test"
            )
            #expect(session.playbackURL.absoluteString == "\(target.expectedPrefix)/ace/r/\(expectedPathSuffix)")
            #expect(session.statURL.absoluteString == "\(target.expectedPrefix)/ace/stat/\(expectedPathSuffix)")
            #expect(session.commandURL.absoluteString == "\(target.expectedPrefix)/ace/cmd/\(expectedPathSuffix)")

            // Passing an un-rebased :6878 URL into fetchStats/stopStream must still rebase onto target baseURL
            let stats = try await client.fetchStats(
                statURL: URL(string: "http://127.0.0.1:6878/ace/stat/\(expectedPathSuffix)")!
            )
            #expect(stats.status == .prebuf)

            await client.stopStream(
                commandURL: URL(string: "http://127.0.0.1:6878/ace/cmd/\(expectedPathSuffix)")!
            )

            let recordedURLs = requests.get().compactMap { $0.url?.absoluteString }
            #expect(recordedURLs == [
                "\(target.expectedPrefix)/webui/api/service?method=get_version",
                "\(target.expectedPrefix)/ace/getstream?id=31e32a6d3f59b968104caab59fab392971f13ef9&format=json&pid=rebase-test",
                "\(target.expectedPrefix)/ace/stat/\(expectedPathSuffix)",
                "\(target.expectedPrefix)/ace/cmd/\(expectedPathSuffix)?method=stop",
            ])
        }
    }

    @Test("Decodes is_live in AceStreamStats as Int, Bool, or nil when absent")
    func decodesIsLiveInStreamStats() async throws {
        let baseURL = URL(string: "http://127.0.0.1:51234")!
        let statURL = URL(string: "http://127.0.0.1:6878/ace/stat/live-check")!

        let cases: [(field: String, expected: Bool?)] = [
            ("\"is_live\": 1,", true),
            ("\"is_live\": 0,", false),
            ("\"is_live\": true,", true),
            ("\"is_live\": false,", false),
            ("", nil),
        ]

        for testCase in cases {
            let json = """
            {
              "response": {
                \(testCase.field)
                "status": "dl",
                "peers": 8,
                "speed_down": 1200,
                "speed_up": 50,
                "downloaded": 4096,
                "uploaded": 512,
                "progress": 100
              },
              "error": null
            }
            """
            let client = AceEngineClient(baseURL: baseURL) { request in
                (Data(json.utf8), Self.makeHTTPResponse(url: request.url!))
            }
            let stats = try await client.fetchStats(statURL: statURL)
            #expect(stats.isLive == testCase.expected)
        }
    }

    @Test("Normalizes ISO 639-1 codes to ISO 639-2 and passes 3-letter codes through")
    func normalizesAudioLanguageToISO639_2() {
        #expect(AceEngineClient.normalizeAudioLanguageToISO639_2("en") == "eng")
        #expect(AceEngineClient.normalizeAudioLanguageToISO639_2("vi") == "vie")
        #expect(AceEngineClient.normalizeAudioLanguageToISO639_2("es") == "spa")
        #expect(AceEngineClient.normalizeAudioLanguageToISO639_2("fr") == "fra")
        #expect(AceEngineClient.normalizeAudioLanguageToISO639_2("de") == "deu")
        #expect(AceEngineClient.normalizeAudioLanguageToISO639_2("ja") == "jpn")
        #expect(AceEngineClient.normalizeAudioLanguageToISO639_2("EN-US") == "eng")
        #expect(AceEngineClient.normalizeAudioLanguageToISO639_2("fr_CA") == "fra")
        #expect(AceEngineClient.normalizeAudioLanguageToISO639_2("zh_CN") == "zho")
        #expect(AceEngineClient.normalizeAudioLanguageToISO639_2("  es  ") == "spa")
        #expect(AceEngineClient.normalizeAudioLanguageToISO639_2("eng") == "eng")
        #expect(AceEngineClient.normalizeAudioLanguageToISO639_2("ger") == "ger")
        #expect(AceEngineClient.normalizeAudioLanguageToISO639_2("und") == nil)
        #expect(AceEngineClient.normalizeAudioLanguageToISO639_2("UND") == nil)
        #expect(AceEngineClient.normalizeAudioLanguageToISO639_2("auto") == nil)
        #expect(AceEngineClient.normalizeAudioLanguageToISO639_2("none") == nil)
        #expect(AceEngineClient.normalizeAudioLanguageToISO639_2("xx") == nil)
        #expect(AceEngineClient.normalizeAudioLanguageToISO639_2("123") == nil)
        #expect(AceEngineClient.normalizeAudioLanguageToISO639_2("e1n") == nil)
        #expect(AceEngineClient.normalizeAudioLanguageToISO639_2("english") == nil)
        #expect(AceEngineClient.normalizeAudioLanguageToISO639_2("") == nil)
        #expect(AceEngineClient.normalizeAudioLanguageToISO639_2("   ") == nil)
        #expect(AceEngineClient.normalizeAudioLanguageToISO639_2(nil) == nil)
    }

    @Test("startHLSStream builds /ace/manifest.m3u8 queries across source types, rebases URLs, and handles errors")
    func startHLSStreamBuildsManifestRequests() async throws {
        let captured = LockedBox<[URLRequest]>([])
        let hash = "0123456789abcdef0123456789abcdef01234567"
        let hlsJSON = #"""
        {
          "response": {
            "playback_url": "http://127.0.0.1:6878/ace/r/0123456789abcdef0123456789abcdef01234567/3ef2e4f065e9dc31350ea0ebbf4f2f11.m3u8",
            "stat_url": "http://127.0.0.1:6878/ace/stat/0123456789abcdef0123456789abcdef01234567/3ef2e4f065e9dc31350ea0ebbf4f2f11",
            "command_url": "http://127.0.0.1:6878/ace/cmd/0123456789abcdef0123456789abcdef01234567/3ef2e4f065e9dc31350ea0ebbf4f2f11",
            "infohash": "0123456789abcdef0123456789abcdef01234567",
            "playback_session_id": "hls-sess-1",
            "is_live": 1
          },
          "error": null
        }
        """#

        let baseURL = URL(string: "http://127.0.0.1:50081")!
        let client = AceEngineClient(baseURL: baseURL) { request in
            captured.mutate { $0.append(request) }
            return (Data(hlsJSON.utf8), Self.makeHTTPResponse(url: request.url!))
        }

        let infohashSession = try await client.startHLSStream(
            source: .infohash(hash),
            pid: "hls-pid-1",
            preferredAudioLanguage: "en"
        )
        #expect(infohashSession.playbackURL.absoluteString == "http://127.0.0.1:50081/ace/r/\(hash)/3ef2e4f065e9dc31350ea0ebbf4f2f11.m3u8")
        #expect(infohashSession.statURL.absoluteString == "http://127.0.0.1:50081/ace/stat/\(hash)/3ef2e4f065e9dc31350ea0ebbf4f2f11")
        #expect(infohashSession.commandURL.absoluteString == "http://127.0.0.1:50081/ace/cmd/\(hash)/3ef2e4f065e9dc31350ea0ebbf4f2f11")
        #expect(infohashSession.infohash == hash)
        #expect(infohashSession.isLive == true)

        _ = try await client.startHLSStream(
            source: .infohash(hash),
            pid: "hls-pid-2",
            preferredAudioLanguage: "und"
        )

        let tempFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("hls-test-\(UUID().uuidString).acelive")
        let payload = Data([0x64, 0x34, 0x3A, 0x69, 0x6E, 0x66, 0x6F, 0x65])
        try payload.write(to: tempFile)
        defer { try? FileManager.default.removeItem(at: tempFile) }

        _ = try await client.startHLSStream(
            source: .localFile(tempFile),
            pid: "hls-pid-3",
            preferredAudioLanguage: "vi"
        )

        _ = try await client.startHLSStream(
            source: .contentID(hash),
            pid: "hls+pid"
        )

        let magnet = "magnet:?xt=urn:btih:\(hash)&dn=A+B#1"
        _ = try await client.startHLSStream(
            source: .magnet(magnet),
            pid: "hls-pid-5",
            preferredAudioLanguage: "spa"
        )

        let transportURL = URL(string: "https://streams.example.com/ch.acelive?a=1&b=c+d")!
        _ = try await client.startHLSStream(
            source: .transportURL(transportURL),
            pid: "hls-pid-6"
        )

        let requests = captured.get()
        #expect(requests.count == 6)

        let req1 = requests[0]
        #expect(req1.httpMethod == "GET")
        let url1 = try #require(req1.url)
        #expect(url1.path == "/ace/manifest.m3u8")
        let query1 = try #require(URLComponents(url: url1, resolvingAgainstBaseURL: false)?.percentEncodedQuery)
        #expect(query1 == "infohash=\(hash)&transcode_audio=1&preferred_audio_language=eng&format=json&pid=hls-pid-1")

        let req2 = requests[1]
        #expect(req2.httpMethod == "GET")
        let url2 = try #require(req2.url)
        let query2 = try #require(URLComponents(url: url2, resolvingAgainstBaseURL: false)?.percentEncodedQuery)
        #expect(query2 == "infohash=\(hash)&transcode_audio=1&format=json&pid=hls-pid-2")

        let req3 = requests[2]
        #expect(req3.httpMethod == "POST")
        let url3 = try #require(req3.url)
        #expect(url3.path == "/ace/manifest.m3u8")
        #expect(req3.value(forHTTPHeaderField: "Content-Type") == "application/octet-stream")
        #expect(req3.httpBody == payload)
        let query3 = try #require(URLComponents(url: url3, resolvingAgainstBaseURL: false)?.percentEncodedQuery)
        #expect(query3 == "transcode_audio=1&preferred_audio_language=vie&format=json&pid=hls-pid-3")

        let url4 = try #require(requests[3].url)
        let query4 = try #require(URLComponents(url: url4, resolvingAgainstBaseURL: false)?.percentEncodedQuery)
        #expect(query4 == "id=\(hash)&transcode_audio=1&format=json&pid=hls%2Bpid")

        let expectedMagnet = AceLinkParser.percentEncodeQueryValue(magnet)
        let url5 = try #require(requests[4].url)
        let query5 = try #require(URLComponents(url: url5, resolvingAgainstBaseURL: false)?.percentEncodedQuery)
        #expect(query5 == "magnet=\(expectedMagnet)&transcode_audio=1&preferred_audio_language=spa&format=json&pid=hls-pid-5")

        let expectedTransport = AceLinkParser.percentEncodeQueryValue(transportURL.absoluteString)
        let url6 = try #require(requests[5].url)
        let query6 = try #require(URLComponents(url: url6, resolvingAgainstBaseURL: false)?.percentEncodedQuery)
        #expect(query6 == "url=\(expectedTransport)&transcode_audio=1&format=json&pid=hls-pid-6")

        for remoteBase in ["http://192.168.1.40:6878", "http://[2001:db8::1]:6878"] {
            let remoteClient = AceEngineClient(baseURL: URL(string: remoteBase)!) { request in
                (Data(hlsJSON.utf8), Self.makeHTTPResponse(url: request.url!))
            }
            let rebased = try await remoteClient.startHLSStream(source: .infohash(hash), pid: "remote-hls")
            #expect(rebased.playbackURL.absoluteString == "\(remoteBase)/ace/r/\(hash)/3ef2e4f065e9dc31350ea0ebbf4f2f11.m3u8")
            #expect(rebased.statURL.absoluteString == "\(remoteBase)/ace/stat/\(hash)/3ef2e4f065e9dc31350ea0ebbf4f2f11")
            #expect(rebased.commandURL.absoluteString == "\(remoteBase)/ace/cmd/\(hash)/3ef2e4f065e9dc31350ea0ebbf4f2f11")
        }

        let missingFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("missing-hls-\(UUID().uuidString).acelive")
        await #expect(throws: AceEngineError.self) {
            try await client.startHLSStream(source: .localFile(missingFile), pid: "missing")
        }

        let failingClient = AceEngineClient(baseURL: baseURL) { request in
            (Data(#"{"response":null,"error":"unknown playback session id"}"#.utf8), Self.makeHTTPResponse(url: request.url!))
        }
        await #expect(throws: AceEngineError.staleSession) {
            try await failingClient.startHLSStream(source: .infohash(hash), pid: "stale")
        }
    }

    @Test("Hot-swarm local -> AirPlay HLS -> local pid handoff transfers playback session without premature method=stop")
    func hotSwarmPIDHandoffWithoutPrematureStop() async throws {
        let hash = "0d2ea218fe968212fe36e7d1beda6b9a55dc65c9"
        let recorded = LockedBox<[String]>([])
        let baseURL = URL(string: "http://127.0.0.1:50081")!

        let client = AceEngineClient(baseURL: baseURL) { request in
            let urlStr = request.url?.absoluteString ?? ""
            recorded.mutate { $0.append(urlStr) }
            let path = request.url?.path ?? ""

            if path == "/ace/getstream" {
                let isSecond = urlStr.contains("pid=mpv-2")
                let sid = isSecond ? "84281c00000000000000000000000000" : "d4b6fd00000000000000000000000000"
                let json = #"""
                {
                  "response": {
                    "playback_url": "http://127.0.0.1:6878/ace/r/\#(hash)/\#(sid)",
                    "stat_url": "http://127.0.0.1:6878/ace/stat/\#(hash)/\#(sid)",
                    "command_url": "http://127.0.0.1:6878/ace/cmd/\#(hash)/\#(sid)",
                    "infohash": "\#(hash)",
                    "playback_session_id": "\#(sid)",
                    "is_live": 1
                  },
                  "error": null
                }
                """#
                return (Data(json.utf8), Self.makeHTTPResponse(url: request.url!))
            }

            if path == "/ace/manifest.m3u8" {
                let sid = "a31b0c00000000000000000000000000"
                let json = #"""
                {
                  "response": {
                    "playback_url": "http://127.0.0.1:6878/ace/r/\#(hash)/\#(sid).m3u8",
                    "stat_url": "http://127.0.0.1:6878/ace/stat/\#(hash)/\#(sid)",
                    "command_url": "http://127.0.0.1:6878/ace/cmd/\#(hash)/\#(sid)",
                    "infohash": "\#(hash)",
                    "playback_session_id": "\#(sid)",
                    "is_live": 1
                  },
                  "error": null
                }
                """#
                return (Data(json.utf8), Self.makeHTTPResponse(url: request.url!))
            }

            let statJSON = #"{"response":{"status":"dl","peers":12,"speed_down":1800,"speed_up":40,"downloaded":1024,"uploaded":64,"total_progress":100,"is_live":1},"error":null}"#
            return (Data(statJSON.utf8), Self.makeHTTPResponse(url: request.url!))
        }

        let mpv1 = try await client.startStream(source: .contentID(hash), pid: "mpv-1")
        let hls = try await client.startHLSStream(source: .infohash(mpv1.infohash), pid: "hls-1", preferredAudioLanguage: "en")
        let hlsStats = try await client.fetchStats(statURL: hls.statURL)
        #expect(hlsStats.status == .dl)

        let mpv2 = try await client.startStream(source: .infohash(hls.infohash), pid: "mpv-2")
        let mpv2Stats = try await client.fetchStats(statURL: mpv2.statURL)
        #expect(mpv2Stats.status == .dl)

        let urls = recorded.get()
        #expect(urls == [
            "http://127.0.0.1:50081/ace/getstream?id=\(hash)&format=json&pid=mpv-1",
            "http://127.0.0.1:50081/ace/manifest.m3u8?infohash=\(hash)&transcode_audio=1&preferred_audio_language=eng&format=json&pid=hls-1",
            "http://127.0.0.1:50081/ace/stat/\(hash)/a31b0c00000000000000000000000000",
            "http://127.0.0.1:50081/ace/getstream?infohash=\(hash)&format=json&pid=mpv-2",
            "http://127.0.0.1:50081/ace/stat/\(hash)/84281c00000000000000000000000000",
        ])
        #expect(urls.allSatisfy { !$0.contains("method=stop") })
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
