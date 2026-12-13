import AceCore
import AceEngineRuntime
import Foundation
import Testing

@Suite("VMAssetManifest & Golden Fixtures Tests")
struct VMAssetManifestTests {
    private static func fixturesDirectory(filePath: String = #filePath) -> URL {
        URL(fileURLWithPath: filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures")
            .appendingPathComponent("engine-3.2.11")
    }

    @Test("Decodes VMAssetManifest schema cleanly")
    func decodesVMAssetManifest() throws {
        let json = """
        {
          "schema_version": 1,
          "built_at_utc": "2026-12-12T22:58:20Z",
          "kernel": {
            "kernel_release": "7.3.8-0-virt",
            "config_name": "boot/config-7.3.8-0-virt",
            "arm64_4k_pages": true,
            "image_size": 38207488,
            "image_sha256": "e554a17240795013",
            "modules_load_order": [
              "/lib/modules/7.3.8-0-virt/kernel/net/core/failover.ko",
              "/lib/modules/7.3.8-0-virt/kernel/drivers/net/virtio_net.ko",
              "/lib/modules/7.3.8-0-virt/kernel/fs/virtiofs.ko"
            ]
          },
          "initramfs": {
            "filename": "initramfs.cpio.gz",
            "compression": "gzip",
            "size_bytes": 117912345,
            "sha256": "abcdef0123456789",
            "file_count": 2808,
            "symlink_count": 72,
            "uncompressed_payload_bytes": 277684224
          },
          "acestream": {
            "version": "3.2.11",
            "filename": "acestream_3.2.11_ubuntu_22.04_x86_64_py3.10.tar.gz",
            "sha256": "9b6bbd76a55e5a434641afae3b9cf8e6154ce1cf392152ec3aed5ac265432b2e",
            "engine_flags": "--live-cache-type memory --live-mem-cache-size 134217728 --vod-cache-type memory --memory-cache-limit 134217728",
            "dedup_saved_bytes": 63344640,
            "dedup_symlink_count": 19,
            "dropped_s390x_bytes": 258867
          },
          "python": {
            "version": "3.10.19+20251014",
            "filename": "cpython-3.10.19+20251014-x86_64-unknown-linux-gnu-install_only.tar.gz",
            "sha256": "85c96114de83d783db18137f3858bcd3b5a9c4cbe9053f0072d7b5f52154a8c9",
            "wheels": [
              {
                "name": "aiohttp",
                "version": "3.9.5",
                "filename": "aiohttp-3.9.5-cp310-cp310-manylinux_2_17_x86_64.manylinux2014_x86_64.whl",
                "sha256": "c26959ca7b75ff768e2776d8055bf9582a6267e24556bb7f7bd29e677932be72"
              }
            ]
          },
          "ubuntu_base": {
            "version": "22.04.5",
            "filename": "ubuntu-base-22.04.5-base-amd64.tar.gz",
            "sha256": "242cd8898b33ea806ef5f13b1076ed7c76f9f989d18384452f7166692438ff1a"
          },
          "alpine": {
            "branch": "v3.25",
            "arch": "aarch64",
            "packages": {
              "linux-virt": {
                "version": "7.3.8-r0",
                "filename": "linux-virt-7.3.8-r0.apk",
                "sha256": "367cb89d78bd84e7ac79775344236c7e4721378e799aff425f1b79bb5cb48bad",
                "source": "pinned"
              }
            }
          }
        }
        """

        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("aceplay-manifest-test-\(UUID().uuidString).json")
        try Data(json.utf8).write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let manifest = try VMAssetManifest.load(from: tmp)
        #expect(manifest.schemaVersion == 1)
        #expect(manifest.kernel.kernelRelease == "7.3.8-0-virt")
        #expect(manifest.kernel.arm644KPages == true)
        #expect(manifest.kernel.modulesLoadOrder.count == 3)
        #expect(manifest.acestream.version == "3.2.11")
        #expect(manifest.acestream.dedupSymlinkCount == 19)
        #expect(manifest.acestream.engineFlags?.contains("--memory-cache-limit 134217728") == true)
        #expect(manifest.python.wheels.first?.name == "aiohttp")
        #expect(manifest.alpine.packages["linux-virt"]?.version == "7.3.8-r0")
        #expect(manifest.summaryDescription.contains("acestream=3.2.11"))
    }

    @Test("Golden 3.2.11 JSON fixtures exist and are valid JSON")
    func goldenFixturesAreValidJSON() throws {
        let dir = Self.fixturesDirectory()
        let requiredFiles = [
            "version.json",
            "getstream-acelive-post.json",
            "stat-prebuf.json",
            "command-stop.json",
            "stat-after-stop.json",
            "error-invalid-id.json",
            "error-missing-descriptor.json",
        ]

        for filename in requiredFiles {
            let fileURL = dir.appendingPathComponent(filename)
            let data = try Data(contentsOf: fileURL)
            let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            #expect(obj != nil, "Fixture \(filename) is not a JSON object")
        }

        // Verify exact 3.2.11 version fixture values
        let versionData = try Data(contentsOf: dir.appendingPathComponent("version.json"))
        let versionObj = try #require(try JSONSerialization.jsonObject(with: versionData) as? [String: Any])
        let result = try #require(versionObj["result"] as? [String: Any])
        #expect(result["version"] as? String == "3.2.11")
        #expect(result["code"] as? Int == 3021100)
        #expect(result["platform"] as? String == "linux")
    }

    @Test("Parses built build/vm-assets/manifest.json when present")
    func parsesRealBuiltManifestIfPresent() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let manifestURL = repoRoot.appendingPathComponent("build/vm-assets/manifest.json")
        guard FileManager.default.fileExists(atPath: manifestURL.path) else {
            return
        }
        let manifest = try VMAssetManifest.load(from: manifestURL)
        #expect(manifest.schemaVersion == 1)
        #expect(manifest.kernel.arm644KPages == true)
        #expect(manifest.acestream.version == "3.2.11")
        #expect(manifest.acestream.dedupSymlinkCount >= 10)
        #expect(!manifest.python.wheels.isEmpty)
        #expect(!manifest.kernel.modulesLoadOrder.isEmpty)
        #expect(manifest.kernel.modulesLoadOrder.contains { $0.hasSuffix("/sch_fq.ko") })
        #expect(manifest.kernel.modulesLoadOrder.contains { $0.hasSuffix("/tcp_bbr.ko") })
        let engineFlags = try #require(manifest.acestream.engineFlags)
        #expect(engineFlags.contains("--live-buffer-time 25"))
        #expect(engineFlags.contains("--live-mem-cache-size 209715200"))
        #expect(engineFlags.contains("--memory-cache-limit 209715200"))
        #expect(engineFlags.contains("--slots-manager-use-cpu-limit 0"))
        #expect(engineFlags.contains("--startup-max-peers 80"))
        #expect(engineFlags.contains("--max-peers 80"))
        #expect(engineFlags.contains("--max-peers-limit 150"))
    }

    @Test("AceEngineClient decodes all 7 real 3.2.11 golden fixtures and rebases IPv4/IPv6 URLs")
    func aceEngineClientDecodesGolden3211Fixtures() async throws {
        let dir = Self.fixturesDirectory()
        func loadFixture(_ name: String) throws -> Data {
            try Data(contentsOf: dir.appendingPathComponent(name))
        }
        @Sendable func makeHTTP200(_ request: URLRequest) -> HTTPURLResponse {
            HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
        }

        // 1. version.json (top-level `result` with extra `websocket_port`)
        let versionData = try loadFixture("version.json")
        let versionClient = AceEngineClient(baseURL: URL(string: "http://127.0.0.1:51234")!) { req in
            (versionData, makeHTTP200(req))
        }
        let version = try await versionClient.version()
        #expect(version == AceEngineVersion(version: "3.2.11", platform: "linux", code: 3021100))

        // 2. getstream-acelive-post.json (integer `is_live: 0`, URLs on :61280 rebased onto :51234 and IPv6 [::1]:54321)
        let getstreamData = try loadFixture("getstream-acelive-post.json")
        let postClient = AceEngineClient(baseURL: URL(string: "http://127.0.0.1:51234")!) { req in
            #expect(req.httpMethod == "POST")
            #expect(req.value(forHTTPHeaderField: "Content-Type") == "application/octet-stream")
            return (getstreamData, makeHTTP200(req))
        }
        let session = try await postClient.startStream(
            transportFileData: Data("d4:infodee".utf8),
            filename: "sample.acelive",
            pid: "golden-test"
        )
        #expect(session.infohash == "31e32a6d3f59b968104caab59fab392971f13ef9")
        #expect(session.playbackSessionID == "2bab256916f9f0e6b4698591eba5ad4de07271cf")
        #expect(session.isLive == false)
        #expect(session.playbackURL.port == 51234)
        #expect(session.statURL.port == 51234)
        #expect(session.commandURL.port == 51234)

        let ipv6Base = URL(string: "http://[::1]:54321")!
        let rebasedIPv6 = AceEngineClient.rebase(session.statURL, onto: ipv6Base)
        #expect(rebasedIPv6?.absoluteString.hasPrefix("http://[::1]:54321/ace/stat/") == true)

        // 3. stat-prebuf.json
        let statData = try loadFixture("stat-prebuf.json")
        let statClient = AceEngineClient(baseURL: URL(string: "http://127.0.0.1:51234")!) { req in
            (statData, makeHTTP200(req))
        }
        let stats = try await statClient.fetchStats(statURL: session.statURL)
        #expect(stats.status == .prebuf)
        #expect(stats.peers == 0)
        #expect(stats.progress == 0)

        // 4. command-stop.json
        let stopData = try loadFixture("command-stop.json")
        let stopClient = AceEngineClient(baseURL: URL(string: "http://127.0.0.1:51234")!) { req in
            #expect(req.url?.query?.contains("method=stop") == true)
            return (stopData, makeHTTP200(req))
        }
        await stopClient.stopStream(commandURL: session.commandURL)

        // 5. stat-after-stop.json -> .staleSession
        let staleData = try loadFixture("stat-after-stop.json")
        let staleClient = AceEngineClient(baseURL: URL(string: "http://127.0.0.1:51234")!) { req in
            (staleData, makeHTTP200(req))
        }
        await #expect(throws: AceEngineError.staleSession) {
            _ = try await staleClient.fetchStats(statURL: session.statURL)
        }

        // 6. error-invalid-id.json -> .engineError("failed to load content")
        let invalidIDData = try loadFixture("error-invalid-id.json")
        let invalidIDClient = AceEngineClient(baseURL: URL(string: "http://127.0.0.1:51234")!) { req in
            (invalidIDData, makeHTTP200(req))
        }
        await #expect(throws: AceEngineError.engineError("failed to load content")) {
            _ = try await invalidIDClient.startStream(
                source: .contentID("0000000000000000000000000000000000000000"),
                pid: "bad-id"
            )
        }

        // 7. error-missing-descriptor.json -> .engineError("missing content descriptor")
        let missingDescData = try loadFixture("error-missing-descriptor.json")
        let missingDescClient = AceEngineClient(baseURL: URL(string: "http://127.0.0.1:51234")!) { req in
            (missingDescData, makeHTTP200(req))
        }
        await #expect(throws: AceEngineError.engineError("missing content descriptor")) {
            _ = try await missingDescClient.startStream(
                transportFileData: Data(),
                filename: "empty.acelive",
                pid: "empty"
            )
        }
    }

    @Test("BundledVMEngineProvider fails fast when assets are missing")
    func bundledProviderReportsMissingAssets() async {
        let emptyDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aceplay-empty-assets-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: emptyDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: emptyDir) }

        let status = BundledVMEngineProvider.rosettaStatus()
        let provider = BundledVMEngineProvider(assetsDirectory: emptyDir)

        do {
            _ = try await provider.start(onProgress: nil)
            Issue.record("Expected start() to throw on empty assets directory")
        } catch let error as EngineProviderError {
            switch status {
            case .installed:
                if case .assetsMissing = error {
                    // expected
                } else {
                    Issue.record("Expected assetsMissing, got \(error)")
                }
            case .notInstalled:
                #expect(error == .rosettaNotInstalled)
            case .unsupported:
                #expect(error == .rosettaUnsupported)
            }
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }
}
