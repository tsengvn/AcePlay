import Foundation

/// Parsed representation of `build/vm-assets/manifest.json` written by `Scripts/build-vm-assets.sh` (E24).
public struct VMAssetManifest: Codable, Sendable, Equatable {
    public struct KernelInfo: Codable, Sendable, Equatable {
        public let kernelRelease: String
        public let configName: String
        public let arm644KPages: Bool
        public let imageSize: Int64
        public let imageSHA256: String
        public let modulesLoadOrder: [String]

        enum CodingKeys: String, CodingKey {
            case kernelRelease = "kernel_release"
            case configName = "config_name"
            case arm644KPages = "arm64_4k_pages"
            case imageSize = "image_size"
            case imageSHA256 = "image_sha256"
            case modulesLoadOrder = "modules_load_order"
        }
    }

    public struct InitramfsInfo: Codable, Sendable, Equatable {
        public let filename: String
        public let compression: String
        public let sizeBytes: Int64
        public let sha256: String
        public let fileCount: Int
        public let symlinkCount: Int
        public let uncompressedPayloadBytes: Int64

        enum CodingKeys: String, CodingKey {
            case filename
            case compression
            case sizeBytes = "size_bytes"
            case sha256
            case fileCount = "file_count"
            case symlinkCount = "symlink_count"
            case uncompressedPayloadBytes = "uncompressed_payload_bytes"
        }
    }

    public struct AceStreamInfo: Codable, Sendable, Equatable {
        public let version: String
        public let filename: String
        public let sha256: String
        public let engineFlags: String?
        public let dedupSavedBytes: Int64
        public let dedupSymlinkCount: Int
        public let droppedS390xBytes: Int64

        enum CodingKeys: String, CodingKey {
            case version
            case filename
            case sha256
            case engineFlags = "engine_flags"
            case dedupSavedBytes = "dedup_saved_bytes"
            case dedupSymlinkCount = "dedup_symlink_count"
            case droppedS390xBytes = "dropped_s390x_bytes"
        }
    }

    public struct WheelInfo: Codable, Sendable, Equatable {
        public let name: String
        public let version: String
        public let filename: String
        public let sha256: String
    }

    public struct PythonInfo: Codable, Sendable, Equatable {
        public let version: String
        public let filename: String
        public let sha256: String
        public let wheels: [WheelInfo]
    }

    public struct UbuntuBaseInfo: Codable, Sendable, Equatable {
        public let version: String
        public let filename: String
        public let sha256: String
    }

    public struct AlpinePackageInfo: Codable, Sendable, Equatable {
        public let version: String
        public let filename: String
        public let sha256: String
        public let source: String
        public let pinnedVersion: String?

        enum CodingKeys: String, CodingKey {
            case version
            case filename
            case sha256
            case source
            case pinnedVersion = "pinned_version"
        }
    }

    public struct AlpineInfo: Codable, Sendable, Equatable {
        public let branch: String
        public let arch: String
        public let packages: [String: AlpinePackageInfo]
    }

    public let schemaVersion: Int
    public let builtAtUTC: String
    public let kernel: KernelInfo
    public let initramfs: InitramfsInfo
    public let acestream: AceStreamInfo
    public let python: PythonInfo
    public let ubuntuBase: UbuntuBaseInfo
    public let alpine: AlpineInfo

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case builtAtUTC = "built_at_utc"
        case kernel
        case initramfs
        case acestream
        case python
        case ubuntuBase = "ubuntu_base"
        case alpine
    }

    public static func load(from url: URL) throws -> VMAssetManifest {
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(VMAssetManifest.self, from: data)
    }

    public var summaryDescription: String {
        "kernel=\(kernel.kernelRelease)(4k=\(kernel.arm644KPages)) acestream=\(acestream.version) python=\(python.version) initramfs=\(initramfs.filename)(\(initramfs.sizeBytes / (1024 * 1024))MB)"
    }
}
