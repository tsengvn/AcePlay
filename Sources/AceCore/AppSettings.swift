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
        AppSettings()
    }

    public func save(to fileURL: URL? = nil) throws {
        fatalError("unimplemented")
    }
}
