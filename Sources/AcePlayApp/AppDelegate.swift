import AceCore
import AppKit
import Observation
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class PlayerWindow: NSWindow {
    var onPasteCommand: (() -> Void)?
    var onSpaceCommand: (() -> Void)?

    @objc func paste(_ sender: Any?) {
        onPasteCommand?()
    }

    override func keyDown(with event: NSEvent) {
        let disallowedModifiers: NSEvent.ModifierFlags = [.command, .option, .control]
        if event.charactersIgnoringModifiers == " ",
           event.modifierFlags.intersection(disallowedModifiers).isEmpty,
           !(firstResponder is NSTextView) {
            onSpaceCommand?()
            return
        }
        super.keyDown(with: event)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate {
    private var coordinator: PlayerCoordinator?
    private var playerWindow: PlayerWindow?
    private var statusItem: NSStatusItem?
    private var statusMenu: NSMenu?
    private var wakeObserver: NSObjectProtocol?

    private var pendingOpenURLs: [URL] = []
    private var isTerminating: Bool = false

    // MARK: - NSApplicationDelegate

    func applicationDidFinishLaunching(_ notification: Notification) {
        let coordinator = PlayerCoordinator()
        self.coordinator = coordinator

        configureMainMenu()
        configurePlayerWindow(coordinator: coordinator)
        configureStatusItem()
        configureWakeObserver()

        coordinator.onRequestShowWindow = { [weak self] in
            self?.showPlayerWindow()
        }
        coordinator.onRequestToggleFullscreen = { [weak self] in
            self?.playerWindow?.toggleFullScreen(nil)
        }

        startObservingCoordinator()
        coordinator.startUp()

        if !pendingOpenURLs.isEmpty {
            let urls = pendingOpenURLs
            pendingOpenURLs.removeAll()
            handleIncomingURLs(urls)
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showPlayerWindow()
        return true
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard !urls.isEmpty else { return }
        if coordinator == nil {
            pendingOpenURLs.append(contentsOf: urls)
            return
        }
        handleIncomingURLs(urls)
    }

    func windowWillClose(_ notification: Notification) {
        // P2-15: Stop audio/stream playback when closing the player window while keeping the VM warm (F1).
        coordinator?.cancelCurrentStream()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !isTerminating else { return .terminateLater }
        isTerminating = true

        if let observer = wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            wakeObserver = nil
        }

        guard let coordinator else {
            return .terminateNow
        }

        Task { @MainActor in
            await coordinator.shutdownForTermination()
            NSApplication.shared.reply(toApplicationShouldTerminate: true)
        }

        return .terminateLater
    }

    // MARK: - Chromeless IINA-style Window

    private func configurePlayerWindow(coordinator: PlayerCoordinator) {
        let initialRect = NSRect(x: 0, y: 0, width: 1024, height: 576)
        let style: NSWindow.StyleMask = [
            .titled,
            .closable,
            .miniaturizable,
            .resizable,
            .fullSizeContentView,
        ]

        let window = PlayerWindow(
            contentRect: initialRect,
            styleMask: style,
            backing: .buffered,
            defer: false
        )

        window.title = "AcePlay"
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 640, height: 360)
        window.backgroundColor = NSColor(srgbRed: 8 / 255, green: 10 / 255, blue: 15 / 255, alpha: 1)
        window.appearance = NSAppearance(named: .darkAqua)
        window.collectionBehavior = [.fullScreenPrimary]
        window.delegate = self

        window.onPasteCommand = { [weak coordinator] in
            coordinator?.pasteAndPlayFromClipboard()
        }
        window.onSpaceCommand = { [weak coordinator] in
            coordinator?.togglePlayPause()
        }

        let rootView = PlayerRootView(coordinator: coordinator)
        let hostingView = NSHostingView(rootView: rootView)
        hostingView.translatesAutoresizingMaskIntoConstraints = false
        window.contentView = hostingView

        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)

        self.playerWindow = window
    }

    private func showPlayerWindow() {
        guard let window = playerWindow else { return }
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        window.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    // MARK: - Menu Bar (NSStatusItem)

    private func configureStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu

        self.statusItem = item
        self.statusMenu = menu
        updateStatusItemAppearance()
    }

    private func updateStatusItemAppearance() {
        guard let button = statusItem?.button, let coordinator else { return }

        let symbolName: String
        switch coordinator.engineState {
        case .ready:
            if coordinator.isAirPlayActive {
                symbolName = "airplayvideo"
            } else {
                symbolName = coordinator.isEngineDNSDegraded ? "exclamationmark.triangle" : "dot.radiowaves.left.and.right"
            }
        case .booting:
            symbolName = "arrow.triangle.2.circlepath"
        case .rosettaMissing, .error:
            symbolName = "exclamationmark.triangle.fill"
        case .stopped:
            symbolName = "play.tv"
        }

        if let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "AcePlay") {
            image.isTemplate = true
            button.image = image
            button.imagePosition = .imageLeading
        }

        button.title = " \(coordinator.engineBadgeText)"
        button.toolTip = coordinator.engineStateLabel
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === statusMenu, let coordinator else { return }
        menu.removeAllItems()

        // Engine status header
        let statusHeader = NSMenuItem(title: coordinator.engineStateLabel, action: nil, keyEquivalent: "")
        statusHeader.isEnabled = false
        menu.addItem(statusHeader)
        menu.addItem(.separator())

        // Quick Play from Clipboard (⌘V)
        let pasteItem = NSMenuItem(
            title: "Quick Play from Clipboard",
            action: #selector(actionQuickPlayClipboard),
            keyEquivalent: "v"
        )
        pasteItem.keyEquivalentModifierMask = [.command]
        pasteItem.target = self
        menu.addItem(pasteItem)

        // Favorites submenu
        let favItem = NSMenuItem(title: "Favorites", action: nil, keyEquivalent: "")
        let favMenu = NSMenu(title: "Favorites")
        if coordinator.favorites.isEmpty {
            let empty = NSMenuItem(title: "(No Favorites)", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            favMenu.addItem(empty)
        } else {
            for channel in coordinator.favorites {
                let chItem = NSMenuItem(
                    title: channel.title,
                    action: #selector(actionPlayMenuChannel(_:)),
                    keyEquivalent: ""
                )
                chItem.target = self
                chItem.representedObject = channel
                favMenu.addItem(chItem)
            }
        }
        favItem.submenu = favMenu
        menu.addItem(favItem)

        // Recents submenu
        let recItem = NSMenuItem(title: "Recents", action: nil, keyEquivalent: "")
        let recMenu = NSMenu(title: "Recents")
        if coordinator.recents.isEmpty {
            let empty = NSMenuItem(title: "(No Recents)", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            recMenu.addItem(empty)
        } else {
            for channel in coordinator.recents.prefix(12) {
                let chItem = NSMenuItem(
                    title: channel.title,
                    action: #selector(actionPlayMenuChannel(_:)),
                    keyEquivalent: ""
                )
                chItem.target = self
                chItem.representedObject = channel
                recMenu.addItem(chItem)
            }
        }
        recItem.submenu = recMenu
        menu.addItem(recItem)

        menu.addItem(.separator())

        // Open Quick Switcher (⌘K)
        let switcherItem = NSMenuItem(
            title: "Open Quick Switcher",
            action: #selector(actionToggleQuickSwitcher),
            keyEquivalent: "k"
        )
        switcherItem.keyEquivalentModifierMask = [.command]
        switcherItem.target = self
        menu.addItem(switcherItem)

        // Show / Hide Player Window
        let isVisible = playerWindow?.isVisible == true
        let windowToggleItem = NSMenuItem(
            title: isVisible ? "Hide Player Window" : "Show Player Window",
            action: #selector(actionTogglePlayerWindow),
            keyEquivalent: ""
        )
        windowToggleItem.target = self
        menu.addItem(windowToggleItem)

        // Restart Engine VM
        let restartItem = NSMenuItem(
            title: "Restart Engine VM",
            action: #selector(actionRestartEngine),
            keyEquivalent: ""
        )
        restartItem.target = self
        menu.addItem(restartItem)

        // Settings (⌘,)
        let settingsItem = NSMenuItem(
            title: "Settings…",
            action: #selector(actionOpenSettings),
            keyEquivalent: ","
        )
        settingsItem.keyEquivalentModifierMask = [.command]
        settingsItem.target = self
        menu.addItem(settingsItem)

        menu.addItem(.separator())

        // Quit AcePlay (⌘Q)
        let quitItem = NSMenuItem(
            title: "Quit AcePlay",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        quitItem.keyEquivalentModifierMask = [.command]
        menu.addItem(quitItem)
    }

    // MARK: - Main Application Menu

    private func configureMainMenu() {
        let mainMenu = NSMenu()

        // App menu
        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu(title: "AcePlay")
        appMenu.addItem(withTitle: "About AcePlay", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())

        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(actionOpenSettings), keyEquivalent: ",")
        settingsItem.target = self
        appMenu.addItem(settingsItem)
        appMenu.addItem(.separator())

        appMenu.addItem(withTitle: "Hide AcePlay", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = appMenu.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit AcePlay", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        // File menu
        let fileMenuItem = NSMenuItem()
        let fileMenu = NSMenu(title: "File")

        let quickSwitcher = NSMenuItem(title: "Quick Switcher…", action: #selector(actionToggleQuickSwitcher), keyEquivalent: "k")
        quickSwitcher.target = self
        fileMenu.addItem(quickSwitcher)

        let openFile = NSMenuItem(title: "Open .acelive File…", action: #selector(actionOpenFilePanel), keyEquivalent: "o")
        openFile.target = self
        fileMenu.addItem(openFile)

        fileMenu.addItem(.separator())
        fileMenu.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        fileMenuItem.submenu = fileMenu
        mainMenu.addItem(fileMenuItem)

        // Edit menu (routes ⌘V via responder chain: TextField gets text paste, PlayerWindow gets Paste & Play)
        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        // Playback menu
        let playbackMenuItem = NSMenuItem()
        let playbackMenu = NSMenu(title: "Playback")

        let playPause = NSMenuItem(title: "Play / Pause", action: #selector(actionTogglePlayPause), keyEquivalent: "p")
        playPause.keyEquivalentModifierMask = [.command]
        playPause.target = self
        playbackMenu.addItem(playPause)

        let seekBack = NSMenuItem(title: "Jump Back 10 Seconds", action: #selector(actionSeekBack10s), keyEquivalent: "[")
        seekBack.keyEquivalentModifierMask = [.command]
        seekBack.target = self
        playbackMenu.addItem(seekBack)

        let floatItem = NSMenuItem(title: "Float on Top", action: #selector(actionToggleFloatOnTop), keyEquivalent: "t")
        floatItem.keyEquivalentModifierMask = [.command]
        floatItem.target = self
        playbackMenu.addItem(floatItem)

        let vlcItem = NSMenuItem(title: "Open Active Stream in VLC", action: #selector(actionOpenInVLC), keyEquivalent: "v")
        vlcItem.keyEquivalentModifierMask = [.command, .shift]
        vlcItem.target = self
        playbackMenu.addItem(vlcItem)

        playbackMenu.addItem(.separator())
        let fullscreen = NSMenuItem(title: "Toggle Fullscreen", action: #selector(actionToggleFullscreen), keyEquivalent: "f")
        fullscreen.keyEquivalentModifierMask = [.command, .control]
        fullscreen.target = self
        playbackMenu.addItem(fullscreen)

        playbackMenuItem.submenu = playbackMenu
        mainMenu.addItem(playbackMenuItem)

        // Engine menu
        let engineMenuItem = NSMenuItem()
        let engineMenu = NSMenu(title: "Engine")
        let restart = NSMenuItem(title: "Restart Engine VM", action: #selector(actionRestartEngine), keyEquivalent: "r")
        restart.keyEquivalentModifierMask = [.command, .shift]
        restart.target = self
        engineMenu.addItem(restart)
        engineMenuItem.submenu = engineMenu
        mainMenu.addItem(engineMenuItem)

        NSApplication.shared.mainMenu = mainMenu
    }

    // MARK: - Reactive Observation (@Observable -> AppKit)

    private func startObservingCoordinator() {
        guard let coordinator else { return }

        withObservationTracking {
            _ = coordinator.engineBadgeText
            _ = coordinator.engineState
            _ = coordinator.engineStateLabel
            _ = coordinator.isEngineDNSDegraded
            _ = coordinator.isAirPlayActive
            _ = coordinator.isFloatOnTop
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, let coordinator = self.coordinator else { return }
                self.updateStatusItemAppearance()
                self.playerWindow?.level = coordinator.isFloatOnTop ? .floating : .normal
                self.startObservingCoordinator()
            }
        }
    }

    // MARK: - Sleep / Wake Observer (E11)

    private func configureWakeObserver() {
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.coordinator?.handleSystemWake()
            }
        }
    }

    // MARK: - Incoming URLs

    private func handleIncomingURLs(_ urls: [URL]) {
        guard let first = urls.first, let coordinator else { return }
        showPlayerWindow()
        coordinator.play(url: first)
    }

    // MARK: - Menu Actions

    @objc private func actionQuickPlayClipboard() {
        showPlayerWindow()
        coordinator?.pasteAndPlayFromClipboard()
    }

    @objc private func actionPlayMenuChannel(_ sender: NSMenuItem) {
        guard let channel = sender.representedObject as? ChannelRecord else { return }
        showPlayerWindow()
        coordinator?.play(channel: channel)
    }

    @objc private func actionToggleQuickSwitcher() {
        showPlayerWindow()
        coordinator?.isSettingsPresented = false
        coordinator?.isPalettePresented.toggle()
    }

    @objc private func actionTogglePlayerWindow() {
        guard let window = playerWindow else { return }
        if window.isVisible {
            window.orderOut(nil)
        } else {
            showPlayerWindow()
        }
    }

    @objc private func actionRestartEngine() {
        coordinator?.restartEngine(retryStreamAfter: coordinator?.uiMode == .playing)
    }

    @objc private func actionOpenSettings() {
        showPlayerWindow()
        coordinator?.isPalettePresented = false
        coordinator?.isSettingsPresented = true
    }

    @objc private func actionOpenFilePanel() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [UTType(filenameExtension: "acelive") ?? .data]
        panel.title = "Open Ace Stream Transport File"

        if panel.runModal() == .OK, let url = panel.url {
            showPlayerWindow()
            coordinator?.play(url: url)
        }
    }

    @objc private func actionTogglePlayPause() {
        // Avoid hijacking Space when editing a text field
        if let firstResponder = playerWindow?.firstResponder, firstResponder is NSTextView {
            return
        }
        coordinator?.togglePlayPause()
    }

    @objc private func actionSeekBack10s() {
        coordinator?.seekBack10s()
    }

    @objc private func actionToggleFloatOnTop() {
        coordinator?.toggleFloatOnTop()
    }

    @objc private func actionOpenInVLC() {
        coordinator?.openActiveStreamInVLC()
    }

    @objc private func actionToggleFullscreen() {
        playerWindow?.toggleFullScreen(nil)
    }
}
