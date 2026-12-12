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
