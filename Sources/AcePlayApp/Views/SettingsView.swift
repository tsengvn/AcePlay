import AceCore
import AceEngineRuntime
import AcePlayer
import SwiftUI

struct SettingsView: View {
    @Bindable var coordinator: PlayerCoordinator

    @State private var selectedModeIsBundled: Bool = true
    @State private var remoteHost: String = ""
    @State private var remotePortText: String = "6878"
    @State private var remoteValidationError: String?
    @State private var autoStartVM: Bool = true
    @State private var deinterlaceMode: DeinterlaceMode = .auto
    @State private var defaultAudioLang: String = "en"
    @State private var vlcInstalled: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Header + Tabs
            HStack {
                Text(coordinator.tr("AcePlay Preferences", "Tuỳ chỉnh AcePlay"))
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)

                Spacer()

                HStack(spacing: 4) {
                    ForEach(PlayerCoordinator.SettingsTab.allCases, id: \.self) { tab in
                        Button {
                            coordinator.settingsTab = tab
                        } label: {
                            Text(coordinator.l10n.settingsTabTitle(tab))
                                .font(.system(size: 11.5, weight: .medium))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(coordinator.settingsTab == tab ? Color.blue : Color.white.opacity(0.08))
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                                .foregroundStyle(.white)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            Divider()
                .overlay(Color.white.opacity(0.1))

            if coordinator.settingsTab == .engine {
                engineTabBody
            } else {
                playbackTabBody
            }

            Divider()
                .overlay(Color.white.opacity(0.1))

            HStack {
                Spacer()
                Button {
                    savePlaybackAndClose()
                } label: {
                    Text(coordinator.tr("Done", "Xong"))
                        .font(.system(size: 12, weight: .semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .background(Color.blue)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(18)
        .frame(width: 470)
        .background(.ultraThinMaterial)
        .background(Color(red: 20 / 255, green: 23 / 255, blue: 31 / 255).opacity(0.92))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color.white.opacity(0.16), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .shadow(color: .black.opacity(0.6), radius: 30, y: 16)
        .onAppear {
            loadFromCoordinator()
            vlcInstalled = ExternalPlayerLauncher.vlcApplicationURL() != nil
        }
        .onExitCommand {
            savePlaybackAndClose()
        }
    }

    // MARK: - Engine Tab (No localPort / vmMemoryMB per S5)

    private var engineTabBody: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker(coordinator.tr("Engine Mode", "Chế độ Engine"), selection: $selectedModeIsBundled) {
                Text(coordinator.tr("Bundled VM (No Docker)", "Máy ảo tích hợp (Không cần Docker)")).tag(true)
                Text(coordinator.tr("Remote Engine", "Engine từ xa")).tag(false)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .onChange(of: selectedModeIsBundled) { _, isBundled in
                remoteValidationError = nil
                coordinator.remoteTestStatus = nil
                if isBundled {
                    var updated = coordinator.settings
                    updated.engineMode = .bundledVM
                    coordinator.saveSettings(updated)
                }
            }

            if selectedModeIsBundled {
                VStack(alignment: .leading, spacing: 10) {
                    prefInfoRow(
                        label: coordinator.tr("Engine Status", "Trạng thái Engine"),
                        value: coordinator.engineEndpointSummary
                    )

                    prefRow(label: coordinator.tr("Auto-start VM on Launch", "Tự khởi động máy ảo khi mở")) {
                        Toggle("", isOn: $autoStartVM)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .onChange(of: autoStartVM) { _, newValue in
                                var updated = coordinator.settings
                                updated.autoStartVM = newValue
                                coordinator.saveSettings(updated, restartEngineIfModeChanged: false)
                            }
                    }

                    prefRow(label: coordinator.tr("Upload Cap", "Giới hạn tải lên")) {
                        Picker(coordinator.tr("Upload Cap", "Giới hạn tải lên"), selection: uploadCapBinding) {
                            ForEach(UploadCapPreset.allCases, id: \.self) { preset in
                                Text(preset.localizedTitle(coordinator.settings.appLanguage)).tag(preset)
                            }
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()
                        .frame(width: 205)
                    }

                    Text(coordinator.tr(
                        "Bundled VM only. Small TCP ACK/control packets stay unthrottled (~2–3% of download rate). Low-seed swarms may buffer more when capped. Changing restarts the engine when idle, or applies on next VM restart or next channel start while playing.",
                        "Chỉ áp dụng cho máy ảo tích hợp. Gói tin điều khiển TCP ACK nhỏ không bị giới hạn (~2–3% tốc độ tải xuống). Luồng ít nguồn có thể tải đệm lâu hơn khi giới hạn. Thay đổi sẽ khởi động lại engine khi nhàn rỗi, hoặc áp dụng ở lần khởi động máy ảo / mở kênh tiếp theo."
                    ))
                        .font(.system(size: 10.5))
                        .foregroundStyle(.white.opacity(0.6))
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    if coordinator.isRosettaMissing {
                        HStack {
                            Text(coordinator.tr("Rosetta for Linux VM is not installed", "Chưa cài đặt Rosetta cho máy ảo Linux"))
                                .font(.system(size: 11))
                                .foregroundStyle(.orange)
                            Spacer()
                            secondaryButton(
                                coordinator.isInstallingRosetta
                                    ? coordinator.tr("Installing…", "Đang cài đặt…")
                                    : coordinator.tr("Install Rosetta", "Cài đặt Rosetta")
                            ) {
                                coordinator.installRosetta()
                            }
                            .disabled(coordinator.isInstallingRosetta)
                        }
                    }

                    HStack(spacing: 8) {
                        secondaryButton(coordinator.tr("Restart VM", "Khởi động lại máy ảo")) {
                            coordinator.restartEngine(retryStreamAfter: coordinator.uiMode == .playing || coordinator.uiMode == .booting)
                        }
                        if coordinator.pendingUploadCapRestart {
                            Text(coordinator.tr(
                                "Applies on next VM restart or next channel start",
                                "Áp dụng ở lần khởi động lại máy ảo hoặc mở kênh tiếp theo"
                            ))
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.orange)
                        }
                        Spacer()
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    prefRow(label: coordinator.tr("Remote Host", "Địa chỉ máy chủ")) {
                        TextField("e.g. 192.168.1.40", text: $remoteHost)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11.5, design: .monospaced))
                            .frame(width: 200)
                            .onChange(of: remoteHost) { _, _ in
                                remoteValidationError = nil
                            }
                    }

                    prefRow(label: coordinator.tr("Engine Port", "Cổng Engine")) {
                        TextField("6878", text: $remotePortText)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11.5, design: .monospaced))
                            .frame(width: 90)
                            .onChange(of: remotePortText) { _, _ in
                                remoteValidationError = nil
                            }
                    }

                    if let validationError = remoteValidationError {
                        Text(validationError)
                            .font(.system(size: 11))
                            .foregroundStyle(.red)
                    }

                    if let status = coordinator.remoteTestStatus {
                        Text(status)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(coordinator.remoteTestSucceeded ? .green : .red)
                    }

                    HStack(spacing: 8) {
                        secondaryButton(
                            coordinator.isTestingRemote
                                ? coordinator.tr("Testing…", "Đang kiểm tra…")
                                : coordinator.tr("Test Connection", "Kiểm tra kết nối")
                        ) {
                            if let (host, port) = validateRemoteInputs() {
                                coordinator.testRemoteEngine(host: host, port: port)
                            }
                        }
                        .disabled(coordinator.isTestingRemote)

                        secondaryButton(coordinator.tr("Apply Remote Engine", "Áp dụng Engine từ xa")) {
                            if let (host, port) = validateRemoteInputs() {
                                var updated = coordinator.settings
                                updated.engineMode = .remote(host: host, port: port)
                                coordinator.saveSettings(updated)
                            }
                        }
                        Spacer()
                    }
                }
            }

            Divider()
                .overlay(Color.white.opacity(0.08))

            VStack(alignment: .leading, spacing: 6) {
                prefRow(label: coordinator.tr("URL Scheme Handler", "Trình xử lý liên kết")) {
                    secondaryButton(coordinator.tr(
                        "Set AcePlay as Default for acestream://",
                        "Đặt AcePlay làm mặc định cho acestream://"
                    )) {
                        coordinator.setAsDefaultAcestreamHandler()
                    }
                }
                if let handlerStatus = coordinator.defaultHandlerStatus {
                    Text(handlerStatus)
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.75))
                }
            }
        }
    }

    // MARK: - Playback Tab (No prebufferSeconds per S5)

    private var playbackTabBody: some View {
        VStack(alignment: .leading, spacing: 11) {
            prefInfoRow(label: coordinator.tr("Playback Backend", "Trình phát"), value: "Embedded libmpv (MPVKit)")
            prefInfoRow(label: coordinator.tr("Hardware Decode", "Giải mã phần cứng"), value: "VideoToolbox")

            prefRow(label: coordinator.tr("Deinterlace", "Khử xen kẽ")) {
                Picker(coordinator.tr("Deinterlace", "Khử xen kẽ"), selection: $deinterlaceMode) {
                    ForEach(DeinterlaceMode.allCases, id: \.self) { mode in
                        Text(mode.localizedTitle(coordinator.settings.appLanguage)).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 220)
                .onChange(of: deinterlaceMode) { _, newValue in
                    var updated = coordinator.settings
                    updated.deinterlaceMode = newValue
                    coordinator.saveSettings(updated, restartEngineIfModeChanged: false)
                }
            }

            prefRow(label: coordinator.tr("Video Resolution", "Độ phân giải video")) {
                Picker(coordinator.tr("Video Resolution", "Độ phân giải video"), selection: videoResolutionBinding) {
                    ForEach(VideoResolutionPreset.allCases, id: \.self) { preset in
                        Text(preset.localizedTitle(coordinator.settings.appLanguage)).tag(preset)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .frame(width: 170)
                .help(coordinator.l10n.resolutionHelpTooltip)
            }

            prefRow(label: coordinator.tr("Default Audio / Sub Language", "Ngôn ngữ âm thanh / phụ đề")) {
                Picker(coordinator.tr("Default Audio / Sub Language", "Ngôn ngữ âm thanh / phụ đề"), selection: $defaultAudioLang) {
                    ForEach(PlayerCoordinator.audioLanguageOptions, id: \.code) { opt in
                        Text(coordinator.l10n.audioLanguageName(code: opt.code)).tag(opt.code)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .frame(width: 170)
                .onChange(of: defaultAudioLang) { _, newValue in
                    var updated = coordinator.settings
                    updated.defaultAudioLang = newValue
                    coordinator.saveSettings(updated, restartEngineIfModeChanged: false)
                }
            }

            prefRow(label: coordinator.tr("App Language", "Ngôn ngữ ứng dụng")) {
                Picker(coordinator.tr("App Language", "Ngôn ngữ ứng dụng"), selection: appLanguageBinding) {
                    ForEach(AppLanguage.allCases, id: \.self) { lang in
                        Text(lang.displayName).tag(lang)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .frame(width: 170)
            }

            prefRow(label: coordinator.tr("External Fallback", "Trình phát ngoài")) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(vlcInstalled ? Color.green : Color.gray)
                        .frame(width: 7, height: 7)
                    Text(
                        vlcInstalled
                            ? coordinator.tr("VLC.app · Available", "VLC.app · Khả dụng")
                            : coordinator.tr("VLC.app · Not Found", "VLC.app · Không tìm thấy")
                    )
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(vlcInstalled ? Color(red: 134 / 255, green: 239 / 255, blue: 172 / 255) : .white.opacity(0.65))
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.black.opacity(0.32))
                .overlay(
                    RoundedRectangle(cornerRadius: 5)
                        .stroke(Color.white.opacity(0.12), lineWidth: 1)
                )
                .clipShape(RoundedRectangle(cornerRadius: 5))
            }
        }
    }

    // MARK: - Helpers

    private var uploadCapBinding: Binding<UploadCapPreset> {
        Binding(
            get: { coordinator.settings.uploadCap },
            set: { newValue in
                guard newValue != coordinator.settings.uploadCap else { return }
                var updated = coordinator.settings
                updated.uploadCap = newValue
                coordinator.saveSettings(updated, restartEngineIfModeChanged: false)
            }
        )
    }

    private var videoResolutionBinding: Binding<VideoResolutionPreset> {
        Binding(
            get: { coordinator.settings.videoResolution },
            set: { newValue in
                guard newValue != coordinator.settings.videoResolution else { return }
                var updated = coordinator.settings
                updated.videoResolution = newValue
                coordinator.saveSettings(updated, restartEngineIfModeChanged: false)
            }
        )
    }

    private var appLanguageBinding: Binding<AppLanguage> {
        Binding(
            get: { coordinator.settings.appLanguage },
            set: { newValue in
                guard newValue != coordinator.settings.appLanguage else { return }
                var updated = coordinator.settings
                updated.appLanguage = newValue
                coordinator.saveSettings(updated, restartEngineIfModeChanged: false)
            }
        )
    }

    private func loadFromCoordinator() {
        autoStartVM = coordinator.settings.autoStartVM
        deinterlaceMode = coordinator.settings.deinterlaceMode
        defaultAudioLang = coordinator.settings.defaultAudioLang
        switch coordinator.settings.engineMode {
        case .bundledVM:
            selectedModeIsBundled = true
            remoteHost = ""
            remotePortText = "6878"
        case .remote(let host, let port):
            selectedModeIsBundled = false
            remoteHost = host
            remotePortText = String(port)
        }
    }

    private func validateRemoteInputs() -> (String, UInt16)? {
        do {
            let validHost = try AceLinkParser.validateRemoteHost(remoteHost)
            guard let port = UInt16(remotePortText.trimmingCharacters(in: .whitespacesAndNewlines)),
                  port > 0 else {
                remoteValidationError = coordinator.tr(
                    "Port must be between 1 and 65535.",
                    "Cổng phải nằm trong khoảng từ 1 đến 65535."
                )
                return nil
            }
            remoteValidationError = nil
            return (validHost, port)
        } catch {
            remoteValidationError = error.localizedDescription
            return nil
        }
    }

    /// P2-1: Done and ESC persist only playback/auto-start toggles without committing an unapplied Remote form.
    private func savePlaybackAndClose() {
        var updated = coordinator.settings
        updated.autoStartVM = autoStartVM
        updated.deinterlaceMode = deinterlaceMode
        updated.defaultAudioLang = defaultAudioLang
        coordinator.saveSettings(updated, restartEngineIfModeChanged: false)
        coordinator.isSettingsPresented = false
    }

    private func prefRow<Content: View>(label: String, @ViewBuilder trailing: () -> Content) -> some View {
        HStack(spacing: 10) {
            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(Color(red: 203 / 255, green: 213 / 255, blue: 225 / 255))
            Spacer(minLength: 8)
            trailing()
        }
    }

    private func prefInfoRow(label: String, value: String) -> some View {
        prefRow(label: label) {
            Text(value)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.white.opacity(0.92))
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.black.opacity(0.36))
                .overlay(
                    RoundedRectangle(cornerRadius: 5)
                        .stroke(Color.white.opacity(0.12), lineWidth: 1)
                )
                .clipShape(RoundedRectangle(cornerRadius: 5))
        }
    }

    private func secondaryButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11.5, weight: .medium))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color.white.opacity(0.09))
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color.white.opacity(0.16), lineWidth: 1)
                )
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .foregroundStyle(.white)
        }
        .buttonStyle(.plain)
    }
}
