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

/// Explicit command from the native app menu; ordinary playback return
/// changes visibility without requesting a navigation reset.
@MainActor
private final class LibraryHomeNavigationRequest: ObservableObject {
    @Published private(set) var generation = 0
    func requestHome() { generation += 1 }
}

@MainActor
final class LibraryWindowShellView: NSView {
    private let playerContainer: NSView
    private let library: NSHostingView<LibraryShellContent>
    private let homeRequest: LibraryHomeNavigationRequest
    private let openFiles: ([String]) -> Void
    private var showingIdlePlayer: Bool
    private weak var libraryResponder: NSResponder?
    private var previousMinimum: NSSize?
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
         openFiles: @escaping ([String]) -> Void) {
        self.playerContainer = playerContainer
        self.openFiles = openFiles
        showingIdlePlayer = startLocation == .player
        let request = LibraryHomeNavigationRequest()
        homeRequest = request
        library = NSHostingView(rootView: LibraryShellContent(scanner: scanner, homeRequest: request, openFiles: openFiles))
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
        if active && !wasPlaying && !library.isHidden { libraryResponder = window?.firstResponder }
        isPlaybackActive = active
        hasDeferredLibraryToolbar = !active && deferLibraryToolbar
        if !active && wasPlaying { showingIdlePlayer = false }
        updateVisibility()
        if !active, wasPlaying, let responder = libraryResponder { window?.makeFirstResponder(responder) }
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

    func showIdlePlayer() {
        guard !isPlaybackActive else { return }
        showingIdlePlayer = true
        updateVisibility()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateVisibility()
    }

    private func updateVisibility() {
        let showPlayer = isPlaybackActive || showingIdlePlayer
        playerContainer.isHidden = !showPlayer
        library.isHidden = showPlayer
        guard let window else { return }
        if showPlayer, window.toolbar === libraryToolbar {
            window.toolbar = nil
            if let previousMinimum { window.minSize = previousMinimum }
            previousMinimum = nil
        } else if !showPlayer, !hasDeferredLibraryToolbar, window.toolbar !== libraryToolbar {
            previousMinimum = window.minSize
            window.toolbar = libraryToolbar
            window.toolbarStyle = .unified
            window.minSize = LibraryHomeLayout.minimumWindowSize
        }
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        library.isHidden || draggedPaths(sender).isEmpty ? [] : .copy
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let paths = draggedPaths(sender)
        guard !library.isHidden, !paths.isEmpty else { return false }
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
    @ObservedObject var scanner: LibraryScanActions
    @ObservedObject var homeRequest: LibraryHomeNavigationRequest
    let openFiles: ([String]) -> Void
    @State private var navigation = LibraryNavigation()
    @State private var folders: [LibraryFolderStore.Folder] = []
    @State private var videos: [LibraryFolderStore.IndexedVideo] = []
    @State private var missingDetailVideos: [LibraryFolderStore.IndexedVideo] = []
    @State private var query = ""
    @State private var titleFilter = LibraryTitleFilter()
    @State private var titleFilterFocused = false
    @State private var selectedGenre: String?
    @State private var sidebarWidth = LibrarySidebarWidthCalibration()
    @State private var homeOffset: CGFloat = 0
    @State private var heroHeight: CGFloat = 0
    @State private var seriesHeroHeight: CGFloat = 0
    @State private var seriesOffset: CGFloat = 0
    @State private var sort = Sort.recent
    @State private var pendingRemoval: LibraryFolderStore.Folder?
    @State private var errorMessage: String?
    @StateObject private var edits = LibrarySettingsEdits()

    private struct RefreshKey: Equatable {
        let scan: Int
        let playback: Int
        let detail: LibraryDetailDestination?
    }

    private enum Sort: String, CaseIterable { case recent = "Date Added", title = "Title", year = "Release Year" }
    private var needsReviewCount: Int { videos.filter(\.needsReview).count }
    private var folder: LibraryFolderStore.Folder? {
        guard case .folder(let id) = navigation.destination else { return nil }
        return folders.first { $0.id == id }
    }
    private var canAddFolder: Bool { !edits.isBusy && !scanner.isScanning }
    private var genreNames: [String] { Set(videos.flatMap(\.genres)).sorted() }

    private var detailVideos: [LibraryFolderStore.IndexedVideo] { videos + missingDetailVideos }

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
            if navigation.detail != nil || (navigation.destination == .home && heroHeight > 0) {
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
                            switch direction {
                            case .back: navigation.goBack()
                            case .forward: navigation.goForward()
                            }
                        }
                    }
                    .ignoresSafeArea(edges: .top)
                    .onGeometryChange(for: CGRect.self) { proxy in
                        proxy.frame(in: .named("librarySplit"))
                    } action: { frame in
                        sidebarWidth.observe(detailFrame: frame)
                    }
            }
            .coordinateSpace(name: "librarySplit")
            .toolbar(removing: .sidebarToggle)
        }
        // The native split view extends into the title bar; clipping this stack
        // would cut off that region, including the first sidebar rows.
        .task(id: RefreshKey(scan: scanner.revision, playback: scanner.playbackRevision, detail: navigation.detail)) { await refresh() }
        .onChange(of: homeRequest.generation) { _, _ in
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
            if let target = navigation.detail {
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
                LibraryHomeView(videos: videos, hasFolders: !folders.isEmpty, canAddFolder: canAddFolder,
                                heroHeight: $heroHeight, scrollOffset: $homeOffset,
                                play: play, addFolder: chooseFolder, openPoster: openPoster, openInfo: openInfo, loadTracks: loadTracks, openDestination: selectDestination,
                                updateContinueWatching: updateContinueWatching, markPortraitWatched: markPortraitWatched,
                                fileInfo: heroFileInfo, canPlay: canPlay, isScanning: scanner.isScanning,
                                allFoldersOffline: !folders.isEmpty && folders.allSatisfy { !$0.isAvailable })
            } else if navigation.destination == .recentlyAdded {
                LibraryRecentlyAddedView(videos: videos, canPlay: canPlay, play: play, openPoster: openPoster,
                                         markPortraitWatched: markPortraitWatched, titleFilter: titleFilter, filterField: AnyView(titleFilterField),
                                         emptyLibraryAction: folders.isEmpty ? AnyView(Button("Add Folder", systemImage: "plus", action: chooseFolder)
                                            .libraryActionCursor().disabled(!canAddFolder)) : nil)
            } else {
                nonHomeContent
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            if navigation.detail == nil && showsTitleFilter {
                LibraryTitleFilterShortcut(isFieldFocused: titleFilterFocused,
                                           focus: focusTitleFilter, escape: escapeTitleFilter)
            }
        }
    }

    private var browseSectionTitle: String? {
        switch navigation.destination {
        case .movies: "Movies"
        case .tvShows: "TV Shows"
        default: folder?.name
        }
    }

    private var showsTitleFilter: Bool { navigation.destination.supportsTitleFilter }

    private var nonHomeContent: some View {
        let entries = LibraryPosterEntry.grouped(displayedVideos, allVideos: videos)
        let visibleEntries = titleFilter.entries(entries, for: navigation.destination)
        return LibraryBrowseLayout {
            if selectedGenre != nil || (browseSectionTitle != nil && displayedVideos.isEmpty && !showsTitleFilter) {
                contextualActions.padding(.horizontal, LibrarySpacing.contentInset)
            }
            if navigation.destination == .search {
                searchInput.padding(.horizontal, LibrarySpacing.contentInset)
            }
            if navigation.destination == .genres && selectedGenre == nil && !genreNames.isEmpty {
                List(genreNames, id: \.self) { genre in
                    Button(genre) { selectedGenre = genre }.libraryActionCursor()
                }
                .scrollContentBackground(.hidden)
                .contentMargins(.horizontal, LibrarySpacing.contentInset, for: .scrollContent)
            } else if !displayedVideos.isEmpty || showsTitleFilter {
                LibraryBrowseScroll {
                    VStack(alignment: .leading, spacing: LibrarySpacing.headingGap) {
                        if browseSectionTitle != nil {
                            contextualActions
                        } else {
                            HStack(spacing: LibrarySpacing.controlGap) {
                                Spacer()
                                if showsTitleFilter { titleFilterField }
                                sortMenu
                            }
                        }
                        if showsTitleFilter && visibleEntries.isEmpty {
                            // Keep this exact header/field mounted when typing yields no matches.
                            if titleFilter.hasQuery && !entries.isEmpty {
                                ContentUnavailableView(navigation.destination == .movies ? "No matching movies" : "No matching titles", systemImage: "magnifyingglass",
                                                       description: Text("Try a different title."))
                                    .frame(maxWidth: .infinity)
                            } else {
                                emptyBrowseContent
                                    .frame(maxWidth: .infinity)
                            }
                        } else {
                            LibraryPosterGrid {
                                ForEach(visibleEntries) { entry in
                                    LibraryPortraitCard(entry: entry, showType: navigation.destination.showsCardType,
                                                        canPlay: canPlay(entry.video), markWatched: markPortraitWatched) {
                                        openPoster(entry)
                                    }
                                }
                            }
                        }
                    }
                }
            } else if navigation.destination == .search && folders.isEmpty {
                VStack(alignment: .leading, spacing: LibrarySpacing.controlGap) {
                    Text("Add a folder to search your videos.").foregroundStyle(.secondary)
                    Button("Add Folder", systemImage: "plus", action: chooseFolder)
                        .libraryActionCursor()
                        .disabled(!canAddFolder)
                }
                .padding(.horizontal, LibrarySpacing.contentInset)
                Spacer(minLength: 0)
            } else if navigation.destination == .search && searchQuery.isEmpty {
                Spacer(minLength: 0)
            } else {
                emptyBrowseContent
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.horizontal, LibrarySpacing.contentInset)
            }
        }
    }

    private var emptyBrowseContent: some View {
        ContentUnavailableView {
            Label(emptyTitle, systemImage: emptyIcon)
        } description: {
            if let emptyGuidance { Text(emptyGuidance) }
        } actions: {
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
        if let cached = video.trackMetadata, cached.duration != nil { return cached }
        let store = scanner.store
        return await LibraryTrackProbeGate.shared.run {
            // Recheck after waiting so another visible view's successful probe
            // can satisfy this request without opening another mpv instance.
            let cached = try? await store.cachedTrackMetadata(for: video)
            if let cached, cached.duration != nil { return cached }
            guard !Task.isCancelled,
                  let tracks = try? await store.inspectVideo(video, inspect: { LibraryTrackProbe.inspect($0) }),
                  !Task.isCancelled else { return cached }
            guard (try? await store.saveTrackMetadata(tracks, for: video)) == true else { return cached }
            return tracks
        }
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
            TextField("Search movies, TV shows, and filenames", text: $query)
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
        selectedGenre = nil
        titleFilter.clear()
        titleFilterFocused = false
        homeOffset = 0
        navigation.select(destination)
    }

    private var contextualActions: some View {
        HStack(alignment: browseSectionTitle != nil ? .top : .center, spacing: LibrarySpacing.controlGap) {
            if selectedGenre != nil {
                Button { selectedGenre = nil } label: { Image(systemName: "chevron.left") }
                    .libraryActionCursor()
                    .accessibilityLabel("Back to genres")
            }
            Text(selectedGenre ?? browseSectionTitle ?? "")
                .font(browseSectionTitle != nil ? .title2.weight(.semibold) : .headline)
                .lineLimit(1).accessibilityAddTraits(.isHeader)
            Spacer()
            if showsTitleFilter { titleFilterField }
            if browseSectionTitle != nil && (!displayedVideos.isEmpty || showsTitleFilter) { sortMenu }
            if let folder {
                Button { scanner.scan(folder.id) } label: {
                    Image(systemName: "arrow.clockwise").frame(height: LibrarySpacing.compactControlLabelHeight)
                }
                    .frame(height: LibrarySpacing.compactControlHeight)
                    .libraryActionCursor()
                    .accessibilityLabel("Rescan \(folder.name)")
                    .disabled(scanner.isScanning || edits.isBusy || !folder.isAvailable)
                Button { pendingRemoval = folder } label: {
                    Image(systemName: "minus.circle").frame(height: LibrarySpacing.compactControlLabelHeight)
                }
                    .frame(height: LibrarySpacing.compactControlHeight)
                    .libraryActionCursor()
                    .accessibilityLabel("Remove \(folder.name)")
                    .disabled(scanner.isScanning || edits.isBusy)
            }
        }
        .frame(minHeight: browseSectionTitle == nil ? 28 : nil, alignment: .topLeading)
    }

    private func focusTitleFilter() {
        guard showsTitleFilter, navigation.detail == nil else { return }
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
        case .movies: return "No movies yet"
        case .tvShows: return "No TV shows yet"
        case .otherVideos: return "No other videos yet"
        case .genres: return selectedGenre == nil ? "No genres yet" : "No videos in this genre"
        case .needsReview: return "Nothing to review"
        case .search: return "No results"
        default: return "No videos"
        }
    }

    private var emptyGuidance: String? {
        switch navigation.destination {
        case .movies: return "Add a folder that contains movies."
        case .tvShows: return "Add a folder that contains TV shows."
        case .recentlyAdded, .otherVideos: return "Add a folder to bring in more videos."
        case .genres, .needsReview: return folders.isEmpty ? "Add a folder to get started." : nil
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
        let search = searchQuery
        let filtered = videos.filter { video in
            switch navigation.destination {
            case .home, .recentlyAdded: true
            case .movies: video.kind == "movie"
            case .tvShows: video.kind == "episode"
            case .otherVideos: video.kind == "other"
            case .genres: selectedGenre.map(video.genres.contains) ?? false
            case .needsReview: video.needsReview
            case .folder(let id): video.folderID == id
            case .search:
                !search.isEmpty && [video.title, video.showTitle ?? "", video.relativePath]
                    .contains { $0.localizedStandardContains(search) }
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

    private func play(_ video: LibraryFolderStore.IndexedVideo) {
        let components = video.relativePath.split(separator: "/", omittingEmptySubsequences: false)
        guard video.isOnline, !components.isEmpty,
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return }
        Task {
            do {
                let current = try await scanner.store.folders()
                guard let folder = current.first(where: { $0.id == video.folderID && $0.isAvailable }) else {
                    await refresh()
                    return
                }
                let base = URL(fileURLWithPath: folder.path, isDirectory: true).resolvingSymlinksInPath()
                let file = base.appendingPathComponent(video.relativePath).resolvingSymlinksInPath()
                guard file.path.hasPrefix(base.path == "/" ? "/" : base.path + "/") else { return }
                guard (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else {
                    scanner.scan(folder.id)
                    return
                }
                openFiles([file.path])
            } catch { errorMessage = error.localizedDescription }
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
                await refresh()
            } catch { errorMessage = error.localizedDescription }
        }
    }

    private func markPortraitWatched(_ ids: [Int64], _ watched: Bool) {
        edits.enqueue {
            do {
                try await scanner.store.setWatched(ids, watched: watched)
                await refresh()
            } catch { errorMessage = error.localizedDescription }
        }
    }

    private func refresh() async {
        do {
            let target = navigation.detail
            let scope: LibraryFolderStore.DetailScope?
            switch target {
            case .video(let id): scope = .video(id)
            case .series(let id): scope = .show(id)
            case nil: scope = nil
            }
            let updatedFolders = try await scanner.store.folders()
            let rows = try await scanner.store.indexedVideos(includingMissingFor: scope)
            guard !Task.isCancelled, navigation.detail == target else { return }
            folders = updatedFolders
            missingDetailVideos = rows.filter(\.isMissing)
            videos = rows.filter { !$0.isMissing }
            navigation.reconcile(folders: Set(updatedFolders.map(\.id)), needsReviewCount: needsReviewCount)
        } catch {
            if !Task.isCancelled { errorMessage = error.localizedDescription }
        }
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
    @ViewBuilder let content: () -> Content

    var body: some View {
        ScrollView(content: content)
            .contentMargins(.horizontal, LibrarySpacing.contentInset, for: .scrollContent)
            .contentMargins(.bottom, LibrarySpacing.verticalInset, for: .scrollContent)
    }
}

/// Browse views share the vertical spacing of Home’s shelves without a reserved toolbar.
struct LibraryBrowseLayout<Content: View>: View {
    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: LibrarySpacing.sectionGap) { content }
            .padding(.top, LibrarySpacing.verticalInset)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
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
