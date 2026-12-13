// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import MediaPlayer
import Sparkle
import UniformTypeIdentifiers
import CMPV
#if canImport(CPIP)
import CPIP
#endif

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, PlayerDelegate, PIPViewControllerDelegate, NSMenuItemValidation, SPUUpdaterDelegate {
    private static let homepageContentSize = NSSize(width: 1000, height: 650)
    private static let settingsSidebarWidth: CGFloat = 300

    var window: NSWindow!
    private var playerView: PlayerView!
    private var playerContainer: NSVisualEffectView!
    private var homepageView: HomepageView!
    private var hudOverlay: HUDOverlayView!
    private var settingsSplitItem: NSSplitViewItem!
    private var isSettingsOpen = false
    private var settingsMonitor: Any?
    private var volumeShortcutMonitor: Any?
    private var playbackPointerMonitor: Any?
    private var isPaused = true
    private var currentFilePath: String?
    private var positionTimer: Timer?
    private var pendingFilePath: String?
    private var sleepActivity: NSObjectProtocol?
    private var updaterController: SPUStandardUpdaterController?
    private let vidExts: Set<String> = ["mp4", "mkv", "webm", "mov", "m4v", "avi"]
    private var isPiPActive = false
    private var isAutomaticPiP = false
    private var isFullscreenSettled = false
    private var autoPiPSpace = AutoPiPSpace()
    private var spaceChangeTimer: Timer?
    private var pipController: PIPViewController?
    private var pipDismissal = PiPNativeDismissal()
    private var pipVideo: NSViewController?
    private var savedWindowSize: NSSize?
    private var hasShownWindow = false
    private var currentVideoAspectRatio: CGFloat?
    private let applicationPath = URL(fileURLWithPath: "/Applications/vidp.app")
    private static let supportURL = URL(string: "https://buymeacoffee.com/mdopeace")!

    #if SWIFT_PACKAGE
    /// Repo root, home to the files SwiftPM does not copy into the executable.
    private static var projectRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    }
    #endif

    private var appVersion: String? {
        if let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String {
            return version
        }

        #if SWIFT_PACKAGE
        let plistURL = Self.projectRoot.appendingPathComponent("Info.plist")
        if let data = try? Data(contentsOf: plistURL),
           let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] {
            return plist["CFBundleShortVersionString"] as? String
        }
        #endif

        return nil
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        #if SWIFT_PACKAGE
        // SwiftPM launches the executable directly, outside an .app bundle,
        // so Launch Services has no bundle icon to show in the Dock. Load the
        // canonical icon used by scripts/build.sh without duplicating it.
        let iconURL = Self.projectRoot.appendingPathComponent("resources/vidp.icns")
        if let icon = NSImage(contentsOf: iconURL) {
            NSApp.applicationIconImage = icon
        }
        #endif

        setupMainMenu()

        playerView = PlayerView(frame: .zero)

        playerContainer = NSVisualEffectView()
        playerContainer.material = .windowBackground
        playerContainer.state = .active
        playerContainer.blendingMode = .behindWindow
        playerContainer.wantsLayer = true

        window = NSWindow(
            contentRect: NSRect(origin: .zero, size: Self.homepageContentSize),
            styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView],
            backing: .buffered,
            defer: false)
        window.title = "Vidp"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isOpaque = false
        window.backgroundColor = .clear
        window.delegate = self
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(activeSpaceDidChange),
            name: NSWorkspace.activeSpaceDidChangeNotification, object: nil
        )

        homepageView = HomepageView(playerContainer: playerContainer)
        let playerController = NSViewController()
        playerController.view = homepageView
        let settingsSidebar = SettingsSidebarView(
            frame: NSRect(x: 0, y: 0, width: Self.settingsSidebarWidth, height: 650))
        let settingsController = NSViewController()
        settingsController.view = settingsSidebar
        settingsSidebar.onDone = { [weak self] in self?.closeSettingsSidebar() }

        let splitViewController = NSSplitViewController()
        splitViewController.splitView = DividerlessSplitView()
        splitViewController.splitView.isVertical = true
        splitViewController.splitView.dividerStyle = .thin
        splitViewController.addSplitViewItem(NSSplitViewItem(viewController: playerController))
        settingsSplitItem = NSSplitViewItem(viewController: settingsController)
        settingsSplitItem.minimumThickness = Self.settingsSidebarWidth
        settingsSplitItem.maximumThickness = Self.settingsSidebarWidth
        settingsSplitItem.canCollapse = true
        splitViewController.addSplitViewItem(settingsSplitItem)
        settingsSplitItem.isCollapsed = true
        splitViewController.view.wantsLayer = true
        splitViewController.view.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        window.contentViewController = splitViewController

        playerView.translatesAutoresizingMaskIntoConstraints = false
        playerContainer.addSubview(playerView)
        NSLayoutConstraint.activate([
            playerView.leadingAnchor.constraint(equalTo: playerContainer.leadingAnchor),
            playerView.trailingAnchor.constraint(equalTo: playerContainer.trailingAnchor),
            playerView.topAnchor.constraint(equalTo: playerContainer.topAnchor),
            playerView.bottomAnchor.constraint(equalTo: playerContainer.bottomAnchor),
        ])

        if let error = playerView.setup() {
            NSLog("vidp setup failed: \(error)")
        }
        let mpvReady = playerView.mpv != nil
        playerView.delegate = self
        playerView.onPiPToggle = { [weak self] in self?.togglePiP() }

        hudOverlay = HUDOverlayView(frame: .zero)
        hudOverlay.translatesAutoresizingMaskIntoConstraints = false
        hudOverlay.playerView = playerView
        hudOverlay.onControlsLockToggle = { [weak self] in self?.toggleControlsLock() }
        playerView.isVideoDropAllowed = { [weak self] in self?.hudOverlay?.controlsLocked != true }
        playerView.onRevealControls = { [weak self] in self?.hudOverlay.revealControls() }
        hudOverlay.onSettingsToggle = { [weak self] in self?.toggleSettingsSidebar() }
        hudOverlay.onPiPToggle = { [weak self] in self?.togglePiP() }
        hudOverlay.onFullscreenToggle = { [weak self] in
            self?.window.toggleFullScreen(nil)
        }
        hudOverlay.onBack = { [weak self] in self?.closeCurrentVideo() }
        hudOverlay.onSupport = { [weak self] in self?.openSupportLink() }
        playerContainer.addSubview(hudOverlay)
        NSLayoutConstraint.activate([
            hudOverlay.leadingAnchor.constraint(equalTo: playerContainer.leadingAnchor),
            hudOverlay.trailingAnchor.constraint(equalTo: playerContainer.trailingAnchor),
            hudOverlay.topAnchor.constraint(equalTo: playerContainer.topAnchor),
            hudOverlay.bottomAnchor.constraint(equalTo: playerContainer.bottomAnchor),
        ])

        // Parented to the player column, not the HUD, so it shows while the HUD is hidden.
        let volumeIconView = NSImageView()
        volumeIconView.imageScaling = .scaleProportionallyUpOrDown
        volumeIconView.contentTintColor = NSColor(white: 1, alpha: 0.5)
        let volumeIconConfig = NSImage.SymbolConfiguration(pointSize: HUDOverlayView.titlePointSize * HUDOverlayView.osdScale, weight: .semibold)
        volumeIconView.image = NSImage(systemSymbolName: "speaker.wave.2", accessibilityDescription: nil)?
            .withSymbolConfiguration(volumeIconConfig)
        volumeIconView.translatesAutoresizingMaskIntoConstraints = false
        hudOverlay.volumeIconWidth = volumeIconView.widthAnchor.constraint(equalToConstant: 40 * HUDOverlayView.osdScale)
        hudOverlay.volumeIconHeight = volumeIconView.heightAnchor.constraint(equalToConstant: 40 * HUDOverlayView.osdScale)
        NSLayoutConstraint.activate([
            hudOverlay.volumeIconWidth,
            hudOverlay.volumeIconHeight,
        ])
        let volumeLabel = NSTextField(labelWithString: "")
        volumeLabel.font = AppSettings.hudFont(named: AppSettings.hudFontName,
                                               size: HUDOverlayView.titlePointSize * HUDOverlayView.osdScale,
                                               bold: AppSettings.hudBold, italic: AppSettings.hudItalic)
        volumeLabel.textColor = NSColor(white: 1, alpha: 0.5)
        volumeLabel.translatesAutoresizingMaskIntoConstraints = false
        let volumeStack = ClickThroughStackView(views: [volumeIconView, volumeLabel])
        volumeStack.orientation = .horizontal
        volumeStack.spacing = 10 * HUDOverlayView.osdScale
        volumeStack.alignment = .centerY
        volumeStack.translatesAutoresizingMaskIntoConstraints = false
        volumeStack.alphaValue = 0
        playerContainer.addSubview(volumeStack)

        let volumeCenterY = volumeStack.centerYAnchor.constraint(equalTo: playerContainer.centerYAnchor)
        let volumeAboveTransport = volumeStack.bottomAnchor.constraint(equalTo: hudOverlay.transportStack.topAnchor, constant: -12)
        NSLayoutConstraint.activate([
            volumeStack.centerXAnchor.constraint(equalTo: playerContainer.centerXAnchor),
            volumeCenterY,
        ])

        hudOverlay.volumeLabel = volumeLabel
        hudOverlay.volumeIconView = volumeIconView
        hudOverlay.volumeStack = volumeStack
        hudOverlay.volumeCenterY = volumeCenterY
        hudOverlay.volumeAboveTransport = volumeAboveTransport

        setupRemoteCommands()
        restoreVolume()
        installVolumeShortcutMonitor()
        installPlaybackPointerMonitor()

        // Cold-start open: stay hidden until the first video-size event, so the
        // window appears once, directly at video size.
        let cliFile = CommandLine.arguments.dropFirst().first(where: { !$0.hasPrefix("-") })
        // pendingFilePath (Open With) wins over the CLI arg; without mpv there is
        // no size/file/error event to ever show the window, so load() no-ops.
        let launchFile = UpdatePlaybackHandoff().takeLaunchFile(
            explicit: pendingFilePath ?? cliFile,
            currentBuild: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        )
        if let launchFile, mpvReady {
            pendingFilePath = nil
            playerView.hideOverlay()
            open(path: launchFile)
        } else {
            revealHomepage()
        }

        if Bundle.main.bundleIdentifier != nil {
            updaterController = SPUStandardUpdaterController(
                startingUpdater: true, updaterDelegate: self, userDriverDelegate: nil
            )
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows, !hasShownWindow {
            revealHomepage()
        } else {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        }
        return true
    }

    private func setupMainMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        // Tahoe auto-icons standard items (About, Quit) only; custom items
        // need explicit images to match.
        func menuIcon(_ name: String) -> NSImage? {
            let img = NSImage(systemSymbolName: name, accessibilityDescription: nil)
            img?.isTemplate = true
            return img
        }
        let aboutItem = appMenu.addItem(withTitle: "About Vidp", action: #selector(showAbout), keyEquivalent: "")
        aboutItem.target = self
        aboutItem.image = menuIcon("info.circle")
        let updatesItem = appMenu.addItem(withTitle: "Check for Updates\u{2026}", action: #selector(checkForUpdates), keyEquivalent: "")
        updatesItem.target = self
        updatesItem.image = menuIcon("arrow.triangle.2.circlepath")
        let supportItem = appMenu.addItem(withTitle: "Buy Me a Coffee\u{2026}", action: #selector(openSupportLink), keyEquivalent: "")
        supportItem.target = self
        supportItem.image = menuIcon("heart")
        appMenu.addItem(.separator())
        let settingsItem = appMenu.addItem(withTitle: "Settings\u{2026}", action: #selector(showSettings), keyEquivalent: ",")
        settingsItem.target = self
        settingsItem.image = menuIcon("gear")
        let removeItem = appMenu.addItem(withTitle: "Remove Vidp\u{2026}", action: #selector(uninstallApp), keyEquivalent: "")
        removeItem.target = self
        removeItem.image = menuIcon("trash")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Vidp", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        let fileMenuItem = NSMenuItem()
        let fileMenu = NSMenu(title: "File")
        fileMenu.addItem(withTitle: "Open\u{2026}", action: #selector(openDocument), keyEquivalent: "o")
        fileMenu.addItem(.separator())
        fileMenu.addItem(withTitle: "Make Default Player\u{2026}", action: #selector(makeDefaultPlayer), keyEquivalent: "")
        fileMenuItem.submenu = fileMenu
        mainMenu.addItem(fileMenuItem)

        let viewMenuItem = NSMenuItem()
        let viewMenu = NSMenu(title: "View")
        let fullscreenItem = NSMenuItem(title: "Enter Full Screen", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        fullscreenItem.keyEquivalentModifierMask = [.command, .control]
        viewMenu.addItem(fullscreenItem)
        viewMenuItem.submenu = viewMenu
        mainMenu.addItem(viewMenuItem)

        let playbackMenuItem = NSMenuItem()
        let playbackMenu = PlaybackMenu(title: "Playback")
        playbackMenu.settingsOpen = { [weak self] in
            self?.isSettingsOpen == true || self?.hudOverlay?.isSpeedMenuOpen == true
        }
        // Full Keyboard Access: Space activates the focused HUD button.
        playbackMenu.focusedButtonTakesSpace = { [weak self] in
            self?.window?.firstResponder is NSButton
        }
        // Real key equivalents mirroring PlayerView.keyDown; they stay disabled
        // while a sheet/panel is open so they can't steal keystrokes (see
        // validateMenuItem).
        func playbackItem(_ title: String, _ key: String, _ action: Selector,
                          modifiers: NSEvent.ModifierFlags = []) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = modifiers
            item.target = self
            return item
        }
        let leftArrow = String(Character(UnicodeScalar(NSLeftArrowFunctionKey)!))
        let rightArrow = String(Character(UnicodeScalar(NSRightArrowFunctionKey)!))
        let upArrow = String(Character(UnicodeScalar(NSUpArrowFunctionKey)!))
        let downArrow = String(Character(UnicodeScalar(NSDownArrowFunctionKey)!))
        playbackMenu.addItem(playbackItem("Play/Pause", " ", #selector(togglePlayPause)))
        playbackMenu.addItem(.separator())
        playbackMenu.addItem(playbackItem("Skip Forward 10 Seconds", rightArrow, #selector(skipForward)))
        playbackMenu.addItem(playbackItem("Skip Back 10 Seconds", leftArrow, #selector(skipBack)))
        playbackMenu.addItem(playbackItem("Skip Forward 30 Seconds", rightArrow, #selector(skipForward30), modifiers: .shift))
        playbackMenu.addItem(playbackItem("Skip Back 30 Seconds", leftArrow, #selector(skipBack30), modifiers: .shift))
        playbackMenu.addItem(.separator())
        playbackMenu.addItem(playbackItem("Increase Volume", upArrow, #selector(volumeUp)))
        playbackMenu.addItem(playbackItem("Decrease Volume", downArrow, #selector(volumeDown)))
        playbackMenu.addItem(playbackItem("Mute", "m", #selector(toggleMute)))
        playbackMenu.addItem(.separator())
        playbackMenu.addItem(playbackItem("Next Video", "l", #selector(playNext)))
        playbackMenu.addItem(playbackItem("Previous Video", "h", #selector(playPrev)))
        playbackMenu.addItem(playbackItem("Picture in Picture", "p", #selector(togglePiPFromMenu)))
        playbackMenu.addItem(.separator())
        playbackMenu.addItem(playbackItem("Lock Controls", "l", #selector(toggleControlsLock), modifiers: .command))
        playbackMenu.addItem(playbackItem("Close Video", "w", #selector(closeVideo), modifiers: .command))
        playbackMenuItem.submenu = playbackMenu
        mainMenu.addItem(playbackMenuItem)

        let windowMenuItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)
        NSApplication.shared.windowsMenu = windowMenu

        let helpMenuItem = NSMenuItem()
        helpMenuItem.submenu = NSMenu(title: "Help")
        mainMenu.addItem(helpMenuItem)
        NSApplication.shared.helpMenu = helpMenuItem.submenu

        NSApp.mainMenu = mainMenu
    }

    private func setupRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()

        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            self?.playerView.cyclePause()
            return .success
        }

        center.playCommand.addTarget { [weak self] _ in
            guard let self else { return .commandFailed }
            if self.isPaused {
                self.playerView.cyclePause()
            }
            return .success
        }

        center.pauseCommand.addTarget { [weak self] _ in
            guard let self else { return .commandFailed }
            if !self.isPaused {
                self.playerView.cyclePause()
            }
            return .success
        }

        center.nextTrackCommand.addTarget { [weak self] _ in
            self?.playerView.nextTrack()
            return .success
        }

        center.previousTrackCommand.addTarget { [weak self] _ in
            self?.playerView.prevTrack()
            return .success
        }

        center.skipForwardCommand.preferredIntervals = [10]
        center.skipForwardCommand.addTarget { [weak self] _ in
            self?.playerView.seek(seconds: 10)
            return .success
        }

        center.skipBackwardCommand.preferredIntervals = [10]
        center.skipBackwardCommand.addTarget { [weak self] _ in
            self?.playerView.seek(seconds: -10)
            return .success
        }
    }

    // MARK: - Modal panels

    private func makeAlert() -> NSAlert {
        let alert = NSAlert()
        alert.icon = NSApp.applicationIconImage
        return alert
    }

    /// App-modal alerts pause the video, then resume only if it was playing.
    @discardableResult
    private func runModalPaused<T>(_ body: () -> T) -> T {
        let wasPlaying = playerView?.boolProperty("pause") == false
        if wasPlaying { playerView?.cyclePause() }
        defer { if wasPlaying { playerView?.unpause() } }
        return body()
    }

    // Finder "Open With" sends files here (odoc Apple Event).
    func application(_ application: NSApplication, openFiles files: [String]) {
        if hudOverlay != nil {
            open(path: files[0])
        } else {
            pendingFilePath = files[0]
        }
    }

    @objc func openDocument() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [
            .movie, .mpeg4Movie, .quickTimeMovie,
            UTType(filenameExtension: "mkv")!,
            UTType(filenameExtension: "webm")!,
            UTType(filenameExtension: "avi")!,
        ]
        panel.begin { [weak self] response in
            if response == .OK, let url = panel.url {
                self?.open(path: url.path)
            }
        }
    }

    @objc private func showSettings() {
        toggleSettingsSidebar()
    }

    private func toggleSettingsSidebar() {
        if isSettingsOpen {
            closeSettingsSidebar()
            return
        }
        guard hudOverlay?.isFileLoaded == true else { return }
        isSettingsOpen.toggle()
        NSAnimationContext.runAnimationGroup { context in
            if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { context.duration = 0 }
            settingsSplitItem.animator().isCollapsed = !isSettingsOpen
        } completionHandler: { [weak self] in
            guard let self, self.isSettingsOpen,
                  let sidebar = self.settingsSplitItem.viewController.view as? SettingsSidebarView
            else { return }
            self.window.makeFirstResponder(sidebar.initialFocusView)
        }
        if isSettingsOpen {
            settingsMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard event.keyCode == 53, self?.isSettingsOpen == true else { return event }
                self?.closeSettingsSidebar()
                return nil
            }
        } else {
            removeSettingsMonitor()
        }
    }

    private func closeSettingsSidebar() {
        guard isSettingsOpen else { return }
        isSettingsOpen = false
        NSAnimationContext.runAnimationGroup { context in
            if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { context.duration = 0 }
            settingsSplitItem.animator().isCollapsed = true
        }
        hudOverlay.revealControls()
        window.makeFirstResponder(playerView)
        removeSettingsMonitor()
    }

    private func removeSettingsMonitor() {
        guard let settingsMonitor else { return }
        NSEvent.removeMonitor(settingsMonitor)
        self.settingsMonitor = nil
    }

    private func installVolumeShortcutMonitor() {
        // Keep the menu items and their advertised shortcuts, but handle these
        // high-frequency keys before AppKit repeatedly activates the menu.
        volumeShortcutMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let window = self.window, NSApp.keyWindow === window,
                  window.attachedSheet == nil, NSApp.modalWindow == nil, !self.isSettingsOpen,
                  self.hudOverlay?.isFileLoaded == true, self.hudOverlay?.isSpeedMenuOpen == false,
                  let playerView = self.playerView
            else { return event }
            return Self.routeVolumeShortcut(event, adjust: playerView.adjustVolume)
        }
    }

    private func installPlaybackPointerMonitor() {
        let pointerEvents: NSEvent.EventTypeMask = [
            .leftMouseDown, .leftMouseUp, .leftMouseDragged,
            .rightMouseDown, .rightMouseUp, .rightMouseDragged,
            .otherMouseDown, .otherMouseUp, .otherMouseDragged, .scrollWheel,
        ]
        playbackPointerMonitor = NSEvent.addLocalMonitorForEvents(matching: pointerEvents) { [weak self] event in
            guard let self, let window = self.window, event.window === window,
                  window.attachedSheet == nil, NSApp.modalWindow == nil, !self.isPiPActive,
                  self.homepageView.isPlaybackActive, self.hudOverlay.isFileLoaded,
                  window.contentLayoutRect.contains(event.locationInWindow),
                  let containerParent = self.playerContainer.superview
            else { return event }

            let playerPoint = self.playerContainer.convert(event.locationInWindow, from: nil)
            if self.hudOverlay.controlsLocked && self.playerContainer.bounds.contains(playerPoint) {
                return Self.routeLockedPlaybackPointer(
                    event, onUnlock: self.hudOverlay.canClickUnlock(at: event.locationInWindow)
                ) { self.hudOverlay.showLockedIcon(flash: true) }
            }
            guard window.isKeyWindow else { return event }
            return Self.routeFullscreenDoubleClick(event, isOnVideo: {
                let point = containerParent.convert(event.locationInWindow, from: nil)
                guard let hit = self.playerContainer.hitTest(point) else { return false }
                if hit === self.playerView { return true }
                return self.hudOverlay.isVideoBackgroundHit(hit)
            }, toggle: { window.toggleFullScreen(nil) })
        }
    }

    static func routeLockedPlaybackPointer(
        _ event: NSEvent, onUnlock: Bool, flash: () -> Void
    ) -> NSEvent? {
        switch event.type {
        case .leftMouseDown, .leftMouseUp, .leftMouseDragged:
            if onUnlock { return event }
        case .rightMouseDown, .rightMouseUp, .rightMouseDragged,
             .otherMouseDown, .otherMouseUp, .otherMouseDragged, .scrollWheel:
            break
        default:
            return event
        }
        if [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(event.type) {
            flash()
        }
        return nil
    }

    static func routeFullscreenDoubleClick(
        _ event: NSEvent, isOnVideo: () -> Bool, toggle: () -> Void
    ) -> NSEvent? {
        guard event.type == .leftMouseDown, event.clickCount == 2,
              event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
              isOnVideo()
        else { return event }
        toggle()
        return nil
    }

    static func routeVolumeShortcut(_ event: NSEvent, adjust: (Int) -> Void) -> NSEvent? {
        guard event.type == .keyDown,
              event.modifierFlags.intersection([.command, .control, .option]).isEmpty
        else { return event }
        switch event.keyCode {
        case 126: adjust(1)
        case 125: adjust(-1)
        default: return event
        }
        return nil
    }

    // MARK: - Playback menu actions (mirror PlayerView.keyDown)

    @objc private func togglePlayPause() { playerView?.cyclePause() }
    @objc private func skipForward() { playerView?.seek(seconds: 10) }
    @objc private func skipBack() { playerView?.seek(seconds: -10) }
    @objc private func skipForward30() { playerView?.seek(seconds: 30) }
    @objc private func skipBack30() { playerView?.seek(seconds: -30) }
    @objc private func volumeUp() { playerView?.adjustVolume(delta: 1) }
    @objc private func volumeDown() { playerView?.adjustVolume(delta: -1) }
    @objc private func toggleMute() { playerView?.toggleMute() }
    @objc private func togglePiPFromMenu() { togglePiP() }
    @objc private func playNext() { playerDidRequestNext() }
    @objc private func playPrev() { playerDidRequestPrev() }
    @objc private func toggleControlsLock() {
        guard hudOverlay?.isFileLoaded == true, !isPiPActive else { return }
        let locked = !hudOverlay.controlsLocked
        if locked { closeSettingsSidebar() }
        // Space and the arrow keys should go back to playback, not a HUD button.
        window.makeFirstResponder(playerView)
        hudOverlay.setControlsLocked(locked)
    }

    @objc private func closeVideo() {
        guard window != nil, playerView != nil, hudOverlay != nil else { return }
        closeCurrentVideo()
    }

    // MARK: - PiP

    func togglePiP() {
        guard hudOverlay?.isFileLoaded ?? false else { return }
        if isPiPActive {
            if isAutomaticPiP && !window.isOnActiveSpace { playerView.pause() }
            exitPiP()
        } else {
            enterPiP()
        }
    }

    private func enterPiP(automatic: Bool = false) {
        guard !isPiPActive, pipController == nil else { return }
        isPiPActive = true
        isAutomaticPiP = automatic
        pipDismissal = PiPNativeDismissal()

        let pip = PIPViewController()
        pip.delegate = self
        let aspectRatio = currentVideoAspectRatio
            ?? playerView.frame.width / max(playerView.frame.height, 1)
        pip.aspectRatio = NSSize(width: aspectRatio, height: 1)
        pip.playing = !isPaused
        pipController = pip

        let vc = NSViewController()
        vc.view = playerView
        pipVideo = vc

        pip.presentAsPicture(inPicture: vc)
        // An ordered window keeps its fullscreen Space, and lets us see when
        // that Space becomes active again. Manual PiP still hides the window.
        if !automatic { window.orderOut(nil) }
    }

    @objc private func activeSpaceDidChange() {
        guard isFullscreenSettled, isAutomaticPiP || !isPiPActive else { return }
        scheduleSpaceCheck()
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        guard (notification.object as? NSWindow) === window else { return }
        let isVisible = window.occlusionState.contains(.visible)
        let canPrepare = isFullscreenSettled && window.styleMask.contains(.fullScreen)
            && window.isVisible && window.isOnActiveSpace && NSApp.isActive
            && window.attachedSheet == nil && NSApp.modalWindow == nil
            && !isPiPActive && AppSettings.autoPictureInPicture && hudOverlay.isFileLoaded && !isPaused
        if autoPiPSpace.observeVisibility(isVisible: isVisible,
                                         canPrepare: canPrepare) {
            // Open native PiP while the outgoing fullscreen Space still owns
            // the video. Opening after the switch can stall its video redraws.
            // Wait for a settled Space departure or restored visibility.
            // A fixed deadline can interrupt a slow trackpad swipe.
            enterPiP(automatic: true)
            return
        }

        // A canceled transition can make the source visible without sending a
        // Space change. Recheck after settling; a momentary visibility event
        // during a real departure should not dismiss an already opened PiP.
        if spaceChangeTimer != nil || (autoPiPSpace.awaitingDeparture && isVisible && window.isOnActiveSpace) {
            scheduleSpaceCheck()
        }
    }

    private func scheduleSpaceCheck() {
        spaceChangeTimer?.invalidate()
        spaceChangeTimer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.spaceChangeTimer = nil
            self.checkFullscreenSpace()
        }
    }

    private func checkFullscreenSpace() {
        guard isFullscreenSettled, window.styleMask.contains(.fullScreen) else { return }
        let canOpen = !isPiPActive && AppSettings.autoPictureInPicture
            && hudOverlay.isFileLoaded && !isPaused
        let isOnSpace = window.isOnActiveSpace
        switch autoPiPSpace.update(isOnSpace: isOnSpace,
                                   isVisible: window.occlusionState.contains(.visible),
                                   automaticPiPIsOpen: isAutomaticPiP, canOpen: canOpen) {
        case .open: enterPiP(automatic: true)
        case .close: exitPiP()
        case .none: break
        }
    }

    private func exitPiP() {
        guard isPiPActive, let pip = pipController else { return }
        let automatic = isAutomaticPiP
        let video = pipVideo
        if !automatic || window.isOnActiveSpace {
            pip.replacementWindow = window
            pip.replacementRect = window.frame
        }
        clearPiPState()
        if let video { pip.dismiss(video) }
        restoreWindowHierarchy(bringForward: !automatic)
    }

    private func clearPiPState() {
        autoPiPSpace.endDeparturePreparation()
        isPiPActive = false
        isAutomaticPiP = false
        pipVideo = nil
        pipController = nil
    }

    /// Reparents the player without switching Spaces after automatic PiP.
    private func restoreWindowHierarchy(bringForward: Bool) {
        playerView.translatesAutoresizingMaskIntoConstraints = false
        playerContainer.addSubview(playerView)
        NSLayoutConstraint.activate([
            playerView.leadingAnchor.constraint(equalTo: playerContainer.leadingAnchor),
            playerView.trailingAnchor.constraint(equalTo: playerContainer.trailingAnchor),
            playerView.topAnchor.constraint(equalTo: playerContainer.topAnchor),
            playerView.bottomAnchor.constraint(equalTo: playerContainer.bottomAnchor),
        ])
        // HUD must be above playerView to receive mouse events.
        playerContainer.addSubview(hudOverlay)
        // Volume indicator must be above HUD so it's visible.
        if let volumeStack = hudOverlay.volumeStack {
            playerContainer.addSubview(volumeStack)
            volumeStack.alphaValue = 0
        }

        if bringForward {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        }
    }

    // MARK: PIPViewControllerDelegate

    func pipWillClose(_ pip: PIPViewController) {
        guard pip === pipController else { return }
        // Only Return to Player should animate toward, and activate, Vidp.
        if pipDismissal.returnsToPlayer {
            pip.replacementWindow = window
            pip.replacementRect = window.frame
        } else {
            pip.replacementWindow = nil
        }
    }

    func pipDidClose(_ pip: PIPViewController) {
        guard pip === pipController else { return }
        let returnsToPlayer = pipDismissal.returnsToPlayer
        let originalWindowWasHidden = !isAutomaticPiP
        clearPiPState()
        restoreWindowHierarchy(bringForward: returnsToPlayer)
        if !returnsToPlayer && originalWindowWasHidden {
            // Manual PiP ordered the player out. Put it back without making
            // it key or activating Vidp from the user's current Space.
            window.orderBack(nil)
        }
    }

    func pipActionPlay(_ pip: PIPViewController) {
        playerView.unpause()
    }

    func pipActionPause(_ pip: PIPViewController) {
        if !isPaused {
            playerView.cyclePause()
        }
    }

    func pipActionStop(_ pip: PIPViewController) {
        guard pip === pipController else { return }
        // The native × button sends Stop before its close animation. The
        // Return to Player control closes without sending Stop.
        pipDismissal.recordStop()
        pip.replacementWindow = nil
        playerView.pause()
    }

    func pipAction(_ pip: PIPViewController, skipInterval interval: TimeInterval) {
        playerView.seek(seconds: interval)
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        // Document panels cannot stack with another sheet or modal panel.
        switch menuItem.action {
        case #selector(makeDefaultPlayer), #selector(uninstallApp):
            // These Launch Services and app-bundle operations require a real
            // Vidp.app; a SwiftPM executable has no registered bundle identity.
            return Bundle.main.bundleIdentifier != nil
        case #selector(checkForUpdates):
            return updaterController?.updater.canCheckForUpdates == true
        case #selector(openDocument):
            guard let window, window.attachedSheet == nil, NSApp.modalWindow == nil else { return false }
            return true
        default:
            break
        }
        if menuItem.action == #selector(showSettings) {
            return window != nil && (hudOverlay?.isFileLoaded ?? false) && NSApp.modalWindow == nil
        }
        if menuItem.action == #selector(toggleControlsLock) {
            menuItem.title = hudOverlay?.controlsLocked == true ? "Unlock Controls" : "Lock Controls"
            return hudOverlay?.isFileLoaded == true && !isPiPActive
                && window?.attachedSheet == nil && NSApp.modalWindow == nil
        }
        if menuItem.action == #selector(toggleMute) {
            menuItem.title = (playerView?.boolProperty("mute") ?? false) ? "Unmute" : "Mute"
        }
        switch menuItem.action {
        case #selector(togglePlayPause),
             #selector(skipForward), #selector(skipBack),
             #selector(skipForward30), #selector(skipBack30),
             #selector(volumeUp), #selector(volumeDown),
             #selector(toggleMute),
             #selector(playNext), #selector(playPrev),
             #selector(togglePiPFromMenu),
             #selector(closeVideo):
            // Disabled items don't match key equivalents, which also keeps
            // single-letter shortcuts from firing while a sheet owns focus.
            guard window?.attachedSheet == nil, NSApp.modalWindow == nil else { return false }
            guard Self.settingsAllowPlaybackShortcut(menuItem, settingsOpen: isSettingsOpen) else {
                return false
            }
            return hudOverlay?.isFileLoaded ?? false
        default:
            return true
        }
    }

    /// AppKit checks menu equivalents before delivering keys to the focused control.
    static func settingsAllowPlaybackShortcut(_ item: NSMenuItem, settingsOpen: Bool) -> Bool {
        !settingsOpen || !item.keyEquivalentModifierMask.intersection([.command, .control, .option]).isEmpty
    }

    /// First reveal of the window: cold-start opens stay hidden until here, so
    /// they appear once, directly at video size.
    private func revealHomepage() {
        guard !hasShownWindow else { return }
        if currentFilePath == nil {
            window.setContentSize(Self.homepageContentSize)
        }
        window.center()
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        hasShownWindow = true
    }

    @objc private func makeDefaultPlayer() {
        guard let bundleIdentifier = Bundle.main.bundleIdentifier else { return }
        let bundleID = bundleIdentifier as CFString
        let types = [
            "org.matroska.mkv",
            "io.iina.mkv",
            "public.movie",
            "public.mpeg-4",
            "com.apple.quicktime-movie",
            "org.webmproject.webm",
        ]
        for uti in types {
            LSSetDefaultRoleHandlerForContentType(uti as CFString, .all, bundleID)
        }
        let alert = makeAlert()
        alert.messageText = "Default Player Set"
        alert.informativeText = "Vidp is now the default player for all supported video types."
        alert.alertStyle = .informational
        alert.addButton(withTitle: "OK")
        runModalPaused { alert.runModal() }
    }

    // MARK: - Uninstall

    @objc private func uninstallApp() {
        // SwiftPM runs the executable outside an app bundle. Avoid treating the
        // .build directory as an uninstallable app during development.
        guard Bundle.main.bundleIdentifier != nil else { return }

        let alert = makeAlert()
        alert.messageText = "Remove Vidp?"
        alert.informativeText = "Choose how to remove Vidp from your system."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Full Cleanup")
        alert.addButton(withTitle: "Remove App Only")
        alert.addButton(withTitle: "Cancel")

        let response = runModalPaused { alert.runModal() }
        switch response {
        case .alertFirstButtonReturn:
            trashApp(wipeDefaults: true)
        case .alertSecondButtonReturn:
            trashApp(wipeDefaults: false)
        default:
            break
        }
    }

    /// Moves the bundle to the Trash, then quits — only once the bundle is really
    /// gone, so a failed Trash leaves the app open to retry. `wipeDefaults` also
    /// clears persisted settings, so a reinstall starts fresh.
    private func trashApp(wipeDefaults: Bool) {
        if wipeDefaults, let bundleID = Bundle.main.bundleIdentifier {
            UserDefaults.standard.removePersistentDomain(forName: bundleID)
        }
        let appPath = Bundle.main.bundlePath
        NSWorkspace.shared.recycle([URL(fileURLWithPath: appPath)]) { _, error in
            DispatchQueue.main.async {
                guard let error else {
                    NSApp.terminate(nil)
                    return
                }
                NSLog("vidp: failed to remove app: \(error)")
                let errAlert = self.makeAlert()
                errAlert.messageText = "Could not remove Vidp"
                errAlert.informativeText = error.localizedDescription
                errAlert.alertStyle = .critical
                errAlert.addButton(withTitle: "OK")
                self.runModalPaused { errAlert.runModal() }
            }
        }
    }

    // MARK: - Version Check

    @objc private func showAbout() {
        let version = appVersion ?? ""
        let alert = makeAlert()
        alert.messageText = "Vidp"
        let sourceURL = URL(string: "https://github.com/vidplabs/vidp")
        let copyright = Bundle.main.object(forInfoDictionaryKey: "NSHumanReadableCopyright") as? String
            ?? "Copyright © 2026 Md Mostafijur Rahman"
        alert.informativeText = [
            version.isEmpty ? nil : "Version \(version)",
            copyright,
            "Licensed under GPL-3.0-or-later. You may redistribute Vidp under its licence terms.",
            "Vidp comes with no warranty.",
            sourceURL?.absoluteString,
        ].compactMap { $0 }.joined(separator: "\n\n")
        alert.alertStyle = .informational
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Licences…")
        alert.addButton(withTitle: "Source Code")
        let response = runModalPaused { alert.runModal() }
        switch response {
        case .alertSecondButtonReturn:
            if let notices = Bundle.main.url(forResource: "LICENSES", withExtension: "md") {
                NSWorkspace.shared.open(notices)
            } else if let licenceURL = URL(string: "https://github.com/vidplabs/vidp/blob/main/LICENSES.md") {
                NSWorkspace.shared.open(licenceURL)
            }
        case .alertThirdButtonReturn:
            if let sourceURL { NSWorkspace.shared.open(sourceURL) }
        default:
            break
        }
    }

    @objc private func checkForUpdates() {
        updaterController?.checkForUpdates(nil)
    }

    @objc private func openSupportLink() {
        NSWorkspace.shared.open(Self.supportURL)
    }

    func updaterWillRelaunchApplication(_ updater: SPUUpdater) {
        savePosition()
        UpdatePlaybackHandoff().record(
            path: currentFilePath,
            currentBuild: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        )
    }

    func playerView(_ playerView: PlayerView, didReceiveFile path: String) {
        open(path: path)
    }

    @discardableResult
    private func open(path suppliedPath: String, advancingPlaylist: Bool = false) -> Bool {
        // Use the same absolute path for mpv, position lookup and update relaunch.
        let path = UpdatePlaybackHandoff.absolutePath(for: suppliedPath)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue else {
            NSLog("vidp: no such file: \(path)")
            // Cold-start with a bad path must still show the homepage.
            revealHomepage()
            return false
        }
        let keepAutomaticPiP = AutoPiPSpace.keepsPiPOpenForVideoChange(
            advancingPlaylist: advancingPlaylist,
            automaticPiPIsOpen: isAutomaticPiP,
            isOnFullscreenSpace: window.isOnActiveSpace
        )
        if isAutomaticPiP && !keepAutomaticPiP { exitPiP() }
        savePosition()
        // Capture the homepage size only when opening from it while windowed;
        // overwriting here with a video-sized or fullscreen frame is what leaked
        // the video size into the homepage.
        if savedWindowSize == nil, !window.styleMask.contains(.fullScreen) {
            savedWindowSize = hasShownWindow
                ? (window.contentView?.bounds.size ?? Self.homepageContentSize)
                : Self.homepageContentSize
        }
        hudOverlay?.setFileLoaded(false, preserveLock: advancingPlaylist)
        currentVideoAspectRatio = nil
        let filename = URL(fileURLWithPath: path).lastPathComponent
        let parsed = MediaNameParser.parse(filename: filename)
        hudOverlay?.setTitle(parsed.title, meta: parsed.metaLine)
        // Synchronous: a cold-start open must never flash the homepage while
        // mpv decodes the first frame.
        playerView.hideOverlay()
        // Deferred cold-start: the first video-size event shows the window at
        // video size (see playerDidUpdateVideoSize).
        // Playlist transitions in Auto PiP must not raise the fullscreen
        // window or pull the viewer out of their current Space.
        if hasShownWindow && !keepAutomaticPiP {
            window.makeKeyAndOrderFront(nil)
        }
        currentFilePath = path
        homepageView.setPlaybackActive(true)
        if advancingPlaylist { playerView.unpause() }
        playerView.load(path: path)
        startPositionTimer()
        return true
    }

    private func closeCurrentVideo() {
        if isAutomaticPiP { exitPiP() }
        savePosition()
        saveVolume()
        positionTimer?.invalidate()
        playerView.stop()
        closeSettingsSidebar()
        hudOverlay.setFileLoaded(false)
        currentFilePath = nil
        homepageView.setPlaybackActive(false)
        // Fullscreen can't resize in place. Exit it only when the homepage was
        // windowed; windowDidExitFullScreen restores its size.
        if window.styleMask.contains(.fullScreen) {
            if savedWindowSize != nil {
                // Hide the transition: AppKit restores the pre-fullscreen frame
                // before windowDidExitFullScreen resizes, flashing the wrong size.
                window.alphaValue = 0
                window.toggleFullScreen(nil)
            }
            return
        }
        if let size = savedWindowSize {
            window.setContentSize(size)
            window.center()
        }
        savedWindowSize = nil
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        resumeTrackingFullscreenSpace()
    }

    func windowWillExitFullScreen(_ notification: Notification) {
        isFullscreenSettled = false
        spaceChangeTimer?.invalidate()
        spaceChangeTimer = nil
        if isAutomaticPiP { exitPiP() }
    }

    private func resumeTrackingFullscreenSpace() {
        autoPiPSpace = AutoPiPSpace(wasOnSpace: window.isOnActiveSpace)
        isFullscreenSettled = true
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        // Un-hide regardless of why we exited (alpha is 1 in normal paths).
        window.alphaValue = 1
        // Back was hit while fullscreen: restore the deferred homepage size.
        guard currentFilePath == nil, let size = savedWindowSize else { return }
        window.setContentSize(size)
        window.center()
        savedWindowSize = nil
    }

    // Takes NSWindow, not Notification, or AppKit never calls it — and a mismatch
    // only warns. Kept in the class body so that warning stays the signal.
    func windowDidFailToExitFullScreen(_ window: NSWindow) {
        if window.styleMask.contains(.fullScreen) { resumeTrackingFullscreenSpace() }
        window.alphaValue = 1
    }

    /// Safety net: AppKit can fail a fullscreen exit silently, leaving
    /// closeCurrentVideo's `alphaValue = 0` with no visible window.
    ///
    /// ponytail: only catches failures involving a focus change; if the window was
    /// already key, recovery needs a Cmd+Tab away and back. A timeout would cover
    /// the rest but can unmask mid-animation — if that trade is worth revisiting,
    /// gate it on an NSWindowDidResize signal instead.
    func windowDidBecomeKey(_ notification: Notification) {
        guard window.alphaValue < 1 else { return }
        window.alphaValue = 1
    }

    private func savePosition() {
        guard let path = currentFilePath, let playerView else { return }
        guard let pos = playerView.doubleProperty("time-pos"),
              let dur = playerView.doubleProperty("duration"), dur > 0 else { return }
        // Don't save if near the end (within 2s) — reopen will start fresh
        guard dur - pos > 2 else {
            UserDefaults.standard.removeObject(forKey: "pos:\(path)")
            return
        }
        UserDefaults.standard.set(pos, forKey: "pos:\(path)")
    }

    private func restorePosition(for path: String) {
        guard let playerView else { return }
        let key = "pos:\(path)"
        guard let saved = UserDefaults.standard.object(forKey: key) as? Double else { return }
        // Seek after a brief delay so mpv has time to settle
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            playerView.seekAbsolute(saved)
        }
    }

    private func startPositionTimer() {
        positionTimer?.invalidate()
        positionTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            self?.savePosition()
            self?.updateNowPlayingInfo()
        }
    }

    private func saveVolume() {
        guard let playerView else { return }
        if let vol = playerView.doubleProperty("volume") {
            UserDefaults.standard.set(Int(vol), forKey: "volume")
        }
    }

    private func restoreVolume() {
        guard let playerView else { return }
        let vol = UserDefaults.standard.integer(forKey: "volume")
        guard vol > 0 else { return }
        playerView.setProperty("volume", "\(min(100, vol))")
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !isPiPActive
    }

    func applicationWillTerminate(_ notification: Notification) {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        spaceChangeTimer?.invalidate()
        if let volumeShortcutMonitor {
            NSEvent.removeMonitor(volumeShortcutMonitor)
            self.volumeShortcutMonitor = nil
        }
        if let playbackPointerMonitor {
            NSEvent.removeMonitor(playbackPointerMonitor)
            self.playbackPointerMonitor = nil
        }
        positionTimer?.invalidate()
        savePosition()
        saveVolume()
    }

    // MARK: PlayerDelegate

    func playerDidUpdateVideoSize(width: Int64, height: Int64) {
        // Straggler mpv size events after back must never resize the homepage.
        guard currentFilePath != nil else { return }
        guard width > 0, height > 0 else { return }
        let aspect = CGFloat(width) / CGFloat(height)
        currentVideoAspectRatio = aspect
        if isAutomaticPiP { pipController?.aspectRatio = NSSize(width: aspect, height: 1) }
        guard let screen = window.screen ?? NSScreen.main else { return }
        playerView.hideOverlay()
        // In fullscreen mpv letterboxes the new aspect ratio itself; resizing here
        // would shrink the fullscreen window to windowed size, leaving blank space.
        guard !window.styleMask.contains(.fullScreen) else { return }
        let sidebarWidth = isSettingsOpen
            ? settingsSplitItem.minimumThickness + splitViewDividerWidth
            : 0
        let maxW = max(320, screen.visibleFrame.width * 0.9 - sidebarWidth)
        let maxH = screen.visibleFrame.height * 0.9
        var size = CGSize(width: maxW, height: maxW / aspect)
        if size.height > maxH {
            size = CGSize(width: maxH * aspect, height: maxH)
        }
        window.setContentSize(NSSize(width: size.width + sidebarWidth, height: size.height))
        window.center()
        // Deferred cold-start open: appear once, directly at video size.
        revealHomepage()
    }

    private var splitViewDividerWidth: CGFloat {
        (window.contentViewController?.view as? NSSplitView)?.dividerThickness ?? 1
    }

    private func updateNowPlayingInfo() {
        guard let playerView, let path = currentFilePath else { return }
        let title = MediaNameParser.parse(filename: URL(fileURLWithPath: path).lastPathComponent).prettyTitle()
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPNowPlayingInfoPropertyPlaybackRate: isPaused ? 0.0 : 1.0,
        ]
        if let elapsed = playerView.doubleProperty("time-pos") {
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsed
        }
        if let duration = playerView.doubleProperty("duration") {
            info[MPMediaItemPropertyPlaybackDuration] = duration
        }
        let center = MPNowPlayingInfoCenter.default()
        center.nowPlayingInfo = info
        center.playbackState = isPaused ? .paused : .playing
    }

    func playerDidChangeSpeed(_ speed: Double) {
        hudOverlay.updateSpeedButton(speed)
    }

    func playerDidUpdatePlaybackState(isPaused: Bool) {
        self.isPaused = isPaused
        pipController?.playing = !isPaused
        hudOverlay.setPaused(isPaused)
        updateSleepActivity(paused: isPaused)
        updateNowPlayingInfo()
    }

    /// Hold a NoDisplaySleepAssertion while playing so macOS doesn't lock/sleep/screensaver.
    private func updateSleepActivity(paused: Bool) {
        if !paused {
            if sleepActivity == nil {
                sleepActivity = ProcessInfo.processInfo.beginActivity(
                    options: [.idleDisplaySleepDisabled],
                    reason: "vidp playback")
            }
        } else if let token = sleepActivity {
            ProcessInfo.processInfo.endActivity(token)
            sleepActivity = nil
        }
    }

    func playerDidEncounterError(_ message: String) {
        NSLog("vidp playback error: \(message)")
        if isAutomaticPiP { exitPiP() }
        hudOverlay.setFileLoaded(false)
        playerView.showOverlay()
        homepageView.setPlaybackActive(false)
        // Never leave a deferred cold-start open invisible.
        revealHomepage()
    }

    func playerDidEndFile() {
        guard currentFilePath != nil else {
            playerView.showOverlay()
            revealHomepage()
            return
        }
        guard playAdjacent(offset: 1) else {
            closeCurrentVideo()
            revealHomepage()
            return
        }
    }

    func playerDidRequestNext() {
        playAdjacent(offset: 1)
    }

    func playerDidRequestPrev() {
        playAdjacent(offset: -1)
    }

    func playerHasNext() -> Bool {
        guard let (files, idx) = adjacentFiles() else { return false }
        return files.indices.contains(idx + 1)
    }

    /// Plays the video `offset` slots away in the folder's natural-sorted list;
    /// false when there is no such file.
    @discardableResult
    private func playAdjacent(offset: Int) -> Bool {
        guard let (files, idx) = adjacentFiles(),
              files.indices.contains(idx + offset) else {
            return false
        }
        let dir = (currentFilePath! as NSString).deletingLastPathComponent
        return open(path: dir + "/" + files[idx + offset], advancingPlaylist: true)
    }

    /// Current folder's video files (natural-sorted) plus the open file's index.
    private func adjacentFiles() -> ([String], Int)? {
        guard let cur = currentFilePath else { return nil }
        let ns = cur as NSString
        let dir = ns.deletingLastPathComponent
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? [])
            .filter { vidExts.contains(($0 as NSString).pathExtension.lowercased()) }
            // localizedStandardCompare = Finder-style natural sort (ep2 < ep10)
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        guard let idx = files.firstIndex(of: ns.lastPathComponent) else { return nil }
        return (files, idx)
    }

    func playerDidFileLoad() {
        guard let path = currentFilePath else { return }
        hudOverlay.setFileLoaded(true)
        hudOverlay.refreshTrackButtons()
        hudOverlay.updateMuteIcon(muted: playerView.boolProperty("mute") ?? false)
        restorePosition(for: path)
        updateNowPlayingInfo()
        // Fallback when no size event arrives (audio-only); delayed so it can't
        // race the size event and reintroduce the flash.
        if !hasShownWindow {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self, self.currentFilePath != nil else { return }
                self.revealHomepage()
            }
        }
    }

    func playerDidAdjustVolume(_ volume: Int) {
        hudOverlay.updateMuteIcon(muted: playerView.boolProperty("mute") ?? false)
        hudOverlay.showVolumeIndicator(volume)
    }

    func playerDidSeek(seconds: Double) {
        hudOverlay.showSkipIndicator(seconds: seconds)
    }

    func playerDidToggleMute(_ muted: Bool) {
        hudOverlay.setMuted(muted)
    }
}

/// Disabled menu items can still consume their equivalents. Yield before AppKit
/// matches them so Settings receives Space, arrows, and single-letter input,
/// and so Space presses a keyboard-focused button instead of toggling playback.
final class PlaybackMenu: NSMenu {
    var settingsOpen: () -> Bool = { false }
    var focusedButtonTakesSpace: () -> Bool = { false }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection([.command, .control, .option]).isEmpty {
            if settingsOpen() { return false }
            if event.charactersIgnoringModifiers == " ", focusedButtonTakesSpace() { return false }
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// No divider line between the player column and the settings panel; the two
/// materials already separate them.
private final class DividerlessSplitView: NSSplitView {
    override var dividerThickness: CGFloat { 0 }
}
