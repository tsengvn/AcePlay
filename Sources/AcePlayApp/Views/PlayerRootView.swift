import AceCore
import AcePlayer
import AVKit
import SwiftUI
import UniformTypeIdentifiers

struct PlayerRootView: View {
    @Bindable var coordinator: PlayerCoordinator

    @State private var isHUDVisible: Bool = true
    @State private var isDropTargeted: Bool = false
    @State private var hudHideTask: Task<Void, Never>?
    @State private var isEditingActiveTitle: Bool = false
    @State private var activeTitleDraft: String = ""

    private var shouldKeepHUDVisible: Bool {
        coordinator.uiMode != .playing
            || coordinator.playbackSnapshot.isPaused
            || coordinator.isTrackPopoverOpen
            || coordinator.isPalettePresented
            || coordinator.isSettingsPresented
            || coordinator.isRoutePickerPresented
            || coordinator.isAirPlayActive
            || isEditingActiveTitle
    }

    private var effectiveHUDVisible: Bool {
        shouldKeepHUDVisible || isHUDVisible
    }

    private var shouldShowBufferingOverlay: Bool {
        guard coordinator.uiMode == .playing, !coordinator.isAirPlayActive else {
            return false
        }
        if coordinator.playbackSnapshot.isBuffering {
            return true
        }
        let status = coordinator.currentStats?.status
        return status == .buf || status == .prebuf
    }

    var body: some View {
        ZStack {
            // Full-bleed dark canvas & embedded libmpv video surface
            Color(red: 8 / 255, green: 10 / 255, blue: 15 / 255)
                .ignoresSafeArea()

            MPVVideoRepresentable(hostView: coordinator.hostView)
                .ignoresSafeArea()
                .opacity(coordinator.uiMode == .playing && !coordinator.isAirPlayActive ? 1 : 0.01)

            if coordinator.uiMode == .playing && coordinator.isAirPlayActive {
                airPlayActiveOverlay
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }

            // Main vertical HUD & state layout
            VStack(spacing: 0) {
                chromelessTopBar
                    .opacity(effectiveHUDVisible ? 1 : 0)
                    .animation(.easeInOut(duration: 0.2), value: effectiveHUDVisible)

                if coordinator.uiMode == .playing {
                    playingHUDLayer
                        .opacity(effectiveHUDVisible ? 1 : 0)
                        .allowsHitTesting(effectiveHUDVisible)
                        .animation(.easeInOut(duration: 0.2), value: effectiveHUDVisible)
                } else {
                    Spacer(minLength: 0)
                    StateOverlaysView(coordinator: coordinator)
                        .padding(18)
                    Spacer(minLength: 0)
                }
            }

            // Centered buffering overlay outside the auto-hiding HUD (F4, F16)
            if shouldShowBufferingOverlay {
                bufferingOverlayPill
                    .allowsHitTesting(false)
                    .transition(.opacity)
                    .zIndex(10)
            }

            // Track popover anchored above bottom-right glass HUD
            if coordinator.uiMode == .playing && coordinator.isTrackPopoverOpen {
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        TrackPopoverView(coordinator: coordinator)
                            .padding(.trailing, 16)
                            .padding(.bottom, 86)
                    }
                }
                .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .bottomTrailing)))
            }

            // Transient notice banner (e.g. "Opened in VLC — keep AcePlay open while watching")
            if let notice = coordinator.transientNotice {
                VStack {
                    transientNoticeBanner(notice)
                        .padding(.top, 50)
                        .padding(.horizontal, 16)
                    Spacer()
                }
                .transition(.move(edge: .top).combined(with: .opacity))
                .zIndex(20)
            }

            // ⌘K Spotlight Quick Switcher Overlay
            if coordinator.isPalettePresented {
                QuickSwitcherView(coordinator: coordinator)
                    .transition(.opacity)
                    .zIndex(30)
            }

            // Settings Overlay
            if coordinator.isSettingsPresented {
                ZStack {
                    Color.black.opacity(0.45)
                        .ignoresSafeArea()
                        .onTapGesture {
                            coordinator.isSettingsPresented = false
                        }
                    SettingsView(coordinator: coordinator)
                        .padding(20)
                }
                .transition(.opacity)
                .zIndex(40)
            }

            // Drag-and-drop highlight ring
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 10)
                    .stroke(Color.blue.opacity(0.85), style: StrokeStyle(lineWidth: 2.5, dash: [8, 5]))
                    .background(Color.blue.opacity(0.08))
                    .padding(6)
                    .allowsHitTesting(false)
                    .zIndex(50)
            }
        }
        .preferredColorScheme(.dark)
        .onContinuousHover { phase in
            switch phase {
            case .active:
                wakeHUD()
            case .ended:
                scheduleHUDHide()
            }
        }
        .onChange(of: coordinator.uiMode) { _, newMode in
            if newMode == .playing {
                wakeHUD()
            } else {
                isEditingActiveTitle = false
                hudHideTask?.cancel()
                isHUDVisible = true
            }
        }
        .onChange(of: isEditingActiveTitle) { _, editing in
            if editing {
                hudHideTask?.cancel()
                isHUDVisible = true
            } else {
                scheduleHUDHide()
            }
        }
        .onChange(of: coordinator.playbackSnapshot.isPaused) { _, paused in
            if paused {
                hudHideTask?.cancel()
                isHUDVisible = true
            } else {
                scheduleHUDHide()
            }
        }
        .onChange(of: coordinator.isTrackPopoverOpen) { _, open in
            if open {
                hudHideTask?.cancel()
                isHUDVisible = true
            } else {
                scheduleHUDHide()
            }
        }
        .onChange(of: coordinator.isRoutePickerPresented) { _, presented in
            if presented {
                hudHideTask?.cancel()
                isHUDVisible = true
            } else {
                scheduleHUDHide()
            }
        }
        .onChange(of: coordinator.isAirPlayActive) { _, active in
            if active {
                hudHideTask?.cancel()
                isHUDVisible = true
            } else {
                scheduleHUDHide()
            }
        }
        .onDrop(of: [.fileURL, .url, .plainText], isTargeted: $isDropTargeted) { providers in
            handleDrop(providers: providers)
        }
    }

    // MARK: - Minimal Translucent Floating Top Bar

    private var chromelessTopBar: some View {
        HStack(spacing: 10) {
            // Traffic-light safe padding (~72pt)
            Spacer()
                .frame(width: 72)

            Text("AcePlay")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white.opacity(0.88))

            Spacer()

            Button {
                coordinator.isSettingsPresented = false
                coordinator.isTrackPopoverOpen = false
                coordinator.isPalettePresented.toggle()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 10, weight: .semibold))
                    Text(coordinator.tr("⌘K Quick Switcher", "⌘K Chuyển nhanh"))
                        .font(.system(size: 11, weight: .medium))
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(
                    coordinator.isPalettePresented
                        ? Color.blue.opacity(0.35)
                        : Color(red: 15 / 255, green: 23 / 255, blue: 42 / 255).opacity(0.78)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(
                            coordinator.isPalettePresented
                                ? Color.blue.opacity(0.65)
                                : Color.white.opacity(0.16),
                            lineWidth: 1
                        )
                )
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .foregroundStyle(coordinator.isPalettePresented ? Color.blue.opacity(0.95) : .white)
            }
            .buttonStyle(.plain)

            Button {
                coordinator.isPalettePresented = false
                coordinator.isTrackPopoverOpen = false
                coordinator.isSettingsPresented.toggle()
            } label: {
                Image(systemName: "gearshape.fill")
                    .font(.system(size: 11, weight: .medium))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(
                        coordinator.isSettingsPresented
                            ? Color.blue.opacity(0.35)
                            : Color(red: 15 / 255, green: 23 / 255, blue: 42 / 255).opacity(0.78)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(
                                coordinator.isSettingsPresented
                                    ? Color.blue.opacity(0.65)
                                    : Color.white.opacity(0.16),
                                lineWidth: 1
                            )
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .foregroundStyle(.white)
            }
            .buttonStyle(.plain)
            .help(coordinator.tr("Settings (⌘,)", "Cài đặt (⌘,)"))
        }
        .padding(.horizontal, 12)
        .padding(.top, 10)
        .padding(.bottom, 8)
        .background(
            LinearGradient(
                colors: [Color.black.opacity(0.72), Color.clear],
                startPoint: .top,
                endPoint: .bottom
            )
        )
    }

    // MARK: - Playing Auto-Hiding HUD

    private var playingHUDLayer: some View {
        VStack(spacing: 0) {
            // Top playback row
            HStack(spacing: 10) {
                HStack(spacing: 8) {
                    Text(
                        coordinator.playbackSnapshot.isPaused
                            ? coordinator.tr("PAUSED", "TẠM DỪNG")
                            : (coordinator.isCurrentStreamLive ? coordinator.tr("● LIVE", "● TRỰC TIẾP") : "VOD")
                    )
                        .font(.system(size: 10, weight: .bold))
                        .tracking(0.4)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(
                            coordinator.playbackSnapshot.isPaused
                                ? Color.gray.opacity(0.7)
                                : (coordinator.isCurrentStreamLive ? Color.red.opacity(0.9) : Color.blue.opacity(0.85))
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                        .foregroundStyle(.white)

                    if isEditingActiveTitle {
                        InlineTitleEditor(
                            text: $activeTitleDraft,
                            placeholder: coordinator.tr("Stream name", "Tên luồng"),
                            onCommit: {
                                coordinator.renameActiveStream(newTitle: activeTitleDraft)
                                isEditingActiveTitle = false
                            },
                            onCancel: {
                                isEditingActiveTitle = false
                            }
                        )
                        .frame(maxWidth: 220)
                    } else {
                        Text(coordinator.activeChannelTitle)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)

                        Button {
                            activeTitleDraft = coordinator.activeChannelTitle
                            isEditingActiveTitle = true
                        } label: {
                            Image(systemName: "pencil")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.white.opacity(0.65))
                                .frame(width: 20, height: 20)
                        }
                        .buttonStyle(.plain)
                        .help(coordinator.tr("Rename stream", "Đổi tên luồng"))
                    }

                    if coordinator.isAirPlayActive {
                        HStack(spacing: 4) {
                            Image(systemName: "airplayvideo")
                                .font(.system(size: 9.5, weight: .semibold))
                            Text("AirPlay")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .foregroundStyle(Color(red: 147 / 255, green: 197 / 255, blue: 253 / 255))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color.blue.opacity(0.28))
                        .overlay(
                            RoundedRectangle(cornerRadius: 4)
                                .stroke(Color.blue.opacity(0.55), lineWidth: 1)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                    }

                    if let codecBadge = coordinator.videoCodecBadgeText {
                        Text(codecBadge)
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.78))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(Color.black.opacity(0.45))
                            .overlay(
                                RoundedRectangle(cornerRadius: 4)
                                    .stroke(Color.white.opacity(0.12), lineWidth: 1)
                            )
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                    }
                }

                Spacer(minLength: 8)

                HStack(spacing: 6) {
                    Text(coordinator.telemetryPillText)
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(Color(white: 0.9))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(.ultraThinMaterial.opacity(0.85))
                        .background(Color(red: 15 / 255, green: 23 / 255, blue: 42 / 255).opacity(0.72))
                        .overlay(
                            Capsule()
                                .stroke(Color.white.opacity(0.16), lineWidth: 1)
                        )
                        .clipShape(Capsule())

                    hudMiniButton(
                        title: coordinator.isFloatOnTop
                            ? coordinator.tr("Pinned", "Đã ghim")
                            : coordinator.tr("Float", "Ghim"),
                        systemImage: coordinator.isFloatOnTop ? "pin.fill" : "pin",
                        isActive: coordinator.isFloatOnTop
                    ) {
                        coordinator.toggleFloatOnTop()
                    }

                    hudMiniButton(
                        title: coordinator.tr("Open in VLC", "Mở bằng VLC"),
                        systemImage: "arrow.up.forward.app",
                        isActive: false
                    ) {
                        coordinator.openActiveStreamInVLC()
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)

            Spacer(minLength: 0)

            // Bottom glass HUD (P2-8: no fake fixed-width progress bars)
            VStack(spacing: 7) {
                // Controls row
                HStack(spacing: 8) {
                    // Left group
                    HStack(spacing: 6) {
                        hudActionButton(
                            label: coordinator.playbackSnapshot.isPaused
                                ? coordinator.tr("Play", "Phát")
                                : coordinator.tr("Pause", "Tạm dừng"),
                            systemImage: coordinator.playbackSnapshot.isPaused ? "play.fill" : "pause.fill"
                        ) {
                            coordinator.togglePlayPause()
                        }

                        hudActionButton(label: "-10s") {
                            coordinator.seekBack10s()
                        }

                        if coordinator.isCurrentStreamLive {
                            hudActionButton(
                                label: coordinator.tr("● Live", "● Trực tiếp"),
                                isActive: !coordinator.playbackSnapshot.isPaused
                            ) {
                                coordinator.snapToLive()
                            }
                        }

                        Button {
                            coordinator.toggleMute()
                        } label: {
                            Image(systemName: volumeIconName)
                                .font(.system(size: 12))
                                .foregroundStyle(.white.opacity(0.9))
                                .frame(width: 24, height: 24)
                        }
                        .buttonStyle(.plain)

                        Slider(
                            value: Binding(
                                get: { coordinator.playbackSnapshot.isMuted ? 0 : coordinator.playbackSnapshot.volume },
                                set: { coordinator.setVolume($0) }
                            ),
                            in: 0...100
                        )
                        .controlSize(.mini)
                        .frame(width: 72)
                        .tint(.white)
                    }

                    Spacer(minLength: 8)

                    // Right group
                    HStack(spacing: 6) {
                        hudActionButton(
                            label: activeTrackButtonLabel,
                            systemImage: "captions.bubble",
                            isActive: coordinator.isTrackPopoverOpen,
                            maxLabelWidth: 130
                        ) {
                            coordinator.isTrackPopoverOpen.toggle()
                        }

                        hudActionButton(
                            label: coordinator.settings.videoResolution.localizedTitle(coordinator.settings.appLanguage),
                            isActive: coordinator.settings.videoResolution != .original
                        ) {
                            coordinator.cycleVideoResolution()
                        }
                        .help(coordinator.l10n.resolutionHelpTooltip)

                        hudActionButton(
                            label: coordinator.playbackSnapshot.aspectRatio.uppercased()
                        ) {
                            coordinator.cycleAspectRatio()
                        }
                        .help(coordinator.tr("Cycle aspect ratio (auto / 16:9 / 4:3)", "Đổi tỷ lệ khung hình (tự động / 16:9 / 4:3)"))

                        AirPlayRoutePickerButton(
                            player: coordinator.airPlayController.avPlayer,
                            onPresentationChanged: { presented in
                                coordinator.isRoutePickerPresented = presented
                            }
                        )
                        .frame(width: 28, height: 26)
                        .background(
                            coordinator.isAirPlayActive || coordinator.isRoutePickerPresented
                                ? Color.blue.opacity(0.32)
                                : Color.white.opacity(0.08)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(
                                    coordinator.isAirPlayActive || coordinator.isRoutePickerPresented
                                        ? Color.blue.opacity(0.6)
                                        : Color.clear,
                                    lineWidth: 1
                                )
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .help("AirPlay")

                        hudActionButton(
                            systemImage: "arrow.up.left.and.arrow.down.right"
                        ) {
                            coordinator.toggleFullscreen()
                        }
                        .help(coordinator.tr("Toggle Fullscreen", "Bật/tắt toàn màn hình"))
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(.ultraThinMaterial)
            .background(Color(red: 20 / 255, green: 23 / 255, blue: 31 / 255).opacity(0.72))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(Color.white.opacity(0.14), lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .padding(14)
            .background(
                LinearGradient(
                    colors: [Color.clear, Color.black.opacity(0.78)],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
        }
    }

    private var volumeIconName: String {
        if coordinator.playbackSnapshot.isMuted || coordinator.playbackSnapshot.volume <= 0.1 {
            return "speaker.slash.fill"
        }
        if coordinator.playbackSnapshot.volume < 45 {
            return "speaker.wave.1.fill"
        }
        return "speaker.wave.2.fill"
    }

    private var activeTrackButtonLabel: String {
        if let selectedAudio = coordinator.playbackSnapshot.audioTracks.first(where: \.isSelected) {
            return coordinator.l10n.audioLabel(selectedAudio.title)
        }
        return coordinator.tr("Audio / Sub", "Âm thanh / Phụ đề")
    }

    private func hudMiniButton(
        title: String,
        systemImage: String,
        isActive: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: systemImage)
                    .font(.system(size: 10))
                Text(title)
                    .font(.system(size: 10.5, weight: .medium))
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                isActive
                    ? Color.blue.opacity(0.35)
                    : Color(red: 15 / 255, green: 23 / 255, blue: 42 / 255).opacity(0.78)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(isActive ? Color.blue.opacity(0.65) : Color.white.opacity(0.16), lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .foregroundStyle(isActive ? Color(red: 191 / 255, green: 219 / 255, blue: 254 / 255) : .white)
        }
        .buttonStyle(.plain)
    }

    private func hudActionButton(
        label: String? = nil,
        systemImage: String? = nil,
        isActive: Bool = false,
        maxLabelWidth: CGFloat? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: 10.5, weight: .semibold))
                }
                if let label {
                    Text(label)
                        .font(.system(size: 11, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: maxLabelWidth)
                }
            }
            .frame(height: 26)
            .padding(.horizontal, 8)
            .background(isActive ? Color.blue.opacity(0.32) : Color.white.opacity(0.08))
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(isActive ? Color.blue.opacity(0.6) : Color.clear, lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .foregroundStyle(.white)
        }
        .buttonStyle(.plain)
    }

    private var airPlayActiveOverlay: some View {
        VStack(spacing: 12) {
            Image(systemName: "airplayvideo")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(Color(red: 147 / 255, green: 197 / 255, blue: 253 / 255))
            Text(coordinator.tr("AirPlay Active", "Đang phát qua AirPlay"))
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.white)
            if !coordinator.activeChannelTitle.isEmpty {
                Text(coordinator.activeChannelTitle)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white.opacity(0.78))
                    .lineLimit(1)
            }
            Text(coordinator.tr("Video is playing on your AirPlay display", "Video đang phát trên thiết bị AirPlay của bạn"))
                .font(.system(size: 12))
                .foregroundStyle(.white.opacity(0.55))
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 22)
        .background(.ultraThinMaterial)
        .background(Color(red: 15 / 255, green: 23 / 255, blue: 42 / 255).opacity(0.72))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .stroke(Color.white.opacity(0.14), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    private var bufferingOverlayLabel: String {
        let status = coordinator.currentStats?.status
        if status == .buf || status == .prebuf {
            return coordinator.tr("Waiting for peers…", "Đang chờ nguồn…")
        }
        return coordinator.l10n.buffering(percent: coordinator.playbackSnapshot.cacheBufferingPercent)
    }

    private var bufferingOverlayPill: some View {
        HStack(spacing: 10) {
            ProgressView()
                .controlSize(.small)
            Text(bufferingOverlayLabel)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.white.opacity(0.94))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial)
        .background(Color(red: 15 / 255, green: 23 / 255, blue: 42 / 255).opacity(0.76))
        .overlay(
            Capsule()
                .stroke(Color.white.opacity(0.18), lineWidth: 1)
        )
        .clipShape(Capsule())
        .shadow(color: .black.opacity(0.45), radius: 14, y: 6)
    }

    private func transientNoticeBanner(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "info.circle.fill")
                .foregroundStyle(Color.blue)
            Text(message)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.white)
            Button {
                coordinator.dismissTransientNotice()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.white.opacity(0.7))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial)
        .background(Color(red: 15 / 255, green: 23 / 255, blue: 42 / 255).opacity(0.88))
        .overlay(
            Capsule()
                .stroke(Color.white.opacity(0.18), lineWidth: 1)
        )
        .clipShape(Capsule())
        .shadow(color: .black.opacity(0.45), radius: 12, y: 6)
    }

    // MARK: - HUD Auto-Hide Timer (2.5 s)

    private func wakeHUD() {
        isHUDVisible = true
        scheduleHUDHide()
    }

    private func scheduleHUDHide() {
        hudHideTask?.cancel()
        guard !shouldKeepHUDVisible else {
            isHUDVisible = true
            return
        }
        hudHideTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(2500))
            guard !Task.isCancelled else { return }
            if !shouldKeepHUDVisible {
                isHUDVisible = false
            }
        }
    }

    // MARK: - Drag and Drop Handler

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                    let url: URL?
                    if let data = item as? Data {
                        url = URL(dataRepresentation: data, relativeTo: nil)
                    } else if let directURL = item as? URL {
                        url = directURL
                    } else if let nsURL = item as? NSURL {
                        url = nsURL as URL
                    } else {
                        url = nil
                    }
                    if let url {
                        Task { @MainActor in
                            coordinator.play(url: url)
                        }
                    }
                }
                return true
            }
            if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
                provider.loadItem(forTypeIdentifier: UTType.url.identifier, options: nil) { item, _ in
                    let url: URL?
                    if let data = item as? Data {
                        url = URL(dataRepresentation: data, relativeTo: nil)
                    } else if let directURL = item as? URL {
                        url = directURL
                    } else {
                        url = nil
                    }
                    if let url {
                        Task { @MainActor in
                            coordinator.play(url: url)
                        }
                    }
                }
                return true
            }
            if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
                provider.loadItem(forTypeIdentifier: UTType.plainText.identifier, options: nil) { item, _ in
                    let text: String?
                    if let str = item as? String {
                        text = str
                    } else if let data = item as? Data {
                        text = String(data: data, encoding: .utf8)
                    } else {
                        text = nil
                    }
                    if let text {
                        Task { @MainActor in
                            coordinator.play(rawInput: text)
                        }
                    }
                }
                return true
            }
        }
        return false
    }
}

// MARK: - Audio & Subtitle Track Popover

private struct TrackPopoverView: View {
    @Bindable var coordinator: PlayerCoordinator

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionTitle(coordinator.tr("Audio Track", "Kênh âm thanh"))

            if coordinator.playbackSnapshot.audioTracks.isEmpty {
                Text(coordinator.tr("No audio tracks detected", "Không phát hiện kênh âm thanh"))
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.5))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
            } else {
                ForEach(coordinator.playbackSnapshot.audioTracks) { track in
                    trackOptionRow(
                        title: formatTrackTitle(track),
                        isSelected: track.isSelected
                    ) {
                        coordinator.selectAudioTrack(id: track.id)
                    }
                }
            }

            Divider()
                .overlay(Color.white.opacity(0.1))
                .padding(.vertical, 2)

            sectionTitle(coordinator.tr("Subtitles", "Phụ đề"))

            let hasSelectedSub = coordinator.playbackSnapshot.subtitleTracks.contains(where: \.isSelected)
            trackOptionRow(title: coordinator.tr("Off", "Tắt"), isSelected: !hasSelectedSub) {
                coordinator.selectSubtitleTrack(id: nil)
            }

            ForEach(coordinator.playbackSnapshot.subtitleTracks) { track in
                trackOptionRow(
                    title: formatTrackTitle(track),
                    isSelected: track.isSelected
                ) {
                    coordinator.selectSubtitleTrack(id: track.id)
                }
            }
        }
        .padding(10)
        .frame(width: 236)
        .background(.ultraThinMaterial)
        .background(Color(red: 22 / 255, green: 25 / 255, blue: 34 / 255).opacity(0.95))
        .overlay(
            RoundedRectangle(cornerRadius: 9)
                .stroke(Color.white.opacity(0.16), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 9))
        .shadow(color: .black.opacity(0.55), radius: 20, y: 10)
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text.uppercased())
            .font(.system(size: 10, weight: .bold))
            .tracking(0.5)
            .foregroundStyle(Color(red: 152 / 255, green: 160 / 255, blue: 179 / 255))
            .padding(.horizontal, 4)
    }

    private func trackOptionRow(title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title)
                    .font(.system(size: 11.5, weight: isSelected ? .semibold : .regular))
                    .lineLimit(1)
                Spacer(minLength: 6)
                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10, weight: .bold))
                }
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 5)
            .background(isSelected ? Color.blue.opacity(0.26) : Color.clear)
            .clipShape(RoundedRectangle(cornerRadius: 5))
            .foregroundStyle(isSelected ? Color(red: 147 / 255, green: 197 / 255, blue: 253 / 255) : .white.opacity(0.92))
        }
        .buttonStyle(.plain)
    }

    private func formatTrackTitle(_ track: MediaTrack) -> String {
        var parts: [String] = []
        if let lang = track.lang, !lang.isEmpty {
            parts.append(lang.uppercased())
        }
        if !track.title.isEmpty {
            parts.append(track.title)
        }
        if let codec = track.codec, !codec.isEmpty {
            parts.append(codec.uppercased())
        }
        return parts.isEmpty ? "Track \(track.id)" : parts.joined(separator: " · ")
    }
}

// MARK: - AirPlay Route Picker Button

private struct AirPlayRoutePickerButton: NSViewRepresentable {
    let player: AVPlayer
    let onPresentationChanged: @MainActor (Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onPresentationChanged: onPresentationChanged)
    }

    func makeNSView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.player = player
        picker.delegate = context.coordinator
        picker.isRoutePickerButtonBordered = false
        picker.setRoutePickerButtonColor(.white, for: .normal)
        picker.setRoutePickerButtonColor(.white, for: .normalHighlighted)
        picker.setRoutePickerButtonColor(.systemBlue, for: .active)
        picker.setRoutePickerButtonColor(.systemBlue, for: .activeHighlighted)
        return picker
    }

    func updateNSView(_ nsView: AVRoutePickerView, context: Context) {
        if nsView.player !== player {
            nsView.player = player
        }
        context.coordinator.onPresentationChanged = onPresentationChanged
    }

    final class Coordinator: NSObject, AVRoutePickerViewDelegate {
        var onPresentationChanged: @MainActor (Bool) -> Void

        init(onPresentationChanged: @MainActor @escaping (Bool) -> Void) {
            self.onPresentationChanged = onPresentationChanged
        }

        func routePickerViewWillBeginPresentingRoutes(_ routePickerView: AVRoutePickerView) {
            let callback = onPresentationChanged
            Task { @MainActor in
                callback(true)
            }
        }

        func routePickerViewDidEndPresentingRoutes(_ routePickerView: AVRoutePickerView) {
            let callback = onPresentationChanged
            Task { @MainActor in
                callback(false)
            }
        }
    }
}
