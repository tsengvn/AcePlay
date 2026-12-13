import Foundation

public enum EngineMode: Codable, Sendable, Equatable {
    case bundledVM
    case remote(host: String, port: UInt16)
}

public enum AppLanguage: String, Codable, CaseIterable, Sendable, Equatable {
    case english = "en"
    case vietnamese = "vi"

    public var displayName: String {
        switch self {
        case .english:
            return "English"
        case .vietnamese:
            return "Tiếng Việt"
        }
    }
}

public enum VideoResolutionPreset: String, Codable, CaseIterable, Sendable, Equatable {
    case original
    case p1080
    case p720
    case p480

    public var maxPixelHeight: Double? {
        switch self {
        case .original:
            return nil
        case .p1080:
            return 1080
        case .p720:
            return 720
        case .p480:
            return 480
        }
    }

    public var isFastScaler: Bool {
        switch self {
        case .original, .p1080:
            return false
        case .p720, .p480:
            return true
        }
    }

    public var displayTitle: String {
        localizedTitle(.english)
    }

    public func localizedTitle(_ lang: AppLanguage) -> String {
        switch self {
        case .original:
            return lang == .vietnamese ? "Gốc" : "Original"
        case .p1080:
            return "1080p"
        case .p720:
            return "720p"
        case .p480:
            return "480p"
        }
    }
}

public enum UploadCapPreset: String, Codable, Sendable, Equatable, CaseIterable {
    case unlimited
    case kb256
    case kb64
    case downloadOnly

    public var capKBps: Int? {
        switch self {
        case .unlimited:
            return nil
        case .kb256:
            return 256
        case .kb64:
            return 64
        case .downloadOnly:
            return 16
        }
    }

    public var displayTitle: String {
        localizedTitle(.english)
    }

    public func localizedTitle(_ lang: AppLanguage) -> String {
        switch self {
        case .unlimited:
            return lang == .vietnamese ? "Không giới hạn" : "Unlimited"
        case .kb256:
            return "256 KB/s"
        case .kb64:
            return "64 KB/s"
        case .downloadOnly:
            return lang == .vietnamese ? "Chỉ tải xuống (≤16 KB/s)" : "Download-Only (≤16 KB/s)"
        }
    }

    public var shortLabel: String? {
        localizedShortLabel(.english)
    }

    public func localizedShortLabel(_ lang: AppLanguage) -> String? {
        switch self {
        case .unlimited:
            return nil
        case .kb256:
            return "↑≤256 KB/s"
        case .kb64:
            return "↑≤64 KB/s"
        case .downloadOnly:
            return lang == .vietnamese ? "Chỉ tải xuống" : "Download-Only"
        }
    }
}

public enum DeinterlaceMode: String, Codable, CaseIterable, Sendable {
    case off
    case auto
    case force

    public var mpvOptionValue: String {
        switch self {
        case .off:
            return "no"
        case .auto:
            return "auto"
        case .force:
            return "yes"
        }
    }

    public var displayTitle: String {
        localizedTitle(.english)
    }

    public func localizedTitle(_ lang: AppLanguage) -> String {
        switch self {
        case .off:
            return lang == .vietnamese ? "Tắt" : "Off"
        case .auto:
            return lang == .vietnamese ? "Tự động" : "Auto"
        case .force:
            return lang == .vietnamese ? "Bắt buộc" : "Force"
        }
    }
}

public struct AppSettings: Codable, Sendable, Equatable {
    public var engineMode: EngineMode
    public var autoStartVM: Bool
    public var deinterlaceMode: DeinterlaceMode
    public var defaultAudioLang: String
    public var uploadCap: UploadCapPreset
    public var appLanguage: AppLanguage
    public var videoResolution: VideoResolutionPreset

    public var deinterlace: Bool {
        get { deinterlaceMode != .off }
        set { deinterlaceMode = newValue ? .auto : .off }
    }

    private enum CodingKeys: String, CodingKey {
        case engineMode
        case autoStartVM
        case deinterlace
        case deinterlaceMode
        case defaultAudioLang
        case uploadCap
        case appLanguage
        case videoResolution
    }

    public init(
        engineMode: EngineMode = .bundledVM,
        autoStartVM: Bool = true,
        deinterlaceMode: DeinterlaceMode = .auto,
        defaultAudioLang: String = "en",
        uploadCap: UploadCapPreset = .unlimited,
        appLanguage: AppLanguage = .english,
        videoResolution: VideoResolutionPreset = .original
    ) {
        self.engineMode = engineMode
        self.autoStartVM = autoStartVM
        self.deinterlaceMode = deinterlaceMode
        self.defaultAudioLang = defaultAudioLang
        self.uploadCap = uploadCap
        self.appLanguage = appLanguage
        self.videoResolution = videoResolution
    }

    public init(
        engineMode: EngineMode = .bundledVM,
        autoStartVM: Bool = true,
        deinterlace: Bool,
        defaultAudioLang: String = "en",
        uploadCap: UploadCapPreset = .unlimited,
        appLanguage: AppLanguage = .english,
        videoResolution: VideoResolutionPreset = .original
    ) {
        self.init(
            engineMode: engineMode,
            autoStartVM: autoStartVM,
            deinterlaceMode: deinterlace ? .auto : .off,
            defaultAudioLang: defaultAudioLang,
            uploadCap: uploadCap,
            appLanguage: appLanguage,
            videoResolution: videoResolution
        )
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.engineMode = try container.decode(EngineMode.self, forKey: .engineMode)
        self.autoStartVM = try container.decode(Bool.self, forKey: .autoStartVM)
        if let mode = try? container.decode(DeinterlaceMode.self, forKey: .deinterlaceMode) {
            self.deinterlaceMode = mode
        } else if let legacy = try? container.decode(Bool.self, forKey: .deinterlace) {
            self.deinterlaceMode = legacy ? .auto : .off
        } else {
            self.deinterlaceMode = .auto
        }
        self.defaultAudioLang = try container.decode(String.self, forKey: .defaultAudioLang)
        self.uploadCap = (try? container.decodeIfPresent(UploadCapPreset.self, forKey: .uploadCap)) ?? .unlimited
        self.appLanguage = (try? container.decodeIfPresent(AppLanguage.self, forKey: .appLanguage)) ?? .english
        self.videoResolution = (try? container.decodeIfPresent(VideoResolutionPreset.self, forKey: .videoResolution)) ?? .original
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(engineMode, forKey: .engineMode)
        try container.encode(autoStartVM, forKey: .autoStartVM)
        try container.encode(deinterlaceMode, forKey: .deinterlaceMode)
        try container.encode(defaultAudioLang, forKey: .defaultAudioLang)
        try container.encode(uploadCap, forKey: .uploadCap)
        try container.encode(appLanguage, forKey: .appLanguage)
        try container.encode(videoResolution, forKey: .videoResolution)
    }

    public static func load(from fileURL: URL? = nil) -> AppSettings {
        let resolvedURL = fileURL ?? defaultFileURL()
        guard let data = try? Data(contentsOf: resolvedURL),
              let decoded = try? JSONDecoder().decode(AppSettings.self, from: data)
        else {
            return AppSettings()
        }
        return decoded
    }

    public func save(to fileURL: URL? = nil) throws {
        let resolvedURL = fileURL ?? Self.defaultFileURL()
        let directory = resolvedURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(self)
        try data.write(to: resolvedURL, options: .atomic)
    }

    private static func defaultFileURL() -> URL {
        let appSupport = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first
            ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent("AcePlay", isDirectory: true)
            .appendingPathComponent("settings.json", isDirectory: false)
    }
}
