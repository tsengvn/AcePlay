import AceCore
import AceEngineRuntime
import Foundation
import Testing

private final class ProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [EngineBootProgress] = []

    func record(_ event: EngineBootProgress) {
        lock.lock()
        events.append(event)
        lock.unlock()
    }

    func snapshot() -> [EngineBootProgress] {
        lock.lock()
        let copy = events
        lock.unlock()
        return copy
    }
}

@Suite("RemoteEngineProvider Tests")
struct RemoteEngineProviderTests {
    @Test("Accepts valid IPv4, IPv6, and DNS hostnames and succeeds with golden 3.2.11 get_version JSON")
    func acceptsValidHostsAndDecodesVersion() async throws {
        let golden = Data(
            #"{"result": {"platform": "linux", "version": "3.2.11", "code": 3021100, "websocket_port": 43875}, "error": null}"#.utf8
        )

        let cases: [(host: String, port: UInt16, expectedBase: String)] = [
            ("127.0.0.1", 6878, "http://127.0.0.1:6878"),
            ("192.168.1.42", 6878, "http://192.168.1.42:6878"),
            ("engine.local", 8080, "http://engine.local:8080"),
            ("::1", 6878, "http://[::1]:6878"),
            ("[::1]", 6878, "http://[::1]:6878"),
            ("fe80::1", 6878, "http://[fe80::1]:6878"),
            ("[fe80::1]", 6878, "http://[fe80::1]:6878"),
            ("2001:db8::1", 6878, "http://[2001:db8::1]:6878"),
            ("[2001:db8::1]", 6878, "http://[2001:db8::1]:6878"),
        ]

        for item in cases {
            let recorder = ProgressRecorder()
            let provider = RemoteEngineProvider(host: item.host, port: item.port) { request in
                #expect(request.url?.path == "/webui/api/service")
                #expect(request.url?.query == "method=get_version")
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                )!
                return (golden, response)
            }

            let url = try await provider.start { progress in
                recorder.record(progress)
            }
            #expect(url.absoluteString == item.expectedBase)
            let steps = recorder.snapshot().map(\.step)
            #expect(steps.contains("connecting_remote"))
            #expect(steps.contains("ready"))
            await provider.stop()
        }
    }

    @Test("Rejects malformed and injection-attempt host strings with invalidRemoteHost (E27)")
    func rejectsInvalidHosts() async {
        let badHosts = [
            "",
            "   ",
            "user@127.0.0.1",
            "evil@127.0.0.1",
            "127.0.0.1/evil",
            "127.0.0.1/path",
            "127.0.0.1?a=b",
            "127.0.0.1#frag",
            "127.0.0.1:6878",
            "127.0.0.1:6878:9999",
            "host:1:2",
            "999.999.999.999",
            "-bad.local",
            "bad..host",
            "bad host",
            "127.0.0.1\r\nHost: evil",
            "127.0.0.1\u{0000}",
            "[not-ipv6]",
        ]

        for host in badHosts {
            let provider = RemoteEngineProvider(host: host, port: 6878) { _ in
                Issue.record("Transport should never be invoked for invalid host: \(host)")
                throw URLError(.badURL)
            }
            do {
                _ = try await provider.start(onProgress: nil)
                Issue.record("Expected invalidRemoteHost error for '\(host)'")
            } catch let error as EngineProviderError {
                if case .invalidRemoteHost = error {
                    // expected
                } else {
                    Issue.record("Wrong EngineProviderError for '\(host)': \(error)")
                }
            } catch {
                Issue.record("Unexpected error type for '\(host)': \(error)")
            }
        }

        // Port 0 must also be rejected
        let zeroPortProvider = RemoteEngineProvider(host: "127.0.0.1", port: 0) { _ in
            throw URLError(.badURL)
        }
        await #expect(throws: EngineProviderError.invalidRemoteHost("127.0.0.1:0")) {
            _ = try await zeroPortProvider.start(onProgress: nil)
        }
    }

    @Test("Fails health check on HTTP errors, engine error envelopes, and corrupt JSON")
    func failsHealthCheckOnBadResponses() async {
        let badPayloads: [(status: Int, body: String)] = [
            (500, "Internal Server Error"),
            (502, "Bad Gateway"),
            (503, "Service Unavailable"),
            (404, "Not Found"),
            (200, ""),
            (200, "not-json"),
            (200, "<html><body>500 error</body></html>"),
            (200, #"{"result": {"version": "3.2.11""#), // truncated JSON
            (200, #"{"result": null, "error": "engine busy"}"#),
            (200, #"{"result": {"platform": "linux"}, "error": null}"#),
            (200, #"{"result": {"platform": "linux", "version": "", "code": 3021100}, "error": null}"#),
        ]

        for sample in badPayloads {
            let provider = RemoteEngineProvider(host: "127.0.0.1", port: 6878) { request in
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: sample.status,
                    httpVersion: "HTTP/1.1",
                    headerFields: nil
                )!
                return (Data(sample.body.utf8), response)
            }

            do {
                _ = try await provider.start(onProgress: nil)
                Issue.record("Expected healthCheckFailed for status=\(sample.status) body=\(sample.body)")
            } catch let error as EngineProviderError {
                if case .healthCheckFailed = error {
                    // expected
                } else {
                    Issue.record("Expected healthCheckFailed, got \(error)")
                }
            } catch {
                Issue.record("Unexpected error: \(error)")
            }
        }
    }
}
