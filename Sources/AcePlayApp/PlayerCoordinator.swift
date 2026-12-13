import AceCore
import AceEngineRuntime
import AcePlayer
import AppKit
import Foundation
import Observation
import os

@MainActor
@Observable
public final class PlayerCoordinator {
    public enum UIMode: Equatable {
        case empty
        case booting
        case playing
        case error
    }

    public enum EngineLifecycleState: Equatable {
        case stopped
        case booting
        case ready(URL)
        case rosettaMissing
        case error(String)
    }

    public enum BootStepStatus: Equatable {
        case pending
        case active
        case done
        case failed
    }

    public struct BootStep: Identifiable, Equatable {
        public let id: Int
        public var title: String
        public var detail: String?
        public var status: BootStepStatus

        public init(id: Int, title: String, detail: String? = nil, status: BootStepStatus) {
            self.id = id
            self.title = title
            self.detail = detail
            self.status = status
        }
    }

    public enum SettingsTab: String, CaseIterable, Equatable {
        case engine = "Engine"
        case playback = "Playback"
    }

    public static let supportedAspectRatios: [String] = ["auto", "16:9", "4:3"]
    public static let audioLanguageOptions: [(code: String, label: String)] = [
        ("en", "English (EN)"),
        ("vi", "Vietnamese (VI)"),
        ("es", "Spanish (ES)"),
        ("fr", "French (FR)"),
        ("de", "German (DE)"),
        ("ja", "Japanese (JA)"),
        ("und", "Original (UND)"),
    ]

    private static let logger = Logger(subsystem: "com.aceplay.app", category: "playback")

    private enum ReconnectTrigger {
        case playbackError(String)
        case endOfFile
        case postStartStaleSession
        case postStartPollFailures(Error)
    }

    private enum ReconnectBufferWaitResult {
        case reload
        case staleSession
        case cancelled
    }

    // MARK: - Owned Services

    public var settings: AppSettings
    public let channelStore: ChannelStore
    public let hostView: MPVVideoHostView
    public let player: MPVPlayerController
    public let airPlayController: AirPlayCastController

    @ObservationIgnored private var engineProvider: (any AceEngineProvider)?
    @ObservationIgnored private var engineClient: AceEngineClient?
    @ObservationIgnored private var engineBaseURL: URL?
    @ObservationIgnored private var activeEngineMode: EngineMode?
    @ObservationIgnored private var activeUploadCap: UploadCapPreset?
    @ObservationIgnored private var activeSession: AceStreamSession?
    @ObservationIgnored private var activeSource: AceStreamSource?
    @ObservationIgnored private var activeTitleIsCustom: Bool = false
    @ObservationIgnored private var airPlayProxy: AirPlayLANProxy?
    @ObservationIgnored private var airPlayTransitionTask: Task<Void, Never>?
    @ObservationIgnored private var currentAirPlayHLSURL: URL?
    @ObservationIgnored private var streamGeneration: UInt64 = 0
    @ObservationIgnored private var engineEpoch: UInt64 = 0
    @ObservationIgnored private var channelMutationGeneration: UInt64 = 0
    @ObservationIgnored private var didAttemptVMRecoveryForCurrentStream: Bool = false
    @ObservationIgnored private var reconnectBudget = ReconnectBudget()
    @ObservationIgnored private var reconnectTask: Task<Void, Never>?
    @ObservationIgnored private var streamTask: Task<Void, Never>?
    @ObservationIgnored private var engineBootTask: Task<URL, Error>?
    @ObservationIgnored private var wakeRecoveryTask: Task<Void, Never>?
    @ObservationIgnored private var noticeDismissTask: Task<Void, Never>?

    // MARK: - Observable UI State

    public var uiMode: UIMode = .empty
    public var engineState: EngineLifecycleState = .stopped
    public var isEngineDNSDegraded: Bool = false
    public var isUploadShapingFailed: Bool = false
    public var pendingUploadCapRestart: Bool = false
    public var isCurrentStreamLive: Bool = true
    public var isRosettaMissing: Bool = false
    public var isInstallingRosetta: Bool = false

    public var activeChannelTitle: String = ""
    public var activeSourceString: String = ""

    public var bootSteps: [BootStep] = []
    public var bootProgressText: String = ""
    public var bootProgressFraction: Double?
    public var bootLogTail: String = ""

    public var errorTitle: String = ""
    public var errorMessage: String = ""
    public var errorIsRosettaMissing: Bool = false

    public var currentStats: AceStreamStats?
    public var playbackSnapshot: PlaybackSnapshot = PlaybackSnapshot()
    public var hasActiveSession: Bool = false

    public var favorites: [ChannelRecord] = []
    public var recents: [ChannelRecord] = []

    public var isPalettePresented: Bool = false {
        didSet {
            if isPalettePresented, case .stopped = engineState, settings.engineMode == .bundledVM {
                warmUpEngineIfNeeded()
            }
        }
    }

    public var isSettingsPresented: Bool = false
    public var settingsTab: SettingsTab = .engine
    public var isTrackPopoverOpen: Bool = false
    public var isAirPlayActive: Bool = false
    public var isRoutePickerPresented: Bool = false
    public var isFloatOnTop: Bool = false
    public var transientNotice: String?

    public var isTestingRemote: Bool = false
    public var remoteTestStatus: String?
    public var remoteTestSucceeded: Bool = false
    public var defaultHandlerStatus: String?

    // Callback hooked by AppDelegate for window presentation / fullscreen
    @ObservationIgnored public var onRequestShowWindow: (() -> Void)?
    @ObservationIgnored public var onRequestToggleFullscreen: (() -> Void)?

    // MARK: - Init

    public init(
        settings: AppSettings = AppSettings.load(),
        channelStore: ChannelStore = ChannelStore()
    ) {
        self.settings = settings
        self.channelStore = channelStore
        let videoHost = MPVVideoHostView(frame: NSRect(x: 0, y: 0, width: 1024, height: 576))
        self.hostView = videoHost
        self.player = MPVPlayerController(hostView: videoHost)
        self.airPlayController = AirPlayCastController()

        self.bootSteps = Self.makeInitialBootSteps(for: settings.engineMode, l10n: L10n(settings.appLanguage))
        wirePlayerCallbacks()
        wireAirPlayCallbacks()
        applyPlayerOptions()
    }

    public var l10n: L10n {
        L10n(settings.appLanguage)
    }

    public func tr(_ en: String, _ vi: String) -> String {
        l10n(en, vi)
    }

    public var activeCanonicalKey: String? {
        activeSource?.canonicalKey
    }

    private func wirePlayerCallbacks() {
        player.onSnapshot = { [weak self] snapshot in
            Task { @MainActor [weak self] in
                guard let self, !self.isAirPlayActive else { return }
                self.playbackSnapshot = snapshot
                self.recordPlaybackHealthIfEligible(
                    isPlaying: snapshot.isPlaying,
                    isBuffering: snapshot.isBuffering
                )
            }
        }
        player.onError = { [weak self] message in
            Task { @MainActor [weak self] in
                guard let self, !self.isAirPlayActive else { return }
                if self.uiMode == .playing {
                    self.scheduleBoundedReconnect(.playbackError(message))
                } else {
                    self.showTransientNotice(message)
                }
            }
        }
        player.onEndOfFile = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, !self.isAirPlayActive else { return }
                guard self.uiMode == .playing, self.activeSession != nil else { return }
                if !self.isCurrentStreamLive && self.playbackSnapshot.duration > 0 {
                    // Treat EOF as finished VOD only when both stats and mpv confirm finite VOD.
                    self.teardownActiveStreamSession()
                    self.uiMode = .empty
                    self.showTransientNotice(self.tr("Playback finished", "Đã phát xong"))
                } else {
                    self.scheduleBoundedReconnect(.endOfFile)
                }
            }
        }
    }

    private func wireAirPlayCallbacks() {
        airPlayController.onExternalPlaybackActiveChanged = { [weak self] active in
            self?.handleExternalPlaybackChanged(active)
        }
        airPlayController.onPlaybackStateChanged = { [weak self] isPlaying, isPaused, isBuffering in
            guard let self, self.isAirPlayActive else { return }
            self.updateAirPlaySnapshot(isPlaying: isPlaying, isPaused: isPaused, isBuffering: isBuffering)
            self.recordPlaybackHealthIfEligible(
                isPlaying: isPlaying,
                isBuffering: isBuffering
            )
        }
        airPlayController.onItemFailed = { [weak self] _ in
            self?.handleAirPlayPlaybackFailed()
        }
        airPlayController.onRequestLiveReload = { [weak self] in
            self?.reloadAirPlayStream()
        }
    }

    private func scheduleBoundedReconnect(_ trigger: ReconnectTrigger) {
        switch trigger {
        case .postStartStaleSession:
            guard (uiMode == .playing || uiMode == .booting), activeSource != nil else { return }
        case .playbackError, .endOfFile, .postStartPollFailures:
            guard uiMode == .playing, activeSession != nil else { return }
        }

        // Coalesce concurrent triggers for the same generation while a reconnect attempt is already in flight.
        guard reconnectTask == nil else { return }

        guard let delay = reconnectBudget.consumeAttempt() else {
            teardownActiveStreamSession()
            switch trigger {
            case .playbackError(let message):
                presentError(title: tr("Playback Error", "Lỗi phát lại"), message: message, isRosetta: false)
            case .endOfFile:
                presentError(
                    title: tr("Stream Disconnected", "Mất kết nối luồng"),
                    message: tr(
                        "The live stream ended repeatedly and could not reconnect.",
                        "Luồng trực tiếp bị ngắt nhiều lần và không thể kết nối lại."
                    ),
                    isRosetta: false
                )
            case .postStartStaleSession:
                presentError(
                    title: tr("Stream Session Expired", "Phiên luồng đã hết hạn"),
                    message: tr(
                        "The engine dropped the stream session repeatedly and could not recover.",
                        "Engine đã ngắt phiên luồng nhiều lần và không thể khôi phục."
                    ),
                    isRosetta: false
                )
            case .postStartPollFailures(let error):
                presentError(
                    title: tr("Stream Unavailable", "Luồng không khả dụng"),
                    message: error.localizedDescription,
                    isRosetta: false
                )
            }
            return
        }

        let myGen = streamGeneration
        let attempt = reconnectBudget.attempts
        let maxAttempts = reconnectBudget.maxAttempts
        showTransientNotice(l10n.reconnecting(attempt, maxAttempts))

        reconnectTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.streamGeneration == myGen {
                    self.reconnectTask = nil
                }
            }

            if delay > 0 {
                do {
                    try await Task.sleep(for: .seconds(delay))
                } catch {
                    return
                }
            }

            guard let self,
                  !Task.isCancelled,
                  self.streamGeneration == myGen
            else {
                return
            }

            switch trigger {
            case .playbackError, .endOfFile:
                guard self.uiMode == .playing, let session = self.activeSession else { return }
                guard let client = self.engineClient else {
                    self.reloadActivePlayback(session: session)
                    return
                }
                do {
                    let stats = try await client.fetchStats(statURL: session.statURL)
                    guard !Task.isCancelled, self.streamGeneration == myGen, self.uiMode == .playing else { return }
                    self.currentStats = stats
                    if let statsIsLive = stats.isLive {
                        self.isCurrentStreamLive = statsIsLive
                    }
                    if stats.status == .buf || stats.status == .prebuf {
                        switch await self.waitForEngineBufferBeforeReload(
                            client: client,
                            session: session,
                            generation: myGen
                        ) {
                        case .reload:
                            self.reloadActivePlayback(session: session)
                        case .staleSession:
                            self.retryCurrentStream(resetVMRecovery: false, resetReconnectBudget: false, showWindow: false)
                        case .cancelled:
                            return
                        }
                    } else {
                        self.reloadActivePlayback(session: session)
                    }
                } catch AceEngineError.staleSession {
                    guard !Task.isCancelled, self.streamGeneration == myGen else { return }
                    self.retryCurrentStream(resetVMRecovery: false, resetReconnectBudget: false, showWindow: false)
                } catch let engineError as AceEngineError {
                    guard !Task.isCancelled, self.streamGeneration == myGen else { return }
                    if Self.isVMRecoverableError(engineError),
                       self.settings.engineMode == .bundledVM,
                       !self.didAttemptVMRecoveryForCurrentStream
                    {
                        self.teardownActiveStreamSession()
                        self.handleStreamError(engineError)
                    } else {
                        self.reloadActivePlayback(session: session)
                    }
                } catch is CancellationError {
                    return
                } catch {
                    guard !Task.isCancelled, self.streamGeneration == myGen, self.uiMode == .playing else { return }
                    self.reloadActivePlayback(session: session)
                }

            case .postStartStaleSession:
                guard self.uiMode == .playing || self.uiMode == .booting else { return }
                self.retryCurrentStream(resetVMRecovery: false, resetReconnectBudget: false, showWindow: false)

            case .postStartPollFailures(let error):
                guard self.uiMode == .playing, let session = self.activeSession else { return }
                if self.settings.engineMode == .bundledVM,
                   !self.didAttemptVMRecoveryForCurrentStream,
                   let engineError = error as? AceEngineError,
                   Self.isVMRecoverableError(engineError)
                {
                    self.teardownActiveStreamSession()
                    self.handleStreamError(engineError)
                } else {
                    self.reloadActivePlayback(session: session)
                }
            }
        }
    }

    private func recordPlaybackHealthIfEligible(
        isPlaying: Bool,
        isBuffering: Bool
    ) {
        guard uiMode == .playing, reconnectTask == nil else { return }
        let engineBuffering = currentStats?.status == .buf || currentStats?.status == .prebuf
        if reconnectBudget.recordPlaybackHealth(
            isPlaying: isPlaying,
            isBuffering: isBuffering || engineBuffering
        ) {
            didAttemptVMRecoveryForCurrentStream = false
        }
    }

    private func waitForEngineBufferBeforeReload(
        client: AceEngineClient,
        session: AceStreamSession,
        generation myGen: UInt64,
        maxAttempts: Int = 12
    ) async -> ReconnectBufferWaitResult {
        for _ in 0..<maxAttempts {
            do {
                try await Task.sleep(for: .seconds(1))
            } catch {
                return .cancelled
            }

            guard !Task.isCancelled, streamGeneration == myGen, uiMode == .playing else {
                return .cancelled
            }

            do {
                let polled = try await client.fetchStats(statURL: session.statURL)
                guard !Task.isCancelled, streamGeneration == myGen, uiMode == .playing else {
                    return .cancelled
                }
                currentStats = polled
                if let statsIsLive = polled.isLive {
                    isCurrentStreamLive = statsIsLive
                }
                if polled.status == .dl {
                    return .reload
                }
            } catch AceEngineError.staleSession {
                guard !Task.isCancelled, streamGeneration == myGen else {
                    return .cancelled
                }
                return .staleSession
            } catch is CancellationError {
                return .cancelled
            } catch {
                guard !Task.isCancelled, streamGeneration == myGen, uiMode == .playing else {
                    return .cancelled
                }
                return .reload
            }
        }

        guard !Task.isCancelled, streamGeneration == myGen, uiMode == .playing else {
            return .cancelled
        }
        return .reload
    }

    // MARK: - Computed Display Properties

    private var activeUploadCapStatusSuffix: String? {
        guard settings.engineMode == .bundledVM,
              let cap = activeUploadCap,
              cap != .unlimited
        else {
            return nil
        }
        if isUploadShapingFailed {
            return tr("Upload cap not applied", "Chưa áp dụng giới hạn tải lên")
        }
        return cap.localizedShortLabel(settings.appLanguage)
    }

    /// Mode + readiness headline for menu bar status dropdown and tooltip (intentionally omits `currentStats`).
    public var menuStatusHeadline: String {
        switch engineState {
        case .stopped:
            switch settings.engineMode {
            case .bundledVM:
                return tr("Bundled VM · Standby", "Máy ảo tích hợp · Chờ")
            case .remote:
                return tr("Remote Engine · Standby", "Engine từ xa · Chờ")
            }
        case .booting:
            switch settings.engineMode {
            case .bundledVM:
                return tr("Bundled VM · Booting…", "Máy ảo tích hợp · Đang khởi động…")
            case .remote:
                return tr("Remote Engine · Connecting…", "Engine từ xa · Đang kết nối…")
            }
        case .ready:
            switch settings.engineMode {
            case .bundledVM:
                if isEngineDNSDegraded {
                    return tr("Bundled Engine · DNS Unavailable", "Engine tích hợp · Lỗi DNS")
                }
                return tr("Bundled Engine · Ready", "Engine tích hợp · Sẵn sàng")
            case .remote:
                return tr("Remote Engine · Ready", "Engine từ xa · Sẵn sàng")
            }
        case .rosettaMissing:
            return tr("Rosetta Required", "Cần cài Rosetta")
        case .error(let msg):
            return "\(tr("Engine Error", "Lỗi Engine")) · \(msg)"
        }
    }

    public var menuEndpointDetail: String {
        let endpoint: String
        if case .ready(let url) = engineState {
            endpoint = Self.formatEndpoint(url)
        } else if let url = engineBaseURL {
            endpoint = Self.formatEndpoint(url)
        } else if case .remote(let host, let port) = settings.engineMode {
            endpoint = "\(host):\(port)"
        } else {
            endpoint = tr("Local microVM", "MicroVM cục bộ")
        }

        var parts = [endpoint]
        if case .ready = engineState {
            if hasActiveSession {
                parts.append(l10n.peers(currentStats?.peers ?? 0))
            } else {
                parts.append(l10n.activeCount(0))
            }
        }
        if let suffix = activeUploadCapStatusSuffix {
            parts.append(suffix)
        }
        return parts.joined(separator: " · ")
    }

    public var engineStateLabel: String {
        switch engineState {
        case .stopped:
            switch settings.engineMode {
            case .bundledVM:
                return tr("Bundled VM · Standby", "Máy ảo tích hợp · Chờ")
            case .remote(let host, let port):
                return "\(tr("Remote Engine", "Engine từ xa")) · \(host):\(port) · \(tr("Standby", "Chờ"))"
            }
        case .booting:
            switch settings.engineMode {
            case .bundledVM:
                let base = tr("Bundled VM · Booting…", "Máy ảo tích hợp · Đang khởi động…")
                if let suffix = activeUploadCapStatusSuffix {
                    return "\(base) · \(suffix)"
                }
                return base
            case .remote(let host, let port):
                return tr("Connecting to \(host):\(port)…", "Đang kết nối tới \(host):\(port)…")
            }
        case .ready(let url):
            let endpoint = Self.formatEndpoint(url)
            let activeText = hasActiveSession
                ? l10n.peers(currentStats?.peers ?? 0)
                : l10n.activeCount(0)
            switch settings.engineMode {
            case .bundledVM:
                let base: String
                if isEngineDNSDegraded {
                    base = "\(tr("Engine ready · DNS unavailable", "Engine sẵn sàng · Lỗi DNS")) · \(endpoint)"
                } else {
                    base = "\(tr("Bundled Engine Ready", "Engine tích hợp sẵn sàng")) · \(endpoint) · \(activeText)"
                }
                if let suffix = activeUploadCapStatusSuffix {
                    return "\(base) · \(suffix)"
                }
                return base
            case .remote:
                return "\(tr("Remote Engine Ready", "Engine từ xa sẵn sàng")) · \(endpoint) · \(activeText)"
            }
        case .rosettaMissing:
            return tr("Rosetta Required for Bundled VM", "Cần cài Rosetta cho máy ảo tích hợp")
        case .error(let msg):
            return "\(tr("Engine Error", "Lỗi Engine")) · \(msg)"
        }
    }

    public var engineEndpointSummary: String {
        if let url = engineBaseURL {
            let modeLabel = settings.engineMode == .bundledVM ? "bundled-vm" : "remote"
            let stateText: String
            switch engineState {
            case .ready: stateText = "alive"
            case .booting: stateText = "booting"
            case .rosettaMissing: stateText = "rosetta-missing"
            case .stopped: stateText = "stopped"
            case .error: stateText = "error"
            }
            let base = "\(modeLabel) · \(Self.formatEndpoint(url)) (\(stateText))"
            if let suffix = activeUploadCapStatusSuffix {
                return "\(base) · \(suffix)"
            }
            return base
        }
        switch settings.engineMode {
        case .bundledVM:
            return "bundled-vm · standby"
        case .remote(let host, let port):
            return "remote · \(host):\(port)"
        }
    }

    public var videoCodecBadgeText: String? {
        var parts: [String] = []
        if playbackSnapshot.videoHeight > 0 {
            if playbackSnapshot.fps >= 48 {
                parts.append("\(playbackSnapshot.videoHeight)p\(Int(playbackSnapshot.fps.rounded()))")
            } else {
                parts.append("\(playbackSnapshot.videoHeight)p")
            }
        }
        if let codec = playbackSnapshot.videoCodec, !codec.isEmpty {
            parts.append(codec.uppercased())
        }
        if !parts.isEmpty {
            parts.append("VideoToolbox")
            return parts.joined(separator: " · ")
        }
        return nil
    }

    public var telemetryPillText: String {
        guard let stats = currentStats else {
            return "\(l10n.peers(0)) · ↓ 0.0 MB/s · ↑ 0.0 MB/s"
        }
        return "\(l10n.peers(stats.peers)) · ↓ \(Self.formatSpeed(kbPerSec: stats.speedDownKBps)) · ↑ \(Self.formatSpeed(kbPerSec: stats.speedUpKBps))"
    }

    // MARK: - Startup (F1 + E8)

    public func startUp() {
        Task { @MainActor in
            await refreshChannels()
        }

        if settings.engineMode == .bundledVM && settings.autoStartVM {
            let status = BundledVMEngineProvider.rosettaStatus()
            switch status {
            case .installed:
                isRosettaMissing = false
                warmUpEngineIfNeeded()
            case .notInstalled:
                isRosettaMissing = true
                engineState = .rosettaMissing
            case .unsupported:
                isRosettaMissing = false
                engineState = .error("Rosetta Linux VM is unsupported on this Mac. Switch to Remote Engine in Settings.")
            }
        }
    }

    public func warmUpEngineIfNeeded() {
        if case .ready = engineState { return }
        if engineBootTask != nil { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            _ = try? await self.ensureEngineRunning(generation: nil)
        }
    }

    // MARK: - Rosetta UX (E8)

    public func installRosetta() {
        guard !isInstallingRosetta else { return }
        isInstallingRosetta = true
        showTransientNotice(tr("Installing Rosetta for Linux VM…", "Đang cài đặt Rosetta cho máy ảo Linux…"))

        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isInstallingRosetta = false }
            do {
                try await BundledVMEngineProvider.installRosetta()
                self.isRosettaMissing = false
                self.errorIsRosettaMissing = false
                self.engineState = .stopped
                self.showTransientNotice(self.tr(
                    "Rosetta installed — starting Bundled Engine VM",
                    "Đã cài Rosetta — đang khởi động máy ảo Engine"
                ))
                if self.activeSource != nil {
                    self.retryCurrentStream()
                } else {
                    self.uiMode = .empty
                    self.warmUpEngineIfNeeded()
                }
            } catch {
                self.isRosettaMissing = true
                self.engineState = .rosettaMissing
                self.showTransientNotice(self.tr(
                    "Rosetta installation did not complete: \(error.localizedDescription). You can switch to Remote Engine in Settings.",
                    "Cài đặt Rosetta chưa hoàn tất: \(error.localizedDescription). Bạn có thể chuyển sang Engine từ xa trong Cài đặt."
                ))
            }
        }
    }

    public func openRemoteEngineSettings() {
        settingsTab = .engine
        isPalettePresented = false
        isSettingsPresented = true
    }

    // MARK: - Channel Store

    public func refreshChannels(expectedGeneration: UInt64? = nil) async {
        let targetGen: UInt64
        if let expectedGeneration {
            targetGen = expectedGeneration
        } else {
            channelMutationGeneration &+= 1
            targetGen = channelMutationGeneration
        }
        let favs = await channelStore.favorites()
        let recs = await channelStore.recents()
        guard targetGen == channelMutationGeneration else { return }
        self.favorites = favs
        self.recents = recs
    }

    private func performChannelMutation(_ mutation: @escaping @Sendable (ChannelStore) async throws -> Void) {
        channelMutationGeneration &+= 1
        let gen = channelMutationGeneration
        Task { @MainActor [weak self] in
            guard let self else { return }
            try? await mutation(self.channelStore)
            await self.refreshChannels(expectedGeneration: gen)
        }
    }

    public func toggleFavorite(channel: ChannelRecord) {
        let channelID = channel.id
        performChannelMutation { try await $0.toggleFavorite(id: channelID) }
    }

    public func deleteChannel(channel: ChannelRecord) {
        let channelID = channel.id
        recents.removeAll { $0.id == channelID }
        favorites.removeAll { $0.id == channelID }
        performChannelMutation { try await $0.delete(id: channelID) }
    }

    public func clearRecents() {
        recents = []
        performChannelMutation { try await $0.clearRecents() }
    }

    public func renameChannel(id: UUID, newTitle: String) {
        let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if let matching = (favorites + recents).first(where: { $0.id == id }),
           matching.source.canonicalKey == activeSource?.canonicalKey
        {
            activeChannelTitle = trimmed
            activeTitleIsCustom = true
        }

        performChannelMutation { try await $0.rename(id: id, title: trimmed) }
    }

    public func renameActiveStream(newTitle: String) {
        let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let source = activeSource else { return }
        activeChannelTitle = trimmed
        activeTitleIsCustom = true
        let rawInput = activeSourceString

        performChannelMutation {
            try await $0.upsertCustomTitle(
                title: trimmed,
                source: source,
                rawInput: rawInput
            )
        }
    }

    private func savedCustomTitle(for source: AceStreamSource) -> String? {
        let key = source.canonicalKey
        return (favorites + recents)
            .first(where: { $0.source.canonicalKey == key && $0.hasCustomTitle })?
            .title
    }

    // MARK: - Playback Entry Points (E14)

    public func play(rawInput: String, preferredTitle: String? = nil) {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            showTransientNotice(tr("Clipboard or input is empty", "Bộ nhớ tạm hoặc ô nhập đang trống"))
            return
        }

        let trimmedPreferred = preferredTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let source = try AceLinkParser.parse(trimmed)
            let resolvedTitle: String
            let isCustom: Bool
            if let custom = trimmedPreferred, !custom.isEmpty {
                resolvedTitle = custom
                isCustom = true
            } else if let saved = savedCustomTitle(for: source) {
                resolvedTitle = saved
                isCustom = true
            } else {
                resolvedTitle = Self.deriveTitle(for: source, rawInput: trimmed)
                isCustom = false
            }
            startPlayback(source: source, rawInput: trimmed, title: resolvedTitle, isCustomTitle: isCustom)
        } catch {
            activeSourceString = trimmed
            activeChannelTitle = trimmedPreferred.flatMap { $0.isEmpty ? nil : $0 } ?? tr("Invalid Stream Link", "Liên kết không hợp lệ")
            presentError(
                title: tr("Could Not Parse Stream Link", "Không thể phân tích liên kết"),
                message: error.localizedDescription,
                isRosetta: false
            )
        }
    }

    public func play(url: URL) {
        if url.isFileURL {
            let ext = url.pathExtension.lowercased()
            guard ext == "acelive" else {
                presentError(
                    title: tr("Unsupported File", "Tệp không được hỗ trợ"),
                    message: tr(
                        "Drop an .acelive transport file or paste an acestream:// link.",
                        "Hãy kéo thả tệp .acelive hoặc dán liên kết acestream://."
                    ),
                    isRosetta: false
                )
                return
            }
            let source = AceStreamSource.localFile(url)
            let resolvedTitle: String
            let isCustom: Bool
            if let saved = savedCustomTitle(for: source) {
                resolvedTitle = saved
                isCustom = true
            } else {
                let fallback = url.deletingPathExtension().lastPathComponent
                resolvedTitle = fallback.isEmpty ? url.lastPathComponent : fallback
                isCustom = false
            }
            startPlayback(source: source, rawInput: url.path, title: resolvedTitle, isCustomTitle: isCustom)
        } else {
            play(rawInput: url.absoluteString)
        }
    }

    public func play(channel: ChannelRecord) {
        startPlayback(
            source: channel.source,
            rawInput: channel.rawInput,
            title: channel.title,
            isCustomTitle: channel.hasCustomTitle
        )
    }

    public func pasteAndPlayFromClipboard() {
        let pasteboard = NSPasteboard.general
        if let fileURLs = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           let firstFile = fileURLs.first,
           firstFile.pathExtension.lowercased() == "acelive" {
            onRequestShowWindow?()
            play(url: firstFile)
            return
        }
        if let text = pasteboard.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            onRequestShowWindow?()
            play(rawInput: text)
        } else {
            showTransientNotice(tr("Clipboard does not contain an Ace Stream link", "Bộ nhớ tạm không chứa liên kết Ace Stream"))
        }
    }

    public func retryCurrentStream(showWindow: Bool = true) {
        retryCurrentStream(resetVMRecovery: true, resetReconnectBudget: true, showWindow: showWindow)
    }

    private func retryCurrentStream(
        resetVMRecovery: Bool,
        resetReconnectBudget: Bool = false,
        showWindow: Bool = true
    ) {
        guard let source = activeSource else {
            if !activeSourceString.isEmpty {
                play(rawInput: activeSourceString, preferredTitle: activeTitleIsCustom ? activeChannelTitle : nil)
            }
            return
        }
        startPlayback(
            source: source,
            rawInput: activeSourceString,
            title: activeChannelTitle.isEmpty ? Self.deriveTitle(for: source, rawInput: activeSourceString) : activeChannelTitle,
            isCustomTitle: activeTitleIsCustom,
            resetVMRecovery: resetVMRecovery,
            resetReconnectBudget: resetReconnectBudget,
            showWindow: showWindow
        )
    }

    public func cancelCurrentStream() {
        teardownActiveStreamSession()
        uiMode = .empty
    }

    private func teardownActiveStreamSession() {
        streamGeneration &+= 1
        reconnectTask?.cancel()
        reconnectTask = nil
        streamTask?.cancel()
        streamTask = nil
        wakeRecoveryTask?.cancel()
        wakeRecoveryTask = nil

        stopAirPlayCastingAndProxy(rearmStandby: false)
        player.stop()
        isTrackPopoverOpen = false

        let oldSession = activeSession
        let oldClient = engineClient
        activeSession = nil
        hasActiveSession = false
        currentStats = nil

        if let oldSession, let oldClient {
            Task.detached {
                await oldClient.stopStream(commandURL: oldSession.commandURL)
            }
        }
    }

    // MARK: - Generation-Guarded Stream Start & Polling (E14)

    private func startPlayback(
        source: AceStreamSource,
        rawInput: String,
        title: String,
        isCustomTitle: Bool = false,
        resetVMRecovery: Bool = true,
        resetReconnectBudget: Bool = true,
        showWindow: Bool = true
    ) {
        if showWindow {
            onRequestShowWindow?()
        }

        // 1. Increment generation, cancel prior tasks, clear stale playback
        streamGeneration &+= 1
        let myGen = streamGeneration
        if resetVMRecovery {
            didAttemptVMRecoveryForCurrentStream = false
        }
        if resetReconnectBudget {
            reconnectBudget.reset()
        } else {
            _ = reconnectBudget.recordPlaybackHealth(isPlaying: false, isBuffering: false)
        }

        reconnectTask?.cancel()
        reconnectTask = nil
        streamTask?.cancel()
        streamTask = nil
        wakeRecoveryTask?.cancel()
        wakeRecoveryTask = nil

        airPlayTransitionTask?.cancel()
        airPlayTransitionTask = nil
        currentAirPlayHLSURL = nil
        if airPlayController.isExternalPlaybackActive {
            // Keep FigPlayer armed across channel switches so AirPlay stays engaged.
            airPlayController.stopCasting(rearmStandby: true)
            isAirPlayActive = true
        } else {
            stopAirPlayCastingAndProxy(rearmStandby: false)
        }

        player.stop()
        isPalettePresented = false
        isSettingsPresented = false
        isTrackPopoverOpen = false

        let oldSession = activeSession
        let oldClient = engineClient
        activeSession = nil
        hasActiveSession = false
        currentStats = nil
        isCurrentStreamLive = true

        activeSource = source
        activeSourceString = rawInput
        activeChannelTitle = title
        activeTitleIsCustom = isCustomTitle
        errorIsRosettaMissing = false

        bootSteps = Self.makeInitialBootSteps(for: settings.engineMode, l10n: l10n)
        bootProgressText = tr("Preparing engine…", "Đang chuẩn bị engine…")
        bootProgressFraction = nil
        uiMode = .booting

        // 2. Fire-and-forget stopStream(oldSession.commandURL) FIRST (slots-manager limit)
        if let oldSession, let oldClient {
            Task.detached(priority: .userInitiated) {
                await oldClient.stopStream(commandURL: oldSession.commandURL)
            }
        }

        streamTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runStreamPipeline(
                generation: myGen,
                source: source,
                rawInput: rawInput
            )
        }
    }

    private func runStreamPipeline(
        generation myGen: UInt64,
        source: AceStreamSource,
        rawInput: String
    ) async {
        do {
            // 3. Ensure engine is started
            updateBootStep(
                index: 0,
                status: .active,
                detail: settings.engineMode == .bundledVM
                    ? tr("Starting bundled microVM…", "Đang khởi động microVM tích hợp…")
                    : tr("Connecting…", "Đang kết nối…")
            )
            let (client, baseURL) = try await ensureEngineRunning(generation: myGen)
            guard myGen == streamGeneration, !Task.isCancelled else { return }

            let endpoint = Self.formatEndpoint(baseURL)
            updateBootStep(
                index: 0,
                title: settings.engineMode == .bundledVM
                    ? (isEngineDNSDegraded
                        ? tr("Engine VM ready (DNS unavailable)", "Máy ảo Engine sẵn sàng (Lỗi DNS)")
                        : tr("Engine VM ready", "Máy ảo Engine sẵn sàng"))
                    : tr("Remote Engine ready", "Engine từ xa sẵn sàng"),
                status: .done,
                detail: endpoint
            )
            updateBootStep(index: 1, status: .active, detail: tr("Requesting stream session…", "Đang yêu cầu phiên luồng…"))
            bootProgressText = tr("Connecting to P2P swarm…", "Đang kết nối mạng P2P…")

            // 4. Generate fresh pid & startStream (or startHLSStream when AirPlay is already active)
            let pid = UUID().uuidString
            let startedAsAirPlay = airPlayController.isExternalPlaybackActive || isAirPlayActive
            let session: AceStreamSession
            if startedAsAirPlay {
                session = try await client.startHLSStream(
                    source: source,
                    pid: pid,
                    preferredAudioLanguage: preferredAirPlayAudioLanguage()
                )
            } else {
                session = try await client.startStream(source: source, pid: pid)
            }

            guard myGen == streamGeneration, !Task.isCancelled else {
                Task.detached {
                    await client.stopStream(commandURL: session.commandURL)
                }
                return
            }

            activeSession = session
            hasActiveSession = true
            isCurrentStreamLive = session.isLive

            // 5. Poll fetchStats(statURL:) every 1 s, reading activeSession dynamically for mid-stream AirPlay handoffs
            var hasStartedPlayback = false
            var consecutivePollFailures = 0

            while !Task.isCancelled && myGen == streamGeneration {
                guard let currentSession = self.activeSession else { break }
                do {
                    let stats = try await client.fetchStats(statURL: currentSession.statURL)
                    guard myGen == streamGeneration, !Task.isCancelled else { return }

                    consecutivePollFailures = 0
                    currentStats = stats
                    if let statsIsLive = stats.isLive {
                        isCurrentStreamLive = statsIsLive
                    }

                    if hasStartedPlayback {
                        recordPlaybackHealthIfEligible(
                            isPlaying: playbackSnapshot.isPlaying,
                            isBuffering: playbackSnapshot.isBuffering
                        )
                        let cacheSecs = String(format: "%.2f", playbackSnapshot.demuxerCacheDuration)
                        Self.logger.debug(
                            "poll status=\(stats.status.rawValue, privacy: .public) peers=\(stats.peers) downKBps=\(stats.speedDownKBps) demuxerCacheDuration=\(cacheSecs, privacy: .public)s buffering=\(self.playbackSnapshot.isBuffering)"
                        )
                    } else {
                        let downStr = Self.formatSpeed(kbPerSec: stats.speedDownKBps)
                        if stats.peers > 0 || stats.status == .dl {
                            updateBootStep(
                                index: 1,
                                title: "\(tr("Connected to P2P swarm", "Đã kết nối mạng P2P")) (\(l10n.peers(stats.peers)))",
                                status: .done,
                                detail: nil
                            )
                        } else {
                            updateBootStep(
                                index: 1,
                                title: "\(tr("Connecting to P2P swarm", "Đang kết nối mạng P2P")) (\(l10n.peers(stats.peers)))",
                                status: .active,
                                detail: tr("Searching peers…", "Đang tìm nguồn…")
                            )
                        }

                        if stats.status == .dl {
                            updateBootStep(
                                index: 2,
                                title: tr("Pre-buffering complete", "Đã nạp bộ đệm xong"),
                                status: .done,
                                detail: downStr
                            )
                            bootProgressFraction = 1.0
                            bootProgressText = "\(tr("Ready", "Sẵn sàng")) · \(downStr)"

                            // 6. Wait until stats.status == .dl BEFORE starting local mpv or AirPlay playback
                            if airPlayController.isExternalPlaybackActive || isAirPlayActive {
                                let proxy = try ensureAirPlayProxy(engineBaseURL: baseURL)
                                let castSession: AceStreamSession
                                if startedAsAirPlay {
                                    castSession = currentSession
                                } else {
                                    let hlsSource: AceStreamSource = currentSession.infohash.isEmpty
                                        ? source
                                        : .infohash(currentSession.infohash)
                                    castSession = try await client.startHLSStream(
                                        source: hlsSource,
                                        pid: UUID().uuidString,
                                        preferredAudioLanguage: preferredAirPlayAudioLanguage()
                                    )
                                    guard myGen == streamGeneration, !Task.isCancelled else {
                                        if activeSession == nil && uiMode != .playing && uiMode != .booting {
                                            Task.detached {
                                                await client.stopStream(commandURL: castSession.commandURL)
                                            }
                                        }
                                        return
                                    }
                                    activeSession = castSession
                                }
                                guard let lanHLSURL = proxy.proxyURL(for: castSession.playbackURL) else {
                                    throw AirPlayLANProxyError.invalidEngineURL
                                }
                                isAirPlayActive = true
                                currentAirPlayHLSURL = lanHLSURL
                                airPlayController.setVolume(playbackSnapshot.volume, muted: playbackSnapshot.isMuted)
                                airPlayController.startCasting(hlsURL: lanHLSURL)
                            } else {
                                applyPlayerOptions()
                                player.load(url: currentSession.playbackURL)
                                airPlayController.armStandby()
                            }
                            uiMode = .playing
                            hasStartedPlayback = true

                            let currentTitle = self.activeChannelTitle
                            let isCustomTitle = self.activeTitleIsCustom
                            performChannelMutation {
                                try await $0.recordPlay(
                                    title: currentTitle,
                                    source: source,
                                    rawInput: rawInput,
                                    isCustomTitle: isCustomTitle
                                )
                            }
                        } else {
                            let pct = max(0, min(100, stats.progress))
                            bootProgressFraction = pct > 0 ? Double(pct) / 100.0 : nil
                            let detail = pct > 0 ? "\(pct)% · ↓ \(downStr)" : "↓ \(downStr)"
                            updateBootStep(
                                index: 2,
                                title: tr("Pre-buffering stream…", "Đang nạp bộ đệm…"),
                                status: .active,
                                detail: detail
                            )
                            bootProgressText = "\(tr("Pre-buffering…", "Đang nạp bộ đệm…")) \(detail)"
                        }
                    }
                } catch AceEngineError.staleSession {
                    guard myGen == streamGeneration, !Task.isCancelled else { return }
                    consecutivePollFailures = 0
                    scheduleBoundedReconnect(.postStartStaleSession)
                    guard myGen == streamGeneration, !Task.isCancelled else { return }
                } catch is CancellationError {
                    return
                } catch {
                    guard myGen == streamGeneration, !Task.isCancelled else { return }
                    consecutivePollFailures += 1
                    if !hasStartedPlayback && consecutivePollFailures >= 5 {
                        throw error
                    }
                    if hasStartedPlayback && consecutivePollFailures >= 3 {
                        consecutivePollFailures = 0
                        scheduleBoundedReconnect(.postStartPollFailures(error))
                        guard myGen == streamGeneration, !Task.isCancelled else { return }
                    }
                }

                try await Task.sleep(for: .seconds(1))
            }
        } catch is CancellationError {
            return
        } catch AceEngineError.staleSession {
            guard myGen == streamGeneration, !Task.isCancelled else { return }
            scheduleBoundedReconnect(.postStartStaleSession)
        } catch {
            guard myGen == streamGeneration, !Task.isCancelled else { return }
            handleStreamError(error)
        }
    }

    private func handleStreamError(_ error: Error) {
        // P2-2: Automatically reboot bundled VM once on HTTP 502 or networkError (dead VM recovery).
        if settings.engineMode == .bundledVM,
           !didAttemptVMRecoveryForCurrentStream,
           activeSource != nil,
           let engineError = error as? AceEngineError,
           Self.isVMRecoverableError(engineError)
        {
            didAttemptVMRecoveryForCurrentStream = true
            engineState = .stopped
            engineClient = nil
            engineBaseURL = nil
            // Force the next ensureEngineRunning to stop the dead provider before rebooting.
            activeUploadCap = nil
            isEngineDNSDegraded = false
            isUploadShapingFailed = false
            pendingUploadCapRestart = false
            showTransientNotice(tr(
                "Engine VM disconnected — rebooting automatically…",
                "Máy ảo Engine mất kết nối — đang tự khởi động lại…"
            ))
            retryCurrentStream(resetVMRecovery: false, resetReconnectBudget: false, showWindow: false)
            return
        }

        if let providerError = error as? EngineProviderError {
            switch providerError {
            case .rosettaNotInstalled:
                isRosettaMissing = true
                engineState = .rosettaMissing
                presentError(
                    title: tr("Rosetta Required", "Cần cài Rosetta"),
                    message: tr(
                        "AcePlay needs Apple Rosetta to run the bundled x86_64 Ace Stream engine inside the Linux microVM. Click Install Rosetta below, or switch to a Remote Engine.",
                        "AcePlay cần Apple Rosetta để chạy Ace Stream engine x86_64 tích hợp trong Linux microVM. Nhấn Cài đặt Rosetta bên dưới hoặc chuyển sang Engine từ xa."
                    ),
                    isRosetta: true
                )
                return
            case .rosettaUnsupported:
                engineState = .error("Rosetta unsupported")
                presentError(
                    title: tr("Bundled VM Unsupported", "Không hỗ trợ máy ảo tích hợp"),
                    message: tr(
                        "This Mac does not support Rosetta Linux virtualization. Switch to Remote Engine mode in Settings.",
                        "Máy Mac này không hỗ trợ ảo hóa Rosetta Linux. Hãy chuyển sang chế độ Engine từ xa trong Cài đặt."
                    ),
                    isRosetta: false
                )
                return
            case .bootTimeout(let tail):
                if !tail.isEmpty {
                    bootLogTail = tail
                }
                engineState = .error("VM boot timed out")
                presentError(
                    title: tr("Engine VM Boot Timed Out", "Khởi động máy ảo Engine quá hạn"),
                    message: tr(
                        "The bundled engine microVM did not become healthy in time. Inspect the serial log or restart the VM.",
                        "MicroVM tích hợp không sẵn sàng kịp thời gian. Hãy xem nhật ký hoặc khởi động lại máy ảo."
                    ),
                    isRosetta: false
                )
                return
            case .assetsMissing(let detail):
                engineState = .error("VM assets missing")
                presentError(
                    title: tr("Bundled VM Assets Missing", "Thiếu tệp máy ảo tích hợp"),
                    message: detail.isEmpty
                        ? tr(
                            "The VM kernel and initramfs were not found. Build VM assets or switch to Remote Engine.",
                            "Không tìm thấy nhân VM và initramfs. Hãy tạo tệp máy ảo hoặc chuyển sang Engine từ xa."
                        )
                        : detail,
                    isRosetta: false
                )
                return
            case .healthCheckFailed(let detail):
                engineState = .error("Health check failed")
                presentError(
                    title: tr("Engine Health Check Failed", "Kiểm tra Engine thất bại"),
                    message: detail,
                    isRosetta: false
                )
                return
            case .invalidRemoteHost(let detail):
                engineState = .error("Invalid remote host")
                presentError(
                    title: tr("Invalid Remote Engine Host", "Địa chỉ Engine từ xa không hợp lệ"),
                    message: detail,
                    isRosetta: false
                )
                return
            case .bridgeFailed(let detail):
                engineState = .error("Bridge failed")
                presentError(
                    title: tr("Local Engine Bridge Failed", "Cầu nối Engine cục bộ thất bại"),
                    message: detail,
                    isRosetta: false
                )
                return
            }
        }

        presentError(
            title: tr("Stream Unavailable", "Luồng không khả dụng"),
            message: error.localizedDescription,
            isRosetta: false
        )
    }

    private func presentError(title: String, message: String, isRosetta: Bool) {
        errorTitle = title
        errorMessage = message
        errorIsRosettaMissing = isRosetta
        uiMode = .error
    }

    // MARK: - Engine Lifecycle

    private func ensureEngineRunning(generation: UInt64?) async throws -> (AceEngineClient, URL) {
        if let existingClient = engineClient,
           let existingURL = engineBaseURL,
           activeEngineMode == settings.engineMode && activeUploadCap == settings.uploadCap,
           case .ready = engineState {
            return (existingClient, existingURL)
        }

        if let existingBoot = engineBootTask,
           activeEngineMode == settings.engineMode && activeUploadCap == settings.uploadCap {
            let epoch = engineEpoch
            let url = try await existingBoot.value
            guard epoch == engineEpoch else {
                throw CancellationError()
            }
            let client = engineClient ?? AceEngineClient(baseURL: url)
            engineClient = client
            return (client, url)
        }

        // Stop any previous provider if engine mode or upload cap changed (P1-1, P1-2, P1-4: clear state before await)
        if let oldProvider = engineProvider,
           activeEngineMode != settings.engineMode || activeUploadCap != settings.uploadCap {
            engineEpoch &+= 1
            let stopEpoch = engineEpoch
            engineBootTask?.cancel()
            engineBootTask = nil
            engineProvider = nil
            engineClient = nil
            engineBaseURL = nil
            activeEngineMode = nil
            activeUploadCap = nil
            isEngineDNSDegraded = false
            isUploadShapingFailed = false
            pendingUploadCapRestart = false
            engineState = .booting
            await oldProvider.stop()
            if Task.isCancelled && stopEpoch == engineEpoch {
                engineState = .stopped
            }
            try Task.checkCancellation()
            guard stopEpoch == engineEpoch else {
                throw CancellationError()
            }
        }

        let mode = settings.engineMode
        let uploadCap = settings.uploadCap
        if case .bundledVM = mode {
            let rosetta = BundledVMEngineProvider.rosettaStatus()
            if rosetta == .notInstalled {
                isRosettaMissing = true
                engineState = .rosettaMissing
                throw EngineProviderError.rosettaNotInstalled
            } else if rosetta == .unsupported {
                engineState = .error("Rosetta unsupported")
                throw EngineProviderError.rosettaUnsupported
            }
            isRosettaMissing = false
        }

        engineEpoch &+= 1
        let epoch = engineEpoch
        let provider = makeProvider(for: mode, uploadCap: uploadCap)
        engineProvider = provider
        activeEngineMode = mode
        activeUploadCap = uploadCap
        isEngineDNSDegraded = false
        isUploadShapingFailed = false
        pendingUploadCapRestart = false
        engineState = .booting

        let bootTask = Task<URL, Error> { @MainActor [weak self] in
            let url = try await provider.start { [weak self] progress in
                Task { @MainActor [weak self] in
                    guard let self, self.engineEpoch == epoch else { return }
                    if progress.step == "ready_degraded" {
                        self.isEngineDNSDegraded = true
                    } else if progress.step == "ready" {
                        self.isEngineDNSDegraded = false
                    }
                    if !progress.logTail.isEmpty {
                        self.bootLogTail = progress.logTail
                    }
                    if self.uiMode == .booting {
                        // P2-16: Keep clean human-readable step title; put progress.detail in subtitle.
                        let detailText = progress.detail.isEmpty ? Self.humanStepLabel(for: progress.step) : progress.detail
                        self.bootProgressText = detailText
                        self.updateBootStep(index: 0, status: .active, detail: detailText)
                    }
                }
            }
            if let self, self.engineEpoch == epoch {
                if let vmProvider = provider as? BundledVMEngineProvider {
                    self.isUploadShapingFailed = await vmProvider.shapingFailed
                } else {
                    self.isUploadShapingFailed = false
                }
            }
            return url
        }

        engineBootTask = bootTask

        do {
            let url = try await bootTask.value
            // P1-2: Never overwrite newer state if restartEngine / mode switch / shutdown bumped engineEpoch.
            guard epoch == engineEpoch else {
                throw CancellationError()
            }
            engineBootTask = nil
            let client = AceEngineClient(baseURL: url)
            engineBaseURL = url
            engineClient = client
            engineState = .ready(url)
            if isUploadShapingFailed {
                showTransientNotice(tr("Upload cap not applied", "Chưa áp dụng giới hạn tải lên"))
            }
            if let generation, generation != streamGeneration {
                throw CancellationError()
            }
            return (client, url)
        } catch {
            if epoch == engineEpoch {
                engineBootTask = nil
                if let providerError = error as? EngineProviderError, providerError == .rosettaNotInstalled {
                    isRosettaMissing = true
                    engineState = .rosettaMissing
                } else if !(error is CancellationError) {
                    engineState = .error(error.localizedDescription)
                }
            }
            throw error
        }
    }

    private func makeProvider(for mode: EngineMode, uploadCap: UploadCapPreset) -> any AceEngineProvider {
        switch mode {
        case .bundledVM:
            return BundledVMEngineProvider(
                assetsDirectory: Self.resolveVMAssetsDirectory(),
                uploadCap: uploadCap
            )
        case .remote(let host, let port):
            return RemoteEngineProvider(host: host, port: port)
        }
    }

    public static func resolveVMAssetsDirectory() -> URL {
        let fm = FileManager.default
        if let bundleVM = Bundle.main.resourceURL?.appendingPathComponent("VM", isDirectory: true) {
            let imageURL = bundleVM.appendingPathComponent("Image")
            if fm.fileExists(atPath: imageURL.path) {
                return bundleVM
            }
        }

        let cwdDevVM = URL(fileURLWithPath: fm.currentDirectoryPath, isDirectory: true)
            .appendingPathComponent("build/vm-assets", isDirectory: true)
        if fm.fileExists(atPath: cwdDevVM.appendingPathComponent("Image").path) {
            return cwdDevVM
        }

        // Walk up from executable path to find dev build/vm-assets (useful under `swift run`)
        var cursor = Bundle.main.executableURL?.deletingLastPathComponent()
        for _ in 0..<6 {
            guard let dir = cursor else { break }
            let candidate = dir.appendingPathComponent("build/vm-assets", isDirectory: true)
            if fm.fileExists(atPath: candidate.appendingPathComponent("Image").path) {
                return candidate
            }
            cursor = dir.deletingLastPathComponent()
        }

        // Default to Bundle resource path when bundled, else cwd dev path
        if let bundleVM = Bundle.main.resourceURL?.appendingPathComponent("VM", isDirectory: true),
           Bundle.main.bundlePath.hasSuffix(".app") {
            return bundleVM
        }
        return cwdDevVM
    }

    public func restartEngine(retryStreamAfter: Bool = false, showWindow: Bool = true) {
        let shouldRetry = retryStreamAfter && activeSource != nil
        streamGeneration &+= 1
        engineEpoch &+= 1
        let restartEpoch = engineEpoch
        reconnectTask?.cancel()
        reconnectTask = nil
        reconnectBudget.reset()
        streamTask?.cancel()
        streamTask = nil
        engineBootTask?.cancel()
        engineBootTask = nil
        wakeRecoveryTask?.cancel()
        wakeRecoveryTask = nil

        stopAirPlayCastingAndProxy(rearmStandby: false)
        player.stop()
        let oldSession = activeSession
        let oldClient = engineClient
        let oldProvider = engineProvider

        activeSession = nil
        hasActiveSession = false
        currentStats = nil
        engineClient = nil
        engineBaseURL = nil
        engineProvider = nil
        activeUploadCap = nil
        isEngineDNSDegraded = false
        isUploadShapingFailed = false
        pendingUploadCapRestart = false
        engineState = .booting

        showTransientNotice(tr("Restarting Engine…", "Đang khởi động lại Engine…"))

        Task { @MainActor [weak self] in
            guard let self else { return }
            if let oldSession, let oldClient {
                await Self.withTimeout(seconds: 0.5) {
                    await oldClient.stopStream(commandURL: oldSession.commandURL)
                }
            }
            if let oldProvider {
                await Self.withTimeout(seconds: 2.0) {
                    await oldProvider.stop()
                }
            }
            guard self.engineEpoch == restartEpoch else { return }
            self.engineState = .stopped
            if shouldRetry {
                self.retryCurrentStream(showWindow: showWindow)
            } else {
                self.warmUpEngineIfNeeded()
            }
        }
    }

    // MARK: - Sleep / Wake Recovery (E11)

    public func handleSystemWake() {
        wakeRecoveryTask?.cancel()
        let currentGen = streamGeneration

        wakeRecoveryTask = Task { @MainActor [weak self] in
            guard let self else { return }
            guard let client = self.engineClient else { return }

            // Check engine health first
            do {
                _ = try await client.version()
            } catch {
                guard currentGen == self.streamGeneration, !Task.isCancelled else { return }
                self.showTransientNotice(self.tr(
                    "Engine unresponsive after wake — restarting…",
                    "Engine không phản hồi sau khi thức dậy — đang khởi động lại…"
                ))
                self.restartEngine(retryStreamAfter: self.activeSession != nil, showWindow: false)
                return
            }

            // If a stream is active, verify stats advance within 10s
            guard self.uiMode == .playing, self.activeSession != nil else { return }
            let baselineBytes = self.currentStats?.downloadedBytes ?? -1
            let deadline = Date().addingTimeInterval(10.0)

            while Date() < deadline {
                guard currentGen == self.streamGeneration, !Task.isCancelled, let polledSession = self.activeSession else { return }
                do {
                    let stats = try await client.fetchStats(statURL: polledSession.statURL)
                    self.currentStats = stats
                    if let statsIsLive = stats.isLive {
                        self.isCurrentStreamLive = statsIsLive
                    }
                    if stats.status == .dl && (stats.downloadedBytes > baselineBytes || stats.speedDownKBps > 0) {
                        return
                    }
                } catch AceEngineError.staleSession {
                    break
                } catch {
                    // Keep checking until 10s stall threshold
                }
                try? await Task.sleep(for: .seconds(2))
            }

            guard currentGen == self.streamGeneration, !Task.isCancelled else { return }
            self.showTransientNotice(self.tr(
                "Stream stalled after wake — recovering…",
                "Luồng bị đứng sau khi thức dậy — đang khôi phục…"
            ))
            self.retryCurrentStream(showWindow: false)
        }
    }

    // MARK: - Open in VLC (E26)

    public func openActiveStreamInVLC() {
        guard let session = activeSession else {
            showTransientNotice(tr("No active stream to hand off to VLC", "Không có luồng đang phát để mở bằng VLC"))
            return
        }

        // Stop AirPlay/proxy and mpv FIRST before handing off to VLC
        stopAirPlayCastingAndProxy(rearmStandby: false)
        player.stop()
        isTrackPopoverOpen = false

        do {
            try ExternalPlayerLauncher.openInVLC(url: session.playbackURL)
            showTransientNotice(tr(
                "Opened in VLC — keep AcePlay open while watching",
                "Đã mở bằng VLC — giữ AcePlay chạy trong khi xem"
            ))
        } catch {
            showTransientNotice(error.localizedDescription)
        }
    }

    // MARK: - AirPlay Transitions & Proxy Management

    private func preferredAirPlayAudioLanguage() -> String? {
        let selectedLang = playbackSnapshot.audioTracks.first(where: \.isSelected)?.lang
        return AceEngineClient.normalizeAudioLanguageToISO639_2(selectedLang)
            ?? AceEngineClient.normalizeAudioLanguageToISO639_2(settings.defaultAudioLang)
    }

    private func ensureAirPlayProxy(engineBaseURL: URL) throws -> AirPlayLANProxy {
        if let existing = airPlayProxy, existing.engineBaseURL == engineBaseURL {
            return existing
        }
        airPlayProxy?.stop()
        let proxy = try AirPlayLANProxy(engineBaseURL: engineBaseURL)
        proxy.start()
        airPlayProxy = proxy
        return proxy
    }

    private func stopAirPlayCastingAndProxy(rearmStandby: Bool, cancelTransitionTask: Bool = true) {
        if cancelTransitionTask {
            airPlayTransitionTask?.cancel()
            airPlayTransitionTask = nil
        }
        currentAirPlayHLSURL = nil
        isAirPlayActive = false
        airPlayProxy?.stop()
        airPlayProxy = nil
        if rearmStandby {
            airPlayController.stopCasting(rearmStandby: true)
        } else {
            airPlayController.disarm()
        }
    }

    private func updateAirPlaySnapshot(
        isPlaying: Bool? = nil,
        isPaused: Bool? = nil,
        isBuffering: Bool? = nil,
        volume: Double? = nil,
        isMuted: Bool? = nil
    ) {
        let current = playbackSnapshot
        playbackSnapshot = PlaybackSnapshot(
            isPlaying: isPlaying ?? current.isPlaying,
            isPaused: isPaused ?? current.isPaused,
            isBuffering: isBuffering ?? current.isBuffering,
            volume: volume ?? current.volume,
            isMuted: isMuted ?? current.isMuted,
            videoWidth: current.videoWidth,
            videoHeight: current.videoHeight,
            fps: current.fps,
            videoCodec: current.videoCodec,
            audioTracks: current.audioTracks,
            subtitleTracks: current.subtitleTracks,
            aspectRatio: current.aspectRatio,
            demuxerCacheDuration: current.demuxerCacheDuration,
            duration: current.duration
        )
    }

    private func handleExternalPlaybackChanged(_ active: Bool) {
        if active {
            guard uiMode == .playing,
                  let session = activeSession,
                  let client = engineClient,
                  let baseURL = engineBaseURL,
                  !isAirPlayActive
            else {
                return
            }

            reconnectTask?.cancel()
            reconnectTask = nil
            airPlayTransitionTask?.cancel()
            isAirPlayActive = true
            isTrackPopoverOpen = false
            airPlayController.setVolume(playbackSnapshot.volume, muted: playbackSnapshot.isMuted)
            updateAirPlaySnapshot(isPlaying: false, isPaused: false, isBuffering: true)
            // Stop mpv so its HTTP stream socket closes; do NOT call stopStream on the old pid so the P2P swarm stays hot.
            player.stop()

            let myGen = streamGeneration
            let preferredLang = preferredAirPlayAudioLanguage()
            let hlsSource: AceStreamSource = session.infohash.isEmpty
                ? (activeSource ?? .infohash(session.infohash))
                : .infohash(session.infohash)

            airPlayTransitionTask = Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    let proxy = try self.ensureAirPlayProxy(engineBaseURL: baseURL)
                    let hlsSession = try await client.startHLSStream(
                        source: hlsSource,
                        pid: UUID().uuidString,
                        preferredAudioLanguage: preferredLang
                    )
                    guard myGen == self.streamGeneration,
                          !Task.isCancelled,
                          self.uiMode == .playing,
                          self.isAirPlayActive
                    else {
                        if self.activeSession == nil && self.uiMode != .playing && self.uiMode != .booting {
                            Task.detached {
                                await client.stopStream(commandURL: hlsSession.commandURL)
                            }
                        }
                        return
                    }
                    guard let lanHLSURL = proxy.proxyURL(for: hlsSession.playbackURL) else {
                        throw AirPlayLANProxyError.invalidEngineURL
                    }
                    self.activeSession = hlsSession
                    self.currentAirPlayHLSURL = lanHLSURL
                    self.airPlayController.startCasting(hlsURL: lanHLSURL)
                } catch is CancellationError {
                    return
                } catch {
                    guard myGen == self.streamGeneration, !Task.isCancelled, self.isAirPlayActive else {
                        return
                    }
                    self.fallbackFromAirPlayToLocal(
                        notice: "\(self.tr("AirPlay failed", "AirPlay thất bại")) — \(error.localizedDescription)",
                        rearmStandby: false
                    )
                }
            }
        } else {
            guard isAirPlayActive else { return }
            if uiMode == .playing {
                fallbackFromAirPlayToLocal(notice: nil, rearmStandby: true)
            } else {
                stopAirPlayCastingAndProxy(rearmStandby: false)
            }
        }
    }

    private func handleAirPlayPlaybackFailed() {
        guard isAirPlayActive, uiMode == .playing else { return }
        fallbackFromAirPlayToLocal(
            notice: tr(
                "AirPlay failed — check Local Network / Firewall settings",
                "AirPlay thất bại — hãy kiểm tra Mạng cục bộ / Tường lửa"
            ),
            rearmStandby: false
        )
    }

    private func fallbackFromAirPlayToLocal(notice: String?, rearmStandby: Bool) {
        reconnectTask?.cancel()
        reconnectTask = nil
        airPlayTransitionTask?.cancel()

        let myGen = streamGeneration
        let oldSession = activeSession
        let client = engineClient
        let fallbackSource = activeSource

        airPlayTransitionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.streamGeneration == myGen {
                    self.airPlayTransitionTask = nil
                }
            }

            let mpvSource: AceStreamSource?
            if let oldSession, !oldSession.infohash.isEmpty {
                mpvSource = .infohash(oldSession.infohash)
            } else {
                mpvSource = fallbackSource
            }

            // Open the replacement /ace/getstream pid BEFORE stopping proxy/HLS so the engine transfers the hot P2P swarm.
            if let client, let mpvSource {
                do {
                    let mpvSession = try await client.startStream(source: mpvSource, pid: UUID().uuidString)
                    guard myGen == self.streamGeneration, !Task.isCancelled, self.uiMode == .playing else {
                        if self.activeSession == nil && self.uiMode != .playing && self.uiMode != .booting {
                            Task.detached {
                                await client.stopStream(commandURL: mpvSession.commandURL)
                            }
                        }
                        return
                    }
                    self.activeSession = mpvSession
                    self.stopAirPlayCastingAndProxy(rearmStandby: rearmStandby, cancelTransitionTask: false)
                    self.applyPlayerOptions()
                    self.player.load(url: mpvSession.playbackURL)
                    if let notice {
                        self.showTransientNotice(notice)
                    }
                    return
                } catch is CancellationError {
                    return
                } catch {
                    guard myGen == self.streamGeneration, !Task.isCancelled else { return }
                    self.stopAirPlayCastingAndProxy(rearmStandby: false, cancelTransitionTask: false)
                    if let notice {
                        self.showTransientNotice(notice)
                    }
                    self.retryCurrentStream(resetVMRecovery: false, resetReconnectBudget: false, showWindow: false)
                    return
                }
            }

            self.stopAirPlayCastingAndProxy(rearmStandby: false, cancelTransitionTask: false)
            if let notice {
                self.showTransientNotice(notice)
            }
        }
    }

    private func reloadAirPlayStream() {
        guard isAirPlayActive, uiMode == .playing else { return }
        if let hlsURL = currentAirPlayHLSURL {
            airPlayController.startCasting(hlsURL: hlsURL)
        } else if let session = activeSession {
            reloadActivePlayback(session: session)
        }
    }

    private func reloadActivePlayback(session: AceStreamSession) {
        if isAirPlayActive {
            guard session.playbackURL.path.lowercased().hasSuffix(".m3u8") else {
                return
            }
            if let baseURL = engineBaseURL,
               let proxy = try? ensureAirPlayProxy(engineBaseURL: baseURL),
               let lanHLSURL = proxy.proxyURL(for: session.playbackURL) {
                currentAirPlayHLSURL = lanHLSURL
                airPlayController.startCasting(hlsURL: lanHLSURL)
            } else {
                fallbackFromAirPlayToLocal(
                    notice: tr(
                        "AirPlay failed — check Local Network / Firewall settings",
                        "AirPlay thất bại — hãy kiểm tra Mạng cục bộ / Tường lửa"
                    ),
                    rearmStandby: false
                )
            }
        } else {
            player.load(url: session.playbackURL)
        }
    }

    // MARK: - Playback Controls

    public func togglePlayPause() {
        guard uiMode == .playing else { return }
        if isAirPlayActive {
            airPlayController.setPaused(!playbackSnapshot.isPaused)
        } else {
            player.setPaused(!playbackSnapshot.isPaused)
        }
    }

    public func seekBack10s() {
        guard uiMode == .playing else { return }
        if isAirPlayActive {
            airPlayController.seek(relativeSeconds: -10)
        } else {
            player.seek(relativeSeconds: -10)
        }
    }

    public func snapToLive() {
        guard uiMode == .playing, let session = activeSession else { return }
        if isAirPlayActive {
            airPlayController.snapToLive()
        } else {
            // P2-8: Reload playbackURL directly for guaranteed live edge instead of seeking +600s.
            player.load(url: session.playbackURL)
            if playbackSnapshot.isPaused {
                player.setPaused(false)
            }
        }
    }

    public func setVolume(_ volume: Double) {
        let clamped = max(0, min(100, volume))
        let muted = clamped == 0 ? true : playbackSnapshot.isMuted
        airPlayController.setVolume(clamped, muted: muted)
        if isAirPlayActive {
            updateAirPlaySnapshot(volume: clamped, isMuted: muted)
        } else {
            player.setVolume(clamped, muted: muted)
        }
    }

    public func toggleMute() {
        let muted = !playbackSnapshot.isMuted
        airPlayController.setVolume(playbackSnapshot.volume, muted: muted)
        if isAirPlayActive {
            updateAirPlaySnapshot(isMuted: muted)
        } else {
            player.setVolume(playbackSnapshot.volume, muted: muted)
        }
    }

    public func selectAudioTrack(id: Int?) {
        player.selectTrack(type: .audio, id: id)
        isTrackPopoverOpen = false
    }

    public func selectSubtitleTrack(id: Int?) {
        player.selectTrack(type: .subtitle, id: id)
        isTrackPopoverOpen = false
    }

    private func applyPlayerOptions(aspectRatio: String? = nil) {
        player.setOptions(
            deinterlaceMode: settings.deinterlaceMode,
            audioLang: settings.defaultAudioLang,
            aspectRatio: aspectRatio ?? playbackSnapshot.aspectRatio,
            videoResolution: settings.videoResolution
        )
    }

    public func cycleVideoResolution() {
        let presets = VideoResolutionPreset.allCases
        let currentIndex = presets.firstIndex(of: settings.videoResolution) ?? 0
        let next = presets[(currentIndex + 1) % presets.count]
        var updated = settings
        updated.videoResolution = next
        saveSettings(updated, restartEngineIfModeChanged: false)
    }

    public func cycleAspectRatio() {
        let list = Self.supportedAspectRatios
        let currentIndex = list.firstIndex(of: playbackSnapshot.aspectRatio) ?? 0
        let next = list[(currentIndex + 1) % list.count]
        setAspectRatio(next)
    }

    public func setAspectRatio(_ ratio: String) {
        applyPlayerOptions(aspectRatio: ratio)
    }

    public func toggleFloatOnTop() {
        isFloatOnTop.toggle()
        showTransientNotice(
            isFloatOnTop
                ? tr("Pinned above other windows", "Đã ghim trên các cửa sổ khác")
                : tr("Float on Top disabled", "Đã tắt ghim cửa sổ")
        )
    }

    public func toggleFullscreen() {
        onRequestToggleFullscreen?()
    }

    // MARK: - Settings & URL Handler (S5, E27, E28)

    public func saveSettings(_ updated: AppSettings, restartEngineIfModeChanged: Bool = true) {
        let modeChanged = updated.engineMode != settings.engineMode
        settings = updated
        do {
            try settings.save()
        } catch {
            showTransientNotice("\(tr("Could not persist settings", "Không thể lưu cài đặt")): \(error.localizedDescription)")
        }

        applyPlayerOptions()

        if modeChanged && restartEngineIfModeChanged {
            pendingUploadCapRestart = false
            restartEngine(retryStreamAfter: activeSource != nil && uiMode == .playing)
        } else if case .bundledVM = updated.engineMode, engineProvider != nil {
            if activeUploadCap != updated.uploadCap {
                if uiMode != .playing && uiMode != .booting {
                    pendingUploadCapRestart = false
                    restartEngine(retryStreamAfter: false)
                } else {
                    pendingUploadCapRestart = true
                }
            } else {
                pendingUploadCapRestart = false
            }
        } else {
            pendingUploadCapRestart = false
        }
    }

    public func testRemoteEngine(host rawHost: String, port: UInt16) {
        isTestingRemote = true
        remoteTestStatus = nil
        remoteTestSucceeded = false

        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isTestingRemote = false }

            do {
                // P2-19: Single get_version probe via RemoteEngineProvider.start(onProgress:).
                let readyDetail = OSAllocatedUnfairLock<String?>(initialState: nil)
                let provider = RemoteEngineProvider(host: rawHost, port: port)
                _ = try await provider.start { progress in
                    if progress.step == "ready" {
                        readyDetail.withLock { $0 = progress.detail }
                    }
                }
                self.remoteTestSucceeded = true
                let detail = readyDetail.withLock { $0 }
                self.remoteTestStatus = detail.map { "OK · \($0)" } ?? "OK"
            } catch {
                self.remoteTestSucceeded = false
                self.remoteTestStatus = error.localizedDescription
            }
        }
    }

    public func setAsDefaultAcestreamHandler() {
        defaultHandlerStatus = nil
        let appURL = Bundle.main.bundleURL
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await NSWorkspace.shared.setDefaultApplication(
                    at: appURL,
                    toOpenURLsWithScheme: "acestream"
                )
                self.defaultHandlerStatus = self.tr(
                    "AcePlay is now the default handler for acestream://",
                    "AcePlay đã là ứng dụng mặc định cho acestream://"
                )
            } catch {
                self.defaultHandlerStatus = "\(self.tr("Could not set default handler", "Không thể đặt làm ứng dụng mặc định")): \(error.localizedDescription)"
            }
        }
    }

    // MARK: - Clean Termination (E22, P1-2, P2-3)

    public func shutdownForTermination() async {
        streamGeneration &+= 1
        engineEpoch &+= 1
        reconnectTask?.cancel()
        reconnectTask = nil
        streamTask?.cancel()
        streamTask = nil
        engineBootTask?.cancel()
        engineBootTask = nil
        wakeRecoveryTask?.cancel()
        wakeRecoveryTask = nil

        stopAirPlayCastingAndProxy(rearmStandby: false)

        let sessionToStop = activeSession
        let clientToStop = engineClient
        let providerToStop = engineProvider
        let playerRef = player

        activeSession = nil
        hasActiveSession = false
        activeUploadCap = nil
        isUploadShapingFailed = false
        pendingUploadCapRestart = false

        // 1. Stop active stream (strict 500 ms budget)
        if let sessionToStop, let clientToStop {
            await Self.withTimeout(seconds: 0.5) {
                await clientToStop.stopStream(commandURL: sessionToStop.commandURL)
            }
        }

        // 2 & 3. Run mpv teardown and VM stop concurrently under strict 2 s budgets (P2-3)
        async let mpvTeardown: Void = Self.withTimeout(seconds: 2.0) {
            playerRef.shutdownSync(timeoutSeconds: 2.0)
        }
        async let engineTeardown: Void = {
            if let providerToStop {
                await Self.withTimeout(seconds: 2.0) {
                    await providerToStop.stop()
                }
            }
        }()
        _ = await (mpvTeardown, engineTeardown)
    }

    // MARK: - Transient Banner

    public func showTransientNotice(_ message: String) {
        transientNotice = message
        noticeDismissTask?.cancel()
        noticeDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            if self?.transientNotice == message {
                self?.transientNotice = nil
            }
        }
    }

    public func dismissTransientNotice() {
        noticeDismissTask?.cancel()
        transientNotice = nil
    }

    // MARK: - Helpers

    private static func isVMRecoverableError(_ error: AceEngineError) -> Bool {
        switch error {
        case .httpStatus(502, _), .networkError:
            return true
        default:
            return false
        }
    }

    private func updateBootStep(index: Int, title: String? = nil, status: BootStepStatus, detail: String?) {
        guard bootSteps.indices.contains(index) else { return }
        if let title {
            bootSteps[index].title = title
        }
        bootSteps[index].status = status
        bootSteps[index].detail = detail
    }

    private static func makeInitialBootSteps(for mode: EngineMode, l10n: L10n) -> [BootStep] {
        let step1Title = mode == .bundledVM
            ? l10n("Engine VM ready", "Máy ảo Engine sẵn sàng")
            : l10n("Remote Engine ready", "Engine từ xa sẵn sàng")
        return [
            BootStep(id: 0, title: step1Title, status: .active),
            BootStep(id: 1, title: l10n("Connect to P2P swarm", "Kết nối mạng P2P"), status: .pending),
            BootStep(id: 2, title: l10n("Pre-buffer stream", "Nạp bộ đệm luồng"), status: .pending),
        ]
    }

    private static func deriveTitle(for source: AceStreamSource, rawInput: String) -> String {
        switch source {
        case .contentID(let id):
            return "Stream \(id.prefix(8))…"
        case .infohash(let hash):
            return "Infohash \(hash.prefix(8))…"
        case .transportURL(let url):
            let name = url.deletingPathExtension().lastPathComponent
            return name.isEmpty ? (url.host ?? "Transport Stream") : name
        case .magnet(let magnet):
            if let comps = URLComponents(string: magnet),
               let dn = comps.queryItems?.first(where: { $0.name == "dn" })?.value,
               !dn.isEmpty {
                return dn
            }
            return "Magnet Stream"
        case .localFile(let fileURL):
            let name = fileURL.deletingPathExtension().lastPathComponent
            return name.isEmpty ? fileURL.lastPathComponent : name
        }
    }

    public static func formatSpeed(kbPerSec: Int) -> String {
        if kbPerSec >= 1024 {
            let mb = Double(kbPerSec) / 1024.0
            return String(format: "%.1f MB/s", mb)
        }
        return "\(max(0, kbPerSec)) KB/s"
    }

    private static func formatEndpoint(_ url: URL) -> String {
        let host = url.host ?? "127.0.0.1"
        if let port = url.port {
            return "\(host):\(port)"
        }
        return host
    }

    private static func humanStepLabel(for step: String) -> String {
        switch step {
        case "configuring_vm":
            return "Configuring microVM…"
        case "starting_vm":
            return "Starting microVM…"
        case "booting_guest":
            return "Booting guest kernel & Rosetta…"
        case "waiting_engine":
            return "Waiting for Ace Stream engine…"
        case "connecting_remote":
            return "Connecting to remote engine…"
        case "ready":
            return "Engine ready"
        case "ready_degraded":
            return "Engine ready · DNS unavailable"
        default:
            return step
        }
    }

    private static func withTimeout(seconds: Double, operation: @escaping @Sendable () async -> Void) async {
        // P2-3: Race unstructured tasks via CheckedContinuation so we never block past `seconds`
        // waiting on a non-cooperative child (unlike withTaskGroup).
        let stateLock = OSAllocatedUnfairLock<Bool>(initialState: false)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            @Sendable func resumeOnce() {
                let shouldResume = stateLock.withLock { alreadyResumed -> Bool in
                    if alreadyResumed { return false }
                    alreadyResumed = true
                    return true
                }
                if shouldResume {
                    continuation.resume()
                }
            }

            let opTask = Task.detached(priority: .userInitiated) {
                await operation()
                resumeOnce()
            }

            Task.detached(priority: .userInitiated) {
                try? await Task.sleep(for: .seconds(seconds))
                opTask.cancel()
                resumeOnce()
            }
        }
    }
}
