import Darwin
import Foundation

/// Retains an upstream socket fd plus an optional owner object (such as `VZVirtioSocketConnection`)
/// so the underlying virtualization socket cannot be closed prematurely while bridged (E12).
internal final class UpstreamSocketHandle: @unchecked Sendable {
    let fd: Int32
    private let lock = NSLock()
    private var closed = false
    private var onClose: (@Sendable () -> Void)?

    init(fd: Int32, onClose: (@Sendable () -> Void)? = nil) {
        self.fd = fd
        self.onClose = onClose
    }

    func closeOnce() {
        lock.lock()
        let alreadyClosed = closed
        closed = true
        let callback = onClose
        onClose = nil
        lock.unlock()

        if !alreadyClosed {
            if fd >= 0 {
                _ = Darwin.close(fd)
            }
            callback?()
        }
    }

    deinit {
        closeOnce()
    }
}

/// Pure-POSIX localhost TCP (`127.0.0.1:0`) to upstream vsock bridge.
///
/// Hardening implemented:
/// - Strict `127.0.0.1:0` ephemeral bind (E5, S1)
/// - `SIGPIPE` ignored process-wide + `SO_NOSIGPIPE` on every socket (E6)
/// - First-request HTTP CSRF/DNS-rebinding guard validating `Host` and `Origin` (E25)
/// - Two blocking threads per active pair with 64 KB buffers, TCP half-close, and immediate `shutdown(SHUT_RDWR)` teardown (S9)
public final class VsockTCPBridge: @unchecked Sendable {
    private static let ignoreSIGPIPEOnce: Void = {
        _ = Darwin.signal(SIGPIPE, SIG_IGN)
    }()

    private static let bufferSize = 64 * 1024
    private static let maxHeaderBytes = 16 * 1024
    private static let forbiddenResponse = Data(
        "HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8
    )
    private static let badGatewayResponse = Data(
        "HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8
    )

    private let connectUpstreamHandle: @Sendable () throws -> UpstreamSocketHandle
    private let listenFD: Int32
    private let wakeReadFD: Int32
    private let wakeWriteFD: Int32
    private let boundPort: UInt16

    private let stateLock = NSLock()
    private var isStarted = false
    private var isStopped = false
    private var acceptThread: Thread?
    private var activeFDs: Set<Int32> = []
    private let activeConnectionsGroup = DispatchGroup()

    public var localPort: UInt16 {
        boundPort
    }

    public convenience init(connectUpstream: @escaping @Sendable () throws -> Int32) throws {
        try self.init(connectUpstreamHandle: {
            let fd = try connectUpstream()
            return UpstreamSocketHandle(fd: fd)
        })
    }

    internal init(connectUpstreamHandle: @escaping @Sendable () throws -> UpstreamSocketHandle) throws {
        _ = Self.ignoreSIGPIPEOnce
        self.connectUpstreamHandle = connectUpstreamHandle

        var wakeFDs: [Int32] = [-1, -1]
        guard Darwin.pipe(&wakeFDs) == 0 else {
            throw EngineProviderError.bridgeFailed("pipe() failed: errno \(errno)")
        }
        Self.setNonBlocking(wakeFDs[0])
        Self.setNonBlocking(wakeFDs[1])

        let sock = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard sock >= 0 else {
            let err = errno
            _ = Darwin.close(wakeFDs[0])
            _ = Darwin.close(wakeFDs[1])
            throw EngineProviderError.bridgeFailed("socket() failed: errno \(err)")
        }

        Self.setNoSigPipe(sock)
        var reuseAddr: Int32 = 1
        _ = Darwin.setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &reuseAddr, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(0).bigEndian
        addr.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)

        let bindResult = withUnsafePointer(to: &addr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(sock, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            let err = errno
            _ = Darwin.close(sock)
            _ = Darwin.close(wakeFDs[0])
            _ = Darwin.close(wakeFDs[1])
            throw EngineProviderError.bridgeFailed("bind(127.0.0.1:0) failed: errno \(err)")
        }

        guard Darwin.listen(sock, 128) == 0 else {
            let err = errno
            _ = Darwin.close(sock)
            _ = Darwin.close(wakeFDs[0])
            _ = Darwin.close(wakeFDs[1])
            throw EngineProviderError.bridgeFailed("listen() failed: errno \(err)")
        }

        var boundAddr = sockaddr_in()
        var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &boundAddr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.getsockname(sock, sockPtr, &boundLen)
            }
        }
        guard nameResult == 0 else {
            let err = errno
            _ = Darwin.close(sock)
            _ = Darwin.close(wakeFDs[0])
            _ = Darwin.close(wakeFDs[1])
            throw EngineProviderError.bridgeFailed("getsockname() failed: errno \(err)")
        }

        self.listenFD = sock
        self.wakeReadFD = wakeFDs[0]
        self.wakeWriteFD = wakeFDs[1]
        self.boundPort = UInt16(bigEndian: boundAddr.sin_port)
    }

    deinit {
        stop()
    }

    public func startAccepting() {
        stateLock.lock()
        guard !isStarted && !isStopped else {
            stateLock.unlock()
            return
        }
        isStarted = true
        let thread = Thread { [weak self] in
            self?.acceptLoop()
        }
        thread.name = "AcePlay.VsockTCPBridge.accept.\(boundPort)"
        acceptThread = thread
        stateLock.unlock()
        thread.start()
    }

    public func stop() {
        stateLock.lock()
        if isStopped {
            stateLock.unlock()
            return
        }
        isStopped = true
        let fdsToWake = Array(activeFDs)
        stateLock.unlock()

        // Wake the poll() accept loop immediately.
        var wakeByte: UInt8 = 1
        _ = Darwin.write(wakeWriteFD, &wakeByte, 1)

        // Shutdown listener and every active bridged fd so blocked reads/writes wake up immediately (S9).
        _ = Darwin.shutdown(listenFD, SHUT_RDWR)
        for fd in fdsToWake {
            _ = Darwin.shutdown(fd, SHUT_RDWR)
        }

        // Wait briefly for in-flight connection worker threads to unwind and close their fds.
        _ = activeConnectionsGroup.wait(timeout: .now() + .seconds(2))

        _ = Darwin.close(listenFD)
        _ = Darwin.close(wakeReadFD)
        _ = Darwin.close(wakeWriteFD)
    }

    // MARK: - Accept Loop

    private func acceptLoop() {
        var pollFDs: [pollfd] = [
            pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0),
            pollfd(fd: wakeReadFD, events: Int16(POLLIN), revents: 0),
        ]

        while !stopped() {
            pollFDs[0].revents = 0
            pollFDs[1].revents = 0

            let ready = Darwin.poll(&pollFDs, nfds_t(pollFDs.count), -1)
            if ready < 0 {
                if errno == EINTR {
                    continue
                }
                break
            }
            if (pollFDs[1].revents & Int16(POLLIN | POLLHUP | POLLERR)) != 0 {
                break
            }
            if (pollFDs[0].revents & Int16(POLLERR | POLLNVAL)) != 0 {
                break
            }
            guard (pollFDs[0].revents & Int16(POLLIN)) != 0 else {
                continue
            }

            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr -> Int32 in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.accept(listenFD, sockPtr, &clientLen)
                }
            }
            if clientFD < 0 {
                if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK {
                    continue
                }
                break
            }

            if stopped() {
                _ = Darwin.close(clientFD)
                break
            }

            Self.setNoSigPipe(clientFD)
            var noDelay: Int32 = 1
            _ = Darwin.setsockopt(clientFD, IPPROTO_TCP, TCP_NODELAY, &noDelay, socklen_t(MemoryLayout<Int32>.size))

            activeConnectionsGroup.enter()
            let worker = Thread { [weak self] in
                guard let self else {
                    _ = Darwin.close(clientFD)
                    return
                }
                defer { self.activeConnectionsGroup.leave() }
                self.handleClient(clientFD: clientFD)
            }
            worker.name = "AcePlay.VsockTCPBridge.c2u.\(clientFD)"
            worker.start()
        }
    }

    // MARK: - Per-Connection CSRF Guard + Bidirectional Pumping (E25, S9)

    private func handleClient(clientFD: Int32) {
        registerActiveFD(clientFD)
        var shouldCloseClient = true
        defer {
            unregisterActiveFD(clientFD)
            if shouldCloseClient {
                _ = Darwin.close(clientFD)
            }
        }

        // 1. Read first HTTP request header block with a bounded timeout so slow clients cannot stall teardown.
        Self.setReadTimeout(clientFD, seconds: 5)
        guard let initialChunk = readInitialHTTPHeaders(from: clientFD) else {
            return
        }
        Self.setReadTimeout(clientFD, seconds: 0)

        // 2. Enforce Host & Origin CSRF / DNS-rebinding policy (E25).
        guard Self.validateFirstHTTPRequestHeaders(initialChunk, allowedPort: boundPort) else {
            _ = Self.writeAll(fd: clientFD, data: Self.forbiddenResponse)
            _ = Darwin.shutdown(clientFD, SHUT_RDWR)
            return
        }

        // 3. Connect upstream (vsock) only after request passes CSRF validation.
        let upstreamHandle: UpstreamSocketHandle
        do {
            upstreamHandle = try connectUpstreamHandle()
        } catch {
            _ = Self.writeAll(fd: clientFD, data: Self.badGatewayResponse)
            _ = Darwin.shutdown(clientFD, SHUT_RDWR)
            return
        }

        let upstreamFD = upstreamHandle.fd
        Self.setNoSigPipe(upstreamFD)
        registerActiveFD(upstreamFD)
        defer {
            unregisterActiveFD(upstreamFD)
            upstreamHandle.closeOnce()
        }

        if stopped() {
            return
        }

        // 4. Forward initial validated bytes to upstream before spawning reverse pump.
        guard Self.writeAll(fd: upstreamFD, data: initialChunk) else {
            _ = Darwin.shutdown(clientFD, SHUT_RDWR)
            _ = Darwin.shutdown(upstreamFD, SHUT_RDWR)
            return
        }

        // 5. Two blocking threads/pair: current thread pumps client -> upstream, sibling pumps upstream -> client (S9).
        let reverseDone = DispatchSemaphore(value: 0)
        let reverseThread = Thread {
            defer { reverseDone.signal() }
            Self.pump(from: upstreamFD, to: clientFD)
        }
        reverseThread.name = "AcePlay.VsockTCPBridge.u2c.\(clientFD)"
        reverseThread.start()

        Self.pump(from: clientFD, to: upstreamFD)
        reverseDone.wait()

        shouldCloseClient = true
    }

    private func readInitialHTTPHeaders(from fd: Int32) -> Data? {
        var accumulated = Data()
        accumulated.reserveCapacity(4096)

        let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: 4096)
        defer { buf.deallocate() }

        let crlfcrlf = Data([0x0D, 0x0A, 0x0D, 0x0A])
        let lflf = Data([0x0A, 0x0A])

        while accumulated.count < Self.maxHeaderBytes {
            if stopped() {
                return nil
            }
            let n = Darwin.read(fd, buf, min(4096, Self.maxHeaderBytes - accumulated.count))
            if n < 0 {
                if errno == EINTR {
                    continue
                }
                return nil
            }
            if n == 0 {
                return accumulated.isEmpty ? nil : accumulated
            }
            accumulated.append(buf, count: n)
            if accumulated.range(of: crlfcrlf) != nil || accumulated.range(of: lflf) != nil {
                return accumulated
            }
        }
        // Oversized header without terminator -> fail closed (403)
        return accumulated
    }

    /// Validates first HTTP request headers per E25:
    /// - Must contain exactly one `Host` header equal to `127.0.0.1:<port>` or `localhost:<port>` (case-insensitive)
    /// - If any `Origin` header is present, every value must be `"null"` (case-insensitive)
    internal static func validateFirstHTTPRequestHeaders(_ rawRequest: Data, allowedPort: UInt16) -> Bool {
        let crlfcrlf = Data([0x0D, 0x0A, 0x0D, 0x0A])
        let lflf = Data([0x0A, 0x0A])

        let headerSlice: Data
        if let range = rawRequest.range(of: crlfcrlf) {
            headerSlice = rawRequest.subdata(in: rawRequest.startIndex..<range.lowerBound)
        } else if let range = rawRequest.range(of: lflf) {
            headerSlice = rawRequest.subdata(in: rawRequest.startIndex..<range.lowerBound)
        } else {
            return false
        }

        guard let headerText = String(data: headerSlice, encoding: .utf8)
                ?? String(data: headerSlice, encoding: .isoLatin1) else {
            return false
        }

        let lines = headerText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
        guard let requestLine = lines.first, requestLine.contains(" HTTP/") else {
            return false
        }

        let allowedHosts: Set<String> = [
            "127.0.0.1:\(allowedPort)",
            "localhost:\(allowedPort)",
        ]

        var matchedHostCount = 0
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else {
                continue
            }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces).lowercased()

            if name == "host" {
                matchedHostCount += 1
                if !allowedHosts.contains(value) {
                    return false
                }
            } else if name == "origin" {
                if value != "null" {
                    return false
                }
            }
        }

        return matchedHostCount == 1
    }

    private static func pump(from srcFD: Int32, to dstFD: Int32) {
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }

        while true {
            let n = Darwin.read(srcFD, buffer, bufferSize)
            if n < 0 {
                if errno == EINTR {
                    continue
                }
                // Peer reset or teardown -> propagate shutdown to wake sibling direction.
                _ = Darwin.shutdown(dstFD, SHUT_WR)
                return
            }
            if n == 0 {
                // Clean EOF -> TCP half-close on destination (S9).
                _ = Darwin.shutdown(dstFD, SHUT_WR)
                return
            }

            if !writeBuffer(fd: dstFD, ptr: buffer, count: n) {
                // Destination closed/EPIPE/ECONNRESET -> abort both directions cleanly (E6, S9).
                _ = Darwin.shutdown(srcFD, SHUT_RDWR)
                _ = Darwin.shutdown(dstFD, SHUT_RDWR)
                return
            }
        }
    }

    private static func writeAll(fd: Int32, data: Data) -> Bool {
        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                return true
            }
            return writeBuffer(fd: fd, ptr: base, count: rawBuf.count)
        }
    }

    private static func writeBuffer(fd: Int32, ptr: UnsafePointer<UInt8>, count: Int) -> Bool {
        var offset = 0
        while offset < count {
            let written = Darwin.write(fd, ptr.advanced(by: offset), count - offset)
            if written < 0 {
                if errno == EINTR {
                    continue
                }
                // EPIPE, ECONNRESET, etc. are treated as normal close (E6).
                return false
            }
            if written == 0 {
                return false
            }
            offset += written
        }
        return true
    }

    // MARK: - Helpers

    private func stopped() -> Bool {
        stateLock.lock()
        let value = isStopped
        stateLock.unlock()
        return value
    }

    private func registerActiveFD(_ fd: Int32) {
        stateLock.lock()
        activeFDs.insert(fd)
        let alreadyStopped = isStopped
        stateLock.unlock()
        if alreadyStopped {
            _ = Darwin.shutdown(fd, SHUT_RDWR)
        }
    }

    private func unregisterActiveFD(_ fd: Int32) {
        stateLock.lock()
        activeFDs.remove(fd)
        stateLock.unlock()
    }

    private static func setNoSigPipe(_ fd: Int32) {
        var one: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    }

    private static func setNonBlocking(_ fd: Int32) {
        let flags = Darwin.fcntl(fd, F_GETFL)
        if flags >= 0 {
            _ = Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
    }

    private static func setReadTimeout(_ fd: Int32, seconds: Int) {
        var tv = timeval(tv_sec: seconds, tv_usec: 0)
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }
}
