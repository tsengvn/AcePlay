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
    private struct State {
        var latest = PlaybackSnapshot()
        var maxDemuxerCacheDuration: Double = 0
    }

    private let lock = OSAllocatedUnfairLock<State>(initialState: State())

    func update(_ snapshot: PlaybackSnapshot) {
        lock.withLock { state in
            state.latest = snapshot
            if snapshot.demuxerCacheDuration > state.maxDemuxerCacheDuration {
                state.maxDemuxerCacheDuration = snapshot.demuxerCacheDuration
            }
        }
    }

    var latest: PlaybackSnapshot {
        lock.withLock { $0.latest }
    }

    var maxDemuxerCacheDuration: Double {
        lock.withLock { $0.maxDemuxerCacheDuration }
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

private final class CounterBox: Sendable {
    private let lock = OSAllocatedUnfairLock<Int>(initialState: 0)

    func increment() {
        lock.withLock { $0 += 1 }
    }

    var count: Int {
        lock.withLock { $0 }
    }
}

private final class BufferingHistoryBox: Sendable {
    private let lock = OSAllocatedUnfairLock<[Bool]>(initialState: [])

    func record(_ isBuffering: Bool) {
        lock.withLock { history in
            if history.last != isBuffering {
                history.append(isBuffering)
            }
        }
    }

    var transitions: [Bool] {
        lock.withLock { $0 }
    }

    var sawTrueThenFalse: Bool {
        lock.withLock { history in
            guard let firstTrue = history.firstIndex(of: true) else { return false }
            return history[firstTrue...].contains(false)
        }
    }
}

// MARK: - Stalling HTTP Fixture Server for Buffering, EOF, and Interruptible Shutdown Tests (F15)

private final class StallingHTTPServer: @unchecked Sendable {
    enum Mode: Sendable {
        /// Sends HTTP headers + initial fraction of TS bytes, stalls for `stallSeconds`, then sends the rest and closes.
        case stallMidStream(initialFraction: Double, stallSeconds: Double)
        /// Sends HTTP headers + partial TS bytes, optionally pauses briefly, then closes the socket cleanly (mid-stream EOF).
        case partialEOF(fraction: Double, closeDelaySeconds: Double)
        /// Sends HTTP headers only and holds the socket open until `stop()` is called.
        case stallIndefinitelyAfterHeaders
    }

    private struct State {
        var stopped: Bool = false
        var activeClientFDs: Set<Int32> = []
        var headersSentCount: Int = 0
    }

    private let listenFD: Int32
    let port: UInt16
    private let fileData: Data
    private let mode: Mode
    private let stateLock = OSAllocatedUnfairLock<State>(initialState: State())
    private let stopSignal = DispatchSemaphore(value: 0)
    private let acceptQueue = DispatchQueue(label: "com.aceplay.tests.stalling.accept")

    init(fileURL: URL, mode: Mode) throws {
        signal(SIGPIPE, SIG_IGN)
        self.fileData = try Data(contentsOf: fileURL)
        self.mode = mode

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

    var streamURL: URL {
        URL(string: "http://127.0.0.1:\(port)/live.ts")!
    }

    var headersSentCount: Int {
        stateLock.withLock { $0.headersSentCount }
    }

    func stop() {
        let clientFDs = stateLock.withLock { state -> [Int32]? in
            if state.stopped { return nil }
            state.stopped = true
            let fds = Array(state.activeClientFDs)
            return fds
        }
        guard let clientFDs else { return }
        // Wake any stalled handler threads.
        for _ in 0..<(clientFDs.count + 4) {
            stopSignal.signal()
        }
        for clientFD in clientFDs {
            Darwin.shutdown(clientFD, SHUT_RDWR)
        }
        Darwin.shutdown(listenFD, SHUT_RDWR)
        Darwin.close(listenFD)
    }

    deinit {
        stop()
    }

    private func startAcceptLoop() {
        acceptQueue.async { [weak self] in
            while let self, !self.stateLock.withLock({ $0.stopped }) {
                var clientAddr = sockaddr_in()
                var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                        Darwin.accept(self.listenFD, sockPtr, &clientLen)
                    }
                }
                if clientFD < 0 {
                    if self.stateLock.withLock({ $0.stopped }) { break }
                    continue
                }
                var noSigPipe: Int32 = 1
                setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

                let inserted = self.stateLock.withLock { state -> Bool in
                    if state.stopped { return false }
                    state.activeClientFDs.insert(clientFD)
                    return true
                }
                guard inserted else {
                    Darwin.close(clientFD)
                    break
                }

                DispatchQueue.global(qos: .userInitiated).async {
                    self.handleClient(fd: clientFD)
                }
            }
        }
    }

    private func handleClient(fd: Int32) {
        defer {
            _ = stateLock.withLock { $0.activeClientFDs.remove(fd) }
            Darwin.close(fd)
        }

        var requestBuffer = [UInt8](repeating: 0, count: 4096)
        let bytesRead = Darwin.read(fd, &requestBuffer, requestBuffer.count)
        guard bytesRead > 0 else { return }

        // Live-style streaming response without Content-Length or Accept-Ranges.
        let headers =
            "HTTP/1.1 200 OK\r\n" +
            "Content-Type: video/mp2t\r\n" +
            "Connection: close\r\n\r\n"
        guard Self.writeAll(fd: fd, data: Data(headers.utf8)) else { return }
        stateLock.withLock { $0.headersSentCount += 1 }

        switch mode {
        case .stallMidStream(let initialFraction, let stallSeconds):
            let splitOffset = Self.tsAlignedOffset(totalBytes: fileData.count, fraction: initialFraction)
            let firstChunk = fileData.subdata(in: 0..<splitOffset)
            guard Self.writeAll(fd: fd, data: firstChunk) else { return }

            if waitInterruptible(seconds: stallSeconds) {
                return
            }

            let remainder = fileData.subdata(in: splitOffset..<fileData.count)
            _ = Self.writeAll(fd: fd, data: remainder)

        case .partialEOF(let fraction, let closeDelaySeconds):
            let partialLength = Self.tsAlignedOffset(totalBytes: fileData.count, fraction: fraction)
            let chunk = fileData.subdata(in: 0..<partialLength)
            guard Self.writeAll(fd: fd, data: chunk) else { return }
            if closeDelaySeconds > 0 {
                _ = waitInterruptible(seconds: closeDelaySeconds)
            }

        case .stallIndefinitelyAfterHeaders:
            while !stateLock.withLock({ $0.stopped }) {
                if waitInterruptible(seconds: 1.0) {
                    break
                }
            }
        }
    }

    /// Waits up to `seconds`, returning `true` early if the server has been stopped.
    private func waitInterruptible(seconds: Double) -> Bool {
        let deadline = DispatchTime.now() + seconds
        _ = stopSignal.wait(timeout: deadline)
        return stateLock.withLock { $0.stopped }
    }

    private static func tsAlignedOffset(totalBytes: Int, fraction: Double) -> Int {
        let clamped = max(0.05, min(0.95, fraction))
        let raw = Int(Double(totalBytes) * clamped)
        let packetSize = 188
        let aligned = (raw / packetSize) * packetSize
        return max(packetSize, min(totalBytes - packetSize, aligned))
    }

    private static func writeAll(fd: Int32, data: Data) -> Bool {
        data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return true }
            var totalWritten = 0
            while totalWritten < rawBuffer.count {
                let written = Darwin.write(fd, base.advanced(by: totalWritten), rawBuffer.count - totalWritten)
                if written <= 0 {
                    return false
                }
                totalWritten += written
            }
            return true
        }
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

private func fixtureURL(named filename: String) throws -> URL {
    guard let fixturesDir = Bundle.module.url(forResource: "Fixtures", withExtension: nil) else {
        throw NSError(domain: "AcePlayerTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "Fixtures bundle missing"])
    }
    let fileURL = fixturesDir.appendingPathComponent(filename)
    guard FileManager.default.fileExists(atPath: fileURL.path) else {
        throw NSError(domain: "AcePlayerTests", code: 2, userInfo: [NSLocalizedDescriptionKey: "\(filename) missing"])
    }
    return fileURL
}

private func sampleFixtureURL() throws -> URL {
    try fixtureURL(named: "sample.ts")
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
        let (hasOpenGLLayer, isAsync, needsDisplayOnBounds, scale, layerIsSRGB, standaloneIsSRGB, failedOptions) = await MainActor.run {
            let hostView = MPVVideoHostView(frame: NSRect(x: 0, y: 0, width: 640, height: 360))
            let layer = hostView.layer as? MPVOpenGLLayer
            let standalone = MPVOpenGLLayer()
            let controller = MPVPlayerController(hostView: hostView)
            let failed = controller.failedOptions
            controller.shutdownSync(timeoutSeconds: 3.0)
            return (
                layer != nil,
                layer?.isAsynchronous ?? true,
                layer?.needsDisplayOnBoundsChange ?? false,
                layer?.contentsScale ?? 0,
                layer?.colorspace?.name == CGColorSpace.sRGB,
                standalone.colorspace?.name == CGColorSpace.sRGB,
                failed
            )
        }

        #expect(hasOpenGLLayer)
        #expect(isAsync == false)
        #expect(needsDisplayOnBounds == true)
        #expect(scale > 0)
        #expect(layerIsSRGB)
        #expect(standaloneIsSRGB)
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

    // MARK: - Live Buffering, EOF, and Interruptible Shutdown Tests (F1, F3, F15, F16)

    @Test("Mid-stream stall triggers isBuffering true then recovers to false with zero onError (F15)")
    func midStreamStallRecoversWithoutError() async throws {
        let server = try StallingHTTPServer(
            fileURL: try sampleFixtureURL(),
            mode: .stallMidStream(initialFraction: 0.65, stallSeconds: 5.5)
        )
        defer { server.stop() }

        let controller = await makeTestController()
        defer { controller.shutdownSync(timeoutSeconds: 3.0) }

        let snapshotBox = SnapshotBox()
        let bufferingHistory = BufferingHistoryBox()
        let errorBox = ErrorBox()

        controller.onSnapshot = { snapshot in
            snapshotBox.update(snapshot)
            bufferingHistory.record(snapshot.isBuffering)
        }
        controller.onError = { errorBox.append($0) }

        controller.load(url: server.streamURL)

        let enteredBuffering = await waitUntil(timeoutSeconds: 6.0) {
            bufferingHistory.transitions.contains(true)
        }
        #expect(enteredBuffering, "Expected isBuffering to enter true during mid-stream stall; transitions=\(bufferingHistory.transitions), latest=\(snapshotBox.latest), errors=\(errorBox.errors)")

        let recoveredFromBuffering = await waitUntil(timeoutSeconds: 10.0) {
            bufferingHistory.sawTrueThenFalse
        }
        #expect(recoveredFromBuffering, "Expected isBuffering to transition true -> false after stall ends; transitions=\(bufferingHistory.transitions), latest=\(snapshotBox.latest), errors=\(errorBox.errors)")
        #expect(snapshotBox.maxDemuxerCacheDuration > 0, "Expected demuxer-cache-duration property to report > 0s during stream playback")
        #expect(errorBox.errors.isEmpty, "Expected zero onError callbacks during mid-stream stall recovery, got: \(errorBox.errors)")
    }

    @Test("Mid-stream clean socket close fires onEndOfFile once and not onError (F1, F15)")
    func midStreamEOFFiresOnEndOfFileOnce() async throws {
        let server = try StallingHTTPServer(
            fileURL: try sampleFixtureURL(),
            mode: .partialEOF(fraction: 0.45, closeDelaySeconds: 0.2)
        )
        defer { server.stop() }

        let controller = await makeTestController()
        defer { controller.shutdownSync(timeoutSeconds: 3.0) }

        let snapshotBox = SnapshotBox()
        let errorBox = ErrorBox()
        let eofBox = CounterBox()

        controller.onSnapshot = { snapshotBox.update($0) }
        controller.onError = { errorBox.append($0) }
        controller.onEndOfFile = { eofBox.increment() }

        controller.load(url: server.streamURL)

        let gotEOF = await waitUntil(timeoutSeconds: 6.0) {
            eofBox.count >= 1
        }
        // Wait briefly to confirm EOF does not double-fire or emit an error.
        try? await Task.sleep(nanoseconds: 250_000_000)

        #expect(gotEOF, "Expected onEndOfFile to fire after partial stream close; latest=\(snapshotBox.latest), errors=\(errorBox.errors)")
        #expect(eofBox.count == 1, "Expected onEndOfFile to fire exactly once, got \(eofBox.count)")
        #expect(snapshotBox.latest.isPlaying == false)
        #expect(snapshotBox.latest.isBuffering == false)
        #expect(snapshotBox.latest.cacheBufferingPercent == nil)
        #expect(errorBox.errors.isEmpty, "Expected no onError on mid-stream EOF, got: \(errorBox.errors)")
    }

    @Test("MPVPlayerController applies Buffering v2 cache options without FFmpeg reconnect flags")
    func appliesBufferingV2CacheOptions() async {
        let controller = await makeTestController()
        defer { controller.shutdownSync(timeoutSeconds: 3.0) }

        #expect(controller.failedOptions.isEmpty, "Unexpected mpv option failures: \(controller.failedOptions)")
        #expect(controller.readPropertyStringSync("cache-pause-initial") == "no")
        let cachePauseWait = Double(controller.readPropertyStringSync("cache-pause-wait") ?? "")
        #expect(cachePauseWait == 8.0)
        #expect(controller.readPropertyStringSync("demuxer-max-bytes") == "\(96 * 1024 * 1024)")
        #expect(controller.readPropertyStringSync("stream-buffer-size") == "\(512 * 1024)")
        let demuxerLavfO = controller.readPropertyStringSync("demuxer-lavf-o") ?? ""
        #expect(demuxerLavfO == "protocol_whitelist=http,tcp")
        #expect(!demuxerLavfO.contains("reconnect"))
        let streamLavfO = controller.readPropertyStringSync("stream-lavf-o") ?? ""
        #expect(!streamLavfO.contains("reconnect"))
    }

    @Test("SnapshotAccumulator debounces estimated-vf-fps and cache-buffering-state transitions")
    func snapshotAccumulatorDebouncesFpsAndCacheBufferingPercent() {
        var accumulator = MPVPlayerController.SnapshotAccumulator()

        #expect(accumulator.updateFPS(0) == false)
        #expect(accumulator.updateFPS(nil) == false)
        #expect(accumulator.updateFPS(25.0) == true)
        #expect(accumulator.fps == 25.0)
        #expect(accumulator.updateFPS(25.4) == false)
        #expect(accumulator.fps == 25.0)
        #expect(accumulator.updateFPS(25.5) == true)
        #expect(accumulator.fps == 25.5)
        #expect(accumulator.updateFPS(nil) == true)
        #expect(accumulator.fps == 0)
        #expect(accumulator.updateFPS(0.2) == true)
        #expect(accumulator.updateFPS(0) == true)
        #expect(accumulator.fps == 0)

        #expect(accumulator.updateCacheBufferingPercent(nil) == false)
        #expect(accumulator.updateCacheBufferingPercent(0) == true)
        #expect(accumulator.cacheBufferingPercent == 0)
        #expect(accumulator.updateCacheBufferingPercent(4) == false)
        #expect(accumulator.cacheBufferingPercent == 0)
        #expect(accumulator.updateCacheBufferingPercent(5) == true)
        #expect(accumulator.cacheBufferingPercent == 5)
        #expect(accumulator.updateCacheBufferingPercent(9) == false)
        #expect(accumulator.updateCacheBufferingPercent(10) == true)
        #expect(accumulator.cacheBufferingPercent == 10)
        #expect(accumulator.updateCacheBufferingPercent(98) == true)
        #expect(accumulator.updateCacheBufferingPercent(100) == true)
        #expect(accumulator.cacheBufferingPercent == 100)
        #expect(accumulator.updateCacheBufferingPercent(0) == true)
        #expect(accumulator.cacheBufferingPercent == 0)
        #expect(accumulator.updateCacheBufferingPercent(nil) == true)
        #expect(accumulator.cacheBufferingPercent == nil)
    }

    @Test("Explicit stop() emits STOP rather than EOF so VM restarts never trigger EOF reconnects (F1, F3)")
    func explicitStopDoesNotTriggerOnEndOfFile() async throws {
        let server = try StallingHTTPServer(
            fileURL: try sampleFixtureURL(),
            mode: .stallIndefinitelyAfterHeaders
        )
        defer { server.stop() }

        let controller = await makeTestController()
        defer { controller.shutdownSync(timeoutSeconds: 3.0) }

        let eofBox = CounterBox()
        let errorBox = ErrorBox()
        controller.onEndOfFile = { eofBox.increment() }
        controller.onError = { errorBox.append($0) }

        controller.load(url: server.streamURL)
        let connected = await waitUntil(timeoutSeconds: 3.0) {
            server.headersSentCount >= 1
        }
        #expect(connected)

        controller.stop()
        try? await Task.sleep(nanoseconds: 300_000_000)

        #expect(eofBox.count == 0, "Explicit stop() must never fire onEndOfFile")
        #expect(errorBox.errors.isEmpty, "Explicit stop() must not emit errors, got: \(errorBox.errors)")
    }

    @Test("shutdownSync(timeoutSeconds: 2.0) interrupts stalled HTTP stream well under 2s despite network-timeout=30 (F15)")
    func shutdownSyncInterruptsStalledStreamUnderNetworkTimeout30() async throws {
        let server = try StallingHTTPServer(
            fileURL: try sampleFixtureURL(),
            mode: .stallIndefinitelyAfterHeaders
        )
        defer { server.stop() }

        let controller = await makeTestController()
        controller.load(url: server.streamURL)

        let headersSent = await waitUntil(timeoutSeconds: 3.0) {
            server.headersSentCount >= 1
        }
        #expect(headersSent, "Expected mpv to connect and receive HTTP headers before shutdownSync")

        let start = ContinuousClock.now
        controller.shutdownSync(timeoutSeconds: 2.0)
        let elapsed = ContinuousClock.now - start

        #expect(elapsed < .seconds(2), "Expected shutdownSync to interrupt blocked network read in < 2.0s, took \(elapsed)")
    }

    @Test("DeinterlaceMode .auto and .force bob-deinterlace 25i sample.ts above 40fps while .off stays below 30fps")
    func deinterlaceModeControlsBobOutputFramerate() async throws {
        let server = try LoopbackHTTPFileServer(fileURL: try sampleFixtureURL())
        defer { server.stop() }

        let controller = await makeTestController()
        defer { controller.shutdownSync(timeoutSeconds: 3.0) }
        #expect(controller.failedOptions.isEmpty, "Unexpected mpv option failures: \(controller.failedOptions)")

        let snapshotBox = SnapshotBox()
        let errorBox = ErrorBox()
        controller.onSnapshot = { snapshotBox.update($0) }
        controller.onError = { errorBox.append($0) }

        controller.setOptions(deinterlaceMode: .auto, audioLang: "en", aspectRatio: "auto")
        controller.load(url: URL(string: "http://127.0.0.1:\(server.port)/sample.ts?mode=auto")!)
        let autoDeinterlaced = await waitUntil(timeoutSeconds: 5.0) {
            snapshotBox.latest.videoWidth > 0 && snapshotBox.latest.fps > 40
        }
        #expect(autoDeinterlaced, "Expected .auto fps > 40 on 25i sample.ts, got \(snapshotBox.latest.fps)")

        controller.stop()
        _ = await waitUntil(timeoutSeconds: 2.0) { !snapshotBox.latest.isPlaying }

        controller.setOptions(deinterlaceMode: .force, audioLang: "en", aspectRatio: "auto")
        controller.load(url: URL(string: "http://127.0.0.1:\(server.port)/sample.ts?mode=force")!)
        let forceDeinterlaced = await waitUntil(timeoutSeconds: 5.0) {
            snapshotBox.latest.videoWidth > 0 && snapshotBox.latest.fps > 40
        }
        #expect(forceDeinterlaced, "Expected .force fps > 40 on 25i sample.ts, got \(snapshotBox.latest.fps)")

        controller.stop()
        _ = await waitUntil(timeoutSeconds: 2.0) { !snapshotBox.latest.isPlaying }

        controller.setOptions(deinterlaceMode: .off, audioLang: "en", aspectRatio: "auto")
        controller.load(url: URL(string: "http://127.0.0.1:\(server.port)/sample.ts?mode=off")!)
        let offFramerate = await waitUntil(timeoutSeconds: 5.0) {
            snapshotBox.latest.videoWidth > 0 && snapshotBox.latest.fps > 0 && snapshotBox.latest.fps < 30
        }
        #expect(offFramerate, "Expected .off fps < 30 on 25i sample.ts, got \(snapshotBox.latest.fps)")
        #expect(errorBox.errors.isEmpty, "Unexpected playback errors: \(errorBox.errors)")
    }

    @Test("ReconnectBudget enforces consecutive 1s/2s/4s attempts and 30s healthy playback reset")
    func reconnectBudgetConsecutiveAttemptsAndHealthyReset() {
        var budget = ReconnectBudget()
        let t0 = ContinuousClock.now

        // Attempt 1 -> 1s backoff; unhealthy / short healthy gaps >30s apart do not expire attempts.
        #expect(budget.consumeAttempt() == 1.0)
        #expect(budget.attempts == 1)

        // Buffering interrupts healthy playback before 30s, so attempt count remains 1 even 45s later.
        #expect(budget.recordPlaybackHealth(isPlaying: true, isBuffering: false, now: t0) == false)
        #expect(budget.recordPlaybackHealth(isPlaying: true, isBuffering: false, now: t0.advanced(by: .seconds(20))) == false)
        #expect(budget.recordPlaybackHealth(isPlaying: true, isBuffering: true, now: t0.advanced(by: .seconds(25))) == false)
        #expect(budget.recordPlaybackHealth(isPlaying: true, isBuffering: false, now: t0.advanced(by: .seconds(45))) == false)
        #expect(budget.consumeAttempt() == 2.0)
        #expect(budget.attempts == 2)

        // Another >60s gap without 30s continuous healthy playback still counts toward the consecutive cap.
        #expect(budget.recordPlaybackHealth(isPlaying: false, isBuffering: false, now: t0.advanced(by: .seconds(110))) == false)
        #expect(budget.consumeAttempt() == 4.0)
        #expect(budget.attempts == 3)

        // 4th consecutive attempt is rejected regardless of elapsed wall time.
        #expect(budget.consumeAttempt() == nil)
        #expect(budget.attempts == 3)

        // Interrupted healthy playback (< 30s) must NOT reset the budget.
        let t1 = t0.advanced(by: .seconds(200))
        #expect(budget.recordPlaybackHealth(isPlaying: true, isBuffering: false, now: t1) == false)
        #expect(budget.recordPlaybackHealth(isPlaying: true, isBuffering: false, now: t1.advanced(by: .seconds(29))) == false)
        #expect(budget.recordPlaybackHealth(isPlaying: true, isBuffering: true, now: t1.advanced(by: .seconds(29.5))) == false)
        #expect(budget.attempts == 3)

        // Sustained continuous healthy playback >= 30s returns true and resets attempts to 0.
        let t2 = t0.advanced(by: .seconds(250))
        #expect(budget.recordPlaybackHealth(isPlaying: true, isBuffering: false, now: t2) == false)
        #expect(budget.recordPlaybackHealth(isPlaying: true, isBuffering: false, now: t2.advanced(by: .seconds(30))) == true)
        #expect(budget.attempts == 0)
        #expect(budget.consumeAttempt() == 1.0)
        #expect(budget.attempts == 1)

        // Explicit reset clears attempts immediately.
        budget.reset()
        #expect(budget.attempts == 0)
        #expect(budget.consumeAttempt() == 1.0)
    }

    @Test("VideoResolutionPreset clamps MPVOpenGLLayer contentsScale across 16:9 and 16:10 frames, tracks setFrameSize, and toggles mpv fast scalers")
    @MainActor
    func videoResolutionClampsContentsScaleAndTogglesFastScalers() throws {
        let hostView = MPVVideoHostView(frame: NSRect(x: 0, y: 0, width: 1024, height: 576))
        let controller = MPVPlayerController(hostView: hostView)
        defer { controller.shutdownSync(timeoutSeconds: 3.0) }
        let nativeScale = hostView.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        #expect(controller.failedOptions.isEmpty, "Unexpected mpv option failures: \(controller.failedOptions)")

        // 16:9 frame (1024x576) with 480p cap -> targetScale = min(nativeScale, 480 / 576)
        controller.setOptions(deinterlaceMode: .auto, audioLang: "en", aspectRatio: "auto", videoResolution: .p480)
        let expected480On1024 = min(nativeScale, max(0.25, 480.0 / 576.0))
        #expect(abs(hostView.openGLLayer.contentsScale - expected480On1024) < 0.002)

        // Verify all 8 fast scaler properties applied on .p480
        #expect(controller.readPropertyStringSync("scale") == "bilinear")
        #expect(controller.readPropertyStringSync("cscale") == "")
        #expect(controller.readPropertyStringSync("dscale") == "bilinear")
        #expect(controller.readPropertyStringSync("dither") == "no")
        #expect(controller.readPropertyStringSync("correct-downscaling") == "no")
        #expect(controller.readPropertyStringSync("linear-downscaling") == "no")
        #expect(controller.readPropertyStringSync("sigmoid-upscaling") == "no")
        #expect(controller.readPropertyStringSync("hdr-compute-peak") == "no")

        // Resizing to 1280x720 via setFrameSize updates contentsScale dynamically to 480 / 720
        hostView.setFrameSize(NSSize(width: 1280, height: 720))
        let expected480On1280 = min(nativeScale, max(0.25, 480.0 / 720.0))
        #expect(abs(hostView.openGLLayer.contentsScale - expected480On1280) < 0.002)

        // 720p on 1920x1080 frame -> 720 / 1080
        hostView.setFrameSize(NSSize(width: 1920, height: 1080))
        controller.setOptions(deinterlaceMode: .auto, audioLang: "en", aspectRatio: "auto", videoResolution: .p720)
        let expected720On1920 = min(nativeScale, max(0.25, 720.0 / 1080.0))
        #expect(abs(hostView.openGLLayer.contentsScale - expected720On1920) < 0.002)
        #expect(controller.readPropertyStringSync("scale") == "bilinear")
        #expect(controller.readPropertyStringSync("cscale") == "")
        #expect(controller.readPropertyStringSync("dscale") == "bilinear")
        #expect(controller.readPropertyStringSync("dither") == "no")
        #expect(controller.readPropertyStringSync("correct-downscaling") == "no")
        #expect(controller.readPropertyStringSync("linear-downscaling") == "no")
        #expect(controller.readPropertyStringSync("sigmoid-upscaling") == "no")
        #expect(controller.readPropertyStringSync("hdr-compute-peak") == "no")

        hostView.setFrameSize(NSSize(width: 720, height: 1080))
        controller.setOptions(deinterlaceMode: .auto, audioLang: "en", aspectRatio: "auto", videoResolution: .p480)
        let splitViewFittedHeight = min(1080.0, 720.0 * 9.0 / 16.0)
        let expected480OnSplitView = min(nativeScale, max(0.25, 480.0 / splitViewFittedHeight))
        #expect(abs(hostView.openGLLayer.contentsScale - expected480OnSplitView) < 0.002)

        hostView.setFrameSize(NSSize(width: 4096, height: 2304))
        #expect(abs(hostView.openGLLayer.contentsScale - 0.25) < 0.002)

        let scaleBeforeZero = hostView.openGLLayer.contentsScale
        hostView.setFrameSize(.zero)
        #expect(hostView.openGLLayer.contentsScale.isFinite)
        #expect(abs(hostView.openGLLayer.contentsScale - scaleBeforeZero) < 0.002)

        hostView.setFrameSize(NSSize(width: 640, height: 360))
        controller.setOptions(deinterlaceMode: .auto, audioLang: "en", aspectRatio: "auto", videoResolution: .p1080)
        #expect(abs(hostView.openGLLayer.contentsScale - nativeScale) < 0.002)

        // 16:10 MacBook fullscreen (1728x1117, fitted 16:9 height = 972) with 1080p cap -> min(nativeScale, 1080 / 972)
        hostView.setFrameSize(NSSize(width: 1728, height: 1117))
        controller.setOptions(deinterlaceMode: .auto, audioLang: "en", aspectRatio: "auto", videoResolution: .p1080)
        let fittedHeight16x10 = min(1117.0, 1728.0 * 9.0 / 16.0)
        let expected1080On16x10 = min(nativeScale, max(0.25, 1080.0 / fittedHeight16x10))
        #expect(abs(hostView.openGLLayer.contentsScale - expected1080On16x10) < 0.002)

        // Verify exact mpv v0.41 defaults restored on .p1080
        #expect(controller.readPropertyStringSync("scale") == "lanczos")
        #expect(controller.readPropertyStringSync("cscale") == "")
        #expect(controller.readPropertyStringSync("dscale") == "hermite")
        #expect(controller.readPropertyStringSync("dither") == "fruit")
        #expect(controller.readPropertyStringSync("correct-downscaling") == "yes")
        #expect(controller.readPropertyStringSync("linear-downscaling") == "yes")
        #expect(controller.readPropertyStringSync("sigmoid-upscaling") == "yes")
        #expect(controller.readPropertyStringSync("hdr-compute-peak") == "auto")

        let dummyWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 720),
            styleMask: [.titled],
            backing: .buffered,
            defer: true
        )
        hostView.setFrameSize(NSSize(width: 1024, height: 576))
        hostView.setMaxRenderPixelHeight(480)
        let inheritWhileCapped1x = hostView.layer(hostView.openGLLayer, shouldInheritContentsScale: 1.0, from: dummyWindow)
        #expect(inheritWhileCapped1x == false)
        #expect(abs(hostView.openGLLayer.contentsScale - (480.0 / 576.0)) < 0.002)

        let inheritWhileCapped2x = hostView.layer(hostView.openGLLayer, shouldInheritContentsScale: 2.0, from: dummyWindow)
        #expect(inheritWhileCapped2x == false)
        #expect(abs(hostView.openGLLayer.contentsScale - (480.0 / 576.0)) < 0.002)

        hostView.setMaxRenderPixelHeight(0)
        #expect(abs(hostView.openGLLayer.contentsScale - nativeScale) < 0.002)
        hostView.setMaxRenderPixelHeight(-480)
        #expect(abs(hostView.openGLLayer.contentsScale - nativeScale) < 0.002)

        let inheritWhenUncapped = hostView.layer(hostView.openGLLayer, shouldInheritContentsScale: 1.0, from: dummyWindow)
        #expect(inheritWhenUncapped == true)
        #expect(abs(hostView.openGLLayer.contentsScale - 1.0) < 0.002)

        let inheritBackToNative = hostView.layer(hostView.openGLLayer, shouldInheritContentsScale: nativeScale, from: dummyWindow)
        #expect(inheritBackToNative == true)
        #expect(abs(hostView.openGLLayer.contentsScale - nativeScale) < 0.002)

        controller.setOptions(deinterlaceMode: .auto, audioLang: "en", aspectRatio: "auto", videoResolution: .p480)
        #expect(controller.readPropertyStringSync("scale") == "bilinear")
        controller.setOptions(deinterlaceMode: .auto, audioLang: "en", aspectRatio: "auto", videoResolution: .original)
        #expect(abs(hostView.openGLLayer.contentsScale - nativeScale) < 0.002)
        #expect(controller.readPropertyStringSync("scale") == "lanczos")
        #expect(controller.readPropertyStringSync("cscale") == "")
        #expect(controller.readPropertyStringSync("dscale") == "hermite")
        #expect(controller.readPropertyStringSync("dither") == "fruit")
        #expect(controller.readPropertyStringSync("correct-downscaling") == "yes")
        #expect(controller.readPropertyStringSync("linear-downscaling") == "yes")
        #expect(controller.readPropertyStringSync("sigmoid-upscaling") == "yes")
        #expect(controller.readPropertyStringSync("hdr-compute-peak") == "auto")
    }

    @Test("Off-MainActor setOptions dispatches contentsScale safely and 3-arg PlaybackBackend defaults to .original")
    func offMainActorSetOptionsAndBackendExtensionDefault() async {
        let (controller, glLayer, nativeScale) = await MainActor.run {
            let hostView = MPVVideoHostView(frame: NSRect(x: 0, y: 0, width: 1024, height: 576))
            let ctrl = MPVPlayerController(hostView: hostView)
            let scale = hostView.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
            return (ctrl, hostView.openGLLayer, scale)
        }
        defer { controller.shutdownSync(timeoutSeconds: 3.0) }

        let expected480 = min(nativeScale, max(0.25, 480.0 / 576.0))
        let ranOffMain = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let offMain = !Thread.isMainThread
                controller.setOptions(deinterlaceMode: .auto, audioLang: "en", aspectRatio: "auto", videoResolution: .p480)
                continuation.resume(returning: offMain)
            }
        }
        #expect(ranOffMain)

        let cappedOffMain = await waitUntil(timeoutSeconds: 2.0) {
            abs(glLayer.contentsScale - expected480) < 0.002
        }
        #expect(cappedOffMain)
        #expect(controller.readPropertyStringSync("scale") == "bilinear")

        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let backend: any PlaybackBackend = controller
                backend.setOptions(deinterlaceMode: .auto, audioLang: "en", aspectRatio: "16:9")
                continuation.resume()
            }
        }

        let restoredToOriginal = await waitUntil(timeoutSeconds: 2.0) {
            abs(glLayer.contentsScale - nativeScale) < 0.002
        }
        #expect(restoredToOriginal)
        #expect(controller.readPropertyStringSync("scale") == "lanczos")
        let aspectVal = Double(controller.readPropertyStringSync("video-aspect-override") ?? "") ?? 0
        #expect(abs(aspectVal - (16.0 / 9.0)) < 0.001)
    }

    @Test("subs-with-matching-audio=forced suppresses matching EN subtitles while auto-selecting VI subtitles")
    func subsWithMatchingAudioForcedPreventsEnglishCCAndSelectsVietnamese() async throws {
        let server = try LoopbackHTTPFileServer(fileURL: try fixtureURL(named: "subs-dual.mkv"))
        defer { server.stop() }

        let controller = await makeTestController()
        defer { controller.shutdownSync(timeoutSeconds: 3.0) }
        #expect(controller.failedOptions.isEmpty, "Unexpected mpv option failures: \(controller.failedOptions)")
        #expect(controller.readPropertyStringSync("subs-with-matching-audio") == "forced")

        let snapshotBox = SnapshotBox()
        let errorBox = ErrorBox()
        controller.onSnapshot = { snapshotBox.update($0) }
        controller.onError = { errorBox.append($0) }

        // 1. English preference on audio=eng + sub=eng + sub=vie -> sid=no (no English CC auto-enabled)
        controller.setOptions(deinterlaceMode: .auto, audioLang: "en", aspectRatio: "auto", videoResolution: .original)
        #expect(controller.readPropertyStringSync("alang") == "en,eng")
        #expect(controller.readPropertyStringSync("slang") == "en,eng")
        controller.load(url: URL(string: "http://127.0.0.1:\(server.port)/subs-dual.mkv?lang=en")!)

        let enLoaded = await waitUntil(timeoutSeconds: 5.0) {
            let s = snapshotBox.latest
            return !s.audioTracks.isEmpty && s.subtitleTracks.count == 2
        }
        #expect(enLoaded, "Expected audio + 2 subtitle tracks; errors: \(errorBox.errors)")
        let enSnap = snapshotBox.latest
        #expect(enSnap.audioTracks.first(where: \.isSelected)?.lang == "eng")
        #expect(enSnap.subtitleTracks.allSatisfy { !$0.isSelected })
        #expect(controller.readPropertyStringSync("sid") == "no")

        controller.stop()
        _ = await waitUntil(timeoutSeconds: 2.0) { !snapshotBox.latest.isPlaying }

        // 2. Vietnamese preference on audio=eng + sub=eng + sub=vie -> audio=eng, sub=vie auto-selected
        controller.setOptions(deinterlaceMode: .auto, audioLang: "vi", aspectRatio: "auto", videoResolution: .original)
        #expect(controller.readPropertyStringSync("alang") == "vi,vie,en,eng")
        #expect(controller.readPropertyStringSync("slang") == "vi,vie")
        controller.load(url: URL(string: "http://127.0.0.1:\(server.port)/subs-dual.mkv?lang=vi")!)

        let viLoaded = await waitUntil(timeoutSeconds: 5.0) {
            let s = snapshotBox.latest
            return !s.audioTracks.isEmpty
                && s.subtitleTracks.contains(where: { $0.lang == "vie" && $0.isSelected })
        }
        #expect(viLoaded, "Expected Vietnamese subtitle to auto-select; tracks=\(snapshotBox.latest.subtitleTracks), errors=\(errorBox.errors)")
        let viSnap = snapshotBox.latest
        #expect(viSnap.audioTracks.first(where: \.isSelected)?.lang == "eng")
        #expect(viSnap.subtitleTracks.first(where: \.isSelected)?.lang == "vie")

        controller.stop()
        _ = await waitUntil(timeoutSeconds: 2.0) { !snapshotBox.latest.isPlaying }

        controller.setOptions(deinterlaceMode: .auto, audioLang: "und", aspectRatio: "auto", videoResolution: .original)
        #expect(controller.readPropertyStringSync("alang") == "")
        #expect(controller.readPropertyStringSync("slang") == "")
        controller.load(url: URL(string: "http://127.0.0.1:\(server.port)/subs-dual.mkv?lang=und")!)

        let undLoaded = await waitUntil(timeoutSeconds: 5.0) {
            let s = snapshotBox.latest
            return !s.audioTracks.isEmpty && s.subtitleTracks.count == 2 && s.subtitleTracks.allSatisfy { !$0.isSelected }
        }
        #expect(undLoaded, "Expected no subtitle auto-selected for und; tracks=\(snapshotBox.latest.subtitleTracks)")
        #expect(controller.readPropertyStringSync("sid") == "no")

        controller.stop()
        _ = await waitUntil(timeoutSeconds: 2.0) { !snapshotBox.latest.isPlaying }

        controller.setOptions(deinterlaceMode: .auto, audioLang: "fr", aspectRatio: "auto", videoResolution: .original)
        #expect(controller.readPropertyStringSync("alang") == "fr,fra,fre")
        #expect(controller.readPropertyStringSync("slang") == "fr,fra,fre")
        controller.load(url: URL(string: "http://127.0.0.1:\(server.port)/subs-dual.mkv?lang=fr")!)

        let frLoaded = await waitUntil(timeoutSeconds: 5.0) {
            let s = snapshotBox.latest
            return !s.audioTracks.isEmpty && s.subtitleTracks.count == 2 && s.subtitleTracks.allSatisfy { !$0.isSelected }
        }
        #expect(frLoaded, "Expected no fallback subtitle for unavailable fr; tracks=\(snapshotBox.latest.subtitleTracks)")
        #expect(controller.readPropertyStringSync("sid") == "no")
        #expect(errorBox.errors.isEmpty)
    }
}
