import AceCore
import AceEngineRuntime
import Foundation
import Testing

@Suite("AceEngineRuntime Smoke Tests")
struct AceEngineRuntimeSmokeTests {
    @Test("Providers and progress models initialize cleanly")
    func runtimeTypesInitialize() async {
        let progress = EngineBootProgress(step: "init", detail: "booting")
        #expect(progress.step == "init")
        #expect(progress.logTail.isEmpty)

        let provider = BundledVMEngineProvider(assetsDirectory: URL(fileURLWithPath: "/tmp"))
        let port = await provider.activePort
        #expect(port == nil)
    }
}
