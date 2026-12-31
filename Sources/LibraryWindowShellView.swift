// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import SwiftUI
import UniformTypeIdentifiers
import VidpLibrary

enum LibraryStartLocation: String {
    case library, player
    static let defaultsKey = "libraryStartLocation"
}

/// The classic AppKit toolbar intercepts pointer events in its native hit
/// region; contemporary transparent toolbar chrome permits full-bleed detail.
/// Let the classic browse view respect the system's measured safe area instead
/// of adding any fixed toolbar height or altering the hero artwork.
enum LibraryBrowseChromePolicy {
    case system, classic

    var respectsNativeTopSafeArea: Bool {
        switch self {
        case .classic: return true
        case .system:
            if #available(macOS 26.0, *) { return false }
            return true
        }
    }

    func detailEdges(artworkBacked: Bool) -> Edge.Set {
        artworkBacked || !respectsNativeTopSafeArea ? .top : []
    }
}

/// Explicit command from the native app menu; ordinary playback return
/// changes visibility without requesting a navigation reset.
@MainActor
private final class LibraryHomeNavigationRequest: ObservableObject {
    @Published private(set) var generation = 0
    private(set) var destination: LibraryDestination?

    func requestHome() {
        destination = nil
        generation += 1
    }

    func requestDestination(_ value: LibraryDestination) {
        destination = value
        generation += 1
    }
}

/// Prevent a new file-open from racing a user-confirmed disk mutation.
@MainActor
final class LibraryDiskActionGate: ObservableObject {
    @Published var isActive = false {
        didSet { if isActive { invalidatePlaybackRequests() } }
    }
    private var playbackGeneration = UUID()

    func beginPlaybackRequest() -> UUID? {
        guard !isActive else { return nil }
        invalidatePlaybackRequests()
        return playbackGeneration
    }

    func invalidatePlaybackRequests() { playbackGeneration = UUID() }

    func isCurrentPlaybackRequest(_ generation: UUID) -> Bool {
        !isActive && playbackGeneration == generation
    }
}

@MainActor
final class LibraryWindowShellView: NSView {
    private let playerContainer: NSView
    private let library: NSHostingView<LibraryShellContent>
    private let homeRequest: LibraryHomeNavigationRequest
    private let diskActionGate = LibraryDiskActionGate()
    var isDiskActionActive: Bool { diskActionGate.isActive }
    /// Share the exact manual-removal gate with the idle auto-delete worker.
    func beginAutomaticDiskAction() -> Bool {
        guard !isPlaybackActive, !diskActionGate.isActive else { return false }
        diskActionGate.isActive = true
        return true
    }
    func endAutomaticDiskAction() { diskActionGate.isActive = false }
    private let openFiles: ([String]) -> Void
    private let openFromBeginning: (String) -> Void
    private var showingIdlePlayer: Bool
    private weak var libraryResponder: NSResponder?
    private weak var protectedSidebar: NSSplitViewItem?
    private var sidebarCollapseObservation: NSKeyValueObservation?
    private var previousMinimum: NSSize?
    private var suppressLibraryToolbarForFullscreen = false
    private lazy var libraryToolbar: NSToolbar = {
        let toolbar = NSToolbar(identifier: "Vidp.LibraryShell")
        toolbar.allowsUserCustomization = false
        return toolbar
    }()
    private(set) var isPlaybackActive = false
    private(set) var hasDeferredLibraryToolbar = false

    init(playerContainer: NSView, scanner: LibraryScanActions,
         startLocation: LibraryStartLocation = LibraryStartLocation(
            rawValue: UserDefaults.standard.string(forKey: LibraryStartLocation.defaultsKey) ?? ""
         ) ?? .library,
         initialDestination: LibraryDestination = .home,
         initialSearchQuery: String = "",
         browseChromePolicy: LibraryBrowseChromePolicy = .system,
         settingsAppActions: LibrarySettingsAppActions? = nil,
         settingsSuggestedPlaces: (() -> [URL])? = nil,
         openFromBeginning: @escaping (String) -> Void = { _ in },
         openLibraryPlayback: ((LibraryPlaybackRequest) -> Void)? = nil,
         flushPlaybackBeforeDiskAction: @escaping () async -> Void = {},
         clearPermanentQueueHistory: @escaping ([String]) -> Void = { _ in },
         openFiles: @escaping ([String]) -> Void) {
        self.playerContainer = playerContainer
        self.openFiles = openFiles
        self.openFromBeginning = openFromBeginning
        showingIdlePlayer = startLocation == .player
        let request = LibraryHomeNavigationRequest()
        homeRequest = request
        library = NSHostingView(rootView: LibraryShellContent(scanner: scanner, homeRequest: request, openFiles: openFiles,
                                                              initialDestination: initialDestination, initialSearchQuery: initialSearchQuery,
                                                              browseChromePolicy: browseChromePolicy,
                                                              settingsAppActions: settingsAppActions,
                                                              settingsSuggestedPlaces: settingsSuggestedPlaces,
                                                              openFromBeginning: openFromBeginning,
                                                              openLibraryPlayback: openLibraryPlayback,
                                                              diskActionGate: diskActionGate,
                                                              diskMutationAllowed: { playerContainer.isHidden },
                                                              flushPlaybackBeforeDiskAction: flushPlaybackBeforeDiskAction,
                                                              clearPermanentQueueHistory: clearPermanentQueueHistory))
        // AppKit owns the player window's size (including its explicit Library
        // minimum and the user's resize). SwiftUI's intrinsic-size negotiation
        // must not turn a destination's ideal content height into a window
        // resize. The four edge constraints below provide the viewport.
        library.sizingOptions = []
        super.init(frame: .zero)
        for surface in [playerContainer, library] {
            surface.translatesAutoresizingMaskIntoConstraints = false
            addSubview(surface)
            NSLayoutConstraint.activate([
                surface.leadingAnchor.constraint(equalTo: leadingAnchor),
                surface.trailingAnchor.constraint(equalTo: trailingAnchor),
                surface.topAnchor.constraint(equalTo: topAnchor),
                surface.bottomAnchor.constraint(equalTo: bottomAnchor),
            ])
        }
        registerForDraggedTypes([.fileURL])
        updateVisibility()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func setPlaybackActive(_ active: Bool, deferLibraryToolbar: Bool = false) {
        let wasPlaying = isPlaybackActive
        if active { diskActionGate.invalidatePlaybackRequests() }
        if active && !wasPlaying && !library.isHidden { libraryResponder = window?.firstResponder }
        isPlaybackActive = active
        hasDeferredLibraryToolbar = !active && deferLibraryToolbar
        if !active && wasPlaying { showingIdlePlayer = false }
        updateVisibility()
        if !active, wasPlaying, let responder = libraryResponder { window?.makeFirstResponder(responder) }
    }

    /// The empty native toolbar provides windowed titlebar chrome, but AppKit
    /// promotes it into a separate opaque fullscreen window over our content.
    /// Suppress it before the native Space transition and restore on exit.
    func setLibraryFullscreenToolbarSuppressed(_ suppressed: Bool) {
        suppressLibraryToolbarForFullscreen = suppressed
        updateVisibility()
    }

    /// The native fullscreen title bar is a separate AppKit window. Do not
    /// mount the Library toolbar while the player Space is animating out.
    func finishDeferredLibraryToolbar() {
        guard hasDeferredLibraryToolbar else { return }
        hasDeferredLibraryToolbar = false
        updateVisibility()
    }

    func showLibrary() {
        guard !isPlaybackActive else { return }
        showingIdlePlayer = false
        updateVisibility()
        homeRequest.requestHome()
    }

    /// Routes an explicit Library destination through the same selection path
    /// as a sidebar selection, without recreating the hosted split view.
    func selectLibraryDestination(_ destination: LibraryDestination) {
        guard !isPlaybackActive, !showingIdlePlayer else { return }
        homeRequest.requestDestination(destination)
    }

    /// Settings is a sidebar destination, not a separate window. Reveal it
    /// from idle Player without silently stopping any actual playback.
    func showLibrarySettings() {
        guard !isPlaybackActive else { return }
        showingIdlePlayer = false
        updateVisibility()
        homeRequest.requestDestination(.settings)
    }

    func showIdlePlayer() {
        guard !isPlaybackActive else { return }
        showingIdlePlayer = true
        updateVisibility()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateVisibility()
    }

    override func layout() {
        super.layout()
        guard !library.isHidden else { return }
        // SwiftUI owns the native split controller. Keep its Library sidebar
        // fixed and visible by setting only the supported AppKit item policy.
        preventLibrarySidebarCollapse(in: library)
    }

    @discardableResult
    private func preventLibrarySidebarCollapse(in view: NSView) -> Bool {
        if let split = view as? NSSplitView,
           let controller = split.delegate as? NSSplitViewController,
           controller.splitViewItems.count == 2,
           let item = controller.splitViewItems.first,
           item.behavior == .sidebar {
            if protectedSidebar !== item {
                protectedSidebar = item
                // SwiftUI can reapply its default item configuration after
                // native layout. Reassert the policy after that transaction.
                sidebarCollapseObservation = item.observe(\.canCollapse, options: [.new]) { [weak self] _, change in
                    guard change.newValue == true else { return }
                    Task { @MainActor [weak self] in
                        guard let self, let sidebar = self.protectedSidebar else { return }
                        if sidebar.canCollapse { sidebar.canCollapse = false }
                        if sidebar.isCollapsed { sidebar.isCollapsed = false }
                    }
                }
            }
            if item.canCollapse { item.canCollapse = false }
            if item.isCollapsed { item.isCollapsed = false }
            return true
        }
        return view.subviews.contains { preventLibrarySidebarCollapse(in: $0) }
    }

    private func updateVisibility() {
        let showPlayer = isPlaybackActive || showingIdlePlayer
        playerContainer.isHidden = !showPlayer
        library.isHidden = showPlayer
        guard let window else { return }
        if showPlayer {
            if window.toolbar === libraryToolbar { window.toolbar = nil }
            if let previousMinimum { window.minSize = previousMinimum }
            previousMinimum = nil
        } else if !hasDeferredLibraryToolbar {
            // Keep the Library's resize constraints independent of whether
            // AppKit's empty toolbar is mounted in the current presentation.
            if previousMinimum == nil { previousMinimum = window.minSize }
            if suppressLibraryToolbarForFullscreen || window.styleMask.contains(.fullScreen) {
                if window.toolbar === libraryToolbar { window.toolbar = nil }
            } else if window.toolbar !== libraryToolbar {
                window.toolbar = libraryToolbar
                window.toolbarStyle = .unified
            }
            window.minSize = LibraryHomeLayout.minimumWindowSize
        }
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        library.isHidden || isDiskActionActive || draggedPaths(sender).isEmpty ? [] : .copy
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let paths = draggedPaths(sender)
        guard !library.isHidden, !isDiskActionActive, !paths.isEmpty else { return false }
        openFiles(paths)
        return true
    }

    private func draggedPaths(_ sender: NSDraggingInfo) -> [String] {
        let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self],
                                                        options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        return urls.filter {
            (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true ||
                (UTType(filenameExtension: $0.pathExtension)?.conforms(to: .movie) ?? false) ||
                ["mkv", "webm", "avi"].contains($0.pathExtension.lowercased())
        }.map(\.path)
    }
}

private struct LibraryShellContent: View {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var scanner: LibraryScanActions
    @ObservedObject var homeRequest: LibraryHomeNavigationRequest
    let openFiles: ([String]) -> Void
    let openFromBeginning: (String) -> Void
    let openLibraryPlayback: ((LibraryPlaybackRequest) -> Void)?
    let browseChromePolicy: LibraryBrowseChromePolicy
    @State private var navigation = LibraryNavigation()
    @State private var folders: [LibraryFolderStore.Folder] = []
    @State private var indexedRows = LibraryItemRows()
    @State private var refreshGeneration = UUID()
    @State private var playbackRequestTask: Task<Void, Never>?
    @State private var query = ""
    @State private var searchSnapshot = UUID()
    @State private var searchResult: SearchResult?
    @State private var titleFilter = LibraryTitleFilter()
    @State private var titleFilterFocused = false
    @State private var selectedGenre: String?
    @State private var sidebarWidth = LibrarySidebarWidthCalibration()
    @State private var windowWidth = LibraryHomeLayout.windowSize.width
    @State private var homeOffset: CGFloat = 0
    @State private var heroHeight: CGFloat = 0
    @State private var seriesHeroHeight: CGFloat = 0
    @State private var seriesOffset: CGFloat = 0
    @State private var sort = Sort.recent
    @State private var pendingRemoval: LibraryFolderStore.Folder?
    @State private var folderScanVisit = LibraryFolderScanVisit()
    @State private var errorMessage: String?
    @ObservedObject private var edits: LibrarySettingsEdits
    @State private var itemInfoWindow: LibraryItemInfoWindow?
    @State private var openItemInfo: LibraryOpenItemInfo?
    @State private var infoProbeTask: Task<Void, Never>?
    @State private var focusedItem: LibraryItemSelection?
    @State private var toastMessage: String?
    @State private var toastGeneration = UUID()
    @State private var toastHovered = false
    @State private var toastOffersUndo = false
    @State private var lastUndo: ItemUndo?
    @ObservedObject private var diskActionGate: LibraryDiskActionGate
    private var diskActionInFlight: Bool { diskActionGate.isActive }
    private let settingsAppActions: LibrarySettingsAppActions?
    private let settingsSuggestedPlaces: (() -> [URL])?
    private let diskMutationAllowed: () -> Bool
    private let flushPlaybackBeforeDiskAction: () async -> Void
    private let clearPermanentQueueHistory: ([String]) -> Void

    private enum ItemUndo {
        case hidden(LibraryFolderStore.ItemActionTarget)
        case ignored(Int64)
        case classified(String)
        case trashed([LibraryTrashReceipt])
    }


    init(scanner: LibraryScanActions, homeRequest: LibraryHomeNavigationRequest, openFiles: @escaping ([String]) -> Void,
         initialDestination: LibraryDestination = .home, initialSearchQuery: String = "",
         browseChromePolicy: LibraryBrowseChromePolicy = .system,
         settingsAppActions: LibrarySettingsAppActions? = nil,
         settingsSuggestedPlaces: (() -> [URL])? = nil,
         openFromBeginning: @escaping (String) -> Void = { _ in },
         openLibraryPlayback: ((LibraryPlaybackRequest) -> Void)? = nil,
         diskActionGate: LibraryDiskActionGate,
         diskMutationAllowed: @escaping () -> Bool = { true },
         flushPlaybackBeforeDiskAction: @escaping () async -> Void = {},
         clearPermanentQueueHistory: @escaping ([String]) -> Void = { _ in }) {
        self.scanner = scanner
        self.settingsAppActions = settingsAppActions
        self.settingsSuggestedPlaces = settingsSuggestedPlaces
        _edits = ObservedObject(wrappedValue: scanner.settingsEdits)
        self.diskActionGate = diskActionGate
        self.diskMutationAllowed = diskMutationAllowed
        self.flushPlaybackBeforeDiskAction = flushPlaybackBeforeDiskAction
        self.clearPermanentQueueHistory = clearPermanentQueueHistory
        self.browseChromePolicy = browseChromePolicy
        self.openFromBeginning = openFromBeginning
        self.openLibraryPlayback = openLibraryPlayback
        self.homeRequest = homeRequest
        self.openFiles = openFiles
        var initial = LibraryNavigation()
        initial.select(initialDestination)
        _navigation = State(initialValue: initial)
        _query = State(initialValue: initialSearchQuery)
    }

    private struct RefreshKey: Equatable {
        let scan: Int
        let playback: Int
        let detail: LibraryDetailDestination?
    }

    private struct SearchKey: Equatable {
        let query: String
        let revision: Int
        let snapshot: UUID
    }
    private struct SearchResult {
        let key: SearchKey
        let ids: Set<Int64>
    }
    private var activeSearchKey: SearchKey? {
        guard navigation.destination == .search, navigation.detail == nil, !searchQuery.isEmpty else { return nil }
        return SearchKey(query: searchQuery, revision: scanner.revision, snapshot: searchSnapshot)
    }
    private var currentSearchIDs: Set<Int64>? {
        // A same-query database refresh must not unmount the results scroller.
        // The cached IDs still intersect the latest eligible browse projection;
        // deleted/hidden rows cannot survive that intersection. A different
        // query never reuses the preceding query's result.
        guard let key = activeSearchKey, searchResult?.key.query == key.query else { return nil }
        return searchResult?.ids
    }
    private func loadSearch(_ key: SearchKey?) async {
        guard let key else { return }
        do {
            let ids = try await scanner.store.searchMediaIDs(matching: key.query)
            guard !Task.isCancelled, activeSearchKey == key else { return }
            searchResult = SearchResult(key: key, ids: ids)
        } catch {
            guard !Task.isCancelled, activeSearchKey == key else { return }
            searchResult = SearchResult(key: key, ids: [])
            errorMessage = error.localizedDescription
        }
    }

    private enum Sort: String, CaseIterable { case recent = "Date Added", title = "Title", year = "Release Year" }
    private var needsReviewCount: Int { videos.filter(\.needsReview).count }
    private var folder: LibraryFolderStore.Folder? {
        guard case .folder(let id) = navigation.destination else { return nil }
        return folders.first { $0.id == id }
    }
    private var selectedFolderVisitID: Int64? { navigation.detail == nil ? folder?.id : nil }
    private var canAddFolder: Bool { !edits.isBusy && !scanner.isScanning && !scanner.isAutoDeleteExecuting }
    private var contentInset: CGFloat { LibrarySpacing.contentInset(forWindowWidth: windowWidth) }
    private var genreNames: [String] { LibraryV2BrowsePresentation.genreNames(in: videos) }
    private var noFoldersPresentation: LibraryNoFoldersPresentation? {
        LibraryNoFoldersPresentation.forDestination(navigation.destination, hasFolders: !folders.isEmpty)
    }

    private var videos: [LibraryFolderStore.IndexedVideo] { indexedRows.browse }
    private var detailVideos: [LibraryFolderStore.IndexedVideo] { indexedRows.detail(for: navigation.detail) }

    private var activeHeroPosterStyle: LibraryPosterStyle? {
        switch navigation.detail {
        case .series(let showID):
            return LibraryPosterEntry.episodes(detailVideos, showID: showID).first.map(LibraryPosterStyle.init(video:))
        case .video(let videoID):
            return detailVideos.first { $0.id == videoID }.map(LibraryPosterStyle.init(video:))
        case nil:
            return LibraryHomeView.featuredVideo(in: videos, canPlay: canPlay).map(LibraryPosterStyle.init(video:))
        }
    }

    var body: some View {
        ZStack(alignment: .top) {
            LibraryNativeWindowBackdrop().ignoresSafeArea(edges: .top)
            if noFoldersPresentation == nil && (navigation.detail != nil || (navigation.destination == .home && heroHeight > 0)) {
                LibraryHeroArtwork(posterStyle: activeHeroPosterStyle)
                    .frame(height: navigation.detail != nil ? seriesHeroHeight : heroHeight)
                    .offset(y: -(navigation.detail != nil ? seriesOffset : homeOffset))
                    .accessibilityHidden(true)
                    .allowsHitTesting(false)
                    .ignoresSafeArea(edges: .top)
            }
            NavigationSplitView {
                sidebar.navigationSplitViewColumnWidth(sidebarWidth.preferredWidth)
            } detail: {
                detailContent
                    .background {
                        LibrarySwipeNavigation(canGoBack: navigation.canGoBack, canGoForward: navigation.canGoForward) { direction in
                            let previous = navigation.destination
                            switch direction {
                            case .back: navigation.goBack()
                            case .forward: navigation.goForward()
                            }
                            if navigation.destination != previous { clearDestinationContext() }
                        }
                    }
                    // Modern chrome and artwork stay full-bleed. Classic
                    // browse headers must remain outside AppKit's toolbar hit region.
                    .ignoresSafeArea(edges: browseChromePolicy.detailEdges(
                        artworkBacked: noFoldersPresentation != nil || navigation.detail != nil || navigation.destination == .home))
                    .onGeometryChange(for: CGRect.self) { proxy in
                        proxy.frame(in: .named("librarySplit"))
                    } action: { frame in
                        sidebarWidth.observe(detailFrame: frame)
                    }
            }
            .coordinateSpace(name: "librarySplit")
            .toolbar(removing: .sidebarToggle)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
            windowWidth = width
        }
        .environment(\.libraryContentInset, contentInset)
        .environment(\.libraryWindowWidth, windowWidth)
        .environment(\.libraryItemActionRouting, LibraryItemActionRouting(context: actionContext, perform: performItemAction, focus: { selection, focused in
            if focused { focusedItem = selection }
            else if focusedItem == selection { focusedItem = nil }
        }, detailAutoDeleteCandidate: detailAutoDeleteCandidate, toggleDetailAutoDelete: toggleDetailAutoDelete))
        .background(LibraryItemShortcut { key in
            switch key {
            case "i":
                guard let selection = keyboardSelection else { return false }
                performItemAction(selection, .getInfo)
                return true
            case "z":
                guard lastUndo != nil else { return false }
                undoItemAction()
                return true
            default: return false
            }
        })
        .overlay(alignment: .bottom) {
            if let toastMessage {
                HStack(spacing: 12) {
                    Text(toastMessage)
                    if toastOffersUndo && lastUndo != nil { Button("Undo", action: undoItemAction).buttonStyle(.plain).foregroundStyle(.blue) }
                }
                .font(.system(size: 13))
                .padding(.horizontal, 16).padding(.vertical, 10)
                .background(.regularMaterial, in: Capsule())
                .padding(.bottom, 24)
                .onHover { toastHovered = $0 }
                .transition(.opacity)
            }
        }
        .onChange(of: navigation.detail) { _, _ in focusedItem = nil }
        .onChange(of: selectedFolderVisitID, initial: true) { _, id in folderScanVisit.select(id) }

        // The native split view extends into the title bar; clipping this stack
        // would cut off that region, including the first sidebar rows.
        .task(id: RefreshKey(scan: scanner.revision, playback: scanner.playbackRevision, detail: navigation.detail)) { await refresh() }
        .task(id: activeSearchKey) { await loadSearch(activeSearchKey) }
        .onChange(of: homeRequest.generation) { _, _ in
            if let destination = homeRequest.destination {
                selectDestination(destination)
                return
            }
            navigation.resetToHome()
            selectedGenre = nil
            homeOffset = 0
            seriesOffset = 0
            seriesHeroHeight = 0
        }
        .alert("Library", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("OK") { errorMessage = nil }
        } message: { Text(errorMessage ?? "") }
        .confirmationDialog("Remove folder from Library?", isPresented: Binding(
            get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }
        ), presenting: pendingRemoval) { folder in
            Button("Remove \(folder.name)", role: .destructive) {
                edits.enqueue {
                    do { try await scanner.removeFolder(folder.id) }
                    catch { errorMessage = error.localizedDescription }
                }
            }
        } message: { _ in Text("The files and playback history stay on your Mac.") }
    }

    private var detailContent: some View {
        ZStack(alignment: .topLeading) {
            if let presentation = noFoldersPresentation {
                LibraryNoFoldersView(presentation: presentation, canAddFolder: canAddFolder, addFolder: chooseFolder)
            } else if let target = navigation.detail {
                LibraryNativeWindowBackdrop()
                switch target {
                case .series(let showID):
                    LibrarySeriesPage(episodes: LibraryPosterEntry.episodes(detailVideos, showID: showID),
                                      heroHeight: $seriesHeroHeight, scrollOffset: $seriesOffset,
                                      canPlay: canPlay, play: play, back: { navigation.goBack() }, loadTracks: loadTracks,
                                      markWatched: markPortraitWatched, fileInfo: heroFileInfo, availabilityReason: availabilityReason)
                        .id(target)
                case .video(let videoID):
                    LibraryMoviePage(video: detailVideos.first { $0.id == videoID },
                                     heroHeight: $seriesHeroHeight, scrollOffset: $seriesOffset,
                                     canPlay: canPlay, play: play, back: { navigation.goBack() }, loadTracks: loadTracks,
                                     markWatched: markPortraitWatched, fileInfo: heroFileInfo, availabilityReason: availabilityReason)
                        .id(target)
                }
            } else if navigation.destination == .home {
                LibraryNativeWindowBackdrop()
                LibraryHomeView(videos: videos, heroHeight: $heroHeight, scrollOffset: $homeOffset,
                                play: play, openPoster: openPoster, openInfo: openInfo, loadTracks: loadTracks, openDestination: openHomeSection,
                                updateContinueWatching: updateContinueWatching, markPortraitWatched: markPortraitWatched,
                                fileInfo: heroFileInfo, canPlay: canPlay, isScanning: scanner.isScanning,
                                allFoldersOffline: !folders.isEmpty && folders.allSatisfy { !$0.isAvailable },
                                allShowVideos: indexedRows.members)
            } else if navigation.destination == .settings {
                settingsContent
                    .background {
                        LibraryV2Theme.canvas(colorScheme).ignoresSafeArea(.container, edges: .top)
                    }
            } else if navigation.destination == .recentlyAdded {
                LibraryBrowseLayout(spacing: LibraryV2BrowsePresentation.headerGap(for: .recentlyAdded)) {
                    contextualActions.padding(.horizontal, contentInset)
                } content: {
                    LibraryRecentlyAddedView(videos: videos, canPlay: canPlay, play: play, openPoster: openPoster,
                                             markPortraitWatched: markPortraitWatched, loadTracks: loadTracks, titleFilter: titleFilter,
                                             allShowVideos: indexedRows.members)
                }
                .background {
                    LibraryV2Theme.canvas(colorScheme).ignoresSafeArea(.container, edges: .top)
                }
            } else {
                nonHomeContent
                    .background {
                        LibraryV2Theme.canvas(colorScheme).ignoresSafeArea(.container, edges: .top)
                    }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            if noFoldersPresentation == nil && navigation.detail == nil && showsTitleFilter && folder?.isAvailable != false {
                LibraryTitleFilterShortcut(isFieldFocused: titleFilterFocused,
                                           focus: focusTitleFilter, escape: escapeTitleFilter)
            }
        }
    }

    private var settingsContent: some View {
        let inset: CGFloat = windowWidth < 900 ? 24 : 40
        return LibraryEmbeddedSettingsPane(scanner: scanner, appActions: settingsAppActions,
            contentInset: inset, compact: windowWidth < 900, suggestedPlaces: settingsSuggestedPlaces)
            // Native scrolling owns its content insets. Reserve the header
            // inside that layout rather than placing a sibling above an
            // AppKit scroll view that can extend to the title-bar safe area.
            .safeAreaInset(edge: .top, spacing: 0) {
                HStack(spacing: 8) {
                    Text("Settings")
                        .font(LibraryHeadingTypography.tabFont)
                        .tracking(LibraryHeadingTypography.tabTracking)
                        .foregroundStyle(LibraryHeadingTypography.color)
                        .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 0)
                    if scanner.isScanning {
                        Button(scanner.isPaused ? "Resume Scan" : "Pause Scan", action: scanner.togglePause)
                            .librarySettingsIntrinsicControl()
                            .libraryActionCursor()
                    } else {
                        Button("Rescan All") { scanner.scan() }
                            .librarySettingsIntrinsicControl()
                            .accessibilityIdentifier("LibrarySettingsRescanAll")
                            .disabled(!canAddFolder || folders.isEmpty)
                            .libraryActionCursor()
                    }
                }
                .padding(.horizontal, inset)
                .frame(height: LibrarySpacing.compactControlHeight)
                .padding(.top, LibraryEmbeddedSettingsLayout.headerTopInset)
                .padding(.bottom, LibraryEmbeddedSettingsLayout.firstSectionGap)
                .background { LibraryV2Theme.canvas(colorScheme) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var browseSectionTitle: String? {
        switch navigation.destination {
        case .recentlyAdded: "Recently Added"
        case .movies: "Movies"
        case .tvShows: "TV Shows"
        case .otherVideos: "Other Videos"
        case .genres: "Genres"
        case .needsReview: "Needs Review"
        default: folder?.name
        }
    }

    private var showsTitleFilter: Bool { navigation.destination.supportsTitleFilter }

    private var nonHomeContent: some View {
        let displayed = displayedVideos
        let entries = LibraryPosterEntry.grouped(displayed, allVideos: indexedRows.members)
        let visibleEntries = titleFilter.entries(entries, for: navigation.destination)
        return LibraryBrowseLayout(spacing: LibraryV2BrowsePresentation.headerGap(for: navigation.destination)) {
            if navigation.destination == .search {
                searchHeader(matchCount: visibleEntries.count)
                    .padding(.horizontal, contentInset)
            } else if let folder {
                VStack(alignment: .leading, spacing: LibrarySpacing.headingGap) {
                    folderHeader(folder, inventory: .init(sizes: displayed.map(\.fileSize)))
                        .padding(.horizontal, contentInset)
                    if let feedback = folderScanVisit.feedback(for: folder.id, current: scanner.scopedFeedback) {
                        scanBanner(for: folder, feedback: feedback)
                            .padding(.horizontal, contentInset)
                    }
                }
            } else if navigation.destination == .genres && selectedGenre == nil && !genreNames.isEmpty {
                browseHeading("Genres", isTabTitle: true)
                    .padding(.horizontal, contentInset)
            } else {
                contextualActions
                    .padding(.horizontal, contentInset)
            }
        } content: {
            if navigation.destination == .search {
                if searchQuery.isEmpty {
                    Spacer(minLength: 0)
                } else if currentSearchIDs == nil {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                        .accessibilityLabel("Searching Library")
                } else if visibleEntries.isEmpty {
                    LibraryV2BrowseEmptyState(title: LibraryV2BrowsePresentation.noResultsTitle(query: searchQuery),
                                               symbol: "magnifyingglass",
                                               guidance: LibraryV2BrowsePresentation.searchGuidance,
                                               titleSize: 16) {
                        Button("Clear Search") { query = "" }
                            .libraryActionCursor()
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.horizontal, contentInset)
                } else {
                    LibraryBrowseScroll {
                        VStack(alignment: .leading, spacing: LibrarySpacing.headingGap) {
                            HStack {
                                browseHeading("Results for “\(searchQuery)”")
                                Spacer()
                                sortMenu
                            }
                            posterGrid(visibleEntries)
                        }
                    }
                }
            } else if let folder {
                if !folder.isAvailable {
                    LibraryV2BrowseEmptyState(title: LibraryV2BrowsePresentation.offlineTitle(folderName: folder.name),
                                               symbol: "externaldrive.badge.xmark",
                                               guidance: LibraryV2BrowsePresentation.offlineGuidance,
                                               titleSize: 14) { EmptyView() }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.horizontal, contentInset)
                } else if visibleEntries.isEmpty {
                    browseEmptyState(hasUnfilteredTitles: !entries.isEmpty)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .padding(.horizontal, contentInset)
                } else {
                    LibraryBrowseScroll {
                        VStack(alignment: .leading, spacing: LibrarySpacing.headingGap) {
                            browseHeading(folder.hint == .mixed ? "Videos" : folder.hint.title)
                            posterGrid(visibleEntries)
                        }
                    }
                }
            } else if navigation.destination == .genres && selectedGenre == nil && !genreNames.isEmpty {
                LibraryBrowseScroll {
                    LibraryPosterGrid {
                        ForEach(genreNames, id: \.self) { genre in
                            LibraryNavigationPosterCard(kind: .genre(genre)) { selectedGenre = genre }
                        }
                    }
                }
            } else {
                if visibleEntries.isEmpty {
                    browseEmptyState(hasUnfilteredTitles: !entries.isEmpty)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .padding(.horizontal, contentInset)
                } else {
                    LibraryBrowseScroll {
                        posterGrid(visibleEntries)
                    }
                }
            }
        }
    }

    private func posterGrid(_ entries: [LibraryPosterEntry]) -> some View {
        LibraryPosterGrid {
            ForEach(entries) { entry in
                LibraryPortraitCard(entry: entry, showType: navigation.destination.showsCardType,
                                    canPlay: canPlay(entry.video), loadTracks: loadTracks, markWatched: markPortraitWatched) {
                    openPoster(entry)
                }
            }
        }
    }

    private func searchHeader(matchCount: Int) -> some View {
        VStack(alignment: .leading, spacing: LibrarySpacing.headingGap) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("Search")
                    .font(LibraryHeadingTypography.tabFont)
                    .tracking(LibraryHeadingTypography.tabTracking)
                    .foregroundStyle(LibraryHeadingTypography.color)
                    .accessibilityAddTraits(.isHeader)
                if !searchQuery.isEmpty && currentSearchIDs != nil {
                    Text(LibraryV2BrowsePresentation.matchCount(matchCount))
                        .font(.system(size: 12))
                        .monospacedDigit()
                        .foregroundStyle(LibraryV2Theme.secondary(colorScheme))
                }
            }
            searchInput
        }
    }

    private func browseHeading(_ title: String, isTabTitle: Bool = false) -> some View {
        Text(title)
            .font(isTabTitle ? LibraryHeadingTypography.tabFont : LibraryHeadingTypography.sectionFont)
            .tracking(isTabTitle ? LibraryHeadingTypography.tabTracking : LibraryHeadingTypography.sectionTracking)
            .foregroundStyle(LibraryHeadingTypography.color)
            .lineLimit(1)
            .truncationMode(.tail)
            .help(title)
            .accessibilityAddTraits(.isHeader)
    }

    private func folderHeader(_ folder: LibraryFolderStore.Folder, inventory: LibraryFolderStore.VideoInventory) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: LibrarySpacing.controlGap) {
                folderHeading(folder, inventory: inventory)
                    .fixedSize(horizontal: true, vertical: true)
                Spacer(minLength: 0)
                folderControls(folder)
                    .fixedSize(horizontal: true, vertical: false)
            }
            VStack(alignment: .leading, spacing: LibrarySpacing.controlGap) {
                folderHeading(folder, inventory: inventory)
                HStack {
                    Spacer(minLength: 0)
                    folderControls(folder)
                }
            }
        }
    }

    private func folderHeading(_ folder: LibraryFolderStore.Folder, inventory: LibraryFolderStore.VideoInventory) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(folder.name)
                .font(LibraryHeadingTypography.tabFont)
                .tracking(LibraryHeadingTypography.tabTracking)
                .foregroundStyle(LibraryHeadingTypography.color)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(folder.name)
                .accessibilityAddTraits(.isHeader)
            Text(LibraryV2BrowsePresentation.folderSummary(itemCount: inventory.count, totalBytes: inventory.totalBytes, hint: folder.hint))
                .font(.system(size: 12))
                .monospacedDigit()
                .foregroundStyle(LibraryV2Theme.secondary(colorScheme))
        }
    }

    private func folderControls(_ folder: LibraryFolderStore.Folder) -> some View {
        HStack(spacing: LibrarySpacing.controlGap) {
            if folder.isAvailable {
                titleFilterField
                sortMenu
            }
            Button {
                guard !scanner.isScanning else { return }
                let previous = scanner.scopedFeedback?.id
                scanner.scan(folder.id)
                // Capture the request synchronously from this very click.
                // Even an almost-instant scan may finish before SwiftUI
                // renders the active phase.
                folderScanVisit.select(folder.id)
                folderScanVisit.begin(scanner.scopedFeedback, previousID: previous)
            } label: {
                Image(systemName: "arrow.clockwise")
                    .frame(height: LibrarySpacing.compactControlLabelHeight)
            }
            .frame(height: LibrarySpacing.compactControlHeight)
            .libraryActionCursor()
            .accessibilityLabel("Rescan \(folder.name)")
            .disabled(scanner.isScanning || edits.isBusy || !folder.isAvailable)
            Button { pendingRemoval = folder } label: {
                Image(systemName: "minus.circle")
                    .frame(height: LibrarySpacing.compactControlLabelHeight)
            }
            .frame(height: LibrarySpacing.compactControlHeight)
            .libraryActionCursor()
            .accessibilityLabel("Remove \(folder.name)")
            .disabled(scanner.isScanning || edits.isBusy)
        }
    }

    private func scanBanner(for folder: LibraryFolderStore.Folder, feedback: LibraryScopedScanFeedback) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: LibrarySpacing.controlGap) {
                VStack(alignment: .leading, spacing: 4) {
                    switch feedback.phase {
                    case .scanning:
                        Text(LibraryV2BrowsePresentation.scanTitle(isScanning: true,
                                                                   isPaused: scanner.isPaused,
                                                                   folderName: folder.name))
                            .font(.system(size: 14, weight: .semibold))
                    case .completed(let summary):
                        Text("Scan complete")
                            .font(.system(size: 14, weight: .semibold))
                        Text(summary)
                            .font(.system(size: 12))
                            .foregroundStyle(LibraryV2Theme.secondary(colorScheme))
                    case .failed(let summary):
                        Text("Scan incomplete")
                            .font(.system(size: 14, weight: .semibold))
                        Text(summary)
                            .font(.system(size: 12))
                            .foregroundStyle(LibraryV2Theme.secondary(colorScheme))
                    }
                }
                Spacer()
                if feedback.phase == .scanning {
                    Button(scanner.isPaused ? "Resume" : "Pause", action: scanner.togglePause)
                        .libraryActionCursor()
                }
            }
            if feedback.phase == .scanning {
                if scanner.isPaused {
                    Capsule()
                        .fill(LibraryV2Theme.hairline(colorScheme))
                        .frame(height: 4)
                        .accessibilityHidden(true)
                } else {
                    ProgressView()
                        .progressViewStyle(.linear)
                        .controlSize(.mini)
                        .frame(height: 4)
                        .clipped()
                        .accessibilityLabel("Scanning \(folder.name)")
                }
            }
        }
        .foregroundStyle(LibraryV2Theme.primary(colorScheme))
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(LibraryV2Theme.surface(colorScheme), in: RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12).strokeBorder(LibraryV2Theme.hairline(colorScheme), lineWidth: 1)
        }
    }

    @ViewBuilder
    private func browseEmptyState(hasUnfilteredTitles: Bool) -> some View {
        if showsTitleFilter && titleFilter.hasQuery && hasUnfilteredTitles {
            LibraryV2BrowseEmptyState(title: navigation.destination == .movies ? "No matching movies" : "No matching titles",
                                       symbol: "magnifyingglass", guidance: "Try a different title.", titleSize: 16) {
                EmptyView()
            }
        } else {
            emptyBrowseContent
        }
    }

    private var emptyBrowseContent: some View {
        LibraryV2BrowseEmptyState(title: emptyTitle, symbol: emptyIcon, guidance: emptyGuidance, titleSize: 16) {
            if emptyGuidance != nil {
                Button("Add Folder", systemImage: "plus", action: chooseFolder)
                    .libraryActionCursor()
                    .disabled(!canAddFolder)
            }
        }
    }

    private func canPlay(_ video: LibraryFolderStore.IndexedVideo) -> Bool {
        video.isOnline && folders.contains { $0.id == video.folderID && $0.isAvailable }
    }

    private func availabilityReason(_ video: LibraryFolderStore.IndexedVideo) -> String? {
        LibraryHeroPlaybackControls.availabilityReason(for: video, folderAvailable: folders.first { $0.id == video.folderID }?.isAvailable == true)
    }

    private func openShow(_ showID: Int64) {
        seriesOffset = 0
        seriesHeroHeight = 0
        navigation.openDetail(showID)
    }

    private func heroFileInfo(_ video: LibraryFolderStore.IndexedVideo) -> [String] {
        LibraryDisplayMetadata.fileInfo(relativePath: video.relativePath, fileSize: video.fileSize,
                                        folderPath: folders.first { $0.id == video.folderID }?.path)
    }

    private func loadTracks(_ video: LibraryFolderStore.IndexedVideo) async -> LibraryTrackDetails? {
        guard canPlay(video) else { return nil }
        return await LibraryTrackMetadataLoader.load(for: video, store: scanner.store)
    }

    private func openPoster(_ entry: LibraryPosterEntry) {
        guard let target = entry.detailDestination else { play(entry.video); return }
        switch target {
        case .series(let id): openShow(id)
        case .video: openInfo(entry.video)
        }
    }

    private func openInfo(_ video: LibraryFolderStore.IndexedVideo) {
        if video.kind == "episode", let showID = video.showID {
            openShow(showID)
        } else {
            seriesOffset = 0
            seriesHeroHeight = 0
            navigation.openDetail(.video(video.id))
        }
    }

    private var searchQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var searchInput: some View {
        HStack(spacing: LibrarySpacing.controlGap) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField("Search titles, folders, and filenames", text: $query)
                .textFieldStyle(.plain)
                .accessibilityLabel("Search Library")
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .libraryActionCursor()
                .accessibilityLabel("Clear search")
            }
        }
        .font(.title3)
        .padding(.horizontal, 16)
        .frame(minHeight: 52)
        .modifier(LibrarySearchSurface())
    }

    private var sidebar: some View {
        LibrarySidebar(selected: Binding(
            get: { navigation.destination }, set: { requested in
                if let requested { selectDestination(requested) }
            }
        ), folders: folders.map { .init(id: $0.id, name: $0.name, isAvailable: $0.isAvailable) },
        needsReviewCount: needsReviewCount, canAddFolder: canAddFolder, addFolder: chooseFolder)
    }

    private func selectDestination(_ destination: LibraryDestination) {
        guard destination != navigation.destination else { return }
        clearDestinationContext()
        navigation.select(destination)
    }

    private func openHomeSection(_ destination: LibraryDestination) {
        let previous = navigation.destination
        navigation.openHomeSection(destination)
        if navigation.destination != previous { clearDestinationContext() }
    }

    private func clearDestinationContext() {
        selectedGenre = nil
        focusedItem = nil
        titleFilter.clear()
        titleFilterFocused = false
        homeOffset = 0
    }

    private var contextualActions: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: LibrarySpacing.controlGap) {
                browseContextTitle
                    .fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 0)
                browseContextControls
                    .fixedSize(horizontal: true, vertical: false)
            }
            VStack(alignment: .leading, spacing: LibrarySpacing.controlGap) {
                browseContextTitle
                HStack {
                    Spacer(minLength: 0)
                    browseContextControls
                }
            }
        }
    }

    private var browseContextTitle: some View {
        HStack(spacing: LibrarySpacing.controlGap) {
            if selectedGenre != nil {
                Button { selectedGenre = nil } label: { Image(systemName: "chevron.left") }
                    .libraryActionCursor()
                    .accessibilityLabel("Back to genres")
            }
            browseHeading(selectedGenre ?? browseSectionTitle ?? "Videos", isTabTitle: true)
        }
    }

    private var browseContextControls: some View {
        HStack(spacing: LibrarySpacing.controlGap) {
            if showsTitleFilter { titleFilterField }
            if navigation.destination != .recentlyAdded && (!displayedVideos.isEmpty || showsTitleFilter) { sortMenu }
        }
    }

    private func focusTitleFilter() {
        guard noFoldersPresentation == nil, showsTitleFilter, navigation.detail == nil else { return }
        titleFilterFocused = true
    }

    private func escapeTitleFilter() {
        if titleFilter.query.isEmpty { titleFilterFocused = false }
        else { titleFilter.clear() }
    }

    private var titleFilterField: some View {
        LibraryNativeTitleFilterField(query: $titleFilter.query, isFocused: $titleFilterFocused,
                                      placeholder: navigation.destination.titleFilterPlaceholder)
            .frame(width: 160, height: LibrarySpacing.compactControlHeight)
    }

    private var sortMenu: some View {
        Menu {
            Picker("Sort by", selection: $sort) {
                ForEach(Sort.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            Label("Sort", systemImage: "arrow.up.arrow.down")
                .frame(height: LibrarySpacing.compactControlLabelHeight)
        }
        .frame(height: LibrarySpacing.compactControlHeight)
        .libraryActionCursor()
        .accessibilityLabel("Sort videos")
    }

    private var emptyTitle: String {
        if let folder, !folder.isAvailable { return "Folder is offline" }
        switch navigation.destination {
        case .recentlyAdded: return "No recently added videos"
        case .movies, .tvShows, .otherVideos: return LibraryV2BrowsePresentation.emptyCategoryTitle(navigation.destination) ?? "No videos"
        case .genres: return selectedGenre == nil ? "No genres yet" : "No videos in this genre"
        case .needsReview: return "Nothing to review"
        case .search: return "No results"
        default: return "No videos"
        }
    }

    private var emptyGuidance: String? {
        switch navigation.destination {
        case .movies, .tvShows, .otherVideos: return LibraryV2BrowsePresentation.emptyCategoryGuidance
        case .recentlyAdded: return "Add a folder to bring in more videos."
        case .genres, .needsReview: return folders.isEmpty ? "Add a folder to get started." : nil
        case .search: return folders.isEmpty ? "Add a folder to search your videos." : nil
        default: return nil
        }
    }

    private var emptyIcon: String {
        switch navigation.destination {
        case .recentlyAdded: "clock"
        case .tvShows: "tv"
        case .search: "magnifyingglass"
        case .genres: "square.grid.2x2"
        case .needsReview: "checkmark.circle"
        case .folder: "folder"
        default: "film"
        }
    }

    private var displayedVideos: [LibraryFolderStore.IndexedVideo] {
        let searchIDs = currentSearchIDs ?? []
        let filtered = videos.filter { video in
            switch navigation.destination {
            case .home, .recentlyAdded: true
            case .settings: false
            case .movies: video.kind == "movie"
            case .tvShows: video.kind == "episode"
            case .otherVideos: video.kind == "other"
            case .genres: LibraryV2BrowsePresentation.matchesGenre(selectedGenre, video: video)
            case .needsReview: video.needsReview
            case .folder(let id): video.folderID == id
            case .search:
                searchIDs.contains(video.id)
            }
        }
        switch sort {
        case .recent: return filtered
        case .title: return filtered.sorted { lhs, rhs in
            let order = (lhs.showTitle ?? lhs.title).localizedStandardCompare(rhs.showTitle ?? rhs.title)
            return order == .orderedSame ? lhs.id < rhs.id : order == .orderedAscending
        }
        case .year: return filtered.sorted { lhs, rhs in
            let left = lhs.year ?? Int.min, right = rhs.year ?? Int.min
            return left == right ? lhs.id < rhs.id : left > right
        }
        }
    }

    private func actionContext(_ selection: LibraryItemSelection) -> LibraryItemActionContext? {
        LibraryItemActionContext(selection: selection, rows: indexedRows.action(for: selection, detail: navigation.detail), folders: folders,
                                 diskActionsEnabled: !diskActionInFlight && !scanner.isScanning && diskMutationAllowed(), canPlay: canPlay)
    }

    /// Scope is proven by the currently displayed detail hero; card, Home,
    /// and keyboard contexts never acquire an auto-delete action.
    private func detailAutoDeleteVideo(_ selection: LibraryItemSelection) -> LibraryFolderStore.IndexedVideo? {
        guard case .video(let id, nil) = selection,
              let video = detailVideos.first(where: { $0.id == id }), canPlay(video), !scanner.isScanning else { return nil }
        switch navigation.detail {
        case .video(let mediaID) where mediaID == id && video.kind == "movie": return video
        case .series(let showID) where video.showID == showID && video.kind == "episode":
            let episodes = LibraryPosterEntry.episodes(detailVideos, showID: showID)
            return LibrarySeriesPage.featuredEpisode(in: episodes, canPlay: canPlay)?.id == id ? video : nil
        default: return nil
        }
    }

    private func detailAutoDeleteCandidate(_ selection: LibraryItemSelection) async -> LibraryAutoDeleteCandidate? {
        guard let video = detailAutoDeleteVideo(selection), let folder = folders.first(where: { $0.id == video.folderID && $0.isAvailable }) else { return nil }
        do {
            let candidate = try await scanner.store.autoDeleteCandidate(for: video, folderPath: folder.path)
            guard detailAutoDeleteVideo(selection)?.fileFingerprint == video.fileFingerprint else { return nil }
            return candidate
        } catch { return nil }
    }

    private func toggleDetailAutoDelete(_ selection: LibraryItemSelection, _ candidate: LibraryAutoDeleteCandidate) {
        guard let window = NSApp.keyWindow, window.attachedSheet == nil else { return }
        edits.enqueue {
            do {
                guard let current = await detailAutoDeleteCandidate(selection), current == candidate,
                      NSApp.keyWindow === window, window.attachedSheet == nil else { throw LibraryDiskActionError.changed }
                if candidate.enabled {
                    try await scanner.store.disableAutoDelete(candidate)
                } else {
                    try await scanner.store.enableAutoDelete(candidate)
                }
                scanner.publishLibraryItemChange()
                await refresh()
                showItemToast(candidate.enabled ? "Auto-delete disabled"
                    : "Auto-delete enabled for this \(candidate.isSeries ? "series" : "movie")")
            } catch { errorMessage = error.localizedDescription }
        }
    }

    private var keyboardSelection: LibraryItemSelection? {
        if let focusedItem, actionContext(focusedItem) != nil { return focusedItem }
        switch navigation.detail {
        case .video(let id): return .video(id)
        case .series(let id):
            return LibrarySeriesPage.featuredEpisode(in: LibraryPosterEntry.episodes(detailVideos, showID: id), canPlay: canPlay).map { .video($0.id) }
        case nil: return nil
        }
    }

    private func performItemAction(_ selection: LibraryItemSelection, _ action: LibraryItemMenuAction) {
        guard let context = actionContext(selection), context.commands.contains(where: { $0.action == action && $0.enabled }) else { return }
        switch action {
        case .play, .startOver:
            if let video = context.playbackVideo { play(video, startOver: action == .startOver) }
        case .removeContinueWatching:
            if case .video(_, let activityID?) = selection {
                edits.enqueue {
                    do { try await scanner.store.updateContinueWatching(activityID, action: .remove); await refresh() }
                    catch { errorMessage = error.localizedDescription }
                }
            }
        case .toggleWatched:
            let next = !context.watched
            if case .show(let showID) = selection {
                edits.enqueue {
                    do {
                        let plan = try await scanner.store.prepareShowWatched(showID, expected: context.videos, nextWatched: next)
                        let unavailable = plan.unavailableCount > 0
                            ? " Includes \(plan.unavailableCount) unavailable \(plan.unavailableCount == 1 ? "file" : "files")." : ""
                        confirmItem(title: "Mark All Episodes of ‘\(plan.title)’ as \(plan.nextWatched ? "Watched" : "Unwatched")?",
                                    body: "\(plan.fileCount) files in \(plan.seasonCount) known seasons.\(unavailable) This clears active Continue Watching progress.",
                                    button: plan.nextWatched ? "Mark as Watched" : "Mark as Unwatched") {
                            edits.enqueue {
                                do {
                                    try await scanner.store.setShowWatched(plan)
                                    scanner.publishLibraryItemChange()
                                    await refresh()
                                } catch { errorMessage = error.localizedDescription }
                            }
                        }
                    } catch { errorMessage = error.localizedDescription }
                }
            } else { markPortraitWatched(context.videos.map(\.id), next) }
        case .getInfo: presentItemInfo(context)
        case .copyMetadata: copyItemText(context.snapshot().metadataCopyText, message: "Copied metadata")
        case .showInFinder: revealItem(context.selection)
        case .notMovieOrShow:
            edits.enqueue {
                do {
                    guard let plan = try await scanner.store.prepareClassification(context.selection.target, expected: context.videos) else {
                        throw LibraryFolderStore.ClassificationSelectionChanged()
                    }
                    let files = plan.fileCount == 1 ? "1 selected file" : "\(plan.fileCount) selected files"
                    let unavailable = plan.unavailableCount > 0
                        ? " Includes \(plan.unavailableCount) unavailable \(plan.unavailableCount == 1 ? "file" : "files"); only Library classification changes."
                        : ""
                    confirmItem(title: "Move ‘\(context.title)’ to Other Videos?",
                                body: "Locks the local classification for \(files).\(unavailable) No files are moved on disk.",
                                button: "Move to Other Videos") {
                        edits.enqueue {
                            do {
                                if let override = try await scanner.store.markNotMovieOrShow(plan) {
                                    scanner.publishLibraryItemChange(); await refresh()
                                    showItemToast("Moved to Other Videos", undo: .classified(override.id))
                                }
                            } catch { errorMessage = error.localizedDescription }
                        }
                    }
                } catch { errorMessage = error.localizedDescription }
            }
        case .removeFromLibrary:
            confirmItem(title: "Remove ‘\(context.title)’ from Library?",
                        body: context.removalExplanation,
                        button: "Remove") {
                edits.enqueue {
                    do {
                        if try await scanner.store.setLibraryHidden(context.selection.target, hidden: true) {
                            scanner.publishLibraryItemChange(); await refresh()
                            showItemToast("Removed from Library", undo: .hidden(context.selection.target))
                        }
                    } catch { errorMessage = error.localizedDescription }
                }
            }
        case .ignoreFile:
            guard let video = context.exactVideo else { return }
            confirmItem(title: "Ignore This File Across Rescans?",
                        body: "Excludes the exact file from Vidp Library even if renamed or rescanned. The file on disk is not deleted.",
                        button: "Ignore") {
                edits.enqueue {
                    do {
                        if try await scanner.store.setUserIgnored(mediaID: video.id, ignored: true) {
                            scanner.publishLibraryItemChange(); await refresh()
                            showItemToast("File ignored", undo: .ignored(video.id))
                        }
                    } catch { errorMessage = error.localizedDescription }
                }
            }
        case .moveToTrash, .deletePermanently:
            beginDiskRemoval(context, action: action == .moveToTrash ? .trash : .permanent)
        case .autoDelete:
            // Detail hero uses the captured, physically verified candidate.
            return
        }
    }

    private func beginDiskRemoval(_ context: LibraryItemActionContext, action: LibraryDiskRemovalAction) {
        guard !diskActionInFlight, !scanner.isScanning, diskMutationAllowed() else { return }
        diskActionGate.isActive = true
        let folderPaths = Dictionary(uniqueKeysWithValues: folders.map { ($0.id, $0.path) })
        edits.enqueue {
            do {
                guard diskMutationAllowed() else { throw LibraryDiskActionError.playing }
                let plan = try await scanner.store.prepareDiskRemoval(context.selection.target, expected: context.videos,
                                                                      folderPaths: folderPaths)
                guard diskMutationAllowed() else { throw LibraryDiskActionError.playing }
                if action == .permanent || plan.requiresTrashConfirmation {
                    guard let window = NSApp.keyWindow, window.attachedSheet == nil else { diskActionGate.isActive = false; return }
                    let alert = LibraryDiskRemovalConfirmation.alert(action: action, filename: plan.filename,
                        title: context.title, count: plan.fileCount, isShow: context.isShow)
                    alert.beginSheetModal(for: window) { response in
                        guard response == .alertSecondButtonReturn else { diskActionGate.isActive = false; return }
                        edits.enqueue { await executeDiskRemoval(plan, action: action) }
                    }
                } else { await executeDiskRemoval(plan, action: action) }
            } catch {
                diskActionGate.isActive = false
                errorMessage = error.localizedDescription
            }
        }
    }

    private func executeDiskRemoval(_ plan: LibraryDiskRemovalPlan, action: LibraryDiskRemovalAction) async {
        defer { diskActionGate.isActive = false }
        do {
            guard diskMutationAllowed() else { throw LibraryDiskActionError.playing }
            // Close-video checkpoints may still be queued when Library first
            // becomes visible. The disk gate blocks new opens while we drain
            // them before unlinking and purging the playback row.
            if action == .permanent { await flushPlaybackBeforeDiskAction() }
            guard diskMutationAllowed() else { throw LibraryDiskActionError.playing }
            let result = try await scanner.store.removeDiskFiles(plan, action: action)
            clearPermanentQueueHistory(result.permanentlyDeletedPaths)
            let successes = result.succeededCount
            if successes > 0 {
                scanner.publishLibraryItemChange()
                await refresh()
                if result.needsRescan { scanner.scan() }
                let partial = successes != result.requestedCount
                let count = partial ? "\(successes) of \(result.requestedCount) files" : (successes == 1 ? "File" : "\(successes) files")
                if action == .trash {
                    expireTrashUndoIfNeeded()
                    lastUndo = nil
                    let undo = result.trashReceipts.isEmpty ? nil : ItemUndo.trashed(result.trashReceipts)
                    let suffix = result.trashReceipts.count < successes && !result.trashReceipts.isEmpty
                        ? " · Undo for \(result.trashReceipts.count)" : ""
                    showItemToast("\(count) moved to Trash\(suffix)", undo: undo)
                } else {
                    expireTrashUndoIfNeeded()
                    lastUndo = nil // Permanent removal must never suggest an Undo.
                    let suffix = result.cleanupFailures.isEmpty ? "" : " · History cleanup pending"
                    showItemToast("\(count) permanently deleted\(suffix)")
                }
            }
            if !result.failures.isEmpty || !result.cleanupFailures.isEmpty {
                let summary = "\(successes) of \(result.requestedCount) files \(action == .trash ? "moved to Trash" : "permanently deleted"); \(result.failures.count) filesystem actions failed."
                errorMessage = ([summary] + result.failures + result.cleanupFailures).joined(separator: "\n")
            }
        } catch { errorMessage = error.localizedDescription }
    }

    private func confirmItem(title: String, body: String, button: String, apply: @escaping () -> Void) {
        guard let window = NSApp.keyWindow, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = body
        alert.addButton(withTitle: button)
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { response in
            if response == .alertFirstButtonReturn { apply() }
        }
    }

    private func expireTrashUndoIfNeeded() {
        guard case .trashed(let receipts) = lastUndo else { return }
        lastUndo = nil
        toastOffersUndo = false
        edits.enqueue {
            do {
                let paths = try await scanner.store.expireTrashUndo(receipts)
                clearPermanentQueueHistory(paths)
                if !paths.isEmpty { scanner.publishLibraryItemChange(); await refresh() }
            } catch { errorMessage = error.localizedDescription }
        }
    }

    private func showItemToast(_ message: String, undo: ItemUndo? = nil) {
        if case .trashed(let current) = lastUndo {
            if case .trashed(let next) = undo, Set(current.map(\.id)) == Set(next.map(\.id)) {
                // A failed partial Undo gets another visible opportunity.
            } else { expireTrashUndoIfNeeded() }
        }
        if let undo { lastUndo = undo }
        toastOffersUndo = undo != nil
        let generation = UUID()
        toastGeneration = generation
        toastHovered = false
        withAnimation(.easeInOut(duration: 0.10)) { toastMessage = message }
        Task { @MainActor in
            var elapsed = 0
            while toastGeneration == generation && elapsed < 35 {
                try? await Task.sleep(for: .milliseconds(100))
                if !toastHovered { elapsed += 1 }
            }
            if toastGeneration == generation {
                expireTrashUndoIfNeeded()
                withAnimation(.easeInOut(duration: 0.10)) { toastMessage = nil }
            }
        }
    }

    private func undoItemAction() {
        guard let undo = lastUndo else { return }
        if case .trashed(let receipts) = undo {
            guard !diskActionInFlight, !scanner.isScanning, diskMutationAllowed() else {
                errorMessage = "Wait until playback or the current scan has finished before restoring the files."
                return
            }
            diskActionGate.isActive = true
            toastGeneration = UUID()
            lastUndo = nil
            edits.enqueue {
                defer { diskActionGate.isActive = false }
                do {
                    guard diskMutationAllowed() else { throw LibraryDiskActionError.playing }
                    let result = try await scanner.store.restoreTrashedFiles(receipts)
                    if result.restoredCount > 0 {
                        scanner.publishLibraryItemChange(); await refresh()
                        if result.needsRescan { scanner.scan() }
                    }
                    if !result.remaining.isEmpty {
                        lastUndo = .trashed(result.remaining)
                        let summary = "Restored \(result.restoredCount) of \(receipts.count) files; \(result.remaining.count) could not be restored."
                        showItemToast(summary, undo: .trashed(result.remaining))
                        errorMessage = ([summary] + result.failures).joined(separator: "\n")
                    } else { showItemToast(result.restoredCount == 1 ? "File restored" : "\(result.restoredCount) files restored") }
                } catch {
                    showItemToast("Could not restore files", undo: undo)
                    errorMessage = error.localizedDescription
                }
            }
            return
        }
        lastUndo = nil
        edits.enqueue {
            do {
                switch undo {
                case .hidden(let target): _ = try await scanner.store.setLibraryHidden(target, hidden: false)
                case .ignored(let id): _ = try await scanner.store.setUserIgnored(mediaID: id, ignored: false)
                case .classified(let id): _ = try await scanner.store.resetOtherClassification(id)
                case .trashed: return // handled above with exact-file receipts
                }
                scanner.publishLibraryItemChange(); await refresh()
                showItemToast("Restored")
            } catch { lastUndo = undo; errorMessage = error.localizedDescription }
        }
    }

    private func copyItemText(_ text: String, message: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        showItemToast(message)
    }

    private func revealItem(_ selection: LibraryItemSelection) {
        guard let context = actionContext(selection) else { return }
        revealItem(context)
    }

    private func revealItem(_ context: LibraryItemActionContext) {
        guard context.canReveal else { return }
        Task {
            do {
                if let video = context.exactVideo {
                    if let file = try await scanner.store.inspectVideo(video, inspect: { $0 }) {
                        NSWorkspace.shared.activateFileViewerSelecting([file])
                    } else { await refresh() }
                } else if let directory = context.commonFolderURL, let folder = context.folder,
                          let witness = context.revealWitness,
                          let witnessURL = try await scanner.store.inspectVideo(witness, inspect: { $0 }),
                          let current = try await scanner.store.folders().first(where: { $0.id == folder.id && $0.isAvailable && $0.path == folder.path }) {
                    let root = URL(fileURLWithPath: current.path).resolvingSymlinksInPath()
                    let resolved = directory.resolvingSymlinksInPath()
                    guard resolved.path.hasPrefix(root.path == "/" ? "/" : root.path + "/"),
                          witnessURL.resolvingSymlinksInPath().path.hasPrefix(resolved.path + "/"),
                          (try? resolved.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else { return }
                    NSWorkspace.shared.activateFileViewerSelecting([resolved])
                }
            } catch { errorMessage = error.localizedDescription }
        }
    }

    private func presentItemInfo(_ context: LibraryItemActionContext) {
        let panel = itemInfoWindow ?? LibraryItemInfoWindow()
        itemInfoWindow = panel
        infoProbeTask?.cancel()
        panel.present(snapshot: context.snapshot(),
                      copyMetadata: { copyItemText($0, message: "Copied metadata") },
                      copyFileInfo: { copyItemText($0, message: "Copied file info") },
                      showInFinder: {
                          guard let info = openItemInfo, let currentPanel = itemInfoWindow,
                                info.isActive(in: currentPanel),
                                let latest = info.context(in: indexedRows, folders: folders, canPlay: canPlay) else { return }
                          revealItem(latest)
                      })
        let info = LibraryOpenItemInfo(context: context, panel: panel)
        openItemInfo = info
        panel.onClose = {
            infoProbeTask?.cancel()
            infoProbeTask = nil
            openItemInfo = nil
        }
        probeItemInfo(context, info: info, panel: panel)
    }

    private func probeItemInfo(_ context: LibraryItemActionContext, info: LibraryOpenItemInfo, panel: LibraryItemInfoWindow) {
        infoProbeTask?.cancel()
        infoProbeTask = nil
        guard let video = context.exactVideo, let probe = info.probe(for: context, panel: panel) else { return }
        // Sufficient cached technical facts already belong to this version.
        if let cached = video.trackMetadata, let duration = cached.duration, duration.isFinite, duration > 0,
           cached.width != nil, cached.videoCodec != nil { return }
        infoProbeTask = Task {
            let tracks = await loadInfoTracks(video)
            guard !Task.isCancelled, openItemInfo === info else { return }
            _ = info.apply(tracks, probe: probe, panel: panel, rows: indexedRows, folders: folders, canPlay: canPlay)
        }
    }

    private func loadInfoTracks(_ video: LibraryFolderStore.IndexedVideo) async -> LibraryTrackDetails? {
        guard canPlay(video) else { return nil }
        return await LibraryTrackMetadataLoader.load(for: video, store: scanner.store, requiresTechnicalDetails: true)
    }

    private func play(_ video: LibraryFolderStore.IndexedVideo) {
        play(video, startOver: false)
    }

    private func play(_ video: LibraryFolderStore.IndexedVideo, startOver: Bool) {
        guard let generation = diskActionGate.beginPlaybackRequest() else { return }
        playbackRequestTask?.cancel()
        let automaticFolderPlaylists = UserDefaults.standard.bool(forKey: LibraryPlaybackRequest.folderPlaylistDefaultsKey)
        playbackRequestTask = Task {
            do {
                let current = try await scanner.store.folders()
                let rows = try await scanner.store.indexedVideos()
                guard !Task.isCancelled, diskActionGate.isCurrentPlaybackRequest(generation) else { return }
                let request = await LibraryPlaybackRequest.make(selectedID: video.id, rows: rows,
                    folders: current, startOver: startOver, automaticFolderPlaylists: automaticFolderPlaylists)
                // A slow mounted volume may have delayed this request while
                // another play or disk mutation began. Never open stale results.
                guard !Task.isCancelled, diskActionGate.isCurrentPlaybackRequest(generation) else { return }
                guard let request else {
                    if current.contains(where: { $0.id == video.folderID && $0.isAvailable }) {
                        scanner.scan(video.folderID)
                    } else { await refresh() }
                    return
                }
                if let openLibraryPlayback { openLibraryPlayback(request) }
                else if startOver { openFromBeginning(request.path) }
                else { openFiles([request.path]) }
            } catch {
                guard !Task.isCancelled, diskActionGate.isCurrentPlaybackRequest(generation) else { return }
                errorMessage = error.localizedDescription
            }
        }
    }

    private func chooseFolder() {
        guard !edits.isBusy, !scanner.isScanning, let window = NSApp.keyWindow else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Add"
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let url = panel.url else { return }
            edits.enqueue {
                do {
                    try await scanner.store.add(url)
                    await refresh()
                    scanner.scan()
                } catch { errorMessage = error.localizedDescription }
            }
        }
    }

    private func updateContinueWatching(_ video: LibraryFolderStore.IndexedVideo, action: LibraryFolderStore.ContinueWatchingAction) {
        edits.enqueue {
            do {
                try await scanner.store.updateContinueWatching(video.id, action: action)
                if action == .markWatched { scanner.publishLibraryItemChange() }
                await refresh()
            } catch { errorMessage = error.localizedDescription }
        }
    }

    private func markPortraitWatched(_ ids: [Int64], _ watched: Bool) {
        edits.enqueue {
            do {
                try await scanner.store.setWatched(ids, watched: watched)
                scanner.publishLibraryItemChange()
                await refresh()
            } catch { errorMessage = error.localizedDescription }
        }
    }

    private func refresh() async {
        let generation = UUID()
        refreshGeneration = generation
        do {
            let target = navigation.detail
            let scope: LibraryFolderStore.DetailScope?
            switch target {
            case .video(let id): scope = .video(id)
            case .series(let id): scope = .show(id)
            case nil: scope = nil
            }
            let requestedInfo = openItemInfo
            let updatedFolders = try await scanner.store.folders()
            let rows = try await scanner.store.indexedVideos(includingMissingFor: scope, includingMissingShowMembers: true,
                                                             retainingInfoVideoID: requestedInfo?.retainedVideoID)
            guard !Task.isCancelled, generation == refreshGeneration, navigation.detail == target else { return }
            if !folders.isEmpty && updatedFolders.isEmpty {
                clearDestinationContext()
                query = ""
                heroHeight = 0
                seriesHeroHeight = 0
                seriesOffset = 0
            }
            folders = updatedFolders
            let projection = LibraryItemRows(rows)
            indexedRows = projection
            searchSnapshot = UUID()
            if let panel = itemInfoWindow, let info = openItemInfo, info.isActive(in: panel) {
                if info === requestedInfo || info.retainedVideoID == requestedInfo?.retainedVideoID {
                    infoProbeTask?.cancel()
                    if let latest = info.refresh(panel: panel, rows: projection, folders: updatedFolders, canPlay: { video in
                        video.isOnline && updatedFolders.contains { $0.id == video.folderID && $0.isAvailable }
                    }) { probeItemInfo(latest, info: info, panel: panel) }
                } else {
                    // A different exact utility was opened while the index
                    // read awaited. Refresh its own missing identity instead
                    // of treating its absence in the older scope as deletion.
                    Task { await refresh() }
                }
            }
            navigation.reconcile(folders: Set(updatedFolders.map(\.id)), needsReviewCount: needsReviewCount)
        } catch {
            if !Task.isCancelled, generation == refreshGeneration { errorMessage = error.localizedDescription }
        }
    }
}


/// The browse contract works from known index fields only; it never invents
/// match counts, metadata or availability actions.
/// Local navigation lifetime, not global scanner state. Only the actual
/// Rescan click in this folder visit grants a request permission to appear.
struct LibraryFolderScanVisit {
    private(set) var folderID: Int64?
    private var requestID: UUID?

    mutating func select(_ id: Int64?) {
        guard folderID != id else { return }
        folderID = id
        requestID = nil
    }

    mutating func begin(_ feedback: LibraryScopedScanFeedback?, previousID: UUID?) {
        guard let feedback, feedback.folderID == folderID, feedback.id != previousID,
              feedback.phase == .scanning else { return }
        requestID = feedback.id
    }

    func feedback(for folderID: Int64, current: LibraryScopedScanFeedback?) -> LibraryScopedScanFeedback? {
        guard let current, self.folderID == folderID, current.folderID == folderID,
              requestID == current.id else { return nil }
        return current
    }
}

enum LibraryV2BrowsePresentation {
    static let topInset = LibrarySpacing.verticalInset
    static func headerGap(for destination: LibraryDestination) -> CGFloat {
        LibrarySpacing.headingGap
    }
    static func genreNames(in videos: [LibraryFolderStore.IndexedVideo]) -> [String] {
        Set(videos.flatMap(\.displayGenres)).sorted()
    }
    static func matchesGenre(_ genre: String?, video: LibraryFolderStore.IndexedVideo) -> Bool {
        genre.map(video.displayGenres.contains) ?? false
    }
    static let searchGuidance = "Try searching by title, folder name, or local filename."
    static let offlineGuidance = "Reconnect the external volume or folder to resume playback."
    static let emptyCategoryGuidance = "Videos matching this category will appear here after scanning."

    static func emptyCategoryTitle(_ destination: LibraryDestination) -> String? {
        switch destination {
        case .movies: "No Movies Yet"
        case .tvShows: "No TV Shows Yet"
        case .otherVideos: "No Other Videos Yet"
        default: nil
        }
    }

    static func scanTitle(isScanning: Bool, isPaused: Bool, folderName: String?) -> String {
        guard isScanning else { return "Library scan" }
        if isPaused { return folderName.map { "Scan of “\($0)” paused" } ?? "Library scan paused" }
        return folderName.map { "Scanning “\($0)”…" } ?? "Scanning Library…"
    }

    static func noResultsTitle(query: String) -> String { "No Results for “\(query)”" }
    static func offlineTitle(folderName: String) -> String { "“\(folderName)” Is Unavailable" }
    static func matchCount(_ count: Int) -> String { "\(count) \(count == 1 ? "match" : "matches")" }

    static func sizeLabel(_ totalBytes: Int64?) -> String? {
        totalBytes.flatMap { $0 >= 0 ? ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) : nil }
    }

    static func folderSummary(itemCount: Int, totalBytes: Int64? = nil, hint: LibraryFolderStore.Hint) -> String {
        var fields = ["\(itemCount) \(itemCount == 1 ? "item" : "items")"]
        if let size = sizeLabel(totalBytes) { fields.append(size) }
        fields.append(hint.title)
        return fields.joined(separator: " · ")
    }

    static func settingsFolderSummary(_ inventory: LibraryFolderStore.VideoInventory) -> String {
        ["\(inventory.count) \(inventory.count == 1 ? "video" : "videos")", sizeLabel(inventory.totalBytes)]
            .compactMap { $0 }.joined(separator: " · ")
    }

    static func scanSummary(_ report: LibraryFolderStore.ScanReport) -> String {
        var fields = ["\(report.indexedFiles) videos checked"]
        if let size = sizeLabel(report.indexedBytes) { fields.append(size) }
        if report.unavailableFolders > 0 { fields.append("\(report.unavailableFolders) offline") }
        return fields.joined(separator: " · ")
    }

    static func matches(query: String, title: String, showTitle: String?, relativePath: String, folderName: String?) -> Bool {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return false }
        // A single letter in common codec/release tags (x264/x265) or
        // folder names is not a useful title search: it can match an entire
        // library. Single-character queries stay scoped to displayed titles.
        let titleMatches = [title, showTitle ?? ""].contains { $0.localizedStandardContains(text) }
        guard text.count > 1 else { return titleMatches }
        return titleMatches || [relativePath, folderName ?? ""].contains { $0.localizedStandardContains(text) }
    }
}

struct LibraryV2BrowseEmptyState<Actions: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    let title: String
    let symbol: String
    let guidance: String?
    let titleSize: CGFloat
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 36, weight: .regular))
                .foregroundStyle(LibraryV2Theme.secondary(colorScheme))
                .accessibilityHidden(true)
            Text(title)
                .font(.system(size: titleSize, weight: .semibold))
                .tracking(-titleSize * 0.01)
                .foregroundStyle(LibraryV2Theme.primary(colorScheme))
                .accessibilityAddTraits(.isHeader)
            if let guidance {
                Text(guidance)
                    .font(.system(size: 13))
                    .foregroundStyle(LibraryV2Theme.secondary(colorScheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
            actions()
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: 460)
    }
}

private struct LibrarySearchSurface: ViewModifier {
    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.glassEffect(.regular, in: Capsule())
        } else {
            content.background(.regularMaterial, in: Capsule())
        }
    }
}

struct LibraryPosterGrid<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        let width = LibraryHomeLayout.posterCard.width
        // Permit fractional layout rounding at the native split divider without
        // changing the poster view's fixed size or the requested gap.
        LazyVGrid(columns: [GridItem(.adaptive(minimum: width - 0.25, maximum: width), spacing: LibrarySpacing.cardGap)],
                  alignment: .leading, spacing: LibrarySpacing.cardGap, content: content)
    }
}

/// Put margins on the scrolling content, not the viewport or scroll indicator.
struct LibraryBrowseScroll<Content: View>: View {
    @Environment(\.libraryContentInset) private var contentInset
    @ViewBuilder let content: () -> Content

    var body: some View {
        ScrollView(content: content)
            .contentMargins(.horizontal, contentInset, for: .scrollContent)
            .contentMargins(.bottom, LibrarySpacing.verticalInset, for: .scrollContent)
    }
}

/// A persistent sibling header covers the native scroll's promoted titlebar
/// area. Its native editors must outlive the empty/results content branch.
/// Home and details use their own artwork-backed layouts.
struct LibraryBrowseLayout<Header: View, Content: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    let spacing: CGFloat
    let header: Header
    let content: Content

    init(spacing: CGFloat = LibrarySpacing.sectionGap,
         @ViewBuilder header: () -> Header, @ViewBuilder content: () -> Content) {
        self.spacing = spacing
        self.header = header()
        self.content = content()
    }

    var body: some View {
        // Preserve the real split viewport rather than allowing a flexible
        // empty-state ideal size to grow the native window.
        GeometryReader { viewport in
            VStack(alignment: .leading, spacing: 0) {
                // Keep the actual native search editor in a stable sibling.
                // Attaching it using safeAreaInset on the changing body would
                // destroy the native editor when results become empty.
                header
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, LibraryV2BrowsePresentation.topInset)
                    .padding(.bottom, spacing)
                    .background { LibraryV2Theme.canvas(colorScheme) }
                    .zIndex(1)
                content
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            .frame(width: viewport.size.width, height: viewport.size.height, alignment: .topLeading)
        }
    }
}


/// Use the same native window material as the approved preview.
struct LibraryNativeWindowBackdrop: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .windowBackground
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}
