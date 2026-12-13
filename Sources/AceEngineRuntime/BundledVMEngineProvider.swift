import AceCore
import Darwin
import Foundation
import Virtualization

// MARK: - Thread-Safe Serial Log Tail Buffer

internal enum ShapingStatus: Sendable, Equatable {
    case ok
    case fail
}

internal final class SerialLogBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private let maxBytes: Int
    private var storage = Data()
    private var pendingLine = ""
    private var detectedReadyDNS: String?
    private var detectedShapingStatus: ShapingStatus?

    init(maxBytes: Int = 32 * 1024) {
        self.maxBytes = maxBytes
    }

    func append(_ chunk: Data) {
        guard !chunk.isEmpty else { return }
        lock.lock()
        storage.append(chunk)
        if storage.count > maxBytes {
            storage.removeFirst(storage.count - maxBytes)
        }
        if let text = String(data: chunk, encoding: .utf8) ?? String(data: chunk, encoding: .isoLatin1) {
            pendingLine.append(text)
            let parts = pendingLine.components(separatedBy: "\n")
            for line in parts.dropLast() {
                scanLineLocked(line)
            }
            pendingLine = parts.last ?? ""
        }
        lock.unlock()
    }

    func appendHostNote(_ note: String) {
        append(Data(("[host] \(note)\n").utf8))
    }

    func readyDNSStatus() -> String? {
        lock.lock()
        let status = detectedReadyDNS
        lock.unlock()
        return status
    }

    func shapingStatus() -> ShapingStatus? {
        lock.lock()
        let status = detectedShapingStatus
        lock.unlock()
        return status
    }

    func shapingFailed() -> Bool {
        shapingStatus() == .fail
    }

    func tail(maxLines: Int = 40) -> String {
        lock.lock()
        let snapshot = storage
        lock.unlock()
        let full = String(data: snapshot, encoding: .utf8) ?? String(data: snapshot, encoding: .isoLatin1) ?? ""
        let lines = full.components(separatedBy: .newlines)
        let trimmed = lines.suffix(maxLines)
        return trimmed.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func scanLineLocked(_ rawLine: String) {
        let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        if let range = line.range(of: "READY dns=") {
            let value = String(line[range.upperBound...]).split(separator: " ").first.map(String.init) ?? "unknown"
            detectedReadyDNS = value
        }
        if let range = line.range(of: "SHAPING ") {
            let token = line[range.upperBound...].split(separator: " ").first
            if token == "ok" {
                detectedShapingStatus = .ok
            } else if token == "fail" {
                detectedShapingStatus = .fail
            }
        }
    }
}

// MARK: - VZVirtualMachineDelegate Proxy (E11)

private final class VMDelegateProxy: NSObject, VZVirtualMachineDelegate, @unchecked Sendable {
    private let onUnexpectedStop: @Sendable (String) -> Void
    private let onLog: @Sendable (String) -> Void

    init(
        onUnexpectedStop: @escaping @Sendable (String) -> Void,
        onLog: @escaping @Sendable (String) -> Void
    ) {
        self.onUnexpectedStop = onUnexpectedStop
        self.onLog = onLog
    }

    func guestDidStop(_ virtualMachine: VZVirtualMachine) {
        onLog("guest stopped cleanly")
        onUnexpectedStop("Guest VM stopped unexpectedly")
    }

    func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: Error) {
        onLog("VM stopped with error: \(error.localizedDescription)")
        onUnexpectedStop("VM stopped with error: \(error.localizedDescription)")
    }

    func virtualMachine(
        _ virtualMachine: VZVirtualMachine,
        networkDevice: VZNetworkDevice,
        attachmentWasDisconnectedWithError error: Error
    ) {
        onLog("NAT network disconnected (\(error.localizedDescription)); reattaching fresh VZNATNetworkDeviceAttachment")
        networkDevice.attachment = VZNATNetworkDeviceAttachment()
    }
}

// MARK: - Dedicated DispatchSerialQueue Actor Owning VZVirtualMachine (E12)

private final class VMQueueState: @unchecked Sendable {
    var vm: VZVirtualMachine?
    var delegate: VMDelegateProxy?
    var socketDevice: VZVirtioSocketDevice?
    var bridge: VsockTCPBridge?
    var serialOutPipe: Pipe?
    var serialInPipe: Pipe?
    var serialLog: SerialLogBuffer?
    var unexpectedStopReason: String?
    var runningURL: URL?
}

private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T?

    func set(_ newValue: T) {
        lock.lock()
        value = newValue
        lock.unlock()
    }

    func get() -> T? {
        lock.lock()
        let v = value
        lock.unlock()
        return v
    }
}

private final class RetainedVsockConnection: @unchecked Sendable {
    private var connection: VZVirtioSocketConnection?

    init(_ connection: VZVirtioSocketConnection) {
        self.connection = connection
    }

    func closeOnVMQueue() {
        connection?.close()
        connection = nil
    }
}

private actor VMRuntimeActor {
    private let queue: DispatchSerialQueue
    private let state = VMQueueState()

    init() {
        self.queue = DispatchSerialQueue(label: "com.aceplay.vm.runtime", qos: .userInitiated)
    }

    nonisolated var unownedExecutor: UnownedSerialExecutor {
        queue.asUnownedSerialExecutor()
    }

    var activePort: UInt16? {
        state.bridge?.localPort
    }

    var shapingFailed: Bool {
        state.serialLog?.shapingFailed() ?? false
    }

    func serialTail(maxLines: Int = 60) -> String {
        state.serialLog?.tail(maxLines: maxLines) ?? ""
    }

    func startVM(
        assetsDirectory: URL,
        memoryMB: Int,
        extraKernelArgs: String?,
        guestVsockPort: UInt32,
        onProgress: (@Sendable (EngineBootProgress) -> Void)?
    ) async throws -> URL {
        // Reuse already-running healthy VM if present
        if let existingURL = state.runningURL, state.vm?.state == .running, state.bridge != nil {
            return existingURL
        }

        // Clean up any partial prior state
        await stopVM()

        // 1. Verify Rosetta availability before building VM configuration (E8)
        switch BundledVMEngineProvider.rosettaStatus() {
        case .installed:
            break
        case .notInstalled:
            throw EngineProviderError.rosettaNotInstalled
        case .unsupported:
            throw EngineProviderError.rosettaUnsupported
        }

        // 2. Locate kernel + initramfs + optional manifest.json
        let kernelURL = assetsDirectory.appendingPathComponent("Image")
        let gzInitramfsURL = assetsDirectory.appendingPathComponent("initramfs.cpio.gz")
        let rawInitramfsURL = assetsDirectory.appendingPathComponent("initramfs.cpio")
        let initramfsURL: URL
        if FileManager.default.fileExists(atPath: gzInitramfsURL.path) {
            initramfsURL = gzInitramfsURL
        } else if FileManager.default.fileExists(atPath: rawInitramfsURL.path) {
            initramfsURL = rawInitramfsURL
        } else {
            throw EngineProviderError.assetsMissing("initramfs.cpio.gz not found in \(assetsDirectory.path)")
        }
        guard FileManager.default.fileExists(atPath: kernelURL.path) else {
            throw EngineProviderError.assetsMissing("Image not found in \(assetsDirectory.path)")
        }

        let serialLog = SerialLogBuffer()
        state.serialLog = serialLog
        state.unexpectedStopReason = nil

        let manifestURL = assetsDirectory.appendingPathComponent("manifest.json")
        if let manifest = try? VMAssetManifest.load(from: manifestURL) {
            serialLog.appendHostNote("loaded manifest: \(manifest.summaryDescription)")
        }

        onProgress?(EngineBootProgress(step: "configuring_vm", detail: "Configuring Linux microVM (\(memoryMB) MB RAM)"))

        // 3. Build VZVirtualMachineConfiguration
        let config = VZVirtualMachineConfiguration()

        let requestedBytes = UInt64(max(memoryMB, 512)) * 1024 * 1024
        config.memorySize = min(
            max(requestedBytes, VZVirtualMachineConfiguration.minimumAllowedMemorySize),
            VZVirtualMachineConfiguration.maximumAllowedMemorySize
        )

        let desiredCPUs = min(4, max(2, ProcessInfo.processInfo.processorCount / 2))
        config.cpuCount = min(
            max(desiredCPUs, VZVirtualMachineConfiguration.minimumAllowedCPUCount),
            VZVirtualMachineConfiguration.maximumAllowedCPUCount
        )

        let epoch = Int(Date().timeIntervalSince1970)
        var cmdline = "console=hvc0 quiet loglevel=3 aceplay.epoch=\(epoch)"
        if let extra = extraKernelArgs?.trimmingCharacters(in: .whitespacesAndNewlines), !extra.isEmpty {
            cmdline += " \(extra)"
        }
        let bootLoader = VZLinuxBootLoader(kernelURL: kernelURL)
        bootLoader.initialRamdiskURL = initramfsURL
        bootLoader.commandLine = cmdline
        config.bootLoader = bootLoader

        // Serial console -> thread-safe tail ring buffer
        let serialOutPipe = Pipe()
        let serialInPipe = Pipe()
        state.serialOutPipe = serialOutPipe
        state.serialInPipe = serialInPipe

        serialOutPipe.fileHandleForReading.readabilityHandler = { [weak serialLog] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            serialLog?.append(data)
        }

        let serialConfig = VZVirtioConsoleDeviceSerialPortConfiguration()
        serialConfig.attachment = VZFileHandleSerialPortAttachment(
            fileHandleForReading: serialInPipe.fileHandleForReading,
            fileHandleForWriting: serialOutPipe.fileHandleForWriting
        )
        config.serialPorts = [serialConfig]

        // NAT network device
        let netConfig = VZVirtioNetworkDeviceConfiguration()
        netConfig.attachment = VZNATNetworkDeviceAttachment()
        config.networkDevices = [netConfig]

        // Vsock device
        config.socketDevices = [VZVirtioSocketDeviceConfiguration()]

        // Memory balloon + hardware RNG entropy (E4, F5)
        config.memoryBalloonDevices = [VZVirtioTraditionalMemoryBalloonDeviceConfiguration()]
        config.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]

        // Rosetta Linux virtiofs share (E8)
        let rosettaShare = try VZLinuxRosettaDirectoryShare()
        let rosettaFS = VZVirtioFileSystemDeviceConfiguration(tag: "rosetta")
        rosettaFS.share = rosettaShare
        config.directorySharingDevices = [rosettaFS]

        try config.validate()

        // 4. Instantiate VZVirtualMachine bound strictly to our DispatchSerialQueue (E12)
        let vm = VZVirtualMachine(configuration: config, queue: queue)
        let stateRef = self.state
        let delegate = VMDelegateProxy(
            onUnexpectedStop: { [weak stateRef] reason in
                stateRef?.unexpectedStopReason = reason
            },
            onLog: { msg in
                serialLog.appendHostNote(msg)
            }
        )
        vm.delegate = delegate
        state.vm = vm
        state.delegate = delegate
        state.socketDevice = vm.socketDevices.first as? VZVirtioSocketDevice

        // 5. Start localhost-to-vsock bridge bound strictly to 127.0.0.1:0 (E5, E12, S1, P2-4)
        let vmQueue = self.queue
        let bridge = try VsockTCPBridge(connectUpstreamHandle: { [weak stateRef] in
            guard let stateRef else {
                throw EngineProviderError.bridgeFailed("VM runtime released")
            }
            return try Self.connectVsockSync(
                vmQueue: vmQueue,
                state: stateRef,
                guestPort: guestVsockPort
            )
        })
        state.bridge = bridge
        bridge.startAccepting()

        var lastEmittedStep: String?
        var lastEmittedDetail: String?
        var lastEmittedTail: String?
        func emitProgressIfChanged(step: String, detail: String, logTail: String) {
            guard step != lastEmittedStep || detail != lastEmittedDetail || logTail != lastEmittedTail else {
                return
            }
            lastEmittedStep = step
            lastEmittedDetail = detail
            lastEmittedTail = logTail
            onProgress?(EngineBootProgress(step: step, detail: detail, logTail: logTail))
        }

        let baseURL = URL(string: "http://127.0.0.1:\(bridge.localPort)")!
        emitProgressIfChanged(
            step: "starting_vm",
            detail: "Starting Linux microVM (bridge on 127.0.0.1:\(bridge.localPort))",
            logTail: serialLog.tail()
        )

        // 6. Boot VM on its dedicated queue (P1-2 reentrancy & cancellation safe)
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                vm.start { result in
                    switch result {
                    case .success:
                        continuation.resume()
                    case .failure(let error):
                        continuation.resume(throwing: error)
                    }
                }
            }
        } catch {
            await teardownAttempt(vm: vm, bridge: bridge)
            throw EngineProviderError.healthCheckFailed("Failed to start VM: \(error.localizedDescription)")
        }

        do {
            try Task.checkCancellation()
            guard state.vm === vm else {
                throw CancellationError()
            }

            // 7. Health check loop up to 90 s (E12, E23, P1-2, P2-6, P2-16)
            let deadline = Date().addingTimeInterval(90.0)
            var backoffNs: UInt64 = 150_000_000 // 150 ms
            let maxBackoffNs: UInt64 = 500_000_000 // 500 ms
            let probeSession = EngineHealthProbe.makeDirectEphemeralSession(timeoutSeconds: 3.0)
            defer { probeSession.invalidateAndCancel() }

            while Date() < deadline {
                try Task.checkCancellation()
                guard state.vm === vm else {
                    throw CancellationError()
                }

                if let stopReason = state.unexpectedStopReason {
                    let tail = serialLog.tail()
                    await teardownAttempt(vm: vm, bridge: bridge)
                    throw EngineProviderError.healthCheckFailed("\(stopReason)\n\(tail)")
                }

                let dnsStatus = serialLog.readyDNSStatus()
                if dnsStatus == nil {
                    emitProgressIfChanged(
                        step: "booting_guest",
                        detail: "Booting guest kernel, Rosetta & network...",
                        logTail: serialLog.tail()
                    )
                } else {
                    let dnsSummary = dnsStatus == "ok" ? "DNS OK" : "DNS unavailable"
                    emitProgressIfChanged(
                        step: "waiting_engine",
                        detail: "Guest ready (\(dnsSummary)); waiting for Ace Stream API...",
                        logTail: serialLog.tail()
                    )

                    do {
                        let version = try await EngineHealthProbe.fetchVersion(
                            baseURL: baseURL,
                            transport: nil,
                            session: probeSession
                        )
                        try Task.checkCancellation()
                        guard state.vm === vm else {
                            throw CancellationError()
                        }

                        state.runningURL = baseURL
                        if dnsStatus == "ok" {
                            emitProgressIfChanged(
                                step: "ready",
                                detail: "Ace Stream \(version.version) ready on 127.0.0.1:\(bridge.localPort) (dns=ok)",
                                logTail: serialLog.tail()
                            )
                        } else {
                            emitProgressIfChanged(
                                step: "ready_degraded",
                                detail: "Engine ready · DNS unavailable (127.0.0.1:\(bridge.localPort))",
                                logTail: serialLog.tail()
                            )
                        }
                        return baseURL
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        try Task.checkCancellation()
                        guard state.vm === vm else {
                            throw CancellationError()
                        }
                        // Engine still warming up under Rosetta; retry after backoff.
                    }
                }

                try await Task.sleep(nanoseconds: backoffNs)
                try Task.checkCancellation()
                guard state.vm === vm else {
                    throw CancellationError()
                }
                backoffNs = min(maxBackoffNs, backoffNs + 50_000_000)
            }

            let finalTail = serialLog.tail()
            await teardownAttempt(vm: vm, bridge: bridge)
            throw EngineProviderError.bootTimeout(logTail: finalTail)
        } catch is CancellationError {
            await teardownAttempt(vm: vm, bridge: bridge)
            throw CancellationError()
        } catch {
            if state.vm === vm {
                await teardownAttempt(vm: vm, bridge: bridge)
            }
            throw error
        }
    }

    private func teardownAttempt(vm: VZVirtualMachine, bridge: VsockTCPBridge) async {
        if state.vm === vm {
            await stopVM()
        } else {
            // Superseded by a concurrent stopVM/startVM while vm.start was in flight (P1-2).
            let bridgeTask = Task.detached(priority: .userInitiated) {
                bridge.stop()
            }
            if vm.canStop {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    vm.stop { _ in
                        continuation.resume()
                    }
                }
            }
            vm.delegate = nil
            await bridgeTask.value
        }
    }

    func stopVM() async {
        // Clear active references synchronously on the VM actor queue first so any
        // pending connectVsockSync fails immediately instead of stalling bridge.stop() (P2-3).
        let bridgeToStop = state.bridge
        let vmToStop = state.vm
        let outPipe = state.serialOutPipe
        let inPipe = state.serialInPipe

        state.runningURL = nil
        state.bridge = nil
        state.vm = nil
        state.delegate = nil
        state.socketDevice = nil
        state.serialOutPipe = nil
        state.serialInPipe = nil

        // Stop the bridge off the VM actor queue so blocked connectVsockSync calls cannot deadlock (P2-3).
        let bridgeStopTask = bridgeToStop.map { bridge in
            Task.detached(priority: .userInitiated) {
                bridge.stop()
            }
        }

        if let vm = vmToStop {
            if vm.canStop {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    vm.stop { _ in
                        continuation.resume()
                    }
                }
            }
            vm.delegate = nil
        }

        if let outPipe {
            outPipe.fileHandleForReading.readabilityHandler = nil
            try? outPipe.fileHandleForReading.close()
            try? outPipe.fileHandleForWriting.close()
        }
        if let inPipe {
            try? inPipe.fileHandleForReading.close()
            try? inPipe.fileHandleForWriting.close()
        }

        if let bridgeStopTask {
            await bridgeStopTask.value
        }
    }

    /// Connects to a guest vsock port on the VM's dedicated queue, `dup()`s the fd, and retains
    /// `VZVirtioSocketConnection` inside `UpstreamSocketHandle` for the full connection lifetime (E12).
    private static func connectVsockSync(
        vmQueue: DispatchSerialQueue,
        state: VMQueueState,
        guestPort: UInt32
    ) throws -> UpstreamSocketHandle {
        let sem = DispatchSemaphore(value: 0)
        let box = LockedBox<Result<UpstreamSocketHandle, Error>>()

        vmQueue.async {
            guard let socketDevice = state.socketDevice, state.vm?.state == .running else {
                box.set(.failure(EngineProviderError.bridgeFailed("VM is not running")))
                sem.signal()
                return
            }

            socketDevice.connect(toPort: guestPort) { result in
                switch result {
                case .success(let connection):
                    let dupFD = Darwin.dup(connection.fileDescriptor)
                    if dupFD < 0 {
                        let err = errno
                        connection.close()
                        box.set(.failure(EngineProviderError.bridgeFailed("dup(vsock) failed: errno \(err)")))
                    } else {
                        // Retain `connection` on the handle's close closure so Virtualization.framework
                        // keeps the underlying XPC vsock stream alive until the bridged pair finishes (E12).
                        let retained = RetainedVsockConnection(connection)
                        let handle = UpstreamSocketHandle(fd: dupFD, onClose: {
                            vmQueue.async {
                                retained.closeOnVMQueue()
                            }
                        })
                        box.set(.success(handle))
                    }
                case .failure(let error):
                    box.set(.failure(EngineProviderError.bridgeFailed("vsock connect failed: \(error.localizedDescription)")))
                }
                sem.signal()
            }
        }

        if sem.wait(timeout: .now() + .seconds(10)) == .timedOut {
            throw EngineProviderError.bridgeFailed("vsock connect(toPort: \(guestPort)) timed out")
        }

        guard let outcome = box.get() else {
            throw EngineProviderError.bridgeFailed("vsock connect returned no result")
        }
        return try outcome.get()
    }
}

// MARK: - Public BundledVMEngineProvider

public final class BundledVMEngineProvider: AceEngineProvider, Sendable {
    private let assetsDirectory: URL
    private let memoryMB: Int
    private let extraKernelArgs: String?
    private let guestVsockPort: UInt32
    private let runtime = VMRuntimeActor()

    public static func kernelArgs(for uploadCap: UploadCapPreset) -> String? {
        guard let cap = uploadCap.capKBps else { return nil }
        return "aceplay.upload_cap_kbps=\(cap)"
    }

    public init(assetsDirectory: URL, memoryMB: Int = 1024, uploadCap: UploadCapPreset = .unlimited) {
        self.assetsDirectory = assetsDirectory
        self.memoryMB = memoryMB
        self.extraKernelArgs = Self.kernelArgs(for: uploadCap)
        self.guestVsockPort = 6878
    }

    internal init(
        assetsDirectory: URL,
        memoryMB: Int = 1024,
        extraKernelArgs: String? = nil,
        guestVsockPort: UInt32 = 6878
    ) {
        self.assetsDirectory = assetsDirectory
        self.memoryMB = memoryMB
        self.extraKernelArgs = extraKernelArgs
        self.guestVsockPort = guestVsockPort
    }

    public static func rosettaStatus() -> RosettaStatus {
        switch VZLinuxRosettaDirectoryShare.availability {
        case .installed:
            return .installed
        case .notInstalled:
            return .notInstalled
        case .notSupported:
            return .unsupported
        @unknown default:
            return .unsupported
        }
    }

    public static func installRosetta() async throws {
        try await VZLinuxRosettaDirectoryShare.installRosetta()
    }

    public var activePort: UInt16? {
        get async {
            await runtime.activePort
        }
    }

    public var shapingFailed: Bool {
        get async {
            await runtime.shapingFailed
        }
    }

    public func start(onProgress: (@Sendable (EngineBootProgress) -> Void)?) async throws -> URL {
        try await runtime.startVM(
            assetsDirectory: assetsDirectory,
            memoryMB: memoryMB,
            extraKernelArgs: extraKernelArgs,
            guestVsockPort: guestVsockPort,
            onProgress: onProgress
        )
    }

    public func stop() async {
        await runtime.stopVM()
    }

    internal func serialLogTail(maxLines: Int = 120) async -> String {
        await runtime.serialTail(maxLines: maxLines)
    }
}
