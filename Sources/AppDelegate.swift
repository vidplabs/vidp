// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import Combine
import MediaPlayer
import Sparkle
import UniformTypeIdentifiers
import CMPV
import VidpLibrary
#if canImport(CPIP)
import CPIP
#endif

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, PlayerDelegate, PIPViewControllerDelegate, NSMenuItemValidation, SPUUpdaterDelegate {
    private static let homepageContentSize = LibraryHomeLayout.windowSize

    var window: NSWindow!
    private var playerView: PlayerView!
    private var playerContainer: NSVisualEffectView!
    private var homepageView: LibraryWindowShellView!
    private var hudOverlay: HUDOverlayView!
    private let libraryScanner = LibraryScanActions()
    private lazy var librarySettingsActions = LibrarySettingsAppActions(
        canCheckForUpdates: updaterController?.updater.canCheckForUpdates == true,
        canManageAppBundle: Bundle.main.bundleIdentifier != nil,
        version: appVersion, build: appBundleValue("CFBundleVersion"),
        copyright: appBundleValue("NSHumanReadableCopyright"),
        makeDefaultPlayer: { [weak self] in self?.makeDefaultPlayer() },
        checkForUpdates: { [weak self] in self?.checkForUpdates() },
        showSupport: { [weak self] in self?.showSupportDialog() },
        showLicences: { [weak self] in self?.showLicences() },
        showSourceCode: { [weak self] in self?.showSourceCode() },
        removeApp: { [weak self] in self?.uninstallApp() })
    private var updaterAvailabilityObservation: NSKeyValueObservation?
    private var isSettingsOpen: Bool { hudOverlay?.isSettingsPopoverOpen == true }
    private var playbackShortcutMonitor: Any?
    private var fullscreenClickMonitor: Any?
    private let hudVideoClick = HUDVideoClick()
    private var isPaused = true
    private var currentFilePath: String?
    private var positionTimer: Timer?
    private var autoDeleteTimer: Timer?
    private var autoDeleteCandidate: LibraryAutoDeleteCandidate?
    private var autoDeleteWitness: LibraryAutoDeleteOpenWitness?
    private var autoDeleteTogglePending = false
    private var autoDeleteCandidateRefresh = UUID()
    private var autoDeleteWorking = false
    private var autoDeleteRuleObserver: AnyCancellable?
    private let playbackLibrary = LibraryPlaybackSession()
    private var savedQueuePositions: [String: Double] = [:]
    private var playbackLoad = UUID()
    private var currentLibraryMetadata: ParsedMedia?
    private let queueMetadata = HUDQueueMetadataPresentation()
    private var resumeGate = PlaybackResumeGate()
    private var applyingSavedSeek = false
    private var chosenTracks: Set<LibraryPlaybackSession.Track> = []
    private var lastPlaybackDuration: Double?
    private var waitingForPlaybackFlush = false
    private var pendingFilePaths: [String] = []
    private var explicitPlaylist: [HUDPlaylistSource]?
    private var libraryPlaybackMode: LibraryPlaybackRequest.Mode?
    private var reopenQueueAfterLoad = false
    private var pendingPlaylistFeedback: HUDQueueSnapshot.Item?
    private let queueProgress = HUDQueueProgress()
    private var loadedQueuePath: String?
    private var sleepActivity: NSObjectProtocol?
    private var updaterController: SPUStandardUpdaterController?
    private let vidExts: Set<String> = ["mp4", "mkv", "webm", "mov", "m4v", "avi"]
    private var isPiPActive = false
    private var isAutomaticPiP = false
    private var isFullscreenSettled = false
    private enum FullscreenTransition { case entering, exiting }
    private var fullscreenTransition: FullscreenTransition?
    private var openingPresentation = PlaybackOpeningPresentation()
    private var fullscreenOpeningVisibility = FullscreenOpeningVisibilityGate()
    private var pausedForFullscreenOpening: UUID?
    private var resizeAfterOpeningFullscreenExit = false
    private var autoPiPSpace = AutoPiPSpace()
    private var playbackPower = PlaybackPowerState()
    private var sleepPlaybackLoad: UUID?
    private var spaceChangeTimer: Timer?
    private var pipController: PIPViewController?
    private var pipDismissal = PiPNativeDismissal()
    private var pipVideo: NSViewController?
    private var savedWindowSize: NSSize?
    private var deferredLibraryReturn = LibraryFullscreenReturnGate()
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

    private var appVersion: String? { appBundleValue("CFBundleShortVersionString") }

    private func appBundleValue(_ key: String) -> String? {
        if let value = Bundle.main.infoDictionary?[key] as? String { return value }

        #if SWIFT_PACKAGE
        let plistURL = Self.projectRoot.appendingPathComponent("Info.plist")
        if let data = try? Data(contentsOf: plistURL),
           let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] {
            return plist[key] as? String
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
        playbackLibrary.prepare()
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(libraryVolumeChanged(_:)),
                              name: NSWorkspace.didMountNotification, object: nil)
        workspace.addObserver(self, selector: #selector(libraryVolumeChanged(_:)),
                              name: NSWorkspace.didUnmountNotification, object: nil)
        libraryScanner.scan()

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
        let workspaceNotifications = NSWorkspace.shared.notificationCenter
        workspaceNotifications.addObserver(
            self, selector: #selector(activeSpaceDidChange),
            name: NSWorkspace.activeSpaceDidChangeNotification, object: nil
        )
        workspaceNotifications.addObserver(self, selector: #selector(systemWillSleep),
            name: NSWorkspace.willSleepNotification, object: nil)
        workspaceNotifications.addObserver(self, selector: #selector(systemDidWake),
            name: NSWorkspace.didWakeNotification, object: nil)
        workspaceNotifications.addObserver(self, selector: #selector(displaysDidSleep),
            name: NSWorkspace.screensDidSleepNotification, object: nil)
        workspaceNotifications.addObserver(self, selector: #selector(displaysDidWake),
            name: NSWorkspace.screensDidWakeNotification, object: nil)

        homepageView = LibraryWindowShellView(playerContainer: playerContainer, scanner: libraryScanner,
                                               settingsAppActions: librarySettingsActions,
                                               openFromBeginning: { [weak self] path in
                                                   _ = self?.open(path: path, startOver: true)
                                               },
                                               openLibraryPlayback: { [weak self] request in
                                                   guard let self, self.homepageView?.isPlaybackActive != true else { return }
                                                   _ = self.open(path: request.path, replacingPlaylist: request.sources,
                                                                 libraryMode: request.mode, startOver: request.startOver)
                                               },
                                               flushPlaybackBeforeDiskAction: { [weak self] in
                                                   guard let self else { return }
                                                   await withCheckedContinuation { continuation in
                                                       self.playbackLibrary.flush { continuation.resume() }
                                                   }
                                               },
                                               clearPermanentQueueHistory: { [weak self] paths in
                                                   self?.queueProgress.removePermanentlyDeleted(paths: paths)
                                               },
                                               openFiles: { [weak self] paths in self?.open(paths: paths) })
        let playerController = NSViewController()
        playerController.view = homepageView
        window.contentViewController = playerController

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
        playerView.onRevealControls = { [weak self] in self?.hudOverlay.revealControls() }
        hudOverlay.onPiPToggle = { [weak self] in self?.togglePiP() }
        hudOverlay.onFullscreenToggle = { [weak self] in
            self?.window.toggleFullScreen(nil)
        }
        hudOverlay.onBack = { [weak self] in self?.closeCurrentVideo() }
        hudOverlay.onSupport = { [weak self] in self?.showSupportDialog() }
        hudOverlay.onAutoDeleteToggle = { [weak self] in self?.toggleAutoDelete() }
        // No background service. Due requests are considered only while this
        // app runs, under its shared idle playback/disk mutation gate.
        autoDeleteTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            self?.runAutoDeleteIfIdle()
        }
        autoDeleteRuleObserver = libraryScanner.$revision.dropFirst().sink { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, let path = self.loadedQueuePath, path == self.currentFilePath else { return }
                self.refreshAutoDeleteCandidate(path: path, load: self.playbackLoad)
            }
        }
        playerView.onSeekRequested = { [weak self] in
            guard let self, !self.applyingSavedSeek else { return }
            self.resumeGate.startUserSeek()
        }
        playerView.onSeekFinished = { [weak self] in
            guard let self else { return }
            self.resumeGate.completeSeek()
            self.savePosition()
        }
        hudOverlay.onScrubEnded = { [weak self] in self?.savePosition() }
        hudOverlay.onTrackSelected = { [weak self] property, id in
            self?.saveTrack(property: property, id: id)
        }
        hudOverlay.queueSnapshot = { [weak self] in
            guard let self else { return nil }
            // Never show a previous presentation's verified labels while
            // the fresh on-disk identity check is still in flight.
            let generation = self.queueMetadata.begin()
            guard let snapshot = self.currentQueueSnapshot() else { return nil }
            self.loadQueuePositions(paths: snapshot.items.map(\.path))
            self.loadQueueMetadata(paths: snapshot.items.filter { !$0.isPlaying }.map(\.path), generation: generation)
            return snapshot
        }
        hudOverlay.onQueueDismiss = { [weak self] in self?.queueMetadata.invalidate() }
        hudOverlay.onQueueSelection = { [weak self] path in
            guard let self, let item = self.currentQueueSnapshot()?.items.first(where: { $0.path == path && !$0.isPlaying })
            else { return }
            guard self.libraryPlaybackMode != .series || HUDPlaylistSource.isFile(path) else { return }
            if self.open(path: path, advancingPlaylist: true) { self.pendingPlaylistFeedback = item }
        }
        playerContainer.addSubview(hudOverlay)
        NSLayoutConstraint.activate([
            hudOverlay.leadingAnchor.constraint(equalTo: playerContainer.leadingAnchor),
            hudOverlay.trailingAnchor.constraint(equalTo: playerContainer.trailingAnchor),
            hudOverlay.topAnchor.constraint(equalTo: playerContainer.topAnchor),
            hudOverlay.bottomAnchor.constraint(equalTo: playerContainer.bottomAnchor),
        ])

        // Feedback is not a descendant of the fading HUD.
        let playbackFeedback = hudOverlay.playbackFeedback
        playerContainer.addSubview(playbackFeedback)
        NSLayoutConstraint.activate([
            playbackFeedback.centerXAnchor.constraint(equalTo: playerContainer.centerXAnchor),
            playbackFeedback.bottomAnchor.constraint(equalTo: hudOverlay.feedbackDockTopAnchor, constant: -HUDMetrics.smallGap),
            playbackFeedback.leadingAnchor.constraint(greaterThanOrEqualTo: playerContainer.leadingAnchor, constant: 8),
            playbackFeedback.trailingAnchor.constraint(lessThanOrEqualTo: playerContainer.trailingAnchor, constant: -8),
        ])
        placeStateFeedback(inPiP: false)

        setupRemoteCommands()
        restoreVolume()
        installPlaybackShortcutMonitor()
        installFullscreenClickMonitor()

        // Cold-start open: stay hidden until the first video-size event, so the
        // window appears once, directly at video size.
        let cliFile = CommandLine.arguments.dropFirst().first(where: { !$0.hasPrefix("-") })
        // pendingFilePath (Open With) wins over the CLI arg; without mpv there is
        // no size/file/error event to ever show the window, so load() no-ops.
        let launchFile = UpdatePlaybackHandoff().takeLaunchFile(
            explicit: pendingFilePaths.first ?? cliFile,
            currentBuild: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        )
        if let launchFile, mpvReady {
            let requestedPaths = pendingFilePaths
            pendingFilePaths.removeAll()
            playerView.hideOverlay()
            if requestedPaths.isEmpty { open(path: launchFile) }
            else { open(paths: requestedPaths) }
        } else {
            revealHomepage()
        }

        if Bundle.main.bundleIdentifier != nil {
            updaterController = SPUStandardUpdaterController(
                startingUpdater: true, updaterDelegate: self, userDriverDelegate: nil
            )
            updaterAvailabilityObservation = updaterController?.updater.observe(\.canCheckForUpdates, options: [.initial, .new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.librarySettingsActions.canCheckForUpdates = self.updaterController?.updater.canCheckForUpdates == true
                }
            }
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

    func setupMainMenu() {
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
        appMenu.addItem(.separator())
        let settingsItem = appMenu.addItem(withTitle: "Settings\u{2026}", action: #selector(showSettings), keyEquivalent: ",")
        settingsItem.target = self
        settingsItem.image = menuIcon("gear")
        let libraryHome = appMenu.addItem(withTitle: "Library Home", action: #selector(showLibraryHome), keyEquivalent: "")
        libraryHome.target = self
        libraryHome.image = menuIcon("house")
        let playerItem = appMenu.addItem(withTitle: "Show Player", action: #selector(showLibraryPlayer), keyEquivalent: "")
        playerItem.target = self
        playerItem.image = menuIcon("play.rectangle")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Vidp", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        let fileMenuItem = NSMenuItem()
        let fileMenu = NSMenu(title: "File")
        fileMenu.addItem(withTitle: "Open\u{2026}", action: #selector(openDocument), keyEquivalent: "o")
        let rescan = fileMenu.addItem(withTitle: "Rescan Library", action: #selector(rescanLibrary), keyEquivalent: "r")
        rescan.target = self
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
            self?.isSettingsOpen == true || self?.hudOverlay?.isPlaybackMenuOpen == true
        }
        // Full Keyboard Access: Space activates the focused HUD button.
        playbackMenu.focusedButtonTakesSpace = { [weak self] in
            self?.window?.firstResponder is NSButton
        }
        playbackMenu.textInputActive = { [weak self] in
            Self.isEditingText(self?.window?.firstResponder)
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
        playbackMenu.addItem(playbackItem("Play/Pause", "k", #selector(togglePlayPause)))
        playbackMenu.addItem(playbackItem("Play/Pause", " ", #selector(togglePlayPause)))
        playbackMenu.addItem(.separator())
        playbackMenu.addItem(playbackItem("Skip Forward 10 Seconds", "l", #selector(skipForward)))
        playbackMenu.addItem(playbackItem("Skip Back 10 Seconds", "j", #selector(skipBack)))
        playbackMenu.addItem(playbackItem("Skip Forward 10 Seconds", rightArrow, #selector(skipForward)))
        playbackMenu.addItem(playbackItem("Skip Back 10 Seconds", leftArrow, #selector(skipBack)))
        playbackMenu.addItem(playbackItem("Skip Forward 30 Seconds", rightArrow, #selector(skipForward30), modifiers: .shift))
        playbackMenu.addItem(playbackItem("Skip Back 30 Seconds", leftArrow, #selector(skipBack30), modifiers: .shift))
        playbackMenu.addItem(.separator())
        playbackMenu.addItem(playbackItem("Increase Volume", upArrow, #selector(volumeUp)))
        playbackMenu.addItem(playbackItem("Decrease Volume", downArrow, #selector(volumeDown)))
        playbackMenu.addItem(playbackItem("Mute", "m", #selector(toggleMute)))
        playbackMenu.addItem(.separator())
        playbackMenu.addItem(playbackItem("Next Video", "N", #selector(playNext), modifiers: .shift))
        playbackMenu.addItem(playbackItem("Previous Video", "P", #selector(playPrev), modifiers: .shift))
        playbackMenu.addItem(playbackItem("Toggle Player Controls", "h", #selector(toggleHUDFromMenu)))
        playbackMenu.addItem(playbackItem("Toggle Playlist", "q", #selector(togglePlaylistFromMenu)))
        playbackMenu.addItem(playbackItem("Picture in Picture", "p", #selector(togglePiPFromMenu)))
        playbackMenu.addItem(.separator())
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
            guard let self else { return .commandFailed }
            guard self.libraryPlaybackMode != .single else { return .noSuchContent }
            self.playerView.nextTrack()
            return .success
        }

        center.previousTrackCommand.addTarget { [weak self] _ in
            guard let self else { return .commandFailed }
            guard self.libraryPlaybackMode != .single else { return .noSuchContent }
            self.playerView.prevTrack()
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

    /// App-modal alerts pause the video. Resume only the same playback
    /// if it was playing and no system sleep occurred during the modal.
    @discardableResult
    private func runModalPaused<T>(_ body: () -> T) -> T {
        let wasPlaying = currentFilePath != nil && playerView?.boolProperty("pause") == false
        let load = playbackLoad
        let generation = playbackPower.sleepGeneration
        if wasPlaying { playerView?.pause() }
        defer {
            if wasPlaying, playbackLoad == load,
               playbackPower.permitsModalResume(capturedGeneration: generation) {
                playerView?.unpause()
            }
        }
        return body()
    }

    // Finder "Open With" sends files here (odoc Apple Event).
    func application(_ application: NSApplication, openFiles files: [String]) {
        guard !files.isEmpty else { return }
        if hudOverlay != nil { open(paths: files) }
        else { pendingFilePaths = files }
    }

    @objc func openDocument() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.allowedContentTypes = [
            .movie, .mpeg4Movie, .quickTimeMovie,
            UTType(filenameExtension: "mkv")!,
            UTType(filenameExtension: "webm")!,
            UTType(filenameExtension: "avi")!,
        ]
        panel.begin { [weak self] response in
            if response == .OK { self?.open(paths: panel.urls.map(\.path)) }
        }
    }

    enum SettingsDestination: Equatable { case library, player, unavailable }

    static func settingsDestination(hasCurrentFile: Bool, isFileLoaded: Bool, isPiPActive: Bool) -> SettingsDestination {
        guard hasCurrentFile else { return .library }
        // A loaded player owns the HUD Settings. A pending load or PiP must
        // not be interrupted just to navigate to a settings destination.
        return isFileLoaded && !isPiPActive ? .player : .unavailable
    }

    @objc private func showSettings() {
        switch Self.settingsDestination(hasCurrentFile: currentFilePath != nil,
                                        isFileLoaded: hudOverlay?.isFileLoaded == true,
                                        isPiPActive: isPiPActive) {
        case .library:
            showLibrarySettings()
        case .player:
            if NSApp.keyWindow !== window { window?.makeKeyAndOrderFront(nil) }
            hudOverlay.toggleSettingsPopover()
        case .unavailable:
            break
        }
    }

    @objc private func libraryVolumeChanged(_ notification: Notification) {
        libraryScanner.volumeChanged()
    }

    @objc private func rescanLibrary() {
        showLibrarySettings()
        libraryScanner.scan()
    }

    @objc private func showLibraryHome() {
        if currentFilePath != nil { closeCurrentVideo() }
        homepageView?.showLibrary()
    }

    @objc private func showLibraryPlayer() {
        homepageView?.showIdlePlayer()
    }

    private func showLibrarySettings() {
        guard currentFilePath == nil else { return }
        homepageView?.showLibrarySettings()
        window?.makeKeyAndOrderFront(nil)
    }

    private func installPlaybackShortcutMonitor() {
        // Keep the menu items and their advertised shortcuts, but handle these
        // high-frequency keys before AppKit repeatedly activates the menu.
        playbackShortcutMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let window = self.window, NSApp.keyWindow === window,
                  window.attachedSheet == nil, NSApp.modalWindow == nil,
                  self.hudOverlay?.isFileLoaded == true,
                  let playerView = self.playerView
            else { return event }
            // Native menu tracking owns Escape while its popover is active.
            guard !self.hudOverlay.isPlaybackMenuOpen else { return event }
            if event.keyCode == 53,
               event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
               self.hudOverlay.dismissKeyboardPanel() {
                return nil
            }
            guard !self.isSettingsOpen, !Self.isEditingText(window.firstResponder) else { return event }
            return Self.routeVolumeShortcut(event, adjust: playerView.adjustVolume)
        }
    }

    private func installFullscreenClickMonitor() {
        fullscreenClickMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            guard let self else { return event }
            self.hudVideoClick.cancel()
            guard let window = self.window, event.window === window,
                  self.canRouteHUDVideoClick(in: window),
                  window.contentLayoutRect.contains(event.locationInWindow),
                  let containerParent = self.playerContainer.superview
            else { return event }

            if self.isSettingsOpen {
                self.hudOverlay.dismissSettingsPopoverOnOutsideClick(at: event.locationInWindow)
                return event
            }
            let point = containerParent.convert(event.locationInWindow, from: nil)
            guard let hit = self.playerContainer.hitTest(point),
                  hit === self.playerView || self.hudOverlay.isVideoBackgroundHit(hit)
            else { return event }

            if event.clickCount == 1, !self.isSettingsOpen, !self.hudOverlay.isPlaybackMenuOpen,
               event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty {
                let applyClick = self.hudOverlay.captureVideoClickAction()
                self.hudVideoClick.schedule { [weak self, weak window] in
                    guard let self, let window, self.canRouteHUDVideoClick(in: window),
                          !self.isSettingsOpen, !self.hudOverlay.isPlaybackMenuOpen else { return }
                    applyClick()
                }
            }
            return Self.routeFullscreenDoubleClick(event, isOnVideo: { true },
                                                   toggle: { window.toggleFullScreen(nil) })
        }
    }

    private func canRouteHUDVideoClick(in window: NSWindow) -> Bool {
        window.isKeyWindow && window.attachedSheet == nil && NSApp.modalWindow == nil
            && !isPiPActive
            && homepageView.isPlaybackActive && hudOverlay.isFileLoaded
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

    static func isEditingText(_ responder: NSResponder?) -> Bool {
        if let text = responder as? NSTextView { return text.isEditable }
        if let field = responder as? NSTextField { return field.isEditable }
        return false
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
    @objc private func toggleHUDFromMenu() { hudOverlay?.toggleHUDVisibility() }
    @objc private func togglePlaylistFromMenu() { hudOverlay?.toggleQueueSidebar() }
    @objc private func toggleMute() { playerView?.toggleMute() }
    @objc private func togglePiPFromMenu() { togglePiP() }
    @objc private func playNext() { playerDidRequestNext() }
    @objc private func playPrev() { playerDidRequestPrev() }
    @objc private func closeVideo() {
        if let info = NSApp.keyWindow as? LibraryItemInfoNativeWindow { info.performClose(nil); return }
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

    private func placeStateFeedback(inPiP: Bool) {
        let feedback = hudOverlay.stateFeedback
        let parent: NSView = inPiP ? playerView : playerContainer
        guard feedback.superview !== parent else { return }
        feedback.removeFromSuperview()
        // In the player the toast sits above the HUD scrim. In native PiP
        // it travels with the video, which has no HUD header to anchor to.
        parent.addSubview(feedback)
        let top = inPiP ? parent.topAnchor : hudOverlay.feedbackHeaderBottomAnchor!
        NSLayoutConstraint.activate([
            feedback.topAnchor.constraint(equalTo: top, constant: inPiP ? 18 : HUDMetrics.smallGap),
            feedback.centerXAnchor.constraint(equalTo: parent.centerXAnchor),
            feedback.leadingAnchor.constraint(greaterThanOrEqualTo: parent.leadingAnchor, constant: 8),
            feedback.trailingAnchor.constraint(lessThanOrEqualTo: parent.trailingAnchor, constant: -8),
        ])
    }

    private func enterPiP(automatic: Bool = false) {
        guard !isPiPActive, pipController == nil,
              !automatic || !playbackPower.suppressAutomaticPiP else { return }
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

        placeStateFeedback(inPiP: true)
        pip.presentAsPicture(inPicture: vc)
        hudOverlay.showStateFeedback("Picture in Picture on", symbol: "pip.enter")
        // An ordered window keeps its fullscreen Space, and lets us see when
        // that Space becomes active again. Manual PiP still hides the window.
        if !automatic { window.orderOut(nil) }
    }

    @objc private func systemWillSleep() {
        playbackPower.systemWillSleep()
        sleepPlaybackLoad = currentFilePath == nil ? nil : playbackLoad
        pausePlaybackForSleep()
        suspendAutomaticPiPForSleep()
    }

    @objc private func systemDidWake() {
        playbackPower.systemDidWake()
        // Do not resume here. Reassert pause for the exact playback that
        // was active before sleep, even if mpv's notification arrived late.
        if sleepPlaybackLoad == playbackLoad { pausePlaybackForSleep() }
        sleepPlaybackLoad = nil
        rebaseAutomaticPiPAfterSleep()
    }

    @objc private func displaysDidSleep() {
        playbackPower.displaysDidSleep()
        suspendAutomaticPiPForSleep()
    }

    @objc private func displaysDidWake() {
        playbackPower.displaysDidWake()
        rebaseAutomaticPiPAfterSleep()
    }

    private func pausePlaybackForSleep() {
        guard currentFilePath != nil else { return }
        // Neither fullscreen nor a held scrub may resume sleeping media.
        hudOverlay.invalidatePendingScrubResume()
        pausedForFullscreenOpening = nil
        openingPresentation.cancel()
        finishFullscreenOpeningVisibility()
        if playerView.boolProperty("pause") != true { playerView.pause() }
        savePosition()
        updateSleepActivity(paused: true)
    }

    private func suspendAutomaticPiPForSleep() {
        spaceChangeTimer?.invalidate()
        spaceChangeTimer = nil
        // A display occlusion may arrive just before willSleep. Dismiss
        // that automatic PiP without raising the player or animating back.
        if isAutomaticPiP { exitPiP(forSleep: true) }
        autoPiPSpace = AutoPiPSpace()
    }

    private func rebaseAutomaticPiPAfterSleep() {
        guard !playbackPower.suppressAutomaticPiP else { return }
        autoPiPSpace = AutoPiPSpace(wasOnSpace: window.isOnActiveSpace)
        if isFullscreenSettled { scheduleSpaceCheck() }
    }

    @objc private func activeSpaceDidChange() {
        guard !playbackPower.suppressAutomaticPiP, isFullscreenSettled,
              isAutomaticPiP || !isPiPActive else { return }
        scheduleSpaceCheck()
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        guard (notification.object as? NSWindow) === window,
              !playbackPower.suppressAutomaticPiP else { return }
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
        guard !playbackPower.suppressAutomaticPiP else { return }
        spaceChangeTimer?.invalidate()
        spaceChangeTimer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.spaceChangeTimer = nil
            self.checkFullscreenSpace()
        }
    }

    private func checkFullscreenSpace() {
        guard !playbackPower.suppressAutomaticPiP, isFullscreenSettled,
              window.styleMask.contains(.fullScreen) else { return }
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

    private func exitPiP(forSleep: Bool = false) {
        guard isPiPActive, let pip = pipController else { return }
        let automatic = isAutomaticPiP
        let video = pipVideo
        if forSleep {
            pip.replacementWindow = nil
        } else if !automatic || window.isOnActiveSpace {
            pip.replacementWindow = window
            pip.replacementRect = window.frame
        }
        clearPiPState()
        if let video { pip.dismiss(video) }
        restoreWindowHierarchy(bringForward: !automatic && !forSleep)
        if !forSleep { hudOverlay.showStateFeedback("Picture in Picture off", symbol: "pip.exit") }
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
        playerContainer.addSubview(playerView, positioned: .below, relativeTo: hudOverlay)
        NSLayoutConstraint.activate([
            playerView.leadingAnchor.constraint(equalTo: playerContainer.leadingAnchor),
            playerView.trailingAnchor.constraint(equalTo: playerContainer.trailingAnchor),
            playerView.topAnchor.constraint(equalTo: playerContainer.topAnchor),
            playerView.bottomAnchor.constraint(equalTo: playerContainer.bottomAnchor),
        ])
        placeStateFeedback(inPiP: false)
        hudOverlay.playbackFeedback.dismiss()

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
        hudOverlay.showStateFeedback("Picture in Picture off", symbol: "pip.exit")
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
            return window != nil && window.attachedSheet == nil && NSApp.modalWindow == nil
                && Self.settingsDestination(hasCurrentFile: currentFilePath != nil,
                                            isFileLoaded: hudOverlay?.isFileLoaded == true,
                                            isPiPActive: isPiPActive) != .unavailable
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
             #selector(toggleHUDFromMenu), #selector(togglePlaylistFromMenu),
             #selector(togglePiPFromMenu),
             #selector(closeVideo):
            if NSApp.keyWindow is LibraryItemInfoNativeWindow { return menuItem.action == #selector(closeVideo) }
            // Disabled items don't match key equivalents, which also keeps
            // single-letter shortcuts from firing while a sheet owns focus.
            guard window?.attachedSheet == nil, NSApp.modalWindow == nil else { return false }
            guard Self.settingsAllowPlaybackShortcut(menuItem, settingsOpen: isSettingsOpen) else {
                return false
            }
            if libraryPlaybackMode == .single,
               [#selector(playNext), #selector(playPrev), #selector(togglePlaylistFromMenu)].contains(menuItem.action) { return false }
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
            showLicences()
        case .alertThirdButtonReturn:
            showSourceCode()
        default:
            break
        }
    }

    private func showLicences() {
        if let notices = Bundle.main.url(forResource: "LICENSES", withExtension: "md") {
            NSWorkspace.shared.open(notices)
        } else if let licenceURL = URL(string: "https://github.com/vidplabs/vidp/blob/main/LICENSES.md") {
            NSWorkspace.shared.open(licenceURL)
        }
    }

    private func showSourceCode() {
        if let sourceURL = URL(string: "https://github.com/vidplabs/vidp") {
            NSWorkspace.shared.open(sourceURL)
        }
    }

    @objc private func checkForUpdates() {
        guard updaterController?.updater.canCheckForUpdates == true else { return }
        updaterController?.checkForUpdates(nil)
    }

    @objc private func showSupportDialog() {
        guard let window, window.attachedSheet == nil, NSApp.modalWindow == nil else { return }
        hudVideoClick.cancel()
        let alert = makeAlert()
        HUDSupportDialog.configure(alert)
        let monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak window, weak alert] event in
            guard let window, let alert, NSApp.modalWindow === alert.window,
                  event.window === window else { return event }
            NSApp.stopModal(withCode: .alertSecondButtonReturn)
            return nil
        }
        defer { if let monitor { NSEvent.removeMonitor(monitor) } }
        let response = runModalPaused { alert.runModal() }
        if response == .alertFirstButtonReturn { NSWorkspace.shared.open(Self.supportURL) }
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
    private func open(path suppliedPath: String, advancingPlaylist: Bool = false,
                      replacingPlaylist: [HUDPlaylistSource]? = nil,
                      libraryMode: LibraryPlaybackRequest.Mode? = nil,
                      startOver: Bool = false) -> Bool {
        // A user-confirmed Library disk action owns the files until completion.
        guard homepageView?.isDiskActionActive != true else { NSSound.beep(); return false }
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
        recordQueueDeparture()
        resetPlaybackLoad(startOver: startOver)
        let prefersFullscreen = UserDefaults.standard.bool(forKey: PlaybackOpeningPresentation.defaultsKey)
        openingPresentation.begin(fullscreen: prefersFullscreen, advancingPlaylist: advancingPlaylist)
        if prefersFullscreen, !advancingPlaylist, !window.styleMask.contains(.fullScreen),
           fullscreenTransition == nil, !isPiPActive {
            beginFullscreenOpeningVisibility()
        }
        // Capture the homepage size only when opening from it while windowed;
        // overwriting here with a video-sized or fullscreen frame is what leaked
        // the video size into the homepage.
        if savedWindowSize == nil, !window.styleMask.contains(.fullScreen) {
            savedWindowSize = hasShownWindow
                ? (window.contentView?.bounds.size ?? Self.homepageContentSize)
                : Self.homepageContentSize
        }
        if !advancingPlaylist {
            explicitPlaylist = replacingPlaylist
            libraryPlaybackMode = libraryMode
        }
        hudOverlay.playlistAvailable = libraryPlaybackMode != .single
        reopenQueueAfterLoad = advancingPlaylist && (hudOverlay?.isQueueOpen == true || reopenQueueAfterLoad)
        hudVideoClick.cancel()
        hudOverlay?.setFileLoaded(false)
        currentVideoAspectRatio = nil
        let filename = URL(fileURLWithPath: path).lastPathComponent
        let parsed = MediaNameParser.parse(filename: filename)
        hudOverlay?.setMediaMetadata(parsed, fallbackTitle: (filename as NSString).deletingPathExtension)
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
        pendingPlaylistFeedback = nil
        currentFilePath = path
        updateRemoteQueueCommands()
        autoDeleteWitness = LibraryAutoDeleteOpenWitness.capture(path: path)
        if let witness = autoDeleteWitness {
            // Withdraw pending deletion immediately on opening this exact
            // physical version, without requiring the scanner to be idle.
            Task { @MainActor [weak self] in
                guard let self else { return }
                do { if try await self.libraryScanner.store.autoDeletePlaybackOpened(witness) { self.libraryScanner.publishLibraryItemChange() } }
                catch { NSLog("vidp: Auto-delete reopen bookkeeping unavailable") }
            }
        }
        homepageView.setPlaybackActive(true)
        if advancingPlaylist { playerView.unpause() }
        playerView.load(path: path, continuingQueue: advancingPlaylist)
        startPositionTimer()
        return true
    }

    private func closeCurrentVideo() {
        savePosition()
        recordQueueDeparture()
        resetPlaybackLoad()
        // Explicitly closing playback must also restore the window hidden by manual PiP.
        // exitPiP retains the existing automatic/manual Space restoration behavior.
        if isPiPActive { exitPiP() }
        saveVolume()
        positionTimer?.invalidate()
        playerView.stop()
        hudOverlay.dismissSettingsPopover(restoreFocus: false)
        hudVideoClick.cancel()
        hudOverlay.setFileLoaded(false)
        currentFilePath = nil
        explicitPlaylist = nil
        libraryPlaybackMode = nil
        updateRemoteQueueCommands()
        reopenQueueAfterLoad = false
        let needsFullscreenExit = savedWindowSize != nil
            && (window.styleMask.contains(.fullScreen) || fullscreenTransition != nil)
        homepageView.setPlaybackActive(false, deferLibraryToolbar: needsFullscreenExit)
        libraryScanner.reloadAfterPlayback(using: playbackLibrary)
        // Fullscreen can't resize in place. Exit it only when the homepage was
        // windowed; windowDidExitFullScreen restores its size.
        if needsFullscreenExit {
            // Do not toggle a native transition already in flight. If entering,
            // didEnter requests the exit; if exiting, didExit completes the return.
            window.alphaValue = 0
            let transition = deferredLibraryReturn.begin()
            if fullscreenTransition == nil { window.toggleFullScreen(nil) }
            // Native fullscreen can fail silently. A bounded fallback
            // restores the Library toolbar and the window's visibility.
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                guard let self, self.deferredLibraryReturn.isCurrent(transition) else { return }
                let isFullscreen = self.window.styleMask.contains(.fullScreen)
                self.fullscreenTransition = nil
                self.resizeAfterOpeningFullscreenExit = false
                if isFullscreen {
                    self.resumeTrackingFullscreenSpace()
                } else if self.currentFilePath == nil {
                    self.restoreDeferredLibrarySize()
                }
                self.homepageView.setLibraryFullscreenToolbarSuppressed(isFullscreen)
                self.finishDeferredLibraryReturn()
            }
            return
        }
        if window.styleMask.contains(.fullScreen) { return }
        if let size = savedWindowSize {
            window.setContentSize(size)
            window.center()
        }
        savedWindowSize = nil
    }

    func windowWillEnterFullScreen(_ notification: Notification) {
        openingPresentation.nativeTransitionWillBegin()
        fullscreenTransition = .entering
        homepageView.setLibraryFullscreenToolbarSuppressed(true)
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        fullscreenTransition = nil
        homepageView.setLibraryFullscreenToolbarSuppressed(true)
        hudOverlay.updateFullscreenControl(isFullscreen: true, showFeedback: true)
        hudOverlay.needsLayout = true
        resumeTrackingFullscreenSpace()
        if fullscreenOpeningVisibility.isHidden {
            // Let the loaded player draw at fullscreen size before exposing
            // the window. This never changes the windowed opening path.
            playerView.playerLayer?.setNeedsDisplay()
            playerView.playerLayer?.displayIfNeeded()
            finishFullscreenOpeningVisibility()
        }
        if currentFilePath == nil, !deferredLibraryReturn.maySettleOnFailure {
            window.toggleFullScreen(nil)
            return
        }
        applyOpeningPresentationIfReady()
    }

    func windowWillExitFullScreen(_ notification: Notification) {
        openingPresentation.nativeTransitionWillBegin()
        fullscreenTransition = .exiting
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
        fullscreenTransition = nil
        hudOverlay.updateFullscreenControl(isFullscreen: false, showFeedback: true)
        hudOverlay.needsLayout = true
        // Restore the windowed frame before mounting the native Library
        // toolbar. Attaching it in fullscreen briefly shows the title-bar
        // window independently of the hidden player window.
        if currentFilePath == nil { restoreDeferredLibrarySize() }
        else if resizeAfterOpeningFullscreenExit, let aspect = currentVideoAspectRatio {
            // If the Library itself was fullscreen, capture its restored
            // windowed geometry before fitting the newly opened video.
            if savedWindowSize == nil { savedWindowSize = window.contentView?.bounds.size }
            resizeWindowedVideo(aspect: aspect)
        }
        resizeAfterOpeningFullscreenExit = false
        homepageView.setLibraryFullscreenToolbarSuppressed(false)
        finishDeferredLibraryReturn()
        applyOpeningPresentationIfReady()
    }

    private func restoreDeferredLibrarySize() {
        guard let size = savedWindowSize else { return }
        window.setContentSize(size)
        window.center()
        savedWindowSize = nil
    }

    private func finishDeferredLibraryReturn() {
        let needsLayout = homepageView.hasDeferredLibraryToolbar
        homepageView.finishDeferredLibraryToolbar()
        if needsLayout { homepageView.layoutSubtreeIfNeeded() }
        if !fullscreenOpeningVisibility.isHidden { window.alphaValue = 1 }
        deferredLibraryReturn.finish()
    }

    func windowDidFailToEnterFullScreen(_ window: NSWindow) {
        fullscreenTransition = nil
        finishFullscreenOpeningVisibility()
        let isFullscreen = window.styleMask.contains(.fullScreen)
        if !isFullscreen, currentFilePath == nil, !deferredLibraryReturn.maySettleOnFailure {
            restoreDeferredLibrarySize()
            homepageView.setLibraryFullscreenToolbarSuppressed(false)
            finishDeferredLibraryReturn()
        } else {
            homepageView.setLibraryFullscreenToolbarSuppressed(isFullscreen)
        }
    }

    // Takes NSWindow, not Notification, or AppKit never calls it — and a mismatch
    // only warns. Kept in the class body so that warning stays the signal.
    func windowDidFailToExitFullScreen(_ window: NSWindow) {
        // AppKit may report a failed exit while the native animation is
        // still proceeding to didExit. In that interval the fullscreen bit
        // can already be clear, but the window has not regained Library size.
        // A pending Library return must wait for didExit or its watchdog.
        guard deferredLibraryReturn.maySettleOnFailure else { return }
        fullscreenTransition = nil
        resizeAfterOpeningFullscreenExit = false
        let isFullscreen = window.styleMask.contains(.fullScreen)
        if isFullscreen { resumeTrackingFullscreenSpace() }
        homepageView.setLibraryFullscreenToolbarSuppressed(isFullscreen)
        finishDeferredLibraryReturn()
    }

    func windowDidResignKey(_ notification: Notification) {
        hudOverlay?.dismissSettingsPopover(restoreFocus: false)
    }

    func windowDidBecomeKey(_ notification: Notification) {
        // A key callback can precede completion of the native fullscreen
        // animation. Keep the toolbar and window hidden until it completes.
        guard window.alphaValue < 1, deferredLibraryReturn.maySettleOnFailure,
              !fullscreenOpeningVisibility.isHidden else { return }
        window.alphaValue = 1
    }

    private func recordQueueDeparture(reachedEnd: Bool = false) {
        guard let path = loadedQueuePath, let playerView, path == currentFilePath else { return }
        loadedQueuePath = nil
        queueProgress.recordDeparture(path: path, position: playerView.doubleProperty("time-pos"),
                                        duration: playerView.doubleProperty("duration"), reachedEnd: reachedEnd)
    }

    private func resetPlaybackLoad(startOver: Bool = false) {
        finishFullscreenOpeningVisibility()
        playbackLoad = UUID()
        openingPresentation.cancel()
        currentLibraryMetadata = nil
        queueMetadata.invalidate()
        autoDeleteCandidateRefresh = UUID()
        autoDeleteCandidate = nil
        autoDeleteWitness = nil
        hudOverlay?.autoDeleteEnabled = nil
        resumeGate = PlaybackResumeGate(startOver: startOver)
        applyingSavedSeek = false
        chosenTracks.removeAll()
        lastPlaybackDuration = nil
        savedQueuePositions.removeAll()
    }

    private func savePosition(reachedEnd: Bool = false) {
        guard let path = loadedQueuePath, path == currentFilePath, path == playerView?.actualPlaybackPath,
              reachedEnd || (resumeGate.canCheckpoint && hudOverlay?.isDraggingProgress != true
                  && playerView?.boolProperty("seeking") != true),
              let duration = playerView?.doubleProperty("duration") ?? lastPlaybackDuration,
              duration.isFinite, duration > 0 else { return }
        lastPlaybackDuration = duration
        guard let position = reachedEnd ? duration : playerView?.doubleProperty("time-pos"),
              position.isFinite, position >= 0 else { return }
        savedQueuePositions[path] = min(position, duration)
        // Notify only after an actual committed canonical watched transition
        // or a checkpoint releasing a persisted replay/cancel suppression.
        // Unchanged periodic progress does not revalidate the whole Library.
        playbackLibrary.savePosition(path: path, position: position, duration: duration) { [weak self] in
            Task { @MainActor in await self?.libraryScanner.refreshAutoDeleteEligibility(afterCheckpoint: true) }
        }
    }

    private func saveTrack(property: String, id: Int) {
        guard let path = loadedQueuePath, path == currentFilePath, path == playerView?.actualPlaybackPath,
              property == "aid" || property == "sid" else { return }
        let track: LibraryPlaybackSession.Track = property == "aid" ? .audio : .subtitle
        chosenTracks.insert(track)
        playbackLibrary.saveTrack(path: path, track: track, id: id)
    }

    private func restorePlayback(for path: String) {
        let load = playbackLoad
        playerView.restoreSavedTracks()
        // Playback proceeds immediately. Never apply a stale resume if storage
        // is slow, a newer file has opened, or the viewer already sought.
        let deadline = DispatchTime.now() + 1
        playbackLibrary.beginPlayback(path: path, metadata: { [weak self] media in
            guard let self, let media, self.playbackLoad == load, self.loadedQueuePath == path,
                  self.currentFilePath == path, self.playerView.actualPlaybackPath == path else { return }
            // Only the active loaded item can replace the existing filename
            // fallback. Reuse the existing capsule/geometry and controls.
            self.currentLibraryMetadata = media
            let filename = (path as NSString).lastPathComponent
            self.hudOverlay.setMediaMetadata(media, fallbackTitle: (filename as NSString).deletingPathExtension)
            self.updateNowPlayingInfo()
            if self.hudOverlay.isQueueOpen, let snapshot = self.currentQueueSnapshot() {
                self.hudOverlay.updateQueueSnapshot(snapshot)
            }
        }) { [weak self] states in
            guard let self, self.playbackLoad == load, self.loadedQueuePath == path,
                  self.playerView.actualPlaybackPath == path else { return }
            let state = states?[path]
            if let state, self.savedQueuePositions[path] == nil {
                self.savedQueuePositions[path] = state.position
            }
            let isTimely = DispatchTime.now() <= deadline
            let position = state?.resumePosition ?? 0
            let duration = self.playerView.doubleProperty("duration")
            // Legacy positions have no saved duration. Apply the watched rule
            // using the loaded file before deciding whether a resume is usable.
            let hasBookmark = position > 0 && (state?.duration != nil
                || (duration.map { $0 <= 0 || (position / $0 < 0.9 && $0 - position >= 180) } ?? true))
            let shouldSeek = self.resumeGate.resolveLookup(succeeded: states != nil,
                hasBookmark: hasBookmark, beforeDeadline: isTimely, scrubbing: self.hudOverlay.isDraggingProgress)
            if isTimely, let state {
                self.playerView.restoreSavedTracks(audio: state.audioTrackID, subtitle: state.subtitleTrackID,
                    restoreAudio: !self.chosenTracks.contains(.audio),
                    restoreSubtitle: !self.chosenTracks.contains(.subtitle))
            }
            if shouldSeek {
                self.applyingSavedSeek = true
                defer { self.applyingSavedSeek = false }
                self.playerView.seekAbsolute(position)
            }
        }
    }

    private func loadQueueMetadata(paths: [String], generation: UUID) {
        let load = playbackLoad
        let request = playbackLibrary.loadQueueMetadata(paths: paths) { [weak self] metadata in
            guard let self, self.playbackLoad == load, self.hudOverlay.isQueueOpen,
                  self.queueMetadata.resolve(metadata, generation: generation) else { return }
            if let snapshot = self.currentQueueSnapshot() { self.hudOverlay.updateQueueSnapshot(snapshot) }
        }
        queueMetadata.track(request, generation: generation)
    }

    private func loadQueuePositions(paths: [String]) {
        let load = playbackLoad
        playbackLibrary.load(paths: paths) { [weak self] states in
            guard let self, let states, self.playbackLoad == load, self.hudOverlay.isQueueOpen else { return }
            for (path, state) in states where self.savedQueuePositions[path] == nil {
                self.savedQueuePositions[path] = state.position
            }
            if let snapshot = self.currentQueueSnapshot() { self.hudOverlay.updateQueueSnapshot(snapshot) }
        }
    }

    private func startPositionTimer() {
        positionTimer?.invalidate()
        positionTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            guard let self else { return }
            if self.playerView?.boolProperty("pause") == false { self.savePosition() }
            self.updateNowPlayingInfo()
        }
    }

    // MARK: - Auto-delete after watching (explicit per-file/series opt-in)

    private func refreshAutoDeleteCandidate(path: String, load: UUID) {
        guard let witness = autoDeleteWitness else { return }
        let refresh = UUID()
        autoDeleteCandidateRefresh = refresh
        Task { @MainActor [weak self] in
            guard let self else { return }
            let candidate = try? await self.libraryScanner.store.autoDeleteCandidate(path: path)
            guard self.autoDeleteCandidateRefresh == refresh, self.playbackLoad == load, self.loadedQueuePath == path,
                  self.playerView.actualPlaybackPath == path else { return }
            let verified = candidate.flatMap { $0.matches(witness) ? $0 : nil }
            self.autoDeleteCandidate = verified
            self.hudOverlay.autoDeleteEnabled = verified?.enabled
        }
    }

    private func toggleAutoDelete() {
        guard !autoDeleteTogglePending, let candidate = autoDeleteCandidate,
              let path = loadedQueuePath, path == currentFilePath,
              playerView.actualPlaybackPath == path else { return }
        let load = playbackLoad
        autoDeleteTogglePending = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.autoDeleteTogglePending = false }
            do {
                // The same master-gated, identity-verified store is used by
                // both playback and detail screens. No per-item modal/pause.
                if candidate.enabled {
                    try await self.libraryScanner.store.disableAutoDelete(candidate)
                } else {
                    try await self.libraryScanner.store.enableAutoDelete(candidate)
                }
                self.libraryScanner.publishLibraryItemChange()
                guard self.playbackLoad == load, self.loadedQueuePath == path,
                      self.currentFilePath == path else { return }
                self.hudOverlay.showStateFeedback(candidate.enabled ? "Auto-delete disabled"
                    : "Auto-delete enabled for this \(candidate.isSeries ? "series" : "movie")", symbol: "trash")
                self.refreshAutoDeleteCandidate(path: path, load: load)
            } catch {
                NSLog("vidp: Auto-delete operation unavailable: %@", error.localizedDescription)
                guard self.playbackLoad == load, self.loadedQueuePath == path else { return }
                self.hudOverlay.showStateFeedback("Auto-delete unavailable", symbol: "exclamationmark.triangle")
                self.refreshAutoDeleteCandidate(path: path, load: load)
            }
        }
    }

    private func presentAutoDeleteError(_ error: Error) {
        NSLog("vidp: Auto-delete operation unavailable: %@", error.localizedDescription)
        // This reports an idle scheduler's actual disk/cleanup warning, not
        // per-item opt-in. Never interrupt an active playback session.
        guard currentFilePath == nil, let window, window.isVisible, window.attachedSheet == nil else { return }
        NSAlert(error: error).beginSheetModal(for: window)
    }

    private func runAutoDeleteIfIdle() {
        guard !autoDeleteWorking, !waitingForPlaybackFlush, currentFilePath == nil, !libraryScanner.isScanning else { return }
        autoDeleteWorking = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.autoDeleteWorking = false }
            // Reconcile persisted eligibility at startup or when it changes,
            // without waking every enrolled file on an unchanged idle tick.
            // Default-off or no due work must never gate ordinary playback.
            guard (try? await self.libraryScanner.pollAutoDelete()) == true,
                  self.currentFilePath == nil, !self.libraryScanner.isScanning,
                  !self.waitingForPlaybackFlush, self.homepageView.beginAutomaticDiskAction() else { return }
            self.libraryScanner.setAutoDeleteExecuting(true)
            defer { self.libraryScanner.setAutoDeleteExecuting(false); self.homepageView.endAutomaticDiskAction() }
            await withCheckedContinuation { continuation in self.playbackLibrary.flush { continuation.resume() } }
            guard self.currentFilePath == nil, !self.libraryScanner.isScanning, !self.waitingForPlaybackFlush else { return }
            do {
                let result = try await self.libraryScanner.store.processAutoDeleteDue()
                if result.changed {
                    self.queueProgress.removePermanentlyDeleted(paths: result.deletedPaths)
                    self.libraryScanner.setAutoDeleteExecuting(false)
                    self.libraryScanner.publishLibraryItemChange()
                }
                if !result.warnings.isEmpty {
                    self.presentAutoDeleteError(NSError(domain: "Vidp.AutoDelete", code: 1,
                        userInfo: [NSLocalizedDescriptionKey: result.warnings.joined(separator: "\n")]))
                }
            } catch { NSLog("vidp: Auto-delete scheduler deferred (\(type(of: error)))") }
        }
    }

    private func saveVolume() {
        guard let playerView else { return }
        if let vol = playerView.doubleProperty("volume") {
            UserDefaults.standard.set(PlayerVolumePolicy.globalLevel(Int(vol)), forKey: "volume")
        }
    }

    private func restoreVolume() {
        guard let playerView else { return }
        guard UserDefaults.standard.object(forKey: "volume") != nil else { return }
        let vol = PlayerVolumePolicy.globalLevel(UserDefaults.standard.integer(forKey: "volume"))
        playerView.setProperty("volume", "\(vol)")
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !isPiPActive
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if waitingForPlaybackFlush { return .terminateLater }
        savePosition()
        positionTimer?.invalidate()
        autoDeleteTimer?.invalidate()
        waitingForPlaybackFlush = true
        let finish: () -> Void = { [weak self, weak sender] in
            guard let self, self.waitingForPlaybackFlush else { return }
            self.waitingForPlaybackFlush = false
            sender?.reply(toApplicationShouldTerminate: true)
        }
        // AppKit can run a modal loop while waiting for .terminateLater.
        // Main-queue blocks cannot reenter a quit initiated on that queue.
        let modes: [RunLoop.Mode] = [.default, .modalPanel, .eventTracking]
        let timeout = Timer(timeInterval: 1, repeats: false) { _ in finish() }
        for mode in modes { RunLoop.main.add(timeout, forMode: mode) }
        playbackLibrary.flush {
            RunLoop.main.perform(inModes: modes) { finish() }
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        spaceChangeTimer?.invalidate()
        autoDeleteTimer?.invalidate()
        if let playbackShortcutMonitor {
            NSEvent.removeMonitor(playbackShortcutMonitor)
            self.playbackShortcutMonitor = nil
        }
        hudVideoClick.cancel()
        if let fullscreenClickMonitor {
            NSEvent.removeMonitor(fullscreenClickMonitor)
            self.fullscreenClickMonitor = nil
        }
        positionTimer?.invalidate()
        recordQueueDeparture()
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
        playerView.hideOverlay()
        // Avoid resizing the native window in either fullscreen animation.
        if fullscreenTransition == nil, !window.styleMask.contains(.fullScreen) {
            resizeWindowedVideo(aspect: aspect)
            revealHomepage()
        }
        applyOpeningPresentationIfReady()
    }

    private func resizeWindowedVideo(aspect: CGFloat) {
        guard let screen = window.screen ?? NSScreen.main else { return }
        let maxW = max(320, screen.visibleFrame.width * 0.9)
        let maxH = screen.visibleFrame.height * 0.9
        var size = CGSize(width: maxW, height: maxW / aspect)
        if size.height > maxH {
            size = CGSize(width: maxH * aspect, height: maxH)
        }
        window.setContentSize(size)
        window.center()
    }

    private func applyOpeningPresentationIfReady(allowMissingVideoSize: Bool = false) {
        guard !playbackPower.systemSleeping, hasShownWindow, let path = currentFilePath, loadedQueuePath == path,
              hudOverlay.isFileLoaded, homepageView.isPlaybackActive,
              fullscreenTransition == nil,
              currentVideoAspectRatio != nil || allowMissingVideoSize else { return }
        let isFullscreen = window.styleMask.contains(.fullScreen)
        guard openingPresentation.takeToggle(isFullscreen: isFullscreen, isPiPActive: isPiPActive) else { return }
        resizeAfterOpeningFullscreenExit = isFullscreen
        if !isFullscreen, fullscreenOpeningVisibility.isHidden, playerView.boolProperty("pause") == false {
            pausedForFullscreenOpening = playbackLoad
            playerView.pause()
        }
        window.toggleFullScreen(nil)
    }

    private func beginFullscreenOpeningVisibility() {
        let token = fullscreenOpeningVisibility.begin()
        window.alphaValue = 0
        // Failed loads/Space animations may not deliver their completion.
        // Never leave the only app window hidden indefinitely.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, self.fullscreenOpeningVisibility.isCurrent(token) else { return }
            self.finishFullscreenOpeningVisibility()
        }
    }

    private func finishFullscreenOpeningVisibility() {
        guard fullscreenOpeningVisibility.finish() else { return }
        if deferredLibraryReturn.maySettleOnFailure { window.alphaValue = 1 }
        if pausedForFullscreenOpening == playbackLoad, !playbackPower.systemSleeping {
            playerView.unpause()
        }
        pausedForFullscreenOpening = nil
    }

    private func updateNowPlayingInfo() {
        guard let playerView, let path = currentFilePath else { return }
        let info = PlayerNowPlayingInfo.make(path: path, library: currentLibraryMetadata,
            isPaused: isPaused, elapsed: playerView.doubleProperty("time-pos"),
            duration: playerView.doubleProperty("duration"))
        let center = MPNowPlayingInfoCenter.default()
        center.nowPlayingInfo = info
        center.playbackState = isPaused ? .paused : .playing
    }

    func playerDidChangeSpeed(_ speed: Double) {
        hudOverlay.updateSettingsSpeed(speed)
    }

    func playerDidUpdatePlaybackState(isPaused: Bool) {
        if playbackPower.systemSleeping, !isPaused, currentFilePath != nil {
            playerView.pause()
            return
        }
        self.isPaused = isPaused
        if isPaused { savePosition() }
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
        loadedQueuePath = nil
        resetPlaybackLoad()
        if isAutomaticPiP { exitPiP() }
        hudVideoClick.cancel()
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
        savePosition(reachedEnd: true)
        recordQueueDeparture(reachedEnd: true)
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

    private func updateRemoteQueueCommands() {
        let center = MPRemoteCommandCenter.shared()
        if libraryPlaybackMode == .single {
            center.nextTrackCommand.isEnabled = false
            center.previousTrackCommand.isEnabled = false
        } else {
            // Preserve existing external and opt-in folder queue behavior.
            center.nextTrackCommand.isEnabled = true
            center.previousTrackCommand.isEnabled = true
        }
    }

    func playerHasNext() -> Bool {
        guard let (files, idx) = adjacentFiles() else { return false }
        return files.indices.contains(idx + 1)
    }

    /// Walk in the requested direction, skipping candidates that vanish after listing.
    @discardableResult
    private func playAdjacent(offset: Int) -> Bool {
        guard offset == -1 || offset == 1, let (files, index) = adjacentFiles() else { return false }
        var candidate = index + offset
        while files.indices.contains(candidate) {
            let path = files[candidate]
            if HUDPlaylistSource.isFile(path), open(path: path, advancingPlaylist: true) { return true }
            candidate += offset
        }
        return false
    }

    private func open(paths: [String]) {
        guard homepageView?.isDiskActionActive != true else { NSSound.beep(); return }
        let selection = HUDPlaylistSource.resolveSelection(paths.map { UpdatePlaybackHandoff.absolutePath(for: $0) })
        let files = HUDPlaylistSource.paths(from: selection.sources, extensions: vidExts)
        for path in files where HUDPlaylistSource.isFile(path) {
            if open(path: path, replacingPlaylist: selection.explicit) { return }
        }
        revealHomepage()
    }

    private func adjacentFiles() -> ([String], Int)? {
        guard libraryPlaybackMode != .single, let currentFilePath else { return nil }
        let sources = explicitPlaylist ?? [.folder((currentFilePath as NSString).deletingLastPathComponent)]
        let paths = libraryPlaybackMode == .series
            ? HUDPlaylistSource.prevalidatedFilePaths(from: sources)
            : HUDPlaylistSource.paths(from: sources, extensions: vidExts, retaining: currentFilePath)
        let currentKey = HUDQueueSnapshot.pathIdentity(currentFilePath)
        guard let index = paths.firstIndex(where: { HUDQueueSnapshot.pathIdentity($0) == currentKey }) else { return nil }
        return (paths, index)
    }

    private func currentQueueSnapshot() -> HUDQueueSnapshot? {
        guard libraryPlaybackMode != .single, let currentFilePath else { return nil }
        let paths = adjacentFiles()?.0 ?? [currentFilePath]
        var metadata = queueMetadata.values
        // The playing row uses the exact same resolution as the player title.
        metadata[HUDQueueSnapshot.pathIdentity(currentFilePath)] = currentLibraryMetadata
        return HUDQueueSnapshot(paths: paths, currentPath: currentFilePath,
                                progress: queueProgress.fractions, savedPositions: savedQueuePositions,
                                indexedMetadata: metadata)
    }

    func playerDidFileLoad() {
        guard let path = currentFilePath, playerView.currentPath == path else { return }
        loadedQueuePath = path
        lastPlaybackDuration = playerView.doubleProperty("duration")
        restorePlayback(for: path)
        hudOverlay.setFileLoaded(true)
        refreshAutoDeleteCandidate(path: path, load: playbackLoad)
        hudOverlay.refreshTrackButtons()
        if reopenQueueAfterLoad {
            reopenQueueAfterLoad = false
            hudOverlay.toggleQueueSidebar()
        }
        hudOverlay.updateDockVolume(Int(playerView.doubleProperty("volume") ?? 100),
                                    muted: playerView.boolProperty("mute") ?? false)
        if let item = pendingPlaylistFeedback, item.path == path {
            pendingPlaylistFeedback = nil
            hudOverlay.showStateFeedback("Playing · \(item.title)", symbol: "play.fill")
        }
        updateNowPlayingInfo()
        applyOpeningPresentationIfReady()
        // Fallback when no size event arrives (audio-only); delayed so it can't
        // race the size event and reintroduce the flash.
        if !hasShownWindow || currentVideoAspectRatio == nil {
            let load = playbackLoad
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self, self.playbackLoad == load, self.currentFilePath == path else { return }
                self.revealHomepage()
                self.applyOpeningPresentationIfReady(allowMissingVideoSize: true)
            }
        }
    }

    func playerDidChangeSubtitleTrack() {
        guard hudOverlay?.isFileLoaded == true else { return }
        hudOverlay.refreshTrackButtons()
    }

    func playerDidAdjustVolume(_ volume: Int) {
        hudOverlay.updateDockVolume(volume, muted: playerView.boolProperty("mute") ?? false)
        hudOverlay.showVolumeIndicator(volume)
    }

    func playerDidSeek(seconds: Double, position: Double) {
        hudOverlay.showSkipIndicator(seconds: seconds, position: position)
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
    var textInputActive: () -> Bool = { false }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection([.command, .control, .option]).isEmpty {
            if settingsOpen() || textInputActive() { return false }
            if event.charactersIgnoringModifiers == " ", focusedButtonTakesSpace() { return false }
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// The native failure and key callbacks are not evidence of a completed
/// fullscreen-to-Library transition. Keep its token through restoration and
/// layout; a stale watchdog cannot settle a later transition.
struct LibraryFullscreenReturnGate {
    private var token: UUID?
    var maySettleOnFailure: Bool { token == nil }

    mutating func begin() -> UUID {
        let next = UUID()
        token = next
        return next
    }

    func isCurrent(_ candidate: UUID) -> Bool { token == candidate }
    mutating func finish() { token = nil }
}

/// One explicit open consumes one presentation preference, only after the
/// current video is loaded and the native window is ready. Queue advances
/// never force a view, and cancellation invalidates unconsumed preferences.
struct PlaybackOpeningPresentation {
    static let defaultsKey = "openVideosInFullscreen"
    private var desiredFullscreen: Bool?

    mutating func begin(fullscreen: Bool, advancingPlaylist: Bool) {
        desiredFullscreen = advancingPlaylist ? nil : fullscreen
    }

    mutating func cancel() { desiredFullscreen = nil }

    /// Native will-enter/exit catches the menu, shortcut, green button and
    /// other native fullscreen entry points before completion. An automatic
    /// opening request already consumed its preference before toggling, so
    /// this only invalidates a still-pending choice on a newer transition.
    mutating func nativeTransitionWillBegin() { cancel() }

    mutating func takeToggle(isFullscreen: Bool, isPiPActive: Bool) -> Bool {
        guard let desiredFullscreen else { return false }
        self.desiredFullscreen = nil
        return !isPiPActive && desiredFullscreen != isFullscreen
    }
}

/// Independent of the existing fullscreen-to-Library return gate: a stale
/// opening watchdog must never reveal a different playback's hidden window.
struct FullscreenOpeningVisibilityGate {
    private var token: UUID?
    var isHidden: Bool { token != nil }

    mutating func begin() -> UUID {
        let next = UUID()
        token = next
        return next
    }

    func isCurrent(_ candidate: UUID) -> Bool { candidate == token }

    @discardableResult
    mutating func finish() -> Bool {
        guard token != nil else { return false }
        token = nil
        return true
    }
}
