import AceCore
@testable import AcePlayer
import AppKit
import Darwin
import Foundation
import Testing
import os

// MARK: - Minimal POSIX Loopback HTTP Server for Hermetic Fixture Serving

private final class LoopbackHTTPFileServer: @unchecked Sendable {
    private let listenFD: Int32
    let port: UInt16
    private let fileData: Data
    private let stopped = OSAllocatedUnfairLock<Bool>(initialState: false)
    private let acceptQueue = DispatchQueue(label: "com.aceplay.tests.http.accept")

    init(fileURL: URL) throws {
        signal(SIGPIPE, SIG_IGN)
        self.fileData = try Data(contentsOf: fileURL)

        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }

        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            let err = errno
            Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }

        guard Darwin.listen(fd, 16) == 0 else {
            let err = errno
            Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }

        var boundAddr = sockaddr_in()
        var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                getsockname(fd, sockPtr, &addrLen)
            }
        }
        guard nameResult == 0 else {
            let err = errno
            Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }

        self.listenFD = fd
        self.port = UInt16(bigEndian: boundAddr.sin_port)
        startAcceptLoop()
    }

    var sampleURL: URL {
        URL(string: "http://127.0.0.1:\(port)/sample.ts")!
    }

    func stop() {
        let shouldClose = stopped.withLock { isStopped -> Bool in
            if isStopped { return false }
            isStopped = true
            return true
        }
        guard shouldClose else { return }
        Darwin.shutdown(listenFD, SHUT_RDWR)
        Darwin.close(listenFD)
    }

    deinit {
        stop()
    }

    private func startAcceptLoop() {
        acceptQueue.async { [weak self] in
            while let self, !self.stopped.withLock({ $0 }) {
                var clientAddr = sockaddr_in()
                var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                        Darwin.accept(self.listenFD, sockPtr, &clientLen)
                    }
                }
                if clientFD < 0 {
                    if self.stopped.withLock({ $0 }) { break }
                    continue
                }
                var noSigPipe: Int32 = 1
                setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

                let payload = self.fileData
                DispatchQueue.global(qos: .userInitiated).async {
                    Self.handleClient(fd: clientFD, fileData: payload)
                }
            }
        }
    }

    private static func handleClient(fd: Int32, fileData: Data) {
        defer { Darwin.close(fd) }

        var requestBuffer = [UInt8](repeating: 0, count: 4096)
        let bytesRead = Darwin.read(fd, &requestBuffer, requestBuffer.count)
        guard bytesRead > 0 else { return }

        let requestText = String(decoding: requestBuffer[0..<bytesRead], as: UTF8.self)
        let lines = requestText.components(separatedBy: "\r\n")
        let requestLine = lines.first ?? ""
        let isHead = requestLine.hasPrefix("HEAD ")

        // Parse optional Range: bytes=start-end
        var startOffset = 0
        var endOffset = max(0, fileData.count - 1)
        var isRangeRequest = false

        for line in lines.dropFirst() {
            let lower = line.lowercased()
            if lower.hasPrefix("range: bytes=") {
                let spec = String(line.dropFirst("range: bytes=".count))
                let parts = spec.split(separator: "-", omittingEmptySubsequences: false)
                if let first = parts.first, let s = Int(first), s >= 0, s < fileData.count {
                    startOffset = s
                    if parts.count > 1, !parts[1].isEmpty, let e = Int(parts[1]) {
                        endOffset = min(e, fileData.count - 1)
                    } else {
                        endOffset = fileData.count - 1
                    }
                    isRangeRequest = true
                }
                break
            }
        }

        let sliceLength = max(0, endOffset - startOffset + 1)
        let headers: String
        if isRangeRequest {
            headers =
                "HTTP/1.1 206 Partial Content\r\n" +
                "Content-Type: video/mp2t\r\n" +
                "Accept-Ranges: bytes\r\n" +
                "Content-Range: bytes \(startOffset)-\(endOffset)/\(fileData.count)\r\n" +
                "Content-Length: \(sliceLength)\r\n" +
                "Connection: close\r\n\r\n"
        } else {
            headers =
                "HTTP/1.1 200 OK\r\n" +
                "Content-Type: video/mp2t\r\n" +
                "Accept-Ranges: bytes\r\n" +
                "Content-Length: \(fileData.count)\r\n" +
                "Connection: close\r\n\r\n"
        }

        writeAll(fd: fd, data: Data(headers.utf8))
        if !isHead, sliceLength > 0 {
            let slice = fileData.subdata(in: startOffset..<(endOffset + 1))
            writeAll(fd: fd, data: slice)
        }
    }

    private static func writeAll(fd: Int32, data: Data) {
        data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var totalWritten = 0
            while totalWritten < rawBuffer.count {
                let written = Darwin.write(fd, base.advanced(by: totalWritten), rawBuffer.count - totalWritten)
                if written <= 0 {
                    break
                }
                totalWritten += written
            }
        }
    }
}

// MARK: - Thread-safe Test Collector

private final class SnapshotBox: Sendable {
    private let lock = OSAllocatedUnfairLock<PlaybackSnapshot>(initialState: PlaybackSnapshot())

    func update(_ snapshot: PlaybackSnapshot) {
        lock.withLock { $0 = snapshot }
    }

    var latest: PlaybackSnapshot {
        lock.withLock { $0 }
    }
}

private final class ErrorBox: Sendable {
    private let lock = OSAllocatedUnfairLock<[String]>(initialState: [])

    func append(_ error: String) {
        lock.withLock { $0.append(error) }
    }

    var errors: [String] {
        lock.withLock { $0 }
    }
}

private func waitUntil(
    timeoutSeconds: Double = 5.0,
    pollIntervalNanoseconds: UInt64 = 25_000_000,
    condition: @Sendable () -> Bool
) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(timeoutSeconds)
    while ContinuousClock.now < deadline {
        if condition() {
            return true
        }
        try? await Task.sleep(nanoseconds: pollIntervalNanoseconds)
    }
    return condition()
}

private func sampleFixtureURL() throws -> URL {
    guard let fixturesDir = Bundle.module.url(forResource: "Fixtures", withExtension: nil) else {
        throw NSError(domain: "AcePlayerTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "Fixtures bundle missing"])
    }
    let sampleURL = fixturesDir.appendingPathComponent("sample.ts")
    guard FileManager.default.fileExists(atPath: sampleURL.path) else {
        throw NSError(domain: "AcePlayerTests", code: 2, userInfo: [NSLocalizedDescriptionKey: "sample.ts missing"])
    }
    return sampleURL
}

@MainActor
private func makeTestController() -> MPVPlayerController {
    let hostView = MPVVideoHostView(frame: NSRect(x: 0, y: 0, width: 640, height: 360))
    return MPVPlayerController(hostView: hostView)
}

// MARK: - AcePlayer Tests

@Suite("AcePlayer Functional & Security Tests", .serialized)
struct AcePlayerTests {
    @Test("MPVVideoHostView configures MPVOpenGLLayer and MPVPlayerController accepts all hardening options")
    func hostViewLayerAndHardeningOptions() async {
        let (hasOpenGLLayer, isAsync, needsDisplayOnBounds, scale, failedOptions) = await MainActor.run {
            let hostView = MPVVideoHostView(frame: NSRect(x: 0, y: 0, width: 640, height: 360))
            let layer = hostView.layer as? MPVOpenGLLayer
            let controller = MPVPlayerController(hostView: hostView)
            let failed = controller.failedOptions
            controller.shutdownSync(timeoutSeconds: 3.0)
            return (
                layer != nil,
                layer?.isAsynchronous ?? true,
                layer?.needsDisplayOnBoundsChange ?? false,
                layer?.contentsScale ?? 0,
                failed
            )
        }

        #expect(hasOpenGLLayer)
        #expect(isAsync == false)
        #expect(needsDisplayOnBounds == true)
        #expect(scale > 0)
        #expect(failedOptions.isEmpty, "Unexpected mpv option failures: \(failedOptions)")
    }

    @Test("load(url:) rejects non-HTTP schemes via onError and never plays them")
    func rejectsDisallowedURLSchemes() async throws {
        let controller = await makeTestController()
        defer { controller.shutdownSync(timeoutSeconds: 3.0) }

        let snapshotBox = SnapshotBox()
        let errorBox = ErrorBox()
        controller.onSnapshot = { snapshotBox.update($0) }
        controller.onError = { errorBox.append($0) }

        let fixtureURL = try sampleFixtureURL()
        let disallowedURLs: [URL] = [
            fixtureURL, // file://
            URL(string: "ytdl://example.com/watch?v=123")!,
            URL(string: "av://avfoundation:0")!,
            URL(string: "https://127.0.0.1:6878/sample.ts")!,
            URL(string: "lavfi://testsrc")!,
            URL(string: "data:text/plain;base64,SGVsbG8=")!,
            URL(string: "http:///missing-host.ts")!,
        ]

        for badURL in disallowedURLs {
            controller.load(url: badURL)
        }

        let gotAllErrors = await waitUntil(timeoutSeconds: 1.0) {
            errorBox.errors.count == disallowedURLs.count
        }
        #expect(gotAllErrors)
        #expect(errorBox.errors.count == disallowedURLs.count)

        try? await Task.sleep(nanoseconds: 150_000_000)
        let snap = snapshotBox.latest
        #expect(snap.isPlaying == false)
        #expect(snap.videoWidth == 0)
        #expect(snap.videoHeight == 0)
    }

    @Test("MPVPlayerController loads loopback HTTP MPEG-TS, decodes dimensions and tracks, and handles controls")
    func loadsStreamAndControlsWork() async throws {
        let server = try LoopbackHTTPFileServer(fileURL: try sampleFixtureURL())
        defer { server.stop() }

        let controller = await makeTestController()
        defer { controller.shutdownSync(timeoutSeconds: 3.0) }

        let snapshotBox = SnapshotBox()
        let errorBox = ErrorBox()
        controller.onSnapshot = { snapshotBox.update($0) }
        controller.onError = { errorBox.append($0) }

        // Start paused-safe? Load and let mpv decode dimensions + audio tracks.
        controller.load(url: server.sampleURL)

        let decoded = await waitUntil(timeoutSeconds: 5.0) {
            let s = snapshotBox.latest
            return s.videoWidth > 0 && s.videoHeight > 0 && !s.audioTracks.isEmpty
        }

        let loadedSnapshot = snapshotBox.latest
        #expect(decoded, "Expected video dimensions and audio tracks; errors: \(errorBox.errors)")
        #expect(loadedSnapshot.videoWidth == 1280)
        #expect(loadedSnapshot.videoHeight == 720)
        #expect(loadedSnapshot.videoCodec != nil)
        #expect(loadedSnapshot.audioTracks.count >= 2)
        #expect(errorBox.errors.isEmpty)

        // Pause immediately so the 2-second clip does not hit EOF during control assertions.
        controller.setPaused(true)
        let pausedOK = await waitUntil(timeoutSeconds: 2.0) {
            snapshotBox.latest.isPaused == true && snapshotBox.latest.isPlaying == false
        }
        #expect(pausedOK)

        // Volume & mute
        controller.setVolume(45, muted: true)
        let mutedOK = await waitUntil(timeoutSeconds: 2.0) {
            abs(snapshotBox.latest.volume - 45) < 0.5 && snapshotBox.latest.isMuted == true
        }
        #expect(mutedOK)

        controller.setVolume(75, muted: false)
        let unmutedOK = await waitUntil(timeoutSeconds: 2.0) {
            abs(snapshotBox.latest.volume - 75) < 0.5 && snapshotBox.latest.isMuted == false
        }
        #expect(unmutedOK)

        // Track selection (select 2nd audio track, then disable audio track)
        let secondAudioID = loadedSnapshot.audioTracks[1].id
        controller.selectTrack(type: .audio, id: secondAudioID)
        let switchedTrackOK = await waitUntil(timeoutSeconds: 2.0) {
            snapshotBox.latest.audioTracks.first(where: { $0.id == secondAudioID })?.isSelected == true
        }
        #expect(switchedTrackOK)

        controller.selectTrack(type: .audio, id: nil)
        let disabledAudioOK = await waitUntil(timeoutSeconds: 2.0) {
            snapshotBox.latest.audioTracks.allSatisfy { !$0.isSelected }
        }
        #expect(disabledAudioOK)

        // Options updates (deinterlace, audioLang, aspectRatio)
        controller.setOptions(deinterlace: true, audioLang: "spa", aspectRatio: "16:9")
        let aspectSetOK = await waitUntil(timeoutSeconds: 2.0) {
            snapshotBox.latest.aspectRatio == "16:9"
        }
        #expect(aspectSetOK)

        controller.setOptions(deinterlace: false, audioLang: "en", aspectRatio: "auto")
        let aspectAutoOK = await waitUntil(timeoutSeconds: 2.0) {
            snapshotBox.latest.aspectRatio == "auto"
        }
        #expect(aspectAutoOK)

        // Seek relative and resume, then stop
        controller.seek(relativeSeconds: 0.25)
        controller.setPaused(false)
        let resumedOK = await waitUntil(timeoutSeconds: 2.0) {
            snapshotBox.latest.isPaused == false
        }
        #expect(resumedOK)

        controller.stop()
        let stoppedOK = await waitUntil(timeoutSeconds: 2.0) {
            snapshotBox.latest.isPlaying == false
        }
        #expect(stoppedOK)
    }

    @Test("shutdownSync(timeoutSeconds: 3.0) completes cleanly under 3s and is idempotent")
    func shutdownSyncCompletesFastAndIdempotently() async throws {
        let server = try LoopbackHTTPFileServer(fileURL: try sampleFixtureURL())
        defer { server.stop() }

        let controller = await makeTestController()

        let snapshotBox = SnapshotBox()
        controller.onSnapshot = { snapshotBox.update($0) }
        controller.load(url: server.sampleURL)

        let decoded = await waitUntil(timeoutSeconds: 5.0) {
            snapshotBox.latest.videoWidth > 0
        }
        #expect(decoded)

        let start = ContinuousClock.now
        controller.shutdownSync(timeoutSeconds: 3.0)
        let elapsed = ContinuousClock.now - start
        #expect(elapsed < .seconds(3))

        // Second shutdownSync must be a safe, fast no-op.
        let secondStart = ContinuousClock.now
        controller.shutdownSync(timeoutSeconds: 3.0)
        let secondElapsed = ContinuousClock.now - secondStart
        #expect(secondElapsed < .milliseconds(200))
    }

    @Test("ExternalPlayerLauncher detects installed VLC and rejects non-HTTP URLs")
    func externalPlayerLauncherDetectionAndValidation() {
        let vlcExistsOnDisk = FileManager.default.fileExists(atPath: "/Applications/VLC.app")
        let detectedURL = ExternalPlayerLauncher.vlcApplicationURL()
        if vlcExistsOnDisk {
            #expect(detectedURL != nil)
        }

        let invalidURLs: [URL] = [
            URL(string: "file:///tmp/sample.ts")!,
            URL(string: "https://127.0.0.1:6878/sample.ts")!,
            URL(string: "ytdl://example.com/stream")!,
            URL(string: "av://avfoundation:0")!,
            URL(string: "lavfi://testsrc")!,
            URL(string: "data:text/plain;base64,SGVsbG8=")!,
            URL(string: "acestream://0123456789abcdef0123456789abcdef01234567")!,
        ]

        for badURL in invalidURLs {
            #expect(throws: ExternalPlayerError.invalidStreamURL) {
                try ExternalPlayerLauncher.openInVLC(url: badURL)
            }
        }
    }

    @Test("Survives rapid load -> load -> stop -> shutdownSync stress and double shutdownSync idempotency (E18)")
    func rapidLifecycleStressAndDoubleShutdownIdempotency() async throws {
        let server = try LoopbackHTTPFileServer(fileURL: try sampleFixtureURL())
        defer { server.stop() }

        let url1 = URL(string: "http://127.0.0.1:\(server.port)/sample.ts?ch=1")!
        let url2 = URL(string: "http://127.0.0.1:\(server.port)/sample.ts?ch=2")!
        let url3 = URL(string: "http://127.0.0.1:\(server.port)/sample.ts?ch=3")!

        // Burst 1: Immediate back-to-back load -> load -> stop -> shutdownSync without waiting for decode
        do {
            let controller = await makeTestController()
            let errorBox = ErrorBox()
            controller.onError = { errorBox.append($0) }

            controller.load(url: url1)
            controller.load(url: url2)
            controller.stop()

            let t0 = ContinuousClock.now
            controller.shutdownSync(timeoutSeconds: 3.0)
            let elapsed = ContinuousClock.now - t0
            #expect(elapsed < .seconds(3))

            // Second shutdownSync must be an immediate idempotent no-op
            let t1 = ContinuousClock.now
            controller.shutdownSync(timeoutSeconds: 3.0)
            #expect(ContinuousClock.now - t1 < .milliseconds(200))
            #expect(errorBox.errors.isEmpty)
        }

        // Burst 2: Decode -> rapid channel switches (load -> load -> stop -> load) -> stop -> double shutdownSync -> post-shutdown no-ops
        do {
            let controller = await makeTestController()
            let snapshotBox = SnapshotBox()
            let errorBox = ErrorBox()
            controller.onSnapshot = { snapshotBox.update($0) }
            controller.onError = { errorBox.append($0) }

            controller.load(url: url1)
            let firstDecoded = await waitUntil(timeoutSeconds: 5.0) {
                snapshotBox.latest.videoWidth > 0
            }
            #expect(firstDecoded)

            // Rapid channel switch sequence
            controller.load(url: url2)
            controller.load(url: url3)
            controller.stop()
            controller.load(url: url1)

            let reloadedDecoded = await waitUntil(timeoutSeconds: 5.0) {
                snapshotBox.latest.videoWidth == 1280 && snapshotBox.latest.videoHeight == 720
            }
            #expect(reloadedDecoded, "Expected stream to decode after rapid switch; errors: \(errorBox.errors)")

            controller.stop()

            let t0 = ContinuousClock.now
            controller.shutdownSync(timeoutSeconds: 3.0)
            #expect(ContinuousClock.now - t0 < .seconds(3))

            // Double shutdownSync idempotency
            let t1 = ContinuousClock.now
            controller.shutdownSync(timeoutSeconds: 3.0)
            #expect(ContinuousClock.now - t1 < .milliseconds(200))

            // Post-shutdown commands must be safe no-ops without crashing or emitting errors
            controller.load(url: url2)
            controller.stop()
            controller.setPaused(true)
            controller.setVolume(50, muted: true)
            controller.selectTrack(type: .audio, id: nil)
            try? await Task.sleep(nanoseconds: 50_000_000)

            #expect(errorBox.errors.isEmpty, "Unexpected errors during rapid lifecycle stress: \(errorBox.errors)")
        }
    }
}
