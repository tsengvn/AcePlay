import AceCore
@testable import AceEngineRuntime
import Foundation
import Testing

@Suite("BundledVMEngineProvider Upload Cap & Serial Parsing Tests")
struct BundledVMEngineProviderTests {
    @Test("kernelArgs(for:) emits aceplay.upload_cap_kbps only when capped")
    func kernelArgsFormatting() {
        #expect(BundledVMEngineProvider.kernelArgs(for: .unlimited) == nil)
        #expect(BundledVMEngineProvider.kernelArgs(for: .kb256) == "aceplay.upload_cap_kbps=256")
        #expect(BundledVMEngineProvider.kernelArgs(for: .kb64) == "aceplay.upload_cap_kbps=64")
        #expect(BundledVMEngineProvider.kernelArgs(for: .downloadOnly) == "aceplay.upload_cap_kbps=16")
    }

    @Test("BundledVMEngineProvider initializes with default and explicit uploadCap")
    func providerInitializers() async {
        let defaultProvider = BundledVMEngineProvider(assetsDirectory: URL(fileURLWithPath: "/tmp"))
        #expect(await defaultProvider.shapingFailed == false)

        let cappedProvider = BundledVMEngineProvider(
            assetsDirectory: URL(fileURLWithPath: "/tmp"),
            memoryMB: 1024,
            uploadCap: .downloadOnly
        )
        #expect(await cappedProvider.shapingFailed == false)
    }

    @Test("SerialLogBuffer detects SHAPING ok across chunks without clobbering on SHAPING stats")
    func serialLogBufferDetectsShapingOK() {
        let buffer = SerialLogBuffer()
        #expect(buffer.shapingStatus() == nil)
        #expect(buffer.shapingFailed() == false)

        // Split line across two serial chunks
        buffer.append(Data("[init] boot start\nSHAP".utf8))
        #expect(buffer.shapingStatus() == nil)
        #expect(buffer.shapingFailed() == false)

        buffer.append(Data("ING ok cap=16kbps\r\n".utf8))
        #expect(buffer.shapingStatus() == .ok)
        #expect(buffer.shapingFailed() == false)

        // Subsequent periodic stats lines must preserve `.ok`
        buffer.append(Data("SHAPING stats tx=12345 class htb 1:20 rate 128Kbit\n".utf8))
        #expect(buffer.shapingStatus() == .ok)
        #expect(buffer.shapingFailed() == false)
    }

    @Test("SerialLogBuffer detects SHAPING fail only on complete anchored lines")
    func serialLogBufferDetectsShapingFail() {
        let buffer = SerialLogBuffer()

        // Mid-line mentions must NOT trigger shaping status (anchored via hasPrefix after trim)
        buffer.append(Data("foo SHAPING fail cap=16kbps\n".utf8))
        buffer.append(Data("[engine] WARN: SHAPING ok cap=16kbps\n".utf8))
        #expect(buffer.shapingStatus() == nil)
        #expect(buffer.shapingFailed() == false)

        // Incomplete line without trailing newline must not trigger yet
        buffer.append(Data("SHAPING fail cap=64kbps".utf8))
        #expect(buffer.shapingStatus() == nil)
        #expect(buffer.shapingFailed() == false)

        // Newline completes the line
        buffer.append(Data("\nREADY dns=ok\n".utf8))
        #expect(buffer.shapingStatus() == .fail)
        #expect(buffer.shapingFailed() == true)
        #expect(buffer.readyDNSStatus() == "ok")
    }
}
