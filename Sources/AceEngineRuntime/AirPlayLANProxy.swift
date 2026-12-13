import Darwin
import Foundation

public enum AirPlayLANProxyError: Error, LocalizedError, Sendable, Equatable {
    case invalidEngineURL
    case noLANInterface
    case socketFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidEngineURL:
            return "Invalid engine URL for AirPlay proxy."
        case .noLANInterface:
            return "No active Wi-Fi or Ethernet LAN interface found for AirPlay."
        case .socketFailed(let detail):
            return "AirPlay proxy socket error: \(detail)"
        }
    }
}

internal struct NetworkInterfaceCandidate: Sendable, Equatable {
    let name: String
    let ipv4: String
    let flags: UInt32
}

private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

public final class AirPlayLANProxy: @unchecked Sendable {
    private static let ignoreSIGPIPEOnce: Void = {
        _ = Darwin.signal(SIGPIPE, SIG_IGN)
    }()

    private static let maxHeaderBytes = 16 * 1024
    private static let maxPlaylistBytes = 4 * 1024 * 1024
    private static let streamChunkSize = 64 * 1024
    private static let maxConcurrentClients = 16
    private static let headerTimeoutSeconds = 5

    public let engineBaseURL: URL
    public let token: String
    public let lanIP: String

    private let engineHost: String
    private let enginePort: Int
    private let engineHostHeader: String

    private let listenFD: Int32
    private let wakeReadFD: Int32
    private let wakeWriteFD: Int32
    private let boundPort: UInt16

    private let urlSession: URLSession
    private let redirectDelegate: NoRedirectDelegate
    private let ioQueue = DispatchQueue(label: "AcePlay.AirPlayLANProxy.io", attributes: .concurrent)

    private let stateLock = NSLock()
    private var isStarted = false
    private var isStopped = false
    private var acceptThread: Thread?
    private var activeFDs: Set<Int32> = []
    private var activeTasks: [Int32: Task<Void, Never>] = [:]
    private var activeClientCount = 0
    private let activeConnectionsGroup = DispatchGroup()

    public var port: UInt16 {
        boundPort
    }

    public init(
        engineBaseURL: URL,
        token: String? = nil,
        lanIPOverride: String? = nil
    ) throws {
        _ = Self.ignoreSIGPIPEOnce

        guard let components = URLComponents(url: engineBaseURL, resolvingAgainstBaseURL: false),
              let host = components.percentEncodedHost,
              !host.isEmpty
        else {
            throw AirPlayLANProxyError.invalidEngineURL
        }

        let resolvedLANIP: String
        if let override = lanIPOverride, !override.isEmpty {
            resolvedLANIP = override
        } else if let detected = Self.resolveLANIPv4() {
            resolvedLANIP = detected
        } else {
            throw AirPlayLANProxyError.noLANInterface
        }

        var wakeFDs: [Int32] = [-1, -1]
        guard Darwin.pipe(&wakeFDs) == 0 else {
            throw AirPlayLANProxyError.socketFailed("pipe() failed: errno \(errno)")
        }
        Self.setNonBlocking(wakeFDs[0])
        Self.setNonBlocking(wakeFDs[1])

        let sock = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard sock >= 0 else {
            let err = errno
            _ = Darwin.close(wakeFDs[0])
            _ = Darwin.close(wakeFDs[1])
            throw AirPlayLANProxyError.socketFailed("socket() failed: errno \(err)")
        }

        Self.setNoSigPipe(sock)
        var reuseAddr: Int32 = 1
        _ = Darwin.setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &reuseAddr, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(0).bigEndian
        addr.sin_addr = in_addr(s_addr: INADDR_ANY.bigEndian)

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
            throw AirPlayLANProxyError.socketFailed("bind(0.0.0.0:0) failed: errno \(err)")
        }

        guard Darwin.listen(sock, 32) == 0 else {
            let err = errno
            _ = Darwin.close(sock)
            _ = Darwin.close(wakeFDs[0])
            _ = Darwin.close(wakeFDs[1])
            throw AirPlayLANProxyError.socketFailed("listen() failed: errno \(err)")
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
            throw AirPlayLANProxyError.socketFailed("getsockname() failed: errno \(err)")
        }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        configuration.httpMaximumConnectionsPerHost = 6
        configuration.timeoutIntervalForRequest = 45
        configuration.timeoutIntervalForResource = 300
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil

        let delegate = NoRedirectDelegate()

        self.engineBaseURL = engineBaseURL
        self.engineHost = host
        self.enginePort = components.port ?? 80
        self.engineHostHeader = components.port.map { "\(host):\($0)" } ?? host
        self.token = token ?? Self.generateToken()
        self.lanIP = resolvedLANIP
        self.listenFD = sock
        self.wakeReadFD = wakeFDs[0]
        self.wakeWriteFD = wakeFDs[1]
        self.boundPort = UInt16(bigEndian: boundAddr.sin_port)
        self.redirectDelegate = delegate
        self.urlSession = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    }

    deinit {
        stop()
    }

    public func start() {
        stateLock.lock()
        guard !isStarted && !isStopped else {
            stateLock.unlock()
            return
        }
        isStarted = true
        let thread = Thread { [weak self] in
            self?.acceptLoop()
        }
        thread.name = "AcePlay.AirPlayLANProxy.accept.\(boundPort)"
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

        _ = Darwin.shutdown(listenFD, SHUT_RDWR)
        for fd in activeFDs {
            _ = Darwin.shutdown(fd, SHUT_RDWR)
        }
        let tasksToCancel = Array(activeTasks.values)
        activeTasks.removeAll()
        stateLock.unlock()

        for task in tasksToCancel {
            task.cancel()
        }

        urlSession.invalidateAndCancel()

        var wakeByte: UInt8 = 1
        _ = Darwin.write(wakeWriteFD, &wakeByte, 1)

        _ = activeConnectionsGroup.wait(timeout: .now() + .seconds(2))

        _ = Darwin.close(listenFD)
        _ = Darwin.close(wakeReadFD)
        _ = Darwin.close(wakeWriteFD)
    }

    public func proxyURL(for engineURL: URL) -> URL? {
        guard let components = URLComponents(url: engineURL, resolvingAgainstBaseURL: false) else {
            return nil
        }
        let path = components.percentEncodedPath
        guard Self.isAllowedUpstreamPath(path) else {
            return nil
        }
        var out = URLComponents()
        out.scheme = "http"
        out.host = lanIP
        out.port = Int(boundPort)
        out.percentEncodedPath = "/\(token)\(path)"
        out.percentEncodedQuery = components.percentEncodedQuery
        return out.url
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

            Self.setNoSigPipe(clientFD)
            var noDelay: Int32 = 1
            _ = Darwin.setsockopt(clientFD, IPPROTO_TCP, TCP_NODELAY, &noDelay, socklen_t(MemoryLayout<Int32>.size))

            stateLock.lock()
            if isStopped {
                stateLock.unlock()
                _ = Darwin.close(clientFD)
                break
            }
            if activeClientCount >= Self.maxConcurrentClients {
                stateLock.unlock()
                _ = Self.writeAll(fd: clientFD, data: Self.simpleResponse(status: 503, reason: "Service Unavailable"))
                _ = Darwin.shutdown(clientFD, SHUT_RDWR)
                _ = Darwin.close(clientFD)
                continue
            }

            activeClientCount += 1
            activeFDs.insert(clientFD)
            let group = activeConnectionsGroup
            group.enter()

            let task = Task.detached(priority: .userInitiated) { [weak self] in
                guard let self else {
                    _ = Darwin.close(clientFD)
                    group.leave()
                    return
                }
                await self.handleClient(clientFD: clientFD)
            }
            activeTasks[clientFD] = task
            stateLock.unlock()
        }
    }

    // MARK: - Client Handling

    private func handleClient(clientFD: Int32) async {
        defer {
            stateLock.withLock {
                activeTasks.removeValue(forKey: clientFD)
                activeFDs.remove(clientFD)
                activeClientCount = max(0, activeClientCount - 1)
            }
            _ = Darwin.shutdown(clientFD, SHUT_RDWR)
            _ = Darwin.close(clientFD)
            activeConnectionsGroup.leave()
        }

        // Advertise the exact local IPv4 interface the peer connected to so multi-NIC Macs always route back cleanly.
        let advertisedIP = Self.localIPv4(for: clientFD) ?? lanIP

        guard let rawHeaderData = await readRequestHeaders(from: clientFD) else {
            return
        }

        switch Self.parseAndValidateRequest(rawHeaderData, expectedToken: token) {
        case .rejected(let status, let reason, let extraHeaders):
            _ = await writeAllAsync(
                fd: clientFD,
                data: Self.simpleResponse(status: status, reason: reason, extraHeaders: extraHeaders)
            )
            return

        case .valid(let parsed):
            await forwardToUpstream(
                parsed,
                clientFD: clientFD,
                advertisedIP: advertisedIP
            )
        }
    }

    private func forwardToUpstream(
        _ request: ParsedClientRequest,
        clientFD: Int32,
        advertisedIP: String
    ) async {
        var components = URLComponents()
        components.scheme = "http"
        components.percentEncodedHost = engineHost
        components.port = engineBaseURL.port
        components.percentEncodedPath = request.upstreamPath
        components.percentEncodedQuery = request.rawQuery

        guard let upstreamURL = components.url else {
            _ = await writeAllAsync(fd: clientFD, data: Self.simpleResponse(status: 400, reason: "Bad Request"))
            return
        }

        // Always issue GET upstream: VideoHTTPServer.do_HEAD returns 501 for /ace/* and /hls/*.
        var upstreamRequest = URLRequest(url: upstreamURL)
        upstreamRequest.httpMethod = "GET"
        upstreamRequest.setValue(engineHostHeader, forHTTPHeaderField: "Host")
        upstreamRequest.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let rangeHeader = request.rangeHeader {
            upstreamRequest.setValue(rangeHeader, forHTTPHeaderField: "Range")
        }

        do {
            let (asyncBytes, urlResponse) = try await urlSession.bytes(for: upstreamRequest)
            guard let httpResponse = urlResponse as? HTTPURLResponse else {
                asyncBytes.task.cancel()
                _ = await writeAllAsync(fd: clientFD, data: Self.simpleResponse(status: 502, reason: "Bad Gateway"))
                return
            }

            let statusCode = httpResponse.statusCode
            let reason = HTTPURLResponse.localizedString(forStatusCode: statusCode)

            if Self.redirectStatusCodes.contains(statusCode) {
                asyncBytes.task.cancel()
                var headers: [(String, String)] = []
                if let location = httpResponse.value(forHTTPHeaderField: "Location") {
                    let rewritten = Self.rewriteURI(
                        location,
                        advertisedIP: advertisedIP,
                        proxyPort: boundPort,
                        token: token,
                        engineHost: engineHost,
                        enginePort: enginePort
                    )
                    headers.append(("Location", rewritten))
                }
                headers.append(("Content-Length", "0"))
                headers.append(("Connection", "close"))
                _ = await writeAllAsync(fd: clientFD, data: Self.buildHeaderBlock(status: statusCode, reason: reason, headers: headers))
                return
            }

            let contentType = httpResponse.value(forHTTPHeaderField: "Content-Type") ?? ""
            let isPlaylist = (200..<300).contains(statusCode)
                && (request.upstreamPath.lowercased().hasSuffix(".m3u8")
                    || contentType.lowercased().contains("mpegurl"))

            if isPlaylist {
                var bodyData = Data()
                bodyData.reserveCapacity(4096)
                for try await byte in asyncBytes {
                    if (bodyData.count & 0xFFF) == 0 && (stopped() || Task.isCancelled) {
                        asyncBytes.task.cancel()
                        return
                    }
                    bodyData.append(byte)
                    if bodyData.count > Self.maxPlaylistBytes {
                        asyncBytes.task.cancel()
                        _ = await writeAllAsync(fd: clientFD, data: Self.simpleResponse(status: 502, reason: "Bad Gateway"))
                        return
                    }
                }

                let text = String(data: bodyData, encoding: .utf8)
                    ?? String(data: bodyData, encoding: .isoLatin1)
                    ?? ""
                let rewrittenText = Self.rewriteM3U8Playlist(
                    text,
                    advertisedIP: advertisedIP,
                    proxyPort: boundPort,
                    token: token,
                    engineHost: engineHost,
                    enginePort: enginePort
                )
                let rewrittenData = Data(rewrittenText.utf8)

                var headers: [(String, String)] = [
                    ("Content-Type", contentType.isEmpty ? "application/vnd.apple.mpegurl" : contentType),
                    ("Content-Length", "\(rewrittenData.count)"),
                    ("Cache-Control", "no-cache"),
                    ("Connection", "close"),
                ]
                if let acceptRanges = httpResponse.value(forHTTPHeaderField: "Accept-Ranges") {
                    headers.append(("Accept-Ranges", acceptRanges))
                }

                let headerBlock = Self.buildHeaderBlock(status: statusCode, reason: reason, headers: headers)
                guard await writeAllAsync(fd: clientFD, data: headerBlock) else {
                    return
                }
                if !request.isHEAD && !rewrittenData.isEmpty {
                    _ = await writeAllAsync(fd: clientFD, data: rewrittenData)
                }
                return
            }

            // Binary / non-playlist response (e.g. .ts segments, 206 Partial Content, errors).
            var headers: [(String, String)] = []
            if !contentType.isEmpty {
                headers.append(("Content-Type", contentType))
            }
            if let contentLength = httpResponse.value(forHTTPHeaderField: "Content-Length") {
                headers.append(("Content-Length", contentLength))
            }
            if let contentRange = httpResponse.value(forHTTPHeaderField: "Content-Range") {
                headers.append(("Content-Range", contentRange))
            }
            if let acceptRanges = httpResponse.value(forHTTPHeaderField: "Accept-Ranges") {
                headers.append(("Accept-Ranges", acceptRanges))
            }
            if let cacheControl = httpResponse.value(forHTTPHeaderField: "Cache-Control") {
                headers.append(("Cache-Control", cacheControl))
            }
            headers.append(("Connection", "close"))

            let headerBlock = Self.buildHeaderBlock(status: statusCode, reason: reason, headers: headers)
            guard await writeAllAsync(fd: clientFD, data: headerBlock) else {
                asyncBytes.task.cancel()
                return
            }

            if request.isHEAD {
                asyncBytes.task.cancel()
                return
            }

            var chunk = Data()
            chunk.reserveCapacity(Self.streamChunkSize)
            for try await byte in asyncBytes {
                if (chunk.count & 0xFFF) == 0 && (stopped() || Task.isCancelled) {
                    asyncBytes.task.cancel()
                    return
                }
                chunk.append(byte)
                if chunk.count >= Self.streamChunkSize {
                    let toSend = chunk
                    chunk = Data()
                    chunk.reserveCapacity(Self.streamChunkSize)
                    if !(await writeAllAsync(fd: clientFD, data: toSend)) {
                        asyncBytes.task.cancel()
                        return
                    }
                }
            }
            if !chunk.isEmpty {
                _ = await writeAllAsync(fd: clientFD, data: chunk)
            }
        } catch is CancellationError {
            return
        } catch {
            if !stopped() {
                _ = await writeAllAsync(fd: clientFD, data: Self.simpleResponse(status: 502, reason: "Bad Gateway"))
            }
        }
    }

    // MARK: - Request Validation & Path Hardening

    internal struct ParsedClientRequest: Equatable {
        let isHEAD: Bool
        let upstreamPath: String
        let rawQuery: String?
        let rangeHeader: String?
    }

    internal enum RequestValidationResult: Equatable {
        case valid(ParsedClientRequest)
        case rejected(status: Int, reason: String, extraHeaders: [(String, String)])

        static func == (lhs: RequestValidationResult, rhs: RequestValidationResult) -> Bool {
            switch (lhs, rhs) {
            case (.valid(let a), .valid(let b)):
                return a == b
            case (.rejected(let s1, let r1, let h1), .rejected(let s2, let r2, let h2)):
                return s1 == s2 && r1 == r2 && h1.count == h2.count
                    && zip(h1, h2).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
            default:
                return false
            }
        }
    }

    internal static func parseAndValidateRequest(
        _ rawRequest: Data,
        expectedToken: String
    ) -> RequestValidationResult {
        let crlfcrlf = Data([0x0D, 0x0A, 0x0D, 0x0A])
        let lflf = Data([0x0A, 0x0A])

        let headerSlice: Data
        if let range = rawRequest.range(of: crlfcrlf) {
            headerSlice = rawRequest.subdata(in: rawRequest.startIndex..<range.lowerBound)
        } else if let range = rawRequest.range(of: lflf) {
            headerSlice = rawRequest.subdata(in: rawRequest.startIndex..<range.lowerBound)
        } else {
            return .rejected(status: 400, reason: "Bad Request", extraHeaders: [])
        }

        guard let headerText = String(data: headerSlice, encoding: .utf8)
                ?? String(data: headerSlice, encoding: .isoLatin1) else {
            return .rejected(status: 400, reason: "Bad Request", extraHeaders: [])
        }

        let lines = headerText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
        guard let requestLine = lines.first else {
            return .rejected(status: 400, reason: "Bad Request", extraHeaders: [])
        }

        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[2].hasPrefix("HTTP/") else {
            return .rejected(status: 400, reason: "Bad Request", extraHeaders: [])
        }

        let method = String(parts[0])
        let rawTarget = String(parts[1])

        // Reject traversal, backslashes, control chars, and encoded dots/slashes BEFORE token or whitelist checks.
        guard rawTarget.hasPrefix("/") else {
            return .rejected(status: 400, reason: "Bad Request", extraHeaders: [])
        }
        for byte in rawTarget.utf8 {
            if byte < 0x20 || byte == 0x7F || byte == 0x5C {
                return .rejected(status: 400, reason: "Bad Request", extraHeaders: [])
            }
        }

        let rawPath: String
        let rawQuery: String?
        if let qIdx = rawTarget.firstIndex(of: "?") {
            rawPath = String(rawTarget[..<qIdx])
            let querySlice = rawTarget[rawTarget.index(after: qIdx)...]
            rawQuery = querySlice.isEmpty ? nil : String(querySlice)
        } else {
            rawPath = rawTarget
            rawQuery = nil
        }

        let lowerPath = rawPath.lowercased()
        if lowerPath.contains("%2e") || lowerPath.contains("%2f") || lowerPath.contains("%5c") {
            return .rejected(status: 400, reason: "Bad Request", extraHeaders: [])
        }

        let pathSegments = rawPath.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        if pathSegments.contains(where: { $0 == "." || $0 == ".." }) {
            return .rejected(status: 400, reason: "Bad Request", extraHeaders: [])
        }
        if rawPath.contains("//") {
            return .rejected(status: 400, reason: "Bad Request", extraHeaders: [])
        }

        guard method == "GET" || method == "HEAD" else {
            return .rejected(status: 405, reason: "Method Not Allowed", extraHeaders: [("Allow", "GET, HEAD")])
        }

        guard let firstSegment = pathSegments.first,
              constantTimeEquals(String(firstSegment), expectedToken) else {
            return .rejected(status: 403, reason: "Forbidden", extraHeaders: [])
        }

        let remainingSegments = pathSegments.dropFirst()
        let upstreamPath = "/" + remainingSegments.joined(separator: "/")
        guard isAllowedUpstreamPath(upstreamPath) else {
            return .rejected(status: 404, reason: "Not Found", extraHeaders: [])
        }

        var rangeHeader: String?
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            if name == "range" {
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                if !value.isEmpty {
                    rangeHeader = value
                }
            }
        }

        return .valid(
            ParsedClientRequest(
                isHEAD: method == "HEAD",
                upstreamPath: upstreamPath,
                rawQuery: rawQuery,
                rangeHeader: rangeHeader
            )
        )
    }

    internal static func isAllowedUpstreamPath(_ path: String) -> Bool {
        path == "/ace/manifest.m3u8"
            || path.hasPrefix("/ace/m/")
            || path.hasPrefix("/ace/r/")
            || path.hasPrefix("/ace/c/")
            || path.hasPrefix("/hls/")
    }

    // MARK: - Playlist & Location URI Rewriting

    internal static func rewriteM3U8Playlist(
        _ playlist: String,
        advertisedIP: String,
        proxyPort: UInt16,
        token: String,
        engineHost: String,
        enginePort: Int
    ) -> String {
        let usesCRLF = playlist.contains("\r\n")
        let lineEnding = usesCRLF ? "\r\n" : "\n"
        let normalized = playlist.replacingOccurrences(of: "\r\n", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false)

        let rewrittenLines = lines.map { rawLine -> String in
            let line = String(rawLine)
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                return line
            }
            if trimmed.hasPrefix("#") {
                return rewriteURIAttributes(
                    inTagLine: line,
                    advertisedIP: advertisedIP,
                    proxyPort: proxyPort,
                    token: token,
                    engineHost: engineHost,
                    enginePort: enginePort
                )
            }
            return rewriteURI(
                trimmed,
                advertisedIP: advertisedIP,
                proxyPort: proxyPort,
                token: token,
                engineHost: engineHost,
                enginePort: enginePort
            )
        }

        return rewrittenLines.joined(separator: lineEnding)
    }

    private static func rewriteURIAttributes(
        inTagLine line: String,
        advertisedIP: String,
        proxyPort: UInt16,
        token: String,
        engineHost: String,
        enginePort: Int
    ) -> String {
        guard line.contains("URI=\"") else {
            return line
        }
        var result = ""
        var cursor = line.startIndex
        let marker = "URI=\""

        while let markerRange = line.range(of: marker, range: cursor..<line.endIndex) {
            result.append(contentsOf: line[cursor..<markerRange.upperBound])
            let valueStart = markerRange.upperBound
            guard let closingQuote = line[valueStart...].firstIndex(of: "\"") else {
                result.append(contentsOf: line[valueStart...])
                return result
            }
            let rawURI = String(line[valueStart..<closingQuote])
            let rewritten = rewriteURI(
                rawURI,
                advertisedIP: advertisedIP,
                proxyPort: proxyPort,
                token: token,
                engineHost: engineHost,
                enginePort: enginePort
            )
            result.append(rewritten)
            result.append("\"")
            cursor = line.index(after: closingQuote)
        }
        result.append(contentsOf: line[cursor...])
        return result
    }

    internal static func rewriteURI(
        _ rawURI: String,
        advertisedIP: String,
        proxyPort: UInt16,
        token: String,
        engineHost: String,
        enginePort: Int
    ) -> String {
        let trimmed = rawURI.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return rawURI }

        let proxyBase = "http://\(advertisedIP):\(proxyPort)/\(token)"

        if trimmed.hasPrefix("/\(token)/") {
            return "http://\(advertisedIP):\(proxyPort)\(trimmed)"
        }

        if trimmed.hasPrefix("/ace/") || trimmed.hasPrefix("/hls/") {
            return "\(proxyBase)\(trimmed)"
        }

        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.percentEncodedHost?.lowercased()
        else {
            return trimmed
        }

        let targetHosts: Set<String> = [
            engineHost.lowercased(),
            "127.0.0.1",
            "localhost",
        ]
        guard targetHosts.contains(host) else {
            return trimmed
        }

        let uriPort = components.port ?? (scheme == "https" ? 443 : 80)
        guard uriPort == enginePort || uriPort == 6878 else {
            return trimmed
        }

        let path = components.percentEncodedPath
        guard path.hasPrefix("/ace/") || path.hasPrefix("/hls/") else {
            return trimmed
        }

        let querySuffix = components.percentEncodedQuery.map { "?\($0)" } ?? ""
        return "\(proxyBase)\(path)\(querySuffix)"
    }

    // MARK: - LAN IPv4 Resolution

    public static func resolveLANIPv4() -> String? {
        selectLANIPv4(udpRouteIP: probeUDPRouteIPv4(), candidates: listIPv4Interfaces())
    }

    internal static func selectLANIPv4(
        udpRouteIP: String?,
        candidates: [NetworkInterfaceCandidate]
    ) -> String? {
        let valid = candidates.filter { candidate in
            let isUp = (candidate.flags & UInt32(IFF_UP)) != 0
            let isRunning = (candidate.flags & UInt32(IFF_RUNNING)) != 0
            let isLoopback = (candidate.flags & UInt32(IFF_LOOPBACK)) != 0
            return isUp && isRunning && !isLoopback
                && isPhysicalENInterface(candidate.name)
                && isUsableLANIPv4(candidate.ipv4)
        }

        guard !valid.isEmpty else {
            return nil
        }

        if let udpRouteIP, valid.contains(where: { $0.ipv4 == udpRouteIP }) {
            return udpRouteIP
        }

        let sorted = valid.sorted { lhs, rhs in
            let lhsPrivate = isRFC1918(lhs.ipv4)
            let rhsPrivate = isRFC1918(rhs.ipv4)
            if lhsPrivate != rhsPrivate {
                return lhsPrivate
            }
            return enInterfaceIndex(lhs.name) < enInterfaceIndex(rhs.name)
        }
        return sorted.first?.ipv4
    }

    private static func isPhysicalENInterface(_ name: String) -> Bool {
        guard name.hasPrefix("en"), name.count > 2 else { return false }
        return name.dropFirst(2).allSatisfy { $0.isASCII && $0.isNumber }
    }

    private static func enInterfaceIndex(_ name: String) -> Int {
        Int(name.dropFirst(2)) ?? Int.max
    }

    private static func isUsableLANIPv4(_ ipv4: String) -> Bool {
        guard !ipv4.isEmpty,
              ipv4 != "0.0.0.0",
              !ipv4.hasPrefix("127."),
              !ipv4.hasPrefix("169.254.")
        else {
            return false
        }
        return true
    }

    private static func isRFC1918(_ ipv4: String) -> Bool {
        if ipv4.hasPrefix("10.") || ipv4.hasPrefix("192.168.") {
            return true
        }
        let parts = ipv4.split(separator: ".")
        if parts.count == 4, parts[0] == "172", let second = Int(parts[1]), (16...31).contains(second) {
            return true
        }
        return false
    }

    private static func probeUDPRouteIPv4() -> String? {
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return nil }
        defer { _ = Darwin.close(fd) }

        var remote = sockaddr_in()
        remote.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        remote.sin_family = sa_family_t(AF_INET)
        remote.sin_port = UInt16(53).bigEndian
        _ = Darwin.inet_pton(AF_INET, "8.8.8.8", &remote.sin_addr)

        let connectResult = withUnsafePointer(to: &remote) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connectResult == 0 else { return nil }
        return localIPv4(for: fd)
    }

    private static func listIPv4Interfaces() -> [NetworkInterfaceCandidate] {
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard Darwin.getifaddrs(&ifaddrPtr) == 0, let head = ifaddrPtr else {
            return []
        }
        defer { Darwin.freeifaddrs(head) }

        var results: [NetworkInterfaceCandidate] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = head
        while let current = cursor {
            let entry = current.pointee
            if let addrPtr = entry.ifa_addr, addrPtr.pointee.sa_family == sa_family_t(AF_INET) {
                let name = String(cString: entry.ifa_name)
                var sin = addrPtr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                if let ip = ipv4String(from: &sin.sin_addr) {
                    results.append(NetworkInterfaceCandidate(name: name, ipv4: ip, flags: entry.ifa_flags))
                }
            }
            cursor = entry.ifa_next
        }
        return results
    }

    private static func localIPv4(for fd: Int32) -> String? {
        var addr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let res = withUnsafeMutablePointer(to: &addr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.getsockname(fd, sockPtr, &len)
            }
        }
        guard res == 0, let ip = ipv4String(from: &addr.sin_addr), ip != "0.0.0.0" else {
            return nil
        }
        return ip
    }

    private static func ipv4String(from addr: inout in_addr) -> String? {
        var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard Darwin.inet_ntop(AF_INET, &addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil else {
            return nil
        }
        return buf.withUnsafeBufferPointer { ptr -> String? in
            guard let base = ptr.baseAddress else { return nil }
            return String(cString: base)
        }
    }

    // MARK: - Socket I/O Helpers

    private func readRequestHeaders(from fd: Int32) async -> Data? {
        await withCheckedContinuation { continuation in
            ioQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: nil)
                    return
                }
                Self.setReadTimeout(fd, seconds: Self.headerTimeoutSeconds)
                var accumulated = Data()
                accumulated.reserveCapacity(2048)

                let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: 4096)
                defer { buf.deallocate() }

                let crlfcrlf = Data([0x0D, 0x0A, 0x0D, 0x0A])
                let lflf = Data([0x0A, 0x0A])

                while accumulated.count < Self.maxHeaderBytes {
                    if self.stopped() {
                        continuation.resume(returning: nil)
                        return
                    }
                    let n = Darwin.read(fd, buf, min(4096, Self.maxHeaderBytes - accumulated.count))
                    if n < 0 {
                        if errno == EINTR {
                            continue
                        }
                        continuation.resume(returning: nil)
                        return
                    }
                    if n == 0 {
                        continuation.resume(returning: accumulated.isEmpty ? nil : accumulated)
                        return
                    }
                    accumulated.append(buf, count: n)
                    if accumulated.range(of: crlfcrlf) != nil || accumulated.range(of: lflf) != nil {
                        continuation.resume(returning: accumulated)
                        return
                    }
                }
                continuation.resume(returning: accumulated)
            }
        }
    }

    private func writeAllAsync(fd: Int32, data: Data) async -> Bool {
        await withCheckedContinuation { continuation in
            ioQueue.async {
                continuation.resume(returning: Self.writeAll(fd: fd, data: data))
            }
        }
    }

    private static func writeAll(fd: Int32, data: Data) -> Bool {
        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                return true
            }
            var offset = 0
            while offset < rawBuf.count {
                let written = Darwin.write(fd, base.advanced(by: offset), rawBuf.count - offset)
                if written < 0 {
                    if errno == EINTR {
                        continue
                    }
                    return false
                }
                if written == 0 {
                    return false
                }
                offset += written
            }
            return true
        }
    }

    private static let redirectStatusCodes: Set<Int> = [301, 302, 303, 307, 308]

    private static func buildHeaderBlock(
        status: Int,
        reason: String,
        headers: [(String, String)]
    ) -> Data {
        var text = "HTTP/1.1 \(status) \(reason)\r\n"
        for (name, value) in headers {
            text += "\(name): \(value)\r\n"
        }
        text += "\r\n"
        return Data(text.utf8)
    }

    private static func simpleResponse(
        status: Int,
        reason: String,
        extraHeaders: [(String, String)] = []
    ) -> Data {
        var headers = extraHeaders
        headers.append(("Content-Length", "0"))
        headers.append(("Connection", "close"))
        return buildHeaderBlock(status: status, reason: reason, headers: headers)
    }

    private static func generateToken() -> String {
        var rng = SystemRandomNumberGenerator()
        let hi = rng.next()
        let lo = rng.next()
        return String(format: "%016llx%016llx", hi, lo)
    }

    private static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let aBytes = Array(a.utf8)
        let bBytes = Array(b.utf8)
        guard aBytes.count == bBytes.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<aBytes.count {
            diff |= aBytes[i] ^ bBytes[i]
        }
        return diff == 0
    }

    private func stopped() -> Bool {
        stateLock.lock()
        let value = isStopped
        stateLock.unlock()
        return value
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
