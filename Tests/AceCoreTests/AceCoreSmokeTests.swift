import AceCore
import Foundation
import Testing

@Suite("AceCore Smoke Tests")
struct AceCoreSmokeTests {
    @Test("Default settings and models initialize cleanly")
    func modelsAndSettingsInitialize() {
        let settings = AppSettings()
        #expect(settings.engineMode == .bundledVM)
        #expect(settings.autoStartVM == true)
        #expect(settings.deinterlace == true)
        #expect(settings.defaultAudioLang == "en")

        let version = AceEngineVersion(version: "3.2.11", platform: "linux", code: 3021100)
        #expect(version.version == "3.2.11")
    }
}
