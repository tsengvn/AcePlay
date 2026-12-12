import AceCore
import SwiftUI

struct QuickSwitcherView: View {
    @Bindable var coordinator: PlayerCoordinator

    @State private var query: String = ""
    @State private var selectedIndex: Int = 0
    @FocusState private var isInputFocused: Bool

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var filteredFavorites: [ChannelRecord] {
        filterChannels(coordinator.favorites)
    }

    private var filteredRecents: [ChannelRecord] {
        let favIDs = Set(coordinator.favorites.map(\.id))
        return filterChannels(coordinator.recents.filter { !favIDs.contains($0.id) })
    }

    private var allFilteredChannels: [ChannelRecord] {
        filteredFavorites + filteredRecents
    }

    private var selectedChannelID: UUID? {
        guard allFilteredChannels.indices.contains(selectedIndex) else { return nil }
        return allFilteredChannels[selectedIndex].id
    }

    private var directPlayableSource: AceStreamSource? {
        guard !trimmedQuery.isEmpty else { return nil }
        return try? AceLinkParser.parse(trimmedQuery)
    }

    var body: some View {
        ZStack(alignment: .top) {
            Color(red: 6 / 255, green: 8 / 255, blue: 14 / 255)
                .opacity(0.55)
                .ignoresSafeArea()
                .onTapGesture {
                    coordinator.isPalettePresented = false
                }

            VStack(spacing: 0) {
                inputRow
                Divider()
                    .overlay(Color.white.opacity(0.1))
                resultsList
                footerRow
            }
            .frame(maxWidth: 460)
            .background(.ultraThinMaterial)
            .background(Color(red: 22 / 255, green: 25 / 255, blue: 35 / 255).opacity(0.94))
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .stroke(Color.white.opacity(0.18), lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .shadow(color: .black.opacity(0.65), radius: 30, y: 16)
            .padding(.top, 58)
            .padding(.horizontal, 16)
        }
        .onAppear {
            selectedIndex = 0
            DispatchQueue.main.async {
                isInputFocused = true
            }
        }
        .onChange(of: query) { _, _ in
            selectedIndex = 0
        }
        .onChange(of: allFilteredChannels.count) { _, newCount in
            if newCount == 0 {
                selectedIndex = 0
            } else if selectedIndex >= newCount {
                selectedIndex = newCount - 1
            }
        }
        .onKeyPress(.upArrow) {
            guard !allFilteredChannels.isEmpty else { return .ignored }
            selectedIndex = max(0, selectedIndex - 1)
            return .handled
        }
        .onKeyPress(.downArrow) {
            guard !allFilteredChannels.isEmpty else { return .ignored }
            selectedIndex = min(allFilteredChannels.count - 1, selectedIndex + 1)
            return .handled
        }
        .onExitCommand {
            coordinator.isPalettePresented = false
        }
    }

    private var inputRow: some View {
        HStack(spacing: 8) {
            Image(systemName: "command")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white.opacity(0.65))

            TextField(
                "Paste acestream:// link, infohash, magnet, or filter channels…",
                text: $query
            )
            .textFieldStyle(.plain)
            .font(.system(size: 13))
            .foregroundStyle(.white)
            .focused($isInputFocused)
            .onSubmit {
                submitQuery()
            }

            if !trimmedQuery.isEmpty {
                Button {
                    submitQuery()
                } label: {
                    Text("↵ Play")
                        .font(.system(size: 11, weight: .semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.blue)
                        .clipShape(RoundedRectangle(cornerRadius: 5))
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
            }

            Button {
                coordinator.isPalettePresented = false
            } label: {
                Text("ESC")
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                    .background(Color.white.opacity(0.12))
                    .clipShape(RoundedRectangle(cornerRadius: 5))
                    .foregroundStyle(.white.opacity(0.85))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 11)
    }

    private var resultsList: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                if directPlayableSource != nil {
                    Button {
                        coordinator.play(rawInput: trimmedQuery)
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "play.circle.fill")
                                .foregroundStyle(Color.blue)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Play Stream Input")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(.white)
                                Text(trimmedQuery)
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(.white.opacity(0.65))
                                    .lineLimit(1)
                            }
                            Spacer()
                            Text("↵")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.6))
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 7)
                        .background(Color.blue.opacity(0.22))
                        .overlay(
                            RoundedRectangle(cornerRadius: 7)
                                .stroke(Color.blue.opacity(0.45), lineWidth: 1)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 7))
                    }
                    .buttonStyle(.plain)
                }

                if !filteredFavorites.isEmpty {
                    sectionHeader("Favorites")
                    ForEach(filteredFavorites) { channel in
                        channelRow(channel)
                    }
                }

                if !filteredRecents.isEmpty {
                    sectionHeader("Recents")
                    ForEach(filteredRecents) { channel in
                        channelRow(channel)
                    }
                }

                if filteredFavorites.isEmpty && filteredRecents.isEmpty && directPlayableSource == nil {
                    VStack(spacing: 6) {
                        Text(trimmedQuery.isEmpty ? "No saved channels yet" : "No matching channels")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.white.opacity(0.75))
                        Text("Paste an acestream:// content ID, infohash:…, magnet link, or drop an .acelive file.")
                            .font(.system(size: 11))
                            .foregroundStyle(.white.opacity(0.5))
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 20)
                    .padding(.horizontal, 12)
                }
            }
            .padding(8)
        }
        .frame(maxHeight: 270)
    }

    private var footerRow: some View {
        HStack {
            Text(coordinator.engineStateLabel)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(Color(red: 152 / 255, green: 160 / 255, blue: 179 / 255))
                .lineLimit(1)

            Spacer()

            Button {
                coordinator.isPalettePresented = false
                coordinator.isSettingsPresented = true
            } label: {
                Text("↑↓ Navigate · ↵ Play · ⌘, Settings")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Color(red: 152 / 255, green: 160 / 255, blue: 179 / 255))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.black.opacity(0.3))
        .overlay(alignment: .top) {
            Divider().overlay(Color.white.opacity(0.08))
        }
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title.uppercased())
            .font(.system(size: 10, weight: .bold))
            .tracking(0.6)
            .foregroundStyle(Color(red: 152 / 255, green: 160 / 255, blue: 179 / 255))
            .padding(.horizontal, 6)
            .padding(.top, 4)
    }

    private func channelRow(_ channel: ChannelRecord) -> some View {
        let isActive = channel.rawInput == coordinator.activeSourceString && coordinator.uiMode == .playing
        let isHighlighted = directPlayableSource == nil && channel.id == selectedChannelID
        return HStack(spacing: 8) {
            Button {
                coordinator.play(channel: channel)
            } label: {
                HStack(spacing: 8) {
                    Circle()
                        .fill(isActive ? Color.green : Color.gray.opacity(0.6))
                        .frame(width: 7, height: 7)

                    VStack(alignment: .leading, spacing: 1) {
                        Text(channel.title)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.white)
                            .lineLimit(1)

                        Text(shortSourceLabel(channel.source))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.5))
                            .lineLimit(1)
                    }

                    Spacer(minLength: 6)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                coordinator.toggleFavorite(channel: channel)
            } label: {
                Image(systemName: channel.isFavorite ? "star.fill" : "star")
                    .font(.system(size: 11.5))
                    .foregroundStyle(channel.isFavorite ? Color.yellow : Color.white.opacity(0.45))
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .help(channel.isFavorite ? "Remove from Favorites" : "Add to Favorites")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            isHighlighted
                ? Color.blue.opacity(0.28)
                : (isActive ? Color.blue.opacity(0.18) : Color.white.opacity(0.04))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .stroke(
                    isHighlighted
                        ? Color.blue.opacity(0.7)
                        : (isActive ? Color.blue.opacity(0.4) : Color.clear),
                    lineWidth: 1
                )
        )
        .clipShape(RoundedRectangle(cornerRadius: 7))
    }

    private func filterChannels(_ channels: [ChannelRecord]) -> [ChannelRecord] {
        guard !trimmedQuery.isEmpty else { return channels }
        let q = trimmedQuery.lowercased()
        return channels.filter {
            $0.title.lowercased().contains(q) || $0.rawInput.lowercased().contains(q)
        }
    }

    private func submitQuery() {
        if directPlayableSource != nil {
            coordinator.play(rawInput: trimmedQuery)
            return
        }
        if allFilteredChannels.indices.contains(selectedIndex) {
            coordinator.play(channel: allFilteredChannels[selectedIndex])
            return
        }
        if !trimmedQuery.isEmpty {
            coordinator.play(rawInput: trimmedQuery)
        }
    }

    private func shortSourceLabel(_ source: AceStreamSource) -> String {
        switch source {
        case .contentID(let id): return "id: \(id.prefix(16))…"
        case .infohash(let hash): return "infohash: \(hash.prefix(16))…"
        case .transportURL(let url): return url.host ?? url.absoluteString
        case .magnet: return "magnet"
        case .localFile(let url): return url.lastPathComponent
        }
    }
}
