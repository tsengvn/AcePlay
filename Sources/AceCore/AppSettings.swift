import Foundation

public enum EngineMode: Codable, Sendable, Equatable {
    case bundledVM
    case remote(host: String, port: UInt16)
}

public struct AppSettings: Codable, Sendable, Equatable {
    public var engineMode: EngineMode
    public var autoStartVM: Bool
    public var deinterlace: Bool
    public var defaultAudioLang: String

    public init(
        engineMode: EngineMode = .bundledVM,
        autoStartVM: Bool = true,
        deinterlace: Bool = true,
        defaultAudioLang: String = "en"
    ) {
        self.engineMode = engineMode
        self.autoStartVM = autoStartVM
        self.deinterlace = deinterlace
        self.defaultAudioLang = defaultAudioLang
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
