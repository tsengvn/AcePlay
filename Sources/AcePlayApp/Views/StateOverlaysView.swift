import AceCore
import SwiftUI

struct StateOverlaysView: View {
    @Bindable var coordinator: PlayerCoordinator
    @State private var isLogExpanded: Bool = false
    @State private var isEditingTitle: Bool = false
    @State private var titleDraft: String = ""

    var body: some View {
        Group {
            switch coordinator.uiMode {
            case .booting:
                bootingCard
            case .empty:
                emptyReadyCard
            case .error:
                errorCard
            case .playing:
                EmptyView()
            }
        }
        .onChange(of: coordinator.uiMode) { _, newMode in
            if newMode != .booting {
                isEditingTitle = false
            }
        }
    }

    // MARK: - Booting VM & Pre-buffering Card

    private var bootingCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    if isEditingTitle {
                        InlineTitleEditor(
                            text: $titleDraft,
                            placeholder: coordinator.tr("Stream name", "Tên luồng"),
                            onCommit: {
                                coordinator.renameActiveStream(newTitle: titleDraft)
                                isEditingTitle = false
                            },
                            onCancel: {
                                isEditingTitle = false
                            }
                        )
                    } else {
                        HStack(spacing: 6) {
                            Text(coordinator.l10n.starting(coordinator.activeChannelTitle))
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)

                            Button {
                                titleDraft = coordinator.activeChannelTitle
                                isEditingTitle = true
                            } label: {
                                Image(systemName: "pencil")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.white.opacity(0.6))
                                    .frame(width: 20, height: 20)
                            }
                            .buttonStyle(.plain)
                            .help(coordinator.tr("Rename stream", "Đổi tên luồng"))
                        }
                    }

                    if !coordinator.activeSourceString.isEmpty {
                        Text(coordinator.activeSourceString)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.6))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }

                Spacer(minLength: 8)

                Text(coordinator.tr("Booting", "Đang khởi động"))
                    .font(.system(size: 10, weight: .semibold))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Color.orange.opacity(0.22))
                    .foregroundStyle(Color.orange)
                    .clipShape(RoundedRectangle(cornerRadius: 4))
            }

            // 3-step checklist
            VStack(alignment: .leading, spacing: 8) {
                ForEach(coordinator.bootSteps) { step in
                    HStack(spacing: 8) {
                        stepIcon(step.status)
                        Text(step.title)
                            .font(.system(size: 12))
                            .foregroundStyle(step.status == .pending ? .white.opacity(0.55) : .white.opacity(0.92))
                        if let detail = step.detail, !detail.isEmpty {
                            Spacer(minLength: 4)
                            Text(detail)
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.65))
                        }
                    }
                }
            }

            // Progress indicator
            if let fraction = coordinator.bootProgressFraction {
                ProgressView(value: fraction, total: 1.0)
                    .progressViewStyle(.linear)
                    .tint(.blue)
            } else {
                ProgressView()
                    .progressViewStyle(.linear)
                    .tint(.blue)
            }

            if !coordinator.bootProgressText.isEmpty {
                Text(coordinator.bootProgressText)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.7))
            }

            if !coordinator.bootLogTail.isEmpty {
                DisclosureGroup(coordinator.tr("VM Serial Log", "Nhật ký máy ảo"), isExpanded: $isLogExpanded) {
                    ScrollView {
                        Text(coordinator.bootLogTail)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.75))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .frame(maxHeight: 110)
                    .padding(8)
                    .background(Color.black.opacity(0.35))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                }
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.white.opacity(0.8))
            }

            HStack {
                Spacer()
                glassButton(coordinator.tr("Cancel", "Huỷ"), isPrimary: false) {
                    coordinator.cancelCurrentStream()
                }
            }
        }
        .modifier(GlassCardStyle(maxWidth: 430))
    }

    // MARK: - Empty / Ready Card

    private var emptyReadyCard: some View {
        VStack(spacing: 14) {
            VStack(spacing: 8) {
                Image(systemName: "play.fill")
                    .font(.system(size: 20))
                    .foregroundStyle(.white.opacity(0.85))

                Text(coordinator.tr("Paste acestream:// ID or drop .acelive file", "Dán mã acestream:// hoặc kéo thả tệp .acelive"))
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)

                Text(coordinator.tr(
                    "Press ⌘V anywhere to Paste & Play, or ⌘K to open Quick Switcher",
                    "Nhấn ⌘V bất kỳ đâu để Dán & Phát, hoặc ⌘K để mở Chuyển nhanh"
                ))
                    .font(.system(size: 11.5))
                    .foregroundStyle(Color(red: 152 / 255, green: 160 / 255, blue: 179 / 255))
                    .multilineTextAlignment(.center)

                HStack(spacing: 6) {
                    Circle()
                        .fill(engineReadinessColor)
                        .frame(width: 7, height: 7)
                    Text(coordinator.engineStateLabel)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(engineReadinessColor)
                        .lineLimit(1)
                }
                .padding(.top, 2)
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 14)
            .padding(.vertical, 18)
            .background(Color.white.opacity(0.03))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(Color.white.opacity(0.22), style: StrokeStyle(lineWidth: 1.5, dash: [6, 5]))
            )
            .clipShape(RoundedRectangle(cornerRadius: 10))

            // Explicit Rosetta CTA when missing (E8 / F1)
            if coordinator.isRosettaMissing {
                VStack(alignment: .leading, spacing: 8) {
                    Text(coordinator.tr(
                        "Rosetta is required for the bundled Linux engine VM.",
                        "Cần cài Rosetta để chạy máy ảo Linux engine tích hợp."
                    ))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.orange)

                    HStack(spacing: 8) {
                        glassButton(
                            coordinator.isInstallingRosetta
                                ? coordinator.tr("Installing Rosetta…", "Đang cài Rosetta…")
                                : coordinator.tr("Install Rosetta", "Cài đặt Rosetta"),
                            isPrimary: true
                        ) {
                            coordinator.installRosetta()
                        }
                        .disabled(coordinator.isInstallingRosetta)

                        glassButton(coordinator.tr("Switch to Remote Engine", "Chuyển sang Engine từ xa"), isPrimary: false) {
                            coordinator.openRemoteEngineSettings()
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(Color.orange.opacity(0.12))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color.orange.opacity(0.35), lineWidth: 1)
                )
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }

            // Quick-start chips from Favorites & Recents
            let quickChannels = Array((coordinator.favorites + coordinator.recents.filter { r in
                !coordinator.favorites.contains(where: { $0.id == r.id })
            }).prefix(6))

            if !quickChannels.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text(coordinator.tr("QUICK PLAY", "PHÁT NHANH"))
                        .font(.system(size: 9.5, weight: .bold))
                        .tracking(0.6)
                        .foregroundStyle(.white.opacity(0.5))

                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), spacing: 6)], spacing: 6) {
                        ForEach(quickChannels) { channel in
                            Button {
                                coordinator.play(channel: channel)
                            } label: {
                                HStack(spacing: 4) {
                                    if channel.isFavorite {
                                        Image(systemName: "star.fill")
                                            .font(.system(size: 9))
                                            .foregroundStyle(.yellow)
                                    }
                                    Text(channel.title)
                                        .font(.system(size: 11))
                                        .lineLimit(1)
                                }
                                .padding(.horizontal, 9)
                                .padding(.vertical, 5)
                                .frame(maxWidth: .infinity)
                                .background(Color.white.opacity(0.07))
                                .overlay(
                                    Capsule()
                                        .stroke(Color.white.opacity(0.14), lineWidth: 1)
                                )
                                .clipShape(Capsule())
                                .contentShape(Capsule())
                                .foregroundStyle(.white.opacity(0.92))
                            }
                            .buttonStyle(.plain)
                            .contentShape(Capsule())
                            .channelContextMenu(for: channel, coordinator: coordinator) {
                                coordinator.deleteChannel(channel: channel)
                            }
                        }
                    }
                }
            }

            HStack(spacing: 8) {
                glassButton(coordinator.tr("Paste & Play (⌘V)", "Dán & Phát (⌘V)"), isPrimary: true) {
                    coordinator.pasteAndPlayFromClipboard()
                }
                glassButton(coordinator.tr("Quick Switcher (⌘K)", "Chuyển nhanh (⌘K)"), isPrimary: false) {
                    coordinator.isPalettePresented = true
                }
            }
        }
        .modifier(GlassCardStyle(maxWidth: 440))
    }

    // MARK: - Error / Stall Card

    private var errorCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Circle()
                    .fill(Color.red)
                    .frame(width: 8, height: 8)
                Text(coordinator.errorTitle.isEmpty ? coordinator.tr("Stream Error", "Lỗi luồng") : coordinator.errorTitle)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.white)
                Spacer()
                if let stats = coordinator.currentStats {
                    Text(coordinator.l10n.peers(stats.peers))
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.red.opacity(0.22))
                        .foregroundStyle(Color(red: 252 / 255, green: 165 / 255, blue: 165 / 255))
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                }
            }

            Text(coordinator.errorMessage)
                .font(.system(size: 12))
                .foregroundStyle(Color(red: 196 / 255, green: 204 / 255, blue: 218 / 255))

            VStack(alignment: .leading, spacing: 4) {
                if !coordinator.activeSourceString.isEmpty {
                    Text("source: \(coordinator.activeSourceString)")
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Text("engine: \(coordinator.engineEndpointSummary)")
            }
            .font(.system(size: 10.5, design: .monospaced))
            .foregroundStyle(.white.opacity(0.72))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
            .background(Color.black.opacity(0.32))
            .clipShape(RoundedRectangle(cornerRadius: 6))

            if !coordinator.bootLogTail.isEmpty {
                DisclosureGroup(coordinator.tr("VM Serial Log", "Nhật ký máy ảo"), isExpanded: $isLogExpanded) {
                    ScrollView {
                        Text(coordinator.bootLogTail)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.75))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .frame(maxHeight: 110)
                    .padding(8)
                    .background(Color.black.opacity(0.35))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                }
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.white.opacity(0.8))
            }

            HStack(spacing: 8) {
                if coordinator.errorIsRosettaMissing || coordinator.isRosettaMissing {
                    glassButton(
                        coordinator.isInstallingRosetta
                            ? coordinator.tr("Installing…", "Đang cài đặt…")
                            : coordinator.tr("Install Rosetta", "Cài đặt Rosetta"),
                        isPrimary: true
                    ) {
                        coordinator.installRosetta()
                    }
                    .disabled(coordinator.isInstallingRosetta)

                    glassButton(coordinator.tr("Switch to Remote Engine", "Chuyển sang Engine từ xa"), isPrimary: false) {
                        coordinator.openRemoteEngineSettings()
                    }
                } else {
                    if coordinator.hasActiveSession {
                        glassButton(coordinator.tr("Open in VLC", "Mở bằng VLC"), isPrimary: false) {
                            coordinator.openActiveStreamInVLC()
                        }
                    }

                    glassButton(coordinator.tr("Restart Engine VM", "Khởi động lại máy ảo"), isPrimary: false) {
                        coordinator.restartEngine(retryStreamAfter: true)
                    }

                    glassButton(coordinator.tr("Retry Stream", "Thử lại luồng"), isPrimary: true) {
                        coordinator.retryCurrentStream()
                    }
                }

                Spacer(minLength: 4)

                glassButton(coordinator.tr("Dismiss", "Đóng"), isPrimary: false) {
                    coordinator.cancelCurrentStream()
                }
            }
        }
        .modifier(GlassCardStyle(maxWidth: 460))
    }

    // MARK: - Helpers

    private var engineReadinessColor: Color {
        switch coordinator.engineState {
        case .ready:
            return coordinator.isEngineDNSDegraded
                ? Color.orange
                : Color(red: 134 / 255, green: 239 / 255, blue: 172 / 255)
        case .booting:
            return Color.orange
        case .rosettaMissing, .error:
            return Color.red.opacity(0.9)
        case .stopped:
            return Color.white.opacity(0.65)
        }
    }

    @ViewBuilder
    private func stepIcon(_ status: PlayerCoordinator.BootStepStatus) -> some View {
        switch status {
        case .done:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 13))
                .foregroundStyle(.green)
        case .active:
            ProgressView()
                .controlSize(.mini)
                .frame(width: 14, height: 14)
        case .pending:
            Circle()
                .stroke(Color.white.opacity(0.3), lineWidth: 1.5)
                .frame(width: 12, height: 12)
        case .failed:
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 13))
                .foregroundStyle(.red)
        }
    }

    private func glassButton(_ title: String, isPrimary: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11.5, weight: .medium))
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
                .background(isPrimary ? Color.blue : Color.white.opacity(0.09))
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(isPrimary ? Color.blue : Color.white.opacity(0.16), lineWidth: 1)
                )
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .foregroundStyle(.white)
        }
        .buttonStyle(.plain)
    }
}

private struct GlassCardStyle: ViewModifier {
    let maxWidth: CGFloat

    func body(content: Content) -> some View {
        content
            .padding(18)
            .frame(maxWidth: maxWidth)
            .background(.ultraThinMaterial)
            .background(Color(red: 20 / 255, green: 23 / 255, blue: 31 / 255).opacity(0.88))
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .stroke(Color.white.opacity(0.15), lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .shadow(color: .black.opacity(0.5), radius: 26, y: 14)
    }
}
