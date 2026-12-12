import AceCore
import AceEngineRuntime
import AcePlayer
import SwiftUI

struct SettingsView: View {
    @Bindable var coordinator: PlayerCoordinator

    @State private var selectedModeIsBundled: Bool = true
    @State private var remoteHost: String = "127.0.0.1"
    @State private var remotePortText: String = "6878"
    @State private var remoteValidationError: String?
    @State private var autoStartVM: Bool = true
    @State private var deinterlace: Bool = true
    @State private var defaultAudioLang: String = "en"

    private var vlcInstalled: Bool {
        ExternalPlayerLauncher.vlcApplicationURL() != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Header + Tabs
            HStack {
                Text("AcePlay Preferences")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)

                Spacer()

                HStack(spacing: 4) {
                    ForEach(PlayerCoordinator.SettingsTab.allCases, id: \.self) { tab in
                        Button {
                            coordinator.settingsTab = tab
                        } label: {
                            Text(tab.rawValue)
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
                    applyAndClose()
                } label: {
                    Text("Done")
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
        }
        .onExitCommand {
            applyAndClose()
        }
    }

    // MARK: - Engine Tab (No localPort / vmMemoryMB per S5)

    private var engineTabBody: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("Engine Mode", selection: $selectedModeIsBundled) {
                Text("Bundled VM (No Docker)").tag(true)
                Text("Remote Engine").tag(false)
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
                VStack(spacing: 10) {
                    prefInfoRow(
                        label: "Engine Status",
                        value: coordinator.engineEndpointSummary
                    )

                    prefRow(label: "Auto-start VM on Launch") {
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

                    if coordinator.isRosettaMissing {
                        HStack {
                            Text("Rosetta for Linux VM is not installed")
                                .font(.system(size: 11))
                                .foregroundStyle(.orange)
                            Spacer()
                            secondaryButton(coordinator.isInstallingRosetta ? "Installing…" : "Install Rosetta") {
                                coordinator.installRosetta()
                            }
                            .disabled(coordinator.isInstallingRosetta)
                        }
                    }

                    HStack {
                        secondaryButton("Restart VM") {
                            coordinator.restartEngine(retryStreamAfter: coordinator.uiMode == .playing)
                        }
                        Spacer()
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    prefRow(label: "Remote Host") {
                        TextField("e.g. 192.168.1.40", text: $remoteHost)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11.5, design: .monospaced))
                            .frame(width: 200)
                            .onChange(of: remoteHost) { _, _ in
                                remoteValidationError = nil
                            }
                    }

                    prefRow(label: "Engine Port") {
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
                        secondaryButton(coordinator.isTestingRemote ? "Testing…" : "Test Connection") {
                            if let (host, port) = validateRemoteInputs() {
                                coordinator.testRemoteEngine(host: host, port: port)
                            }
                        }
                        .disabled(coordinator.isTestingRemote)

                        secondaryButton("Apply Remote Engine") {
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
                prefRow(label: "URL Scheme Handler") {
                    secondaryButton("Set AcePlay as Default for acestream://") {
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
            prefInfoRow(label: "Playback Backend", value: "Embedded libmpv (MPVKit)")
            prefInfoRow(label: "Hardware Decode", value: "VideoToolbox")

            prefRow(label: "Deinterlace (1080i feeds)") {
                Toggle("", isOn: $deinterlace)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .onChange(of: deinterlace) { _, newValue in
                        var updated = coordinator.settings
                        updated.deinterlace = newValue
                        coordinator.saveSettings(updated, restartEngineIfModeChanged: false)
                    }
            }

            prefRow(label: "Default Audio Language") {
                Picker("Default Audio Language", selection: $defaultAudioLang) {
                    ForEach(PlayerCoordinator.audioLanguageOptions, id: \.code) { opt in
                        Text(opt.label).tag(opt.code)
                    }
                }
                .labelsHidden()
                .frame(width: 170)
                .onChange(of: defaultAudioLang) { _, newValue in
                    var updated = coordinator.settings
                    updated.defaultAudioLang = newValue
                    coordinator.saveSettings(updated, restartEngineIfModeChanged: false)
                }
            }

            prefRow(label: "External Fallback") {
                HStack(spacing: 6) {
                    Circle()
                        .fill(vlcInstalled ? Color.green : Color.gray)
                        .frame(width: 7, height: 7)
                    Text(vlcInstalled ? "VLC.app · Available" : "VLC.app · Not Found")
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

    private func loadFromCoordinator() {
        autoStartVM = coordinator.settings.autoStartVM
        deinterlace = coordinator.settings.deinterlace
        defaultAudioLang = coordinator.settings.defaultAudioLang
        switch coordinator.settings.engineMode {
        case .bundledVM:
            selectedModeIsBundled = true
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
                remoteValidationError = "Port must be between 1 and 65535."
                return nil
            }
            remoteValidationError = nil
            return (validHost, port)
        } catch {
            remoteValidationError = error.localizedDescription
            return nil
        }
    }

    private func applyAndClose() {
        var updated = coordinator.settings
        updated.autoStartVM = autoStartVM
        updated.deinterlace = deinterlace
        updated.defaultAudioLang = defaultAudioLang

        if selectedModeIsBundled {
            updated.engineMode = .bundledVM
            coordinator.saveSettings(updated)
            coordinator.isSettingsPresented = false
        } else if let (host, port) = validateRemoteInputs() {
            updated.engineMode = .remote(host: host, port: port)
            coordinator.saveSettings(updated)
            coordinator.isSettingsPresented = false
        }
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
