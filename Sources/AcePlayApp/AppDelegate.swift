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

private struct WeakAppDelegateBox: @unchecked Sendable {
    weak var value: AppDelegate?
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate {
    private var coordinator: PlayerCoordinator?
    private var playerWindow: PlayerWindow?
    private var statusItem: NSStatusItem?
    private var statusMenu: NSMenu?
    private weak var statusHeadlineItem: NSMenuItem?
    private weak var statusDetailItem: NSMenuItem?
    private var isStatusMenuOpen: Bool = false
    private var lastSymbolName: String?
    private var lastObservedLanguage: AppLanguage?
    private var observationGeneration: UInt64 = 0
    private var wakeObserver: NSObjectProtocol?

    private var pendingOpenURLs: [URL] = []
    private var isTerminating: Bool = false

    // MARK: - NSApplicationDelegate

    func applicationDidFinishLaunching(_ notification: Notification) {
        let coordinator = PlayerCoordinator()
        self.coordinator = coordinator
        self.lastObservedLanguage = coordinator.settings.appLanguage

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

        if symbolName != lastSymbolName,
           let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "AcePlay")
        {
            image.isTemplate = true
            button.image = image
            lastSymbolName = symbolName
        }

        button.imagePosition = .imageOnly
        button.title = ""
        button.toolTip = coordinator.menuStatusHeadline
    }

    func menuWillOpen(_ menu: NSMenu) {
        guard menu === statusMenu, let coordinator else { return }
        isStatusMenuOpen = true
        statusHeadlineItem?.title = coordinator.menuStatusHeadline
        statusDetailItem?.title = coordinator.menuEndpointDetail
        startObservingCoordinator()
    }

    func menuDidClose(_ menu: NSMenu) {
        guard menu === statusMenu else { return }
        isStatusMenuOpen = false
        statusHeadlineItem = nil
        statusDetailItem = nil
        startObservingCoordinator()
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === statusMenu, let coordinator else { return }
        let t = coordinator.l10n
        menu.removeAllItems()

        let headlineItem = NSMenuItem(title: coordinator.menuStatusHeadline, action: nil, keyEquivalent: "")
        headlineItem.isEnabled = false
        menu.addItem(headlineItem)
        statusHeadlineItem = headlineItem

        let detailItem = NSMenuItem(title: coordinator.menuEndpointDetail, action: nil, keyEquivalent: "")
        detailItem.isEnabled = false
        menu.addItem(detailItem)
        statusDetailItem = detailItem

        menu.addItem(.separator())

        let pasteItem = NSMenuItem(
            title: t("Quick Play from Clipboard", "Phát nhanh từ Bộ nhớ tạm"),
            action: #selector(actionQuickPlayClipboard),
            keyEquivalent: "v"
        )
        pasteItem.keyEquivalentModifierMask = [.command]
        pasteItem.target = self
        menu.addItem(pasteItem)

        let favTitle = t("Favorites", "Yêu thích")
        let favItem = NSMenuItem(title: favTitle, action: nil, keyEquivalent: "")
        let favMenu = NSMenu(title: favTitle)
        if coordinator.favorites.isEmpty {
            let empty = NSMenuItem(title: t("(No Favorites)", "(Chưa có mục yêu thích)"), action: nil, keyEquivalent: "")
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

        let recTitle = t("Recents", "Gần đây")
        let recItem = NSMenuItem(title: recTitle, action: nil, keyEquivalent: "")
        let recMenu = NSMenu(title: recTitle)
        if coordinator.recents.isEmpty {
            let empty = NSMenuItem(title: t("(No Recents)", "(Chưa có kênh gần đây)"), action: nil, keyEquivalent: "")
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
            recMenu.addItem(.separator())
            let clearItem = NSMenuItem(
                title: t("Clear Recents", "Xoá tất cả gần đây"),
                action: #selector(actionClearRecentChannels),
                keyEquivalent: ""
            )
            clearItem.target = self
            recMenu.addItem(clearItem)
        }
        recItem.submenu = recMenu
        menu.addItem(recItem)

        menu.addItem(.separator())

        let switcherItem = NSMenuItem(
            title: t("Open Quick Switcher", "Mở Chuyển nhanh"),
            action: #selector(actionToggleQuickSwitcher),
            keyEquivalent: "k"
        )
        switcherItem.keyEquivalentModifierMask = [.command]
        switcherItem.target = self
        menu.addItem(switcherItem)

        let isVisible = playerWindow?.isVisible == true
        let windowToggleItem = NSMenuItem(
            title: isVisible
                ? t("Hide Player Window", "Ẩn cửa sổ phát")
                : t("Show Player Window", "Hiện cửa sổ phát"),
            action: #selector(actionTogglePlayerWindow),
            keyEquivalent: ""
        )
        windowToggleItem.target = self
        menu.addItem(windowToggleItem)

        let restartItem = NSMenuItem(
            title: t("Restart Engine VM", "Khởi động lại máy ảo Engine"),
            action: #selector(actionRestartEngine),
            keyEquivalent: ""
        )
        restartItem.target = self
        menu.addItem(restartItem)

        let settingsItem = NSMenuItem(
            title: t("Settings…", "Cài đặt…"),
            action: #selector(actionOpenSettings),
            keyEquivalent: ","
        )
        settingsItem.keyEquivalentModifierMask = [.command]
        settingsItem.target = self
        menu.addItem(settingsItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(
            title: t("Quit AcePlay", "Thoát AcePlay"),
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        quitItem.keyEquivalentModifierMask = [.command]
        menu.addItem(quitItem)
    }

    // MARK: - Main Application Menu

    private func configureMainMenu() {
        let t = L10n(coordinator?.settings.appLanguage ?? .english)
        let mainMenu = NSMenu()

        // App menu
        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu(title: "AcePlay")
        appMenu.addItem(withTitle: t("About AcePlay", "Giới thiệu AcePlay"), action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())

        let settingsItem = NSMenuItem(title: t("Settings…", "Cài đặt…"), action: #selector(actionOpenSettings), keyEquivalent: ",")
        settingsItem.target = self
        appMenu.addItem(settingsItem)
        appMenu.addItem(.separator())

        appMenu.addItem(withTitle: t("Hide AcePlay", "Ẩn AcePlay"), action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = appMenu.addItem(withTitle: t("Hide Others", "Ẩn ứng dụng khác"), action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(withTitle: t("Show All", "Hiện tất cả"), action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: t("Quit AcePlay", "Thoát AcePlay"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        // File menu
        let fileMenuItem = NSMenuItem()
        let fileMenu = NSMenu(title: t("File", "Tệp"))

        let quickSwitcher = NSMenuItem(title: t("Quick Switcher…", "Chuyển nhanh…"), action: #selector(actionToggleQuickSwitcher), keyEquivalent: "k")
        quickSwitcher.target = self
        fileMenu.addItem(quickSwitcher)

        let openFile = NSMenuItem(title: t("Open .acelive File…", "Mở tệp .acelive…"), action: #selector(actionOpenFilePanel), keyEquivalent: "o")
        openFile.target = self
        fileMenu.addItem(openFile)

        fileMenu.addItem(.separator())
        fileMenu.addItem(withTitle: t("Close Window", "Đóng cửa sổ"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        fileMenuItem.submenu = fileMenu
        mainMenu.addItem(fileMenuItem)

        // Edit menu (routes ⌘V via responder chain: TextField gets text paste, PlayerWindow gets Paste & Play)
        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: t("Edit", "Sửa"))
        editMenu.addItem(withTitle: t("Undo", "Hoàn tác"), action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: t("Redo", "Làm lại"), action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: t("Cut", "Cắt"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: t("Copy", "Sao chép"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: t("Paste", "Dán"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: t("Select All", "Chọn tất cả"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        // Playback menu
        let playbackMenuItem = NSMenuItem()
        let playbackMenu = NSMenu(title: t("Playback", "Phát lại"))

        let playPause = NSMenuItem(title: t("Play / Pause", "Phát / Tạm dừng"), action: #selector(actionTogglePlayPause), keyEquivalent: "p")
        playPause.keyEquivalentModifierMask = [.command]
        playPause.target = self
        playbackMenu.addItem(playPause)

        let seekBack = NSMenuItem(title: t("Jump Back 10 Seconds", "Lùi lại 10 giây"), action: #selector(actionSeekBack10s), keyEquivalent: "[")
        seekBack.keyEquivalentModifierMask = [.command]
        seekBack.target = self
        playbackMenu.addItem(seekBack)

        let floatItem = NSMenuItem(title: t("Float on Top", "Luôn ở trên cùng"), action: #selector(actionToggleFloatOnTop), keyEquivalent: "t")
        floatItem.keyEquivalentModifierMask = [.command]
        floatItem.target = self
        playbackMenu.addItem(floatItem)

        let vlcItem = NSMenuItem(title: t("Open Active Stream in VLC", "Mở luồng đang phát bằng VLC"), action: #selector(actionOpenInVLC), keyEquivalent: "v")
        vlcItem.keyEquivalentModifierMask = [.command, .shift]
        vlcItem.target = self
        playbackMenu.addItem(vlcItem)

        playbackMenu.addItem(.separator())
        let fullscreen = NSMenuItem(title: t("Toggle Fullscreen", "Bật/tắt toàn màn hình"), action: #selector(actionToggleFullscreen), keyEquivalent: "f")
        fullscreen.keyEquivalentModifierMask = [.command, .control]
        fullscreen.target = self
        playbackMenu.addItem(fullscreen)

        playbackMenuItem.submenu = playbackMenu
        mainMenu.addItem(playbackMenuItem)

        // Engine menu
        let engineMenuItem = NSMenuItem()
        let engineMenu = NSMenu(title: t("Engine", "Engine"))
        let restart = NSMenuItem(title: t("Restart Engine VM", "Khởi động lại máy ảo Engine"), action: #selector(actionRestartEngine), keyEquivalent: "r")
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
        observationGeneration &+= 1
        let gen = observationGeneration
        let shouldObserveStats = isStatusMenuOpen

        withObservationTracking {
            _ = coordinator.engineState
            _ = coordinator.isEngineDNSDegraded
            _ = coordinator.isAirPlayActive
            _ = coordinator.isFloatOnTop
            _ = coordinator.settings.appLanguage
            _ = coordinator.settings.engineMode
            _ = coordinator.hasActiveSession
            _ = coordinator.isUploadShapingFailed
            if shouldObserveStats {
                _ = coordinator.currentStats
            }
        } onChange: { [weak self] in
            let box = WeakAppDelegateBox(value: self)
            // Dispatch on CFRunLoopCommonModes so open statusMenu items update live during menu tracking.
            CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) {
                MainActor.assumeIsolated {
                    box.value?.handleCoordinatorObservationChange(generation: gen)
                }
            }
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }
    }

    private func handleCoordinatorObservationChange(generation: UInt64) {
        guard observationGeneration == generation, let coordinator else { return }
        updateStatusItemAppearance()
        if isStatusMenuOpen {
            statusHeadlineItem?.title = coordinator.menuStatusHeadline
            statusDetailItem?.title = coordinator.menuEndpointDetail
        }
        playerWindow?.level = coordinator.isFloatOnTop ? .floating : .normal
        if lastObservedLanguage != coordinator.settings.appLanguage {
            lastObservedLanguage = coordinator.settings.appLanguage
            configureMainMenu()
        }
        startObservingCoordinator()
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

    @objc private func actionClearRecentChannels() {
        coordinator?.clearRecents()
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
        panel.title = coordinator?.tr("Open Ace Stream Transport File", "Mở tệp Ace Stream") ?? "Open Ace Stream Transport File"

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
