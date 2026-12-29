// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import SwiftUI
import VidpLibrary

/// The geometry approved in the LIB-005 visual preview. Keep the hero,
/// Continue Watching and poster shelves at their distinct original ratios.
enum LibraryHomeLayout {
    static let windowSize = NSSize(width: 1220, height: 720)
    static let minimumWindowSize = NSSize(width: 760, height: 510)
    static let heroRatio: CGFloat = 16.0 / 9.0
    static let continueCard = CGSize(width: 294, height: 196)
    static let posterCard = CGSize(width: 168, height: 252)
    static let posterLabelGap: CGFloat = 8
    static let posterLabelHeight: CGFloat = 36
    static let posterFootprint = CGSize(width: 168, height: 296)
    static let homeHeroHeight: CGFloat = 400
}

/// Home is a preview of an existing destination, never its entire catalog.
struct LibraryHomeShelfPreview<Entry> {
    static var contentLimit: Int { 9 }
    let entries: [Entry]
    let showsSeeAll: Bool

    init(_ entries: [Entry], contentLimit: Int = Self.contentLimit) {
        self.entries = Array(entries.prefix(contentLimit))
        showsSeeAll = entries.count > contentLimit
    }
}

/// Shared margins and gaps for Library content. Native chrome and
/// full-bleed artwork keep their own geometry.
enum LibrarySpacing {
    static let contentInset: CGFloat = 40
    static func contentInset(forWindowWidth width: CGFloat) -> CGFloat { width >= 1032 ? 40 : 24 }
    static let verticalInset: CGFloat = 16
    static let sectionGap: CGFloat = 36
    static let headingGap: CGFloat = 16
    static let cardGap: CGFloat = 20
    static let controlGap: CGFloat = 12
    static let compactControlHeight: CGFloat = 24
    static let compactControlLabelHeight: CGFloat = 16
}

private struct LibraryContentInsetKey: EnvironmentKey { static let defaultValue: CGFloat = 40 }
private struct LibraryWindowWidthKey: EnvironmentKey { static let defaultValue: CGFloat = 1220 }
extension EnvironmentValues {
    var libraryContentInset: CGFloat {
        get { self[LibraryContentInsetKey.self] }
        set { self[LibraryContentInsetKey.self] = newValue }
    }
    var libraryWindowWidth: CGFloat {
        get { self[LibraryWindowWidthKey.self] }
        set { self[LibraryWindowWidthKey.self] = newValue }
    }
}

/// Portrait status is conservative: playback history, not shelf visibility,
/// distinguishes a genuinely new title from a partially played one.
enum LibraryPortraitStatus: String {
    case new = "New"
    case watched = "Watched"

    static func showStatus(_ status: LibraryFolderStore.ShowPlaybackStatus?) -> Self? {
        switch status {
        case .watched: .watched
        case .new: .new
        case .mixed, nil: nil
        }
    }

    static func actionTitle(isWatched: Bool) -> String {
        isWatched ? "Mark as Unwatched" : "Mark as Watched"
    }

    static func status(for videos: [LibraryFolderStore.IndexedVideo]) -> Self? {
        guard !videos.isEmpty else { return nil }
        if videos.allSatisfy(\.isWatched) { return .watched }
        if videos.allSatisfy({ !$0.isWatched && $0.lastPlayedAt == nil &&
            ($0.resumePosition ?? 0) == 0 && !$0.isContinueWatchingDismissed }) { return .new }
        return nil
    }
}

/// A show takes the position of its first matching video in the caller’s sorted list.
struct LibraryPosterEntry: Identifiable {
    enum ID: Hashable { case video(Int64), show(Int64) }

    let id: ID
    let video: LibraryFolderStore.IndexedVideo
    var seriesMetadata: [String]? = nil
    var groupedStatus: LibraryPortraitStatus? = nil
    var groupedEpisodeIDs: [Int64] = []

    var watchedTargetIDs: [Int64] {
        if case .show = id { return groupedEpisodeIDs }
        return [video.id]
    }

    var portraitStatus: LibraryPortraitStatus? {
        if case .show = id { return groupedStatus }
        return LibraryPortraitStatus.status(for: [video])
    }

    var showTitle: String? {
        if case .show = id { return video.showTitle ?? video.title }
        return nil
    }

    var detailDestination: LibraryDetailDestination? {
        if case .show(let showID) = id { return .series(showID) }
        if video.kind == "movie" { return .video(video.id) }
        return nil
    }

    static func grouped(_ videos: [LibraryFolderStore.IndexedVideo],
                        allVideos: [LibraryFolderStore.IndexedVideo]? = nil) -> [Self] {
        let episodesByShow = Dictionary(grouping: (allVideos ?? videos).filter { $0.kind == "episode" && $0.showID != nil }, by: \.showID)
        var seenShows = Set<Int64>()
        return videos.compactMap { video in
            guard video.kind == "episode", let showID = video.showID else {
                return Self(id: .video(video.id), video: video)
            }
            guard seenShows.insert(showID).inserted else { return nil }
            return Self(id: .show(showID), video: video,
                        seriesMetadata: LibraryDisplayMetadata.series(episodesByShow[showID] ?? [video]),
                        groupedStatus: LibraryPortraitStatus.showStatus(video.showPlaybackStatus),
                        groupedEpisodeIDs: (episodesByShow[showID] ?? [video]).map(\.id))
        }
    }

    static func episodes(_ videos: [LibraryFolderStore.IndexedVideo], showID: Int64) -> [LibraryFolderStore.IndexedVideo] {
        videos.filter { $0.kind == "episode" && $0.showID == showID }.sorted { lhs, rhs in
            let a = lhs.seasonNumber ?? Int.max, b = rhs.seasonNumber ?? Int.max
            if a != b { return a < b }
            let c = lhs.episodeNumber ?? Int.max, d = rhs.episodeNumber ?? Int.max
            if c != d { return c < d }
            let order = lhs.relativePath.localizedStandardCompare(rhs.relativePath)
            return order == .orderedSame ? lhs.id < rhs.id : order == .orderedAscending
        }
    }
}

/// A show follows its most recently played episode, never an older partial
/// episode just because that episode was skipped rather than marked watched.
struct LibrarySeriesProgress {
    typealias Video = LibraryFolderStore.IndexedVideo
    let episodes: [Video]
    let latest: Video?

    init(_ episodes: [Video]) {
        self.episodes = episodes.sorted { lhs, rhs in
            let l = (lhs.seasonNumber ?? Int.max, lhs.episodeNumber ?? Int.max)
            let r = (rhs.seasonNumber ?? Int.max, rhs.episodeNumber ?? Int.max)
            if l != r { return l < r }
            let order = lhs.relativePath.localizedStandardCompare(rhs.relativePath)
            return order == .orderedSame ? lhs.id < rhs.id : order == .orderedAscending
        }
        // Legacy playback migration preserves the resume position but has no
        // historical play date. Marking an undated episode watched clears that
        // position, so the watched flag must still anchor progression. Use
        // undated evidence only when no dated activity is known.
        latest = episodes.filter { $0.lastPlayedAt != nil }.max {
            let a = $0.lastPlayedAt ?? .distantPast, b = $1.lastPlayedAt ?? .distantPast
            return a == b ? $0.id < $1.id : a < b
        } ?? self.episodes.last { $0.isWatched || ($0.resumePosition ?? 0) > 0 }
    }

    func next(canPlay: (Video) -> Bool = { $0.isOnline }) -> Video? {
        guard let latest else { return nil }
        if !latest.isWatched { return canPlay(latest) ? latest : nil }
        guard let index = episodes.firstIndex(where: { $0.id == latest.id }) else { return nil }
        // Progression is by logical episode, not by file. A watched copy
        // satisfies that episode even when another encoding remains unwatched.
        let watchedEpisodes = Set(episodes.compactMap { video -> EpisodeKey? in
            guard video.isWatched, let number = video.episodeNumber else { return nil }
            return EpisodeKey(season: video.seasonNumber, number: number)
        })
        return episodes.dropFirst(index + 1).first { candidate in
            guard !candidate.isWatched, canPlay(candidate) else { return false }
            guard let number = candidate.episodeNumber else { return true }
            return !watchedEpisodes.contains(EpisodeKey(season: candidate.seasonNumber, number: number))
        }
    }

    private struct EpisodeKey: Hashable {
        let season: Int?
        let number: Int
    }

    func featured(canPlay: (Video) -> Bool = { $0.isOnline }) -> Video? {
        if let next = next(canPlay: canPlay) { return next }
        if let latest, canPlay(latest) { return latest }
        return episodes.first(where: canPlay)
    }
}

struct LibraryContinueWatchingEntry: Identifiable {
    typealias Video = LibraryFolderStore.IndexedVideo
    let id: LibraryPosterEntry.ID
    let video: Video
    let activity: Video

    var title: String? {
        guard case .show = id else { return nil }
        return video.showTitle
    }

    var episodeLabel: String? {
        guard case .show = id else { return nil }
        return video.episodeNumber.map { number in
            video.seasonNumber.map { "S\($0) E\(number)" } ?? "Episode \(number)"
        }
    }

    func target(for action: LibraryFolderStore.ContinueWatchingAction) -> Video {
        switch action {
        case .remove: activity
        case .markWatched: video
        }
    }

    static func entries(from videos: [Video], canPlay: (Video) -> Bool = { $0.isOnline }) -> [Self] {
        var shows: [Int64: [Video]] = [:]
        var entries: [Self] = []
        for video in videos {
            if video.kind == "episode", let showID = video.showID {
                shows[showID, default: []].append(video)
            } else if canPlay(video) && !video.isWatched && !video.isContinueWatchingDismissed && (video.resumePosition ?? 0) > 0 {
                entries.append(.init(id: .video(video.id), video: video, activity: video))
            }
        }
        for (showID, episodes) in shows {
            let progress = LibrarySeriesProgress(episodes)
            guard let activity = progress.latest, !activity.isContinueWatchingDismissed,
                  let video = progress.next(canPlay: canPlay) else { continue }
            entries.append(.init(id: .show(showID), video: video, activity: activity))
        }
        return entries.sorted {
            let a = $0.activity.lastPlayedAt ?? .distantPast, b = $1.activity.lastPlayedAt ?? .distantPast
            return a == b ? $0.activity.id > $1.activity.id : a > b
        }
    }
}

struct LibraryHeroArtwork: View {
    var posterStyle: LibraryPosterStyle? = nil
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let canvas = LibraryV2Theme.canvas(scheme)
        ZStack {
            if let posterStyle { posterStyle.heroBackground }
            else { canvas }
            LinearGradient(stops: [.init(color: canvas.opacity(0), location: 0),
                                   .init(color: canvas.opacity(0.45), location: 0.55),
                                   .init(color: canvas, location: 1)],
                           startPoint: .top, endPoint: .bottom)
            LinearGradient(stops: [.init(color: canvas.opacity(0.85), location: 0),
                                   .init(color: canvas.opacity(0.30), location: 0.45),
                                   .init(color: canvas.opacity(0), location: 1)],
                           startPoint: .leading, endPoint: .trailing)
        }
        .clipped()
        .accessibilityHidden(true)
    }
}

/// The first-folder experience is shared by every Library browse destination.
/// Only the copy and symbol change; layout and the Add Folder action do not.
struct LibraryNoFoldersPresentation: Equatable {
    let title: String
    let symbol: String
    let guidance: String

    static func forDestination(_ destination: LibraryDestination, hasFolders: Bool) -> Self? {
        guard !hasFolders else { return nil }
        return switch destination {
        case .home, .folder:
            .init(title: "Your Library Is Empty", symbol: "film.stack",
                  guidance: "Add a folder of local movies or shows to start watching.")
        case .search:
            .init(title: "Search Your Library", symbol: "magnifyingglass",
                  guidance: "Add a folder to search your videos.")
        case .recentlyAdded:
            .init(title: "Recently Added", symbol: "clock",
                  guidance: "Add a folder to see recently added videos.")
        case .movies:
            .init(title: "Your Movies", symbol: "film",
                  guidance: "Add a folder to browse your movies.")
        case .tvShows:
            .init(title: "Your TV Shows", symbol: "tv",
                  guidance: "Add a folder to browse your TV shows.")
        case .otherVideos:
            .init(title: "Other Videos", symbol: "play.rectangle",
                  guidance: "Add a folder to browse your other videos.")
        case .genres:
            .init(title: "Explore Genres", symbol: "square.grid.2x2",
                  guidance: "Add a folder to browse videos by genre.")
        case .needsReview:
            .init(title: "Needs Review", symbol: "exclamationmark.circle",
                  guidance: "Add a folder to review videos that need attention.")
        case .settings:
            nil
        }
    }
}

struct LibraryNoFoldersView: View {
    let presentation: LibraryNoFoldersPresentation
    let canAddFolder: Bool
    let addFolder: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: presentation.symbol).font(.system(size: 40, weight: .regular)).foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(presentation.title).font(.system(size: 20, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            Text(presentation.guidance)
                .font(.system(size: 13)).foregroundStyle(.secondary).multilineTextAlignment(.center)
            LibraryHeroButton(title: "Add Folder", symbol: "plus", horizontalPadding: 20, height: 40, action: addFolder)
                .disabled(!canAddFolder)
                .accessibilityIdentifier("LibraryNoFoldersAddFolder")
        }
        .padding(40).frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(LibraryV2Theme.canvas(scheme))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("LibraryNoFoldersState")
    }
}

struct LibraryHomeView: View {
    let videos: [LibraryFolderStore.IndexedVideo]
    @Binding var heroHeight: CGFloat
    @Binding var scrollOffset: CGFloat
    let play: (LibraryFolderStore.IndexedVideo) -> Void
    let openPoster: (LibraryPosterEntry) -> Void
    let openInfo: (LibraryFolderStore.IndexedVideo) -> Void
    let loadTracks: (LibraryFolderStore.IndexedVideo) async -> LibraryTrackDetails?
    let openDestination: (LibraryDestination) -> Void
    let updateContinueWatching: (LibraryFolderStore.IndexedVideo, LibraryFolderStore.ContinueWatchingAction) -> Void
    let markPortraitWatched: ([Int64], Bool) -> Void
    let fileInfo: (LibraryFolderStore.IndexedVideo) -> [String]
    let canPlay: (LibraryFolderStore.IndexedVideo) -> Bool
    let isScanning: Bool
    let allFoldersOffline: Bool
    var allShowVideos: [LibraryFolderStore.IndexedVideo]? = nil

    static func emptyMessage(hasFolders: Bool, isScanning: Bool, allFoldersOffline: Bool) -> String {
        if !hasFolders { return "Add a folder to get started." }
        if isScanning { return "Your videos will appear here after scanning." }
        if allFoldersOffline { return "Your Library folders are offline." }
        return "No videos available."
    }

    private var hero: LibraryFolderStore.IndexedVideo? { Self.featuredVideo(in: videos, canPlay: canPlay) }

    static func visibleContinueWatching(in videos: [LibraryFolderStore.IndexedVideo],
                                        hero: LibraryFolderStore.IndexedVideo?,
                                        canPlay: (LibraryFolderStore.IndexedVideo) -> Bool = { $0.isOnline }) -> [LibraryContinueWatchingEntry] {
        continueWatchingPresentation(in: videos, hero: hero, canPlay: canPlay).shelf
    }

    static func continueWatchingPresentation(in videos: [LibraryFolderStore.IndexedVideo],
                                             hero: LibraryFolderStore.IndexedVideo?,
                                             canPlay: (LibraryFolderStore.IndexedVideo) -> Bool = { $0.isOnline })
        -> (shelf: [LibraryContinueWatchingEntry], featured: LibraryContinueWatchingEntry?) {
        let entries = LibraryContinueWatchingEntry.entries(from: videos, canPlay: canPlay)
        guard let hero, canPlay(hero) else { return (entries, nil) }
        let identity: LibraryPosterEntry.ID
        if hero.kind == "episode", let showID = hero.showID {
            identity = .show(showID)
        } else {
            identity = .video(hero.id)
        }
        // The featured title has one Home representation, whether its current
        // action is Play or Resume. Move the queue entry's actions to the hero.
        guard let featured = entries.first(where: { $0.id == identity }) else { return (entries, nil) }
        return (entries.filter { $0.id != identity }, featured)
    }

    static func featuredVideo(in videos: [LibraryFolderStore.IndexedVideo],
                              canPlay: @escaping (LibraryFolderStore.IndexedVideo) -> Bool = { $0.isOnline }) -> LibraryFolderStore.IndexedVideo? {
        // The hero represents the first eligible Continue Watching entry, not
        // independently the latest playback history (which includes dismissals).
        if let first = LibraryContinueWatchingEntry.entries(from: videos, canPlay: canPlay).first {
            return first.video
        }

        // Without an active queue, fall back to legitimate playable content.
        // A dismissed series activity suppresses that show's Home feature, but
        // does not change the direct series detail page's progression.
        let progressByShow = Dictionary(grouping: videos.filter { $0.kind == "episode" && $0.showID != nil }, by: \.showID)
            .mapValues(LibrarySeriesProgress.init)
        func eligible(_ video: LibraryFolderStore.IndexedVideo) -> Bool {
            guard canPlay(video), !video.isContinueWatchingDismissed, !LibraryVideoCard.isInProgress(video) else { return false }
            if video.kind == "episode", let showID = video.showID {
                return progressByShow[showID]?.latest?.isContinueWatchingDismissed != true
            }
            return true
        }
        guard let selected = videos.lazy.filter(eligible).max(by: {
            $0.recentAddedAt == $1.recentAddedAt ? $0.id < $1.id : $0.recentAddedAt < $1.recentAddedAt
        }) else { return nil }
        if selected.kind == "episode", let showID = selected.showID,
           let featured = progressByShow[showID]?.featured(canPlay: eligible) {
            return featured
        }
        return selected
    }

    var body: some View {
        let presentation = Self.continueWatchingPresentation(in: videos, hero: hero, canPlay: canPlay)
        let watching = presentation.shelf
        LibraryHeroPage(heroHeight: $heroHeight, scrollOffset: $scrollOffset, posterStyle: hero.map(LibraryPosterStyle.init(video:)), artworkHeight: LibraryHomeLayout.homeHeroHeight) {
            LibraryHeroCopy(title: hero?.showTitle ?? hero?.title ?? "Your Library", subtitle: hero.flatMap(LibraryHeroPlaybackControls.episodeSubtitle(for:)),
                            posterStyle: hero.map(LibraryPosterStyle.init(video:))) {
                if let hero {
                    LibraryHeroPlaybackControls(video: hero, play: play, info: { openInfo(hero) }, canPlay: canPlay(hero), loadTracks: loadTracks,
                                                continueWatchingEntry: presentation.featured, updateContinueWatching: updateContinueWatching,
                                                watchedTarget: LibraryHeroWatchedTarget(video: hero),
                                                markWatched: markPortraitWatched, fileInfo: fileInfo(hero))
                } else {
                    Text(Self.emptyMessage(hasFolders: true, isScanning: isScanning, allFoldersOffline: allFoldersOffline))
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            }
        } top: {
            EmptyView()
        } shelves: {
            if !watching.isEmpty {
            LibraryCardShelf(title: "Continue Watching", heading: LibraryHeadingTypography.sectionFont) {
                ForEach(watching) { entry in
                    LibraryContinueWatchingCard(entry: entry, canPlay: canPlay(entry.video), loadTracks: loadTracks,
                                                updateContinueWatching: updateContinueWatching) { play(entry.video) }
                }
            }
            }
            TimelineView(LibraryRecentDaySchedule()) { context in
                let entries = LibraryRecentWindow(now: max(context.date, Date())).flattenedEntries(from: videos, allVideos: allShowVideos)
                posterShelf("Recently Added", entries: entries, emptyMessage: "No recent additions.", destination: .recentlyAdded)
            }
            posterShelf("Movies", entries: LibraryPosterEntry.grouped(videos.filter { $0.kind == "movie" }),
                        emptyMessage: "No movies yet.", destination: .movies)
            posterShelf("TV Shows", entries: LibraryPosterEntry.grouped(videos.filter { $0.kind == "episode" }, allVideos: allShowVideos),
                        emptyMessage: "No TV shows yet.", destination: .tvShows)
            posterShelf("Other Videos", entries: LibraryPosterEntry.grouped(videos.filter { $0.kind == "other" }),
                        emptyMessage: "No other videos yet.", destination: .otherVideos)
        }
    }

    private func posterShelf(_ title: String, entries: [LibraryPosterEntry], emptyMessage: String, destination: LibraryDestination) -> some View {
        let preview = LibraryHomeShelfPreview(entries)
        let openSection = { openDestination(destination) }
        return LibraryCardShelf(title: title, heading: LibraryHeadingTypography.sectionFont, emptyMessage: entries.isEmpty ? emptyMessage : nil,
                                openSection: openSection) {
            ForEach(preview.entries) { entry in
                LibraryPortraitCard(entry: entry, showType: destination.showsCardType, canPlay: canPlay(entry.video),
                                    loadTracks: loadTracks, markWatched: markPortraitWatched) { openPoster(entry) }
            }
            if preview.showsSeeAll {
                LibraryHomeSeeAllCard(sectionTitle: title, action: openSection)
            }
        }
    }
}

/// A navigation tile has the same footprint as a poster, but no media
/// artwork, playback data, badges, context menu or duration probes.
struct LibraryHomeSeeAllCard: View {
    let sectionTitle: String
    let action: () -> Void

    var body: some View {
        LibraryNavigationPosterCard(kind: .seeAll(sectionTitle), action: action)
    }
}

/// Media-free destinations reuse the poster footprint and standard card
/// chrome without inventing media records or playback actions.
struct LibraryNavigationPosterCard: View {
    enum Kind {
        case seeAll(String)
        case genre(String)
    }

    let kind: Kind
    let action: () -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var focused: Bool
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: LibraryHomeLayout.posterLabelGap) {
                artwork
                .frame(width: LibraryHomeLayout.posterCard.width, height: LibraryHomeLayout.posterCard.height)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay {
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(LibraryV2Theme.hairline(scheme), lineWidth: 1)
                        .allowsHitTesting(false)
                }
                .overlay {
                    if focused {
                        RoundedRectangle(cornerRadius: 14)
                            .stroke(LibraryV2Theme.focus(scheme), lineWidth: 2)
                            .padding(-3).allowsHitTesting(false)
                    }
                }
                .contentShape(RoundedRectangle(cornerRadius: 12))
                Color.clear
                    .frame(width: LibraryHomeLayout.posterCard.width, height: LibraryHomeLayout.posterLabelHeight)
                    .accessibilityHidden(true)
            }
        }
        .buttonStyle(LibraryV2CardButtonStyle())
        .focused($focused)
        .onHover { hovered = $0 }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: hovered)
        .libraryActionCursor()
        .accessibilityLabel(accessibilityTitle)
        .accessibilityHint("Open section")
    }

    private var accessibilityTitle: String {
        switch kind {
        case .seeAll(let title): "See All \(title)"
        case .genre(let name): name
        }
    }

    @ViewBuilder private var artwork: some View {
        switch kind {
        case .seeAll:
            VStack(spacing: 12) {
                Image(systemName: "arrow.right")
                    .font(.system(size: 23, weight: .medium))
                    .accessibilityHidden(true)
                Text("See All")
                    .font(.system(size: 15, weight: .semibold))
            }
            .foregroundStyle(LibraryV2Theme.primary(scheme))
            .frame(width: LibraryHomeLayout.posterCard.width, height: LibraryHomeLayout.posterCard.height)
            .background(hovered ? LibraryV2Theme.hover(scheme) : LibraryV2Theme.elevated(scheme))
        case .genre(let name):
            LibraryArtworkViewport(size: LibraryHomeLayout.posterCard, hovered: hovered, reduceMotion: reduceMotion) {
                ZStack {
                    LibraryPosterStyle(displayTitle: name).background
                    Text(name)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(LibraryV2Theme.primary(scheme))
                        .lineLimit(5)
                        .minimumScaleFactor(0.75)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 16)
                }
            }
        }
    }
}

/// The ellipsis is a separate button from the playable card. Use the system
/// AppKit menu to anchor above and at the trailing edge of the control.
private struct LibraryContinueWatchingMenu: View {
    let title: String
    let select: (LibraryFolderStore.ContinueWatchingAction) -> Void
    var portraitActionTitle: String? = nil
    var selection: LibraryItemSelection? = nil
    var portraitStyle = false
    var onMenuOpen: (Bool) -> Void = { _ in }
    var heroStyle = false
    var detailHero = false
    @State private var presenter = LibraryNativeItemMenuPresenter()
    @State private var loadingMenu = false
    @Environment(\.libraryItemActionRouting) private var routing
    @FocusState private var menuFocused: Bool
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Group {
            if heroStyle {
                menuButton
                    .modifier(LibraryFloatingChevron.Surface(outline: AnyShape(Circle())))
                    .help("More options")
            } else {
                menuButton
            }
        }
    }

    private var menuButton: some View {
        Button {
            guard !loadingMenu else { return }
            onMenuOpen(true)
            if let selection, let routing, let context = routing.context(selection) {
                if detailHero {
                    loadingMenu = true
                    Task { @MainActor in
                        defer { loadingMenu = false; onMenuOpen(false) }
                        let candidate = await routing.detailAutoDeleteCandidate(selection)
                        guard let current = routing.context(selection) else { return }
                        let commands = candidate.map { LibraryItemActionContext.detailHeroCommands(current.commands, isSeries: $0.isSeries, enabled: $0.enabled) } ?? current.commands
                        presenter.open(commands) { action in
                            if action == .autoDelete, let candidate { routing.toggleDetailAutoDelete(selection, candidate) }
                            else { routing.perform(selection, action) }
                        }
                    }
                    return
                }
                presenter.open(context.commands) { routing.perform(selection, $0) }
            } else {
                let legacy: [LibraryItemMenuCommand] = portraitActionTitle.map { [.init(.toggleWatched, $0)] }
                    ?? [.init(.removeContinueWatching, "Remove from Continue Watching"), .init(.toggleWatched, "Mark as Watched")]
                presenter.open(legacy) { select($0 == .removeContinueWatching ? .remove : .markWatched) }
            }
            onMenuOpen(false)
        } label: {
            if heroStyle {
                Image(systemName: "ellipsis")
                    .font(.system(size: 16, weight: .regular))
                    .foregroundStyle(LibraryV2Theme.primary(scheme))
                    .frame(width: 36, height: 36)
                    .contentShape(Circle())
            } else {
                LibraryCardSlotIcon(symbol: "ellipsis", pointSize: 15,
                                    foreground: portraitStyle ? LibraryV2Theme.primary(scheme).opacity(0.85) : .white.opacity(0.85))
            }
        }
        .buttonStyle(.plain)
        .background(LibraryItemMenuAnchor(presenter: presenter).allowsHitTesting(false))
        .focused($menuFocused)
        .onChange(of: menuFocused) { _, focused in
            if let selection { routing?.focus(selection, focused) }
        }
        .libraryActionCursor()
        .accessibilityLabel("More options for \(title)")
    }


}

struct LibraryHeroPage<Hero: View, Top: View, Shelves: View>: View {
    @Binding var heroHeight: CGFloat
    @Binding var scrollOffset: CGFloat
    var posterStyle: LibraryPosterStyle? = nil
    var artworkHeight: CGFloat? = nil
    @ViewBuilder let hero: () -> Hero
    @ViewBuilder let top: () -> Top
    @ViewBuilder let shelves: () -> Shelves
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                ZStack(alignment: .bottomLeading) {
                    Color.clear.frame(height: artworkHeight ?? LibraryHomeLayout.homeHeroHeight)
                    hero().fixedSize(horizontal: false, vertical: true).padding(.top, 84)
                }
                .background { LibraryHeroArtwork(posterStyle: posterStyle) }
                .overlay(alignment: .topLeading, content: top)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { heroHeight = $0 }
                VStack(alignment: .leading, spacing: LibrarySpacing.sectionGap, content: shelves)
                    .padding(.top, LibrarySpacing.sectionGap).padding(.bottom, LibrarySpacing.verticalInset)
            }
        }
        .background(LibraryV2Theme.canvas(scheme))
        .onScrollGeometryChange(for: CGFloat.self) {
            max(0, $0.contentOffset.y + $0.contentInsets.top)
        } action: { _, offset in scrollOffset = offset }
        .ignoresSafeArea(edges: .top)
    }
}

struct LibraryHeroCopy<Content: View>: View {
    let title: String
    var subtitle: String? = nil
    var posterStyle: LibraryPosterStyle? = nil
    @ViewBuilder let content: () -> Content
    @Environment(\.libraryContentInset) private var contentInset
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.system(size: 32, weight: .bold)).tracking(-0.64).lineLimit(2).minimumScaleFactor(0.7)
                    .frame(maxWidth: 576, alignment: .leading)
                if let subtitle {
                    Text(subtitle).font(.system(size: 18, weight: .semibold)).tracking(-0.18)
                        .foregroundStyle(.primary)
                        .lineLimit(contentInset == 24 ? 1 : 2)
                        .frame(maxWidth: 576, alignment: .leading)
                }
            }
            content()
        }
        .foregroundStyle(LibraryV2Theme.primary(scheme))
        .padding(.horizontal, contentInset).padding(.bottom, 32)
    }
}

enum LibraryDisplayMetadata {
    static func range(_ values: [Int], prefix: String = "") -> String? {
        guard let first = values.min(), let last = values.max() else { return nil }
        return first == last ? "\(prefix)\(first)" : "\(prefix)\(first)–\(prefix)\(last)"
    }

    static func yearRange(_ years: [Int]) -> String? {
        guard let first = years.min(), let last = years.max() else { return nil }
        if first == last { return String(first) }
        if first / 100 == last / 100 {
            return "\(first)–" + String(format: "%02d", last % 100)
        }
        return "\(first)–\(last)"
    }

    static func seasonRange(_ seasons: [Int]) -> String? {
        guard let first = seasons.min(), let last = seasons.max() else { return nil }
        return first == last ? "Season \(first)" : range(seasons, prefix: "S")
    }

    static func series(_ episodes: [LibraryFolderStore.IndexedVideo]) -> [String] {
        let years = episodes.flatMap { [$0.year, $0.showYear].compactMap { $0 } }.filter { $0 > 0 }
        let seasons = episodes.compactMap(\.seasonNumber).filter { $0 >= 0 }
        let count = Set(seasons).count
        let label = count > 0 ? "\(count) \(count == 1 ? "Season" : "Seasons")" : nil
        return [yearRange(years), label].compactMap { $0 }
    }

    static func yearAndGenres(_ video: LibraryFolderStore.IndexedVideo, includeGenres: Bool = true) -> [String] {
        let year = video.displayYear.flatMap { $0 > 0 ? String($0) : nil }
        let genres = video.displayGenres.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return [year, includeGenres && !genres.isEmpty ? genres.joined(separator: ", ") : nil].compactMap { $0 }
    }

    /// Facts about the actual indexed file, using only the known library root
    /// and validated relative path. No extra filesystem access is needed.
    static func fileInfo(relativePath: String, fileSize: Int64?, folderPath: String?) -> [String] {
        let components = relativePath.split(separator: "/", omittingEmptySubsequences: false)
        guard let filename = components.last,
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return [] }
        let format = (String(filename) as NSString).pathExtension.uppercased()
        let size = fileSize.flatMap { $0 >= 0 ? ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) : nil }
        let location: String? = folderPath.flatMap { root in
            guard root.hasPrefix("/") else { return nil }
            let folder = components.dropLast().reduce(URL(fileURLWithPath: root, isDirectory: true)) {
                $0.appendingPathComponent(String($1), isDirectory: true)
            }
            return (folder.standardizedFileURL.path as NSString).abbreviatingWithTildeInPath
        }
        return [format.isEmpty ? nil : format, size, location].compactMap { $0 }
    }

    static func runtime(_ video: LibraryFolderStore.IndexedVideo) -> String? {
        runtime(seconds: [video.mediaDuration, video.playbackDuration].compactMap({ $0 }).first(where: { $0.isFinite && $0 > 0 }))
    }

    static func runtime(seconds: Double?) -> String? {
        guard let seconds, seconds.isFinite, seconds > 0, seconds / 60 < Double(Int.max) else { return nil }
        let minutes = max(1, Int((seconds / 60).rounded()))
        let hours = minutes / 60, rest = minutes % 60
        if hours == 0 { return "\(minutes)m" }
        return rest == 0 ? "\(hours)h" : "\(hours)h \(rest)m"
    }
}

/// The hero acts on the displayed film or current episode. Whole-show
/// watched changes remain a separate, confirmed action on series posters.
struct LibraryHeroWatchedTarget: Equatable {
    let title: String
    let ids: [Int64]
    let isWatched: Bool

    init(video: LibraryFolderStore.IndexedVideo) {
        title = [video.showTitle ?? video.title,
                 video.kind == "episode" ? LibrarySeriesPage.episodeNumberLabel(video) : nil].compactMap { $0 }.joined(separator: " · ")
        ids = [video.id]
        isWatched = video.isWatched
    }

    var actionTitle: String { LibraryPortraitStatus.actionTitle(isWatched: isWatched) }
    var nextWatched: Bool { !isWatched }
}

struct LibraryHeroWatchedMenu: View {
    let target: LibraryHeroWatchedTarget
    let markWatched: ([Int64], Bool) -> Void
    var detailHero = false

    var body: some View {
        LibraryContinueWatchingMenu(title: target.title, select: { _ in
            markWatched(target.ids, target.nextWatched)
        }, portraitActionTitle: target.actionTitle, selection: target.ids.first.map { .video($0) }, heroStyle: true, detailHero: detailHero)
    }
}

private struct LibraryMediaTrackSnapshot {
    let key: String
    let details: LibraryTrackDetails
    static func key(for video: LibraryFolderStore.IndexedVideo, canPlay: Bool) -> String {
        "\(video.id):\(video.folderID):\(video.relativePath):\(video.isOnline):\(video.fileSize ?? -1):\(video.fileModifiedAt ?? -1):\(video.fileFingerprint?.base64EncodedString() ?? "-"):\(video.fileResourceID?.base64EncodedString() ?? "-"):\(video.addedAt.timeIntervalSince1970):\(canPlay)"
    }
    static func value(_ snapshot: Self?, video: LibraryFolderStore.IndexedVideo, canPlay: Bool) -> LibraryTrackDetails? {
        if let snapshot, snapshot.key == key(for: video, canPlay: canPlay) { return snapshot.details }
        return video.trackMetadata
    }
}

/// Shared metadata and playback action used by Home and series heroes.
struct LibraryHeroPlaybackControls: View {
    let video: LibraryFolderStore.IndexedVideo
    let play: (LibraryFolderStore.IndexedVideo) -> Void
    var info: (() -> Void)? = nil
    var canPlay = true
    var loadTracks: ((LibraryFolderStore.IndexedVideo) async -> LibraryTrackDetails?)? = nil
    var continueWatchingEntry: LibraryContinueWatchingEntry? = nil
    var updateContinueWatching: ((LibraryFolderStore.IndexedVideo, LibraryFolderStore.ContinueWatchingAction) -> Void)? = nil
    var watchedTarget: LibraryHeroWatchedTarget? = nil
    var markWatched: (([Int64], Bool) -> Void)? = nil
    var fileInfo: [String] = []
    var unavailableReason: String? = nil
    var detailHero = false
    var detailTracks: LibraryTrackDetails? = nil
    @Environment(\.colorScheme) private var scheme
    @Environment(\.libraryItemActionRouting) private var routing
    @FocusState private var playFocused: Bool
    private var itemSelection: LibraryItemSelection { continueWatchingEntry.map(LibraryItemSelection.init) ?? .video(video.id) }
    @State private var loadedTracks: (key: String, details: LibraryTrackDetails)?
    private var trackKey: String {
        "\(video.id):\(video.folderID):\(video.relativePath):\(video.isOnline):\(video.fileSize ?? -1):\(video.fileModifiedAt ?? -1):\(video.fileFingerprint?.base64EncodedString() ?? "-"):\(video.fileResourceID?.base64EncodedString() ?? "-"):\(video.addedAt.timeIntervalSince1970):\(canPlay)"
    }
    private var tracks: LibraryTrackDetails? {
        if detailHero { return detailTracks ?? video.trackMetadata }
        if let loadedTracks, loadedTracks.key == trackKey { return loadedTracks.details }
        return video.trackMetadata
    }

    static func availabilityReason(for video: LibraryFolderStore.IndexedVideo, folderAvailable: Bool) -> String? {
        if !folderAvailable { return "Folder is offline" }
        if video.isMissing { return "File is missing" }
        if !video.isOnline { return "Folder is offline" }
        return nil
    }

    static func episodeSubtitle(for video: LibraryFolderStore.IndexedVideo) -> String? {
        guard video.kind == "episode",
              let title = LibrarySeriesPage.episodeName(video)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !title.isEmpty else { return nil }
        let ignored = [video.showTitle, video.episodeNumber.map { "Episode \($0)" },
                       LibrarySeriesPage.episodeNumberLabel(video), "Episode"].compactMap { $0 }
        return ignored.contains { $0.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(title) == .orderedSame } ? nil : title
    }

    static func metadataRows(for video: LibraryFolderStore.IndexedVideo, probedDuration: Double? = nil) -> [[String]] {
        let identity = LibraryDisplayMetadata.yearAndGenres(video) +
            [video.kind == "episode" ? LibrarySeriesPage.episodeNumberLabel(video) : nil].compactMap { $0 }
        let duration = [video.mediaDuration, probedDuration, video.playbackDuration].compactMap { $0 }.first { $0.isFinite && $0 > 0 }
        let timing = [LibraryDisplayMetadata.runtime(seconds: duration),
                      LibraryVideoCard.isInProgress(video) ? LibraryVideoCard.timeLeft(video, probedDuration: probedDuration) : nil].compactMap { $0 }
        return [identity, timing].filter { !$0.isEmpty }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            let metadataRows = Self.metadataRows(for: video, probedDuration: tracks?.duration)
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(metadataRows.enumerated()), id: \.offset) { _, row in
                    Text(row.joined(separator: " · "))
                }
                if let unavailableReason { Text(unavailableReason) }
            }
            .font(.system(size: 13, weight: .medium)).monospacedDigit()
            .foregroundStyle(scheme == .dark ? .white.opacity(0.75) : LibraryV2Theme.secondary(scheme))
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 576, alignment: .leading)
            if detailHero, let progress = LibraryVideoCard.playbackTiming(for: video, probedDuration: tracks?.duration).progress {
                ZStack(alignment: .leading) {
                    Capsule().fill(LibraryV2Theme.primary(scheme).opacity(0.25))
                    Capsule().fill(LibraryV2Theme.primary(scheme).opacity(0.90))
                        .frame(width: max(LibraryCardProgressTrack.height, 176 * progress))
                }.frame(width: 176, height: LibraryCardProgressTrack.height).accessibilityHidden(true)
            }
            HStack(spacing: 10) {
                LibraryHeroButton(title: LibraryVideoCard.isInProgress(video) ? "Resume" : "Play", symbol: "play.fill", horizontalPadding: 20) { play(video) }
                    .disabled(!canPlay || !video.isOnline)
                    .focused($playFocused)
                    .onChange(of: playFocused) { _, focused in routing?.focus(itemSelection, focused) }
                if let info {
                    LibraryHeroInfoButton(action: info)
                }
                if let entry = continueWatchingEntry, let updateContinueWatching {
                    LibraryContinueWatchingMenu(title: entry.title ?? entry.video.title,
                                                select: { action in updateContinueWatching(entry.target(for: action), action) },
                                                selection: LibraryItemSelection(entry), heroStyle: true)
                } else if let watchedTarget, let markWatched {
                    LibraryHeroWatchedMenu(target: watchedTarget, markWatched: markWatched, detailHero: detailHero)
                }
            }
        }
        .modifier(LibraryItemSecondaryMenu(selection: itemSelection))
        .task(id: trackKey) {
            guard !detailHero, let loadTracks, canPlay, video.isOnline else { return }
            let key = trackKey
            if let result = await loadTracks(video), !Task.isCancelled {
                loadedTracks = (key, result)
            }
        }
    }
}

struct LibraryDetailFacts: View {
    let fileInfo: [String]
    let tracks: LibraryTrackDetails?
    @Environment(\.colorScheme) private var scheme
    @Environment(\.libraryContentInset) private var contentInset
    @Environment(\.libraryWindowWidth) private var windowWidth

    struct Field: Equatable, Identifiable {
        let label: String
        let value: String
        var id: String { label }
    }

    /// Movie and current episode details share this exact projection. All
    /// known indexed file facts (format, size, containing path) remain intact.
    static func fields(fileInfo: [String], tracks: LibraryTrackDetails?) -> [Field] {
        let audio = tracks?.audio ?? []
        let subtitles = tracks?.subtitles ?? []
        var result: [Field] = []
        if !audio.isEmpty { result.append(.init(label: "Audio", value: audio.joined(separator: ", "))) }
        if !subtitles.isEmpty { result.append(.init(label: "Subtitles", value: subtitles.joined(separator: ", "))) }
        if !fileInfo.isEmpty { result.append(.init(label: "File", value: fileInfo.joined(separator: " · "))) }
        return result
    }

    var body: some View {
        let fields = Self.fields(fileInfo: fileInfo, tracks: tracks)
        if !fields.isEmpty {
            VStack(alignment: .leading, spacing: 20) {
                Rectangle().fill(LibraryV2Theme.hairline(scheme)).frame(height: 1)
                LazyVGrid(columns: Self.columns(windowWidth: windowWidth),
                          alignment: .leading, spacing: 12) {
                    ForEach(fields) { field in
                        HStack(alignment: .top, spacing: 8) {
                            factLabel(field.label + ":")
                            Self.factValue(field.value, scheme: scheme)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(Text(field.label))
                        .accessibilityValue(Text(field.value))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, contentInset)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    static func columns(windowWidth: CGFloat) -> [GridItem] {
        Array(repeating: GridItem(.flexible(minimum: 0), spacing: 40, alignment: .topLeading),
              count: windowWidth < 900 ? 1 : 3)
    }

    private func factLabel(_ text: String) -> some View {
        Text(text).font(.system(size: 12, weight: .semibold))
            .foregroundStyle(LibraryV2Theme.primary(scheme).opacity(0.90)).fixedSize()
    }

    static func factValue(_ text: String, scheme: ColorScheme) -> some View {
        Text(text).font(.system(size: 12)).foregroundStyle(LibraryV2Theme.secondary(scheme))
            .lineLimit(1)
            .truncationMode(.tail)
            .fixedSize(horizontal: false, vertical: true)
            .help(text)
    }

}

struct LibraryHeroInfoButton: View {
    let action: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Button(action: action) {
            Image(systemName: "info.circle")
                .font(.system(size: 16, weight: .regular))
                .foregroundStyle(LibraryV2Theme.primary(scheme))
                .frame(width: 36, height: 36)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .modifier(LibraryFloatingChevron.Surface(outline: AnyShape(Circle())))
        .libraryActionCursor()
        .accessibilityLabel("Info")
        .help("Info")
    }
}

struct LibraryHeroButton: View {
    let title: String
    let symbol: String
    var horizontalPadding: CGFloat = 18
    var height: CGFloat = 36
    let action: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Button(action: action) {
            HStack(spacing: HUDTopBarLayout.supportGap) {
                Image(systemName: symbol)
                    .font(.system(size: symbol == "play.fill" ? 16 : 14, weight: .semibold))
                    .accessibilityHidden(true)
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
            }
            .padding(.horizontal, horizontalPadding)
            .frame(height: height)
            .foregroundStyle(scheme == .dark ? Color.black : .white)
            .background(LibraryV2Theme.primary(scheme), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .libraryActionCursor()
    }
}

struct LibraryShelfPaging: Equatable {
    var offset: CGFloat = 0
    var content: CGFloat = 0
    var viewport: CGFloat = 0

    private var end: CGFloat { max(0, content - viewport) }
    private var current: CGFloat { min(end, max(0, offset)) }

    func target(towardEnd: Bool) -> CGFloat? {
        guard viewport > 0 else { return nil }
        let remaining = towardEnd ? end - current : current
        // 3 landscape cards occupy 922pt vs the nominal 920pt interior.
        // A 2–3pt residual margin (including the classic divider) hides no card.
        guard remaining > 3 else { return nil }
        // Keep a little context from the current page visible.
        let step = max(1, viewport - LibrarySpacing.contentInset)
        return towardEnd ? min(end, current + step) : max(0, current - step)
    }
}

private struct LibraryPortraitShelfVisibilityKey: EnvironmentKey {
    static let defaultValue = true
}
private extension EnvironmentValues {
    var libraryPortraitShelfVisible: Bool {
        get { self[LibraryPortraitShelfVisibilityKey.self] }
        set { self[LibraryPortraitShelfVisibilityKey.self] = newValue }
    }
}

struct LibraryCardShelf<Content: View>: View {
    @Environment(\.libraryContentInset) private var contentInset
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var position = ScrollPosition()
    @State private var paging = LibraryShelfPaging()
    @State private var shelfVisible = false
    @Environment(\.libraryPortraitShelfVisible) private var ancestorShelfVisible
    let title: String
    let heading: Font
    var emptyMessage: String?
    var openSection: (() -> Void)? = nil
    var trailingHeader: AnyView? = nil
    var emptyAction: AnyView? = nil
    @ViewBuilder let content: () -> Content

    private var headingContent: some View {
        Group {
                if let openSection {
                    Button(action: openSection) {
                        HStack(spacing: 6) {
                            Text(title).font(heading).tracking(LibraryHeadingTypography.sectionTracking)
                            Image(systemName: "chevron.right")
                                .font(heading)
                                .accessibilityHidden(true)
                        }
                    }
                    .buttonStyle(.plain)
                    .libraryActionCursor()
                    .accessibilityLabel(title)
                    .accessibilityHint("Open section")
                } else {
                    Text(title).font(heading).tracking(LibraryHeadingTypography.sectionTracking)
                }
        }
        .foregroundStyle(LibraryHeadingTypography.color)
        .accessibilityAddTraits(.isHeader)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: LibrarySpacing.headingGap) {
            if let trailingHeader {
                HStack(alignment: .top, spacing: LibrarySpacing.controlGap) {
                    headingContent
                    Spacer()
                    trailingHeader
                }
                .padding(.horizontal, contentInset)
                .zIndex(1)
            } else {
                headingContent.padding(.horizontal, contentInset)
            }
            if let emptyMessage {
                VStack(alignment: .leading, spacing: LibrarySpacing.controlGap) {
                    Text(emptyMessage).foregroundStyle(.secondary)
                }
                .padding(.horizontal, contentInset)
            } else {
                ScrollView(.horizontal) {
                    LazyHStack(alignment: .top, spacing: LibrarySpacing.cardGap, content: content)
                        .environment(\.libraryPortraitShelfVisible, ancestorShelfVisible && shelfVisible)
                        .padding(.horizontal, contentInset)
                }
                .scrollIndicators(.hidden)
                .background { LibraryShelfSwipeRegion() }
                .scrollPosition($position)
                .onScrollGeometryChange(for: LibraryShelfPaging.self) { geometry in
                    // The native split view can include its sidebar in the scroll
                    // view's visible rect and leading inset. Use that actual scroll
                    // range, but keep the detail viewport for the paging step.
                    let range = max(0, geometry.contentSize.width + geometry.contentInsets.leading
                                    + geometry.contentInsets.trailing - geometry.visibleRect.width)
                    return LibraryShelfPaging(
                        offset: geometry.contentOffset.x + geometry.contentInsets.leading,
                        content: geometry.containerSize.width + range,
                        viewport: geometry.containerSize.width
                    )
                } action: { _, current in
                    paging = current
                }
                .overlay(alignment: .leading) { arrow(towardEnd: false) }
                .overlay(alignment: .trailing) { arrow(towardEnd: true) }
            }
        }
        .onScrollVisibilityChange(threshold: 0.01) { shelfVisible = $0 }
    }

    @ViewBuilder
    private func arrow(towardEnd: Bool) -> some View {
        if let target = paging.target(towardEnd: towardEnd) {
            LibraryFloatingChevron(direction: towardEnd ? "right" : "left",
                                   title: "Scroll \(title) \(towardEnd ? "right" : "left")", style: .shelf) {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.24)) {
                    position.scrollTo(x: target)
                }
            }
            .padding(towardEnd ? .trailing : .leading, LibrarySpacing.controlGap)
        }
    }
}

/// Library inputs already refresh after scans. The only clock-driven
/// refresh is the next local calendar day; use calendar arithmetic for DST.
struct LibraryRecentDaySchedule: TimelineSchedule {
    var calendar: Calendar = .autoupdatingCurrent

    func entries(from startDate: Date, mode: Mode) -> AnySequence<Date> {
        let calendar = self.calendar
        return AnySequence(sequence(first: startDate) { date in
            calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: date))
        })
    }
}

struct LibraryRecentWindow {
    enum Shelf: String, CaseIterable, Identifiable {
        case thisWeek = "This Week"
        case earlierThisMonth = "Earlier This Month"
        case lastMonth = "Last Month"

        var id: Self { self }
    }

    let now: Date
    let startOfWeekRange: Date
    let startOfThisMonth: Date
    let startOfLastMonth: Date

    init(now: Date, calendar: Calendar = .autoupdatingCurrent) {
        self.now = now
        startOfWeekRange = calendar.date(byAdding: .day, value: -7, to: now) ?? now
        let month = calendar.dateInterval(of: .month, for: now)?.start ?? calendar.startOfDay(for: now)
        startOfThisMonth = month
        startOfLastMonth = calendar.date(byAdding: .month, value: -1, to: month) ?? month
    }

    func shelf(for addedAt: Date) -> Shelf? {
        guard addedAt >= startOfLastMonth, addedAt <= now else { return nil }
        if addedAt >= startOfWeekRange { return .thisWeek }
        return addedAt >= startOfThisMonth ? .earlierThisMonth : .lastMonth
    }

    func entries(from videos: [LibraryFolderStore.IndexedVideo], allVideos: [LibraryFolderStore.IndexedVideo]? = nil) -> [Shelf: [LibraryPosterEntry]] {
        let sorted = videos.filter { shelf(for: $0.recentAddedAt) != nil }.sorted { lhs, rhs in
            lhs.recentAddedAt == rhs.recentAddedAt ? lhs.id > rhs.id : lhs.recentAddedAt > rhs.recentAddedAt
        }
        var rows: [Shelf: [LibraryPosterEntry]] = [:]
        for entry in LibraryPosterEntry.grouped(sorted, allVideos: allVideos ?? videos) {
            if let shelf = shelf(for: entry.video.recentAddedAt) { rows[shelf, default: []].append(entry) }
        }
        return rows
    }

    func flattenedEntries(from videos: [LibraryFolderStore.IndexedVideo], allVideos: [LibraryFolderStore.IndexedVideo]? = nil) -> [LibraryPosterEntry] {
        let rows = entries(from: videos, allVideos: allVideos)
        return Shelf.allCases.flatMap { rows[$0, default: []] }
    }
}

struct LibraryRecentlyAddedView: View {
    let videos: [LibraryFolderStore.IndexedVideo]
    let canPlay: (LibraryFolderStore.IndexedVideo) -> Bool
    let play: (LibraryFolderStore.IndexedVideo) -> Void
    let openPoster: (LibraryPosterEntry) -> Void
    let markPortraitWatched: ([Int64], Bool) -> Void
    var loadTracks: ((LibraryFolderStore.IndexedVideo) async -> LibraryTrackDetails?)? = nil
    var titleFilter = LibraryTitleFilter()
    var allShowVideos: [LibraryFolderStore.IndexedVideo]? = nil

    var body: some View {
        TimelineView(LibraryRecentDaySchedule()) { context in
            let rows = LibraryRecentWindow(now: max(context.date, Date())).entries(from: videos, allVideos: allShowVideos)
            ScrollView {
                VStack(alignment: .leading, spacing: LibrarySpacing.sectionGap) {
                    ForEach(LibraryRecentWindow.Shelf.allCases) { shelf in
                        let original = rows[shelf, default: []]
                        let entries = titleFilter.entries(original, for: .recentlyAdded)
                        let emptyMessage: String = !original.isEmpty && titleFilter.hasQuery
                            ? "No matching titles in this period."
                            : "No additions in this period."
                        LibraryRecentPeriodGrid(title: shelf.rawValue,
                                                emptyMessage: entries.isEmpty ? emptyMessage : nil) {
                            ForEach(entries) { entry in
                                LibraryPortraitCard(entry: entry, canPlay: canPlay(entry.video),
                                                    loadTracks: loadTracks, markWatched: markPortraitWatched) { openPoster(entry) }
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, LibrarySpacing.verticalInset)
            }
        }
    }
}

/// Recently Added periods are full browse grids, not Home's horizontally
/// scrolling previews. Share the exact adaptive poster layout with Movies/TV.
struct LibraryRecentPeriodGrid<Content: View>: View {
    let title: String
    var emptyMessage: String?
    @ViewBuilder let content: () -> Content
    @Environment(\.libraryContentInset) private var contentInset

    var body: some View {
        VStack(alignment: .leading, spacing: LibrarySpacing.headingGap) {
            Text(title)
                .font(LibraryHeadingTypography.sectionFont)
                .tracking(LibraryHeadingTypography.sectionTracking)
                .foregroundStyle(LibraryHeadingTypography.color)
                .accessibilityAddTraits(.isHeader)
            if let emptyMessage {
                VStack(alignment: .leading, spacing: LibrarySpacing.controlGap) {
                    Text(emptyMessage).foregroundStyle(.secondary)
                }
            } else {
                LibraryPosterGrid(content: content)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, contentInset)
    }
}

struct LibrarySeriesPage: View {
    struct Season: Identifiable {
        let id: Int?
        let episodes: [LibraryFolderStore.IndexedVideo]

        var title: String { id.map { "Season \($0)" } ?? "Episodes" }
    }

    let episodes: [LibraryFolderStore.IndexedVideo]
    @Binding var heroHeight: CGFloat
    @Binding var scrollOffset: CGFloat
    let canPlay: (LibraryFolderStore.IndexedVideo) -> Bool
    let play: (LibraryFolderStore.IndexedVideo) -> Void
    let back: () -> Void
    let loadTracks: (LibraryFolderStore.IndexedVideo) async -> LibraryTrackDetails?
    let markWatched: ([Int64], Bool) -> Void
    let fileInfo: (LibraryFolderStore.IndexedVideo) -> [String]
    let availabilityReason: (LibraryFolderStore.IndexedVideo) -> String?
    @Environment(\.libraryContentInset) private var contentInset
    @State private var trackSnapshot: LibraryMediaTrackSnapshot?

    static func seasons(for episodes: [LibraryFolderStore.IndexedVideo]) -> [Season] {
        Dictionary(grouping: episodes, by: \.seasonNumber).map { Season(id: $0.key, episodes: $0.value) }
            .sorted { ($0.id ?? Int.max) < ($1.id ?? Int.max) }
    }

    static func episodeNumberLabel(_ episode: LibraryFolderStore.IndexedVideo) -> String? {
        guard let number = episode.episodeNumber else { return nil }
        return episode.seasonNumber.map { "Season \($0) · Episode \(number)" } ?? "Episode \(number)"
    }

    static func episodeCardLabel(_ episode: LibraryFolderStore.IndexedVideo) -> String {
        episode.episodeNumber.map { "Episode \($0)" } ?? episodeName(episode) ?? "Episode"
    }

    static func episodeName(_ episode: LibraryFolderStore.IndexedVideo) -> String? {
        guard !episode.title.isEmpty, episode.title != episode.showTitle else { return nil }
        return episode.title
    }

    private var featured: LibraryFolderStore.IndexedVideo? {
        Self.featuredEpisode(in: episodes, canPlay: canPlay)
    }

    static func featuredEpisode(in episodes: [LibraryFolderStore.IndexedVideo], canPlay: (LibraryFolderStore.IndexedVideo) -> Bool) -> LibraryFolderStore.IndexedVideo? {
        // Match Home's ordinary browse records for playable progression.
        // Detail-only missing rows still carry cached metadata and history,
        // but must not displace an available next episode.
        let progress = LibrarySeriesProgress(episodes.filter { !$0.isMissing })
        return progress.featured(canPlay: canPlay)
            ?? LibrarySeriesProgress(episodes).featured(canPlay: { _ in true })
    }

    var body: some View {
        LibraryHeroPage(heroHeight: $heroHeight, scrollOffset: $scrollOffset, posterStyle: episodes.first.map(LibraryPosterStyle.init(video:))) {
            LibraryHeroCopy(title: episodes.first?.showTitle ?? "TV Show", subtitle: featured.flatMap(LibraryHeroPlaybackControls.episodeSubtitle(for:)),
                            posterStyle: episodes.first.map(LibraryPosterStyle.init(video:))) {
                if let episode = featured {
                    LibraryHeroPlaybackControls(video: episode, play: play, canPlay: canPlay(episode), loadTracks: loadTracks,
                                                watchedTarget: LibraryHeroWatchedTarget(video: episode),
                                                markWatched: markWatched, fileInfo: fileInfo(episode), unavailableReason: availabilityReason(episode), detailHero: true,
                                                detailTracks: LibraryMediaTrackSnapshot.value(trackSnapshot, video: episode, canPlay: canPlay(episode)))
                } else {
                    Text("No episodes available")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            }
        } top: {
            LibrarySeriesBackButton(action: back)
                .padding(.leading, contentInset)
                .padding(.top, LibrarySpacing.verticalInset)
        } shelves: {
            if let episode = featured {
                LibraryDetailFacts(fileInfo: fileInfo(episode),
                                   tracks: LibraryMediaTrackSnapshot.value(trackSnapshot, video: episode, canPlay: canPlay(episode))).id(episode.id)
            }
            ForEach(Self.seasons(for: episodes)) { season in
                LibraryCardShelf(title: season.title, heading: LibraryHeadingTypography.sectionFont) {
                    ForEach(season.episodes) { episode in
                        LibraryEpisodeCard(episode: episode, canPlay: canPlay(episode),
                                           markWatched: markWatched, loadTracks: loadTracks) { play(episode) }
                    }
                }
            }
        }
        .task(id: featured.map { LibraryMediaTrackSnapshot.key(for: $0, canPlay: canPlay($0)) }) {
            guard let episode = featured, canPlay(episode), episode.isOnline else { return }
            let key = LibraryMediaTrackSnapshot.key(for: episode, canPlay: canPlay(episode))
            if let result = await loadTracks(episode), !Task.isCancelled { trackSnapshot = .init(key: key, details: result) }
        }
    }
}

/// The lazy Home shelf hydrates only a displayed card lacking valid timing.
/// Its local result is keyed to the exact indexed file version.
struct LibraryContinueWatchingCard: View {
    let entry: LibraryContinueWatchingEntry
    let canPlay: Bool
    let loadTracks: (LibraryFolderStore.IndexedVideo) async -> LibraryTrackDetails?
    let updateContinueWatching: (LibraryFolderStore.IndexedVideo, LibraryFolderStore.ContinueWatchingAction) -> Void
    let play: () -> Void
    @State private var loadedTracks: LibraryMediaTrackSnapshot?

    private var tracks: LibraryTrackDetails? {
        LibraryMediaTrackSnapshot.value(loadedTracks, video: entry.video, canPlay: canPlay)
    }

    static func probeKey(for video: LibraryFolderStore.IndexedVideo, canPlay: Bool,
                         probedDuration: Double? = nil) -> String? {
        guard canPlay, video.isOnline, !video.isMissing,
              LibraryVideoCard.timingDuration(for: video, probedDuration: probedDuration) == nil,
              LibraryVideoCard.validDuration(video.mediaDuration) == nil,
              LibraryVideoCard.validDuration(probedDuration) == nil else { return nil }
        // An invalid resume cannot be corrected by guessing or probing a
        // duration. A valid legacy resume without a duration can be.
        if LibraryVideoCard.isInProgress(video), video.resumePosition?.isFinite != true { return nil }
        return LibraryMediaTrackSnapshot.key(for: video, canPlay: canPlay)
    }

    private var probeKey: String? { Self.probeKey(for: entry.video, canPlay: canPlay, probedDuration: tracks?.duration) }

    var body: some View {
        LibraryVideoCard.continueWatching(video: entry.video, title: entry.title, episodeLabel: entry.episodeLabel,
                                          hasMenu: true, canPlay: canPlay, probedDuration: tracks?.duration,
                                          itemSelection: LibraryItemSelection(entry), action: play)
            .overlay(alignment: .bottomTrailing) {
                LibraryContinueWatchingMenu(title: entry.title ?? entry.video.title, select: { action in
                    updateContinueWatching(entry.target(for: action), action)
                }, selection: LibraryItemSelection(entry))
                .padding(.trailing, 12)
                .padding(.bottom, 8)
            }
            .modifier(LibraryItemSecondaryMenu(selection: LibraryItemSelection(entry)))
            .task(id: probeKey) {
                guard let key = probeKey, let result = await loadTracks(entry.video),
                      !Task.isCancelled else { return }
                loadedTracks = .init(key: key, details: result)
            }
    }
}

/// Episodes use the same landscape card geometry as Continue Watching, but
/// their menu changes only the individual episode's watched state.
struct LibraryEpisodeCard: View {
    let episode: LibraryFolderStore.IndexedVideo
    let canPlay: Bool
    let markWatched: ([Int64], Bool) -> Void
    var loadTracks: ((LibraryFolderStore.IndexedVideo) async -> LibraryTrackDetails?)? = nil
    let play: () -> Void
    @State private var loadedTracks: LibraryMediaTrackSnapshot?

    static func totalRuntime(for episode: LibraryFolderStore.IndexedVideo, probed: Double? = nil) -> String? {
        guard !episode.isWatched, episode.lastPlayedAt == nil, (episode.resumePosition ?? 0) == 0 else { return nil }
        return LibraryDisplayMetadata.runtime(seconds: episode.mediaDuration ?? episode.playbackDuration ?? probed)
    }

    private var tracks: LibraryTrackDetails? {
        LibraryMediaTrackSnapshot.value(loadedTracks, video: episode, canPlay: canPlay)
    }

    private var totalRuntime: String? {
        Self.totalRuntime(for: episode, probed: tracks?.duration)
    }

    private var probeKey: String? {
        LibraryContinueWatchingCard.probeKey(for: episode, canPlay: canPlay, probedDuration: tracks?.duration)
    }

    var actionTitle: String { LibraryPortraitStatus.actionTitle(isWatched: episode.isWatched) }

    func toggleWatched() { markWatched([episode.id], !episode.isWatched) }

    var body: some View {
        LibraryVideoCard.continueWatching(video: episode, title: LibrarySeriesPage.episodeCardLabel(episode),
                                          hasMenu: true, showType: false, canPlay: canPlay,
                                          totalRuntime: totalRuntime, probedDuration: tracks?.duration,
                                          seasonEpisode: true,
                                          itemSelection: .video(episode.id), action: play)
            .overlay(alignment: .bottomTrailing) {
                LibraryContinueWatchingMenu(title: LibrarySeriesPage.episodeCardLabel(episode),
                                            select: { _ in toggleWatched() }, portraitActionTitle: actionTitle, selection: .video(episode.id))
                    .padding(.trailing, 12)
                    .padding(.bottom, 8)
            }
            .modifier(LibraryItemSecondaryMenu(selection: .video(episode.id)))
            .task(id: probeKey) {
                guard let key = probeKey, let loadTracks, let details = await loadTracks(episode),
                      !Task.isCancelled else { return }
                loadedTracks = .init(key: key, details: details)
            }
    }
}

struct LibraryMoviePage: View {
    let video: LibraryFolderStore.IndexedVideo?
    @Binding var heroHeight: CGFloat
    @Binding var scrollOffset: CGFloat
    let canPlay: (LibraryFolderStore.IndexedVideo) -> Bool
    let play: (LibraryFolderStore.IndexedVideo) -> Void
    let back: () -> Void
    let loadTracks: (LibraryFolderStore.IndexedVideo) async -> LibraryTrackDetails?
    let markWatched: ([Int64], Bool) -> Void
    let fileInfo: (LibraryFolderStore.IndexedVideo) -> [String]
    let availabilityReason: (LibraryFolderStore.IndexedVideo) -> String?
    @Environment(\.libraryContentInset) private var contentInset
    @State private var trackSnapshot: LibraryMediaTrackSnapshot?

    var body: some View {
        LibraryHeroPage(heroHeight: $heroHeight, scrollOffset: $scrollOffset, posterStyle: video.map(LibraryPosterStyle.init(video:))) {
            LibraryHeroCopy(title: video?.title ?? "Video unavailable", posterStyle: video.map(LibraryPosterStyle.init(video:))) {
                if let video {
                    LibraryHeroPlaybackControls(video: video, play: play, canPlay: canPlay(video), loadTracks: loadTracks,
                                                watchedTarget: LibraryHeroWatchedTarget(video: video),
                                                markWatched: markWatched, fileInfo: fileInfo(video), unavailableReason: availabilityReason(video), detailHero: true,
                                                detailTracks: LibraryMediaTrackSnapshot.value(trackSnapshot, video: video, canPlay: canPlay(video)))
                }
            }
        } top: {
            LibrarySeriesBackButton(action: back)
                .padding(.leading, contentInset)
                .padding(.top, LibrarySpacing.verticalInset)
        } shelves: {
            if let video {
                LibraryDetailFacts(fileInfo: fileInfo(video),
                                   tracks: LibraryMediaTrackSnapshot.value(trackSnapshot, video: video, canPlay: canPlay(video))).id(video.id)
            }
        }
        .task(id: video.map { LibraryMediaTrackSnapshot.key(for: $0, canPlay: canPlay($0)) }) {
            guard let video, canPlay(video), video.isOnline else { return }
            let key = LibraryMediaTrackSnapshot.key(for: video, canPlay: canPlay(video))
            if let result = await loadTracks(video), !Task.isCancelled { trackSnapshot = .init(key: key, details: result) }
        }
    }
}

struct LibrarySeriesBackButton: View {
    let action: () -> Void

    var body: some View {
        LibraryFloatingChevron(direction: "left", title: "Back", action: action)
    }
}

struct LibraryFloatingChevron: View {
    enum Style { case navigation, shelf }

    let direction: String
    let title: String
    var style: Style = .navigation
    let action: () -> Void
    @Environment(\.colorScheme) private var scheme

    private var outline: AnyShape { style == .shelf ? AnyShape(Capsule()) : AnyShape(Circle()) }

    var body: some View {
        Button(action: action) {
            Group {
                if style == .shelf {
                    LibraryShelfChevronShape(pointsRight: direction == "right")
                        .stroke(style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                        .frame(width: 12, height: 22)
                } else {
                    Image(systemName: "chevron.\(direction)")
                        .font(.system(size: 14, weight: .semibold))
                }
            }
            .foregroundStyle(LibraryV2Theme.primary(scheme))
            .frame(width: style == .shelf ? 32 : 36, height: style == .shelf ? 56 : 36)
            .contentShape(outline)
        }
        .buttonStyle(.plain)
        .modifier(Surface(outline: outline))
        .libraryActionCursor()
        .accessibilityLabel(title)
        .help(title)
    }

    struct Surface: ViewModifier {
        let outline: AnyShape

        @ViewBuilder
        func body(content: Content) -> some View {
            if #available(macOS 26.0, *) {
                content.glassEffect(.regular.interactive(), in: outline)
            } else {
                content.background(.regularMaterial, in: outline)
            }
        }
    }
}

struct LibraryShelfChevronShape: Shape {
    let pointsRight: Bool

    func path(in rect: CGRect) -> Path {
        // The legs meet at 135°, so the apex has a shallow horizontal depth.
        let depth = min(rect.width, rect.height / (2 * tan(3 * Double.pi / 8)))
        let direction: CGFloat = pointsRight ? 1 : -1
        let back = rect.midX - direction * depth / 2
        let tip = rect.midX + direction * depth / 2
        var path = Path()
        path.move(to: CGPoint(x: back, y: rect.minY))
        path.addLine(to: CGPoint(x: tip, y: rect.midY))
        path.addLine(to: CGPoint(x: back, y: rect.maxY))
        return path
    }
}

/// Hover and keyboard focus reveal an independent native menu button, not a
/// nested control inside the poster's primary play/details button.
struct LibraryPortraitCard: View {
    let entry: LibraryPosterEntry
    var showType = true
    var canPlay = true
    var loadTracks: ((LibraryFolderStore.IndexedVideo) async -> LibraryTrackDetails?)? = nil
    let markWatched: ([Int64], Bool) -> Void
    let action: () -> Void
    @State private var hovered = false
    @State private var menuOpen = false
    @State private var confirmSeries = false
    @State private var pendingWatched = true
    @State private var visible = false
    @State private var loadedTracks: LibraryMediaTrackSnapshot?
    @Environment(\.libraryPortraitShelfVisible) private var shelfVisible
    @FocusState private var focused: Focus?
    @Environment(\.libraryItemActionRouting) private var routing
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private enum Focus: Hashable { case poster, menu }
    private var nextWatched: Bool { entry.portraitStatus != .watched }
    private var actionTitle: String {
        if case .show = entry.id { return "Mark All Episodes as \(nextWatched ? "Watched" : "Unwatched")…" }
        return LibraryPortraitStatus.actionTitle(isWatched: !nextWatched)
    }

    // Accessibility uses the same grouped confirmation as the native menu.
    // Keep isolated preview/legacy callers' existing fallback below.
    static func routeWatched(_ entry: LibraryPosterEntry, through routing: LibraryItemActionRouting?) -> Bool {
        guard let routing else { return false }
        routing.perform(LibraryItemSelection(entry), .toggleWatched)
        return true
    }

    static func probeKey(for entry: LibraryPosterEntry, canPlay: Bool, probedDuration: Double? = nil) -> String? {
        guard case .video = entry.id, entry.video.kind == "movie" || entry.video.kind == "other" else { return nil }
        return LibraryContinueWatchingCard.probeKey(for: entry.video, canPlay: canPlay, probedDuration: probedDuration)
    }

    private var tracks: LibraryTrackDetails? {
        LibraryMediaTrackSnapshot.value(loadedTracks, video: entry.video, canPlay: canPlay)
    }
    private var probeKey: String? {
        guard visible, shelfVisible, loadTracks != nil else { return nil }
        return Self.probeKey(for: entry, canPlay: canPlay, probedDuration: tracks?.duration)
    }

    var body: some View {
        LibraryVideoCard(video: entry.video, showTitle: entry.showTitle, seriesMetadata: entry.seriesMetadata,
                         portraitStatus: entry.portraitStatus, showType: showType, canPlay: canPlay,
                         probedDuration: tracks?.duration, portraitFocused: focused != nil, portraitHovered: hovered || menuOpen, action: action)
            .focused($focused, equals: .poster)
            .accessibilityAction(named: Text(actionTitle), mark)
            .overlay(alignment: .topTrailing) {
                if hovered || focused != nil || menuOpen {
                    LibraryContinueWatchingMenu(title: entry.showTitle ?? entry.video.title,
                                                select: { _ in mark() }, portraitActionTitle: actionTitle, selection: LibraryItemSelection(entry), portraitStyle: true,
                                                onMenuOpen: { menuOpen = $0 })
                        .focused($focused, equals: .menu)
                        .padding(10)
                        .transition(.opacity)
                }
            }
            .animation(reduceMotion ? .easeInOut(duration: 0.1) : .timingCurve(0.2, 0.8, 0.2, 1, duration: 0.15),
                       value: hovered || focused != nil || menuOpen)
            .modifier(LibraryItemSecondaryMenu(selection: LibraryItemSelection(entry)))
            .onChange(of: focused) { _, focused in routing?.focus(LibraryItemSelection(entry), focused != nil) }
            .onHover { hovered = $0 }
            .onScrollVisibilityChange(threshold: 0.01) { visible = $0 }
            .task(id: probeKey) {
                guard let key = probeKey, let loadTracks, let details = await loadTracks(entry.video),
                      !Task.isCancelled else { return }
                loadedTracks = .init(key: key, details: details)
            }
            .alert(pendingWatched ? "Mark all episodes as watched?" : "Mark all episodes as unwatched?", isPresented: $confirmSeries) {
                Button("Cancel", role: .cancel) {}
                Button(pendingWatched ? "Mark as Watched" : "Mark as Unwatched") { markWatched(entry.watchedTargetIDs, pendingWatched) }
            } message: {
                Text("Mark all \(entry.watchedTargetIDs.count) library episodes of \(entry.showTitle ?? entry.video.title) as \(pendingWatched ? "watched" : "unwatched")? Resume positions will be cleared, but playback history is kept.")
            }
    }

    private func mark() {
        guard !Self.routeWatched(entry, through: routing) else { return }
        guard !entry.watchedTargetIDs.isEmpty else { return }
        if case .show = entry.id {
            pendingWatched = nextWatched
            confirmSeries = true
        } else { markWatched(entry.watchedTargetIDs, nextWatched) }
    }
}

/// The same native button and card surface back the Home poster shelf and all browse grids.
struct LibraryVideoCard: View {
    let video: LibraryFolderStore.IndexedVideo
    var wide = false
    var showProgress = false
    var showTitle: String?
    var seriesMetadata: [String]?
    var portraitStatus: LibraryPortraitStatus?
    var titleOverride: String?
    var episodeLabel: String?
    var hasMenu = false
    var showType = true
    var canPlay = true
    var totalRuntime: String? = nil
    var probedDuration: Double? = nil
    // Season rows show only the centered episode label, not a second year/episode line.
    var seasonEpisode = false
    var posterArtwork: Image? = nil
    var portraitFocused = false
    var portraitHovered = false
    var itemSelection: LibraryItemSelection? = nil
    let action: () -> Void
    @State private var hovered = false
    @FocusState private var focused: Bool
    @Environment(\.libraryItemActionRouting) private var routing
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var size: CGSize { wide ? LibraryHomeLayout.continueCard : LibraryHomeLayout.posterCard }

    private var title: String { titleOverride ?? showTitle ?? video.title }

    static func continueWatching(video: LibraryFolderStore.IndexedVideo, title: String? = nil,
                                 episodeLabel: String? = nil, hasMenu: Bool = false,
                                 showType: Bool = true, canPlay: Bool = true, totalRuntime: String? = nil, probedDuration: Double? = nil,
                                 seasonEpisode: Bool = false, itemSelection: LibraryItemSelection? = nil,
                                 action: @escaping () -> Void) -> Self {
        Self(video: video, wide: true, showProgress: true, titleOverride: title,
             episodeLabel: episodeLabel, hasMenu: hasMenu, showType: showType, canPlay: canPlay, totalRuntime: totalRuntime, probedDuration: probedDuration,
             seasonEpisode: seasonEpisode, itemSelection: itemSelection, action: action)
    }

    static func typeLabel(for kind: String?) -> String {
        switch kind {
        case "movie": "Movie"
        case "episode": "TV Series"
        default: "Video"
        }
    }

    static func typeSymbol(for kind: String?) -> String {
        let destination: LibraryDestination = kind == "movie" ? .movies : (kind == "episode" ? .tvShows : .otherVideos)
        return destination.sidebarLabel!.symbol
    }

    private var typeLabel: String { Self.typeLabel(for: video.kind) }
    private var posterStyle: LibraryPosterStyle {
        LibraryPosterStyle(video: video)
    }

    private var titleText: some View {
        Text(title).font(.system(size: wide ? 16 : 15, weight: .semibold))
            .tracking(wide ? -0.16 : 0)
            .foregroundStyle(scheme == .dark ? Color.white : LibraryV2Theme.primary(scheme))
            .lineLimit(wide ? 3 : 5)
            .minimumScaleFactor(0.75)
    }

    static func portraitMetadata(video: LibraryFolderStore.IndexedVideo, seriesMetadata: [String]?, probedDuration: Double? = nil) -> String? {
        var fields = seriesMetadata ?? LibraryDisplayMetadata.yearAndGenres(video, includeGenres: false)
        if seriesMetadata == nil {
            if isInProgress(video), let remaining = timeLeft(video, probedDuration: probedDuration) {
                fields.append(remaining)
            } else if let runtime = LibraryDisplayMetadata.runtime(seconds: [video.mediaDuration, video.playbackDuration, probedDuration].compactMap(validDuration).first) {
                fields.append(runtime)
            }
        }
        var seen = Set<String>()
        let unique = fields.filter { seen.insert($0).inserted }
        return unique.isEmpty ? nil : unique.joined(separator: " · ")
    }

    private var metadata: String? { Self.portraitMetadata(video: video, seriesMetadata: seriesMetadata, probedDuration: probedDuration) }

    @ViewBuilder func artwork(hovered: Bool) -> some View {
        ZStack(alignment: .bottomLeading) {
            LibraryArtworkViewport(size: size, hovered: wide ? hovered : (hovered || portraitHovered),
                                   reduceMotion: reduceMotion) {
                ZStack(alignment: .bottomLeading) {
                    if let posterArtwork, !wide {
                        posterArtwork.resizable().scaledToFill().opacity(canPlay ? 1 : 0.55)
                    } else {
                        posterStyle.background.opacity(canPlay ? 1 : 0.55)
                        VStack(spacing: 4) {
                            titleText
                            if wide, !seasonEpisode, let information = episodeLabel ?? video.year.map(String.init) {
                                Text(information).font(.system(size: 12)).foregroundStyle(scheme == .dark ? .white.opacity(0.70) : LibraryV2Theme.secondary(scheme))
                                    .lineLimit(1)
                            }
                        }
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, wide ? 20 : 16)
                        .padding(.bottom, wide ? 24 : 0)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .opacity(canPlay ? 1 : 0.55)
                    }
                }
            }
            if showProgress {
                LinearGradient(colors: [.clear, .black.opacity(0.75)], startPoint: .top, endPoint: .bottom)
                    .frame(height: 40).allowsHitTesting(false)
                progressPill(video).padding(.leading, 12).padding(.trailing, hasMenu ? 44 : 12).padding(.bottom, 9)
            }
        }
        .frame(width: size.width, height: size.height)
        .background(LibraryV2Theme.canvas(scheme))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(alignment: .topLeading) {
            if !wide, let portraitStatus {
                Text(portraitStatus.rawValue.uppercased()).font(.system(size: 10, weight: .semibold)).tracking(0.4)
                    .foregroundStyle(.white).padding(.horizontal, 8).frame(height: 20)
                    .background(.black.opacity(0.55), in: Capsule())
                    .padding(10).accessibilityHidden(true).allowsHitTesting(false)
            }
        }
        .overlay(alignment: .topTrailing) {
            if showType && !wide && !(portraitFocused || portraitHovered) {
                LibraryCardSlotIcon(symbol: Self.typeSymbol(for: video.kind), pointSize: 13,
                                    foreground: LibraryV2Theme.primary(scheme).opacity(0.85))
                    .padding(10).accessibilityHidden(true).allowsHitTesting(false).transition(.opacity)
            }
        }
        .overlay {
            RoundedRectangle(cornerRadius: 12).strokeBorder(LibraryV2Theme.hairline(scheme), lineWidth: 1)
                .allowsHitTesting(false)
        }
        .overlay {
            if portraitFocused || focused {
                RoundedRectangle(cornerRadius: 14).stroke(LibraryV2Theme.focus(scheme), lineWidth: 2)
                    .padding(-3).allowsHitTesting(false)
            }
        }
        .animation(reduceMotion ? .easeInOut(duration: 0.1) : .timingCurve(0.2, 0.8, 0.2, 1, duration: 0.15),
                   value: hovered || portraitHovered)
        .contentShape(RoundedRectangle(cornerRadius: 12))
    }

    var body: some View {
        Group {
            if wide { cardButton.focused($focused) }
            else { cardButton }
        }
        .onChange(of: focused) { _, focused in
            if let itemSelection { routing?.focus(itemSelection, focused) }
        }
    }

    private var cardButton: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: wide ? 0 : LibraryHomeLayout.posterLabelGap) {
                artwork(hovered: hovered)
                if !wide {
                    VStack(alignment: .leading, spacing: 3) {
                        if posterArtwork != nil {
                            Text(title).font(.system(size: 13, weight: .medium))
                                .foregroundStyle(LibraryV2Theme.primary(scheme).opacity(0.95))
                                .lineLimit(1).help(title)
                        }
                        if let metadata {
                            Text(metadata).font(.system(size: 12)).monospacedDigit()
                                .foregroundStyle(LibraryV2Theme.secondary(scheme)).lineLimit(1).help(metadata)
                        }
                        Spacer(minLength: 0)
                    }
                    .frame(width: size.width, height: LibraryHomeLayout.posterLabelHeight, alignment: .topLeading)
                }
            }
        }
        .buttonStyle(LibraryV2CardButtonStyle())
        .onHover { hovered = $0 }
        .libraryActionCursor()
        .disabled(!opensDetails && (!canPlay || !video.isOnline))
        .accessibilityLabel([title, episodeLabel, showType ? typeLabel : nil, wide ? nil : portraitStatus?.rawValue].compactMap { $0 }.joined(separator: ", "))
        .accessibilityHint(opensDetails ? (showTitle != nil ? "Opens episodes" : "Opens details") : "Plays video")
    }

    private var opensDetails: Bool { !wide && (showTitle != nil || video.kind == "movie") }

    static func isInProgress(_ video: LibraryFolderStore.IndexedVideo) -> Bool {
        !video.isWatched && (video.resumePosition ?? 0) > 0
    }

    static func validDuration(_ duration: Double?) -> Double? {
        guard let duration, duration.isFinite, duration > 0,
              ceil(duration / 60) < Double(Int.max) else { return nil }
        return duration
    }

    static func timingDuration(playback: Double?, media: Double?, probed: Double?,
                               position: Double?, inProgress: Bool) -> Double? {
        if inProgress {
            guard let position, position.isFinite, position > 0 else { return nil }
            return [playback, probed, media].compactMap(validDuration).first { $0 > position }
        }
        return [playback, probed, media].compactMap(validDuration).first
    }

    static func timingDuration(for video: LibraryFolderStore.IndexedVideo, probedDuration: Double? = nil) -> Double? {
        timingDuration(playback: video.playbackDuration, media: video.mediaDuration, probed: probedDuration,
                       position: video.resumePosition, inProgress: isInProgress(video))
    }

    static func timeLeft(_ video: LibraryFolderStore.IndexedVideo, probedDuration: Double? = nil) -> String? {
        guard isInProgress(video), let duration = timingDuration(for: video, probedDuration: probedDuration),
              let position = video.resumePosition else { return nil }
        return remainingLabel(minutes: Int(ceil((duration - position) / 60)))
    }

    struct PlaybackTiming: Equatable {
        let progress: Double?
        let text: String?
    }

    static func playbackTiming(for video: LibraryFolderStore.IndexedVideo, probedDuration: Double? = nil,
                               totalRuntime: String? = nil) -> PlaybackTiming {
        let duration = timingDuration(for: video, probedDuration: probedDuration)
        if isInProgress(video) {
            guard let duration, let position = video.resumePosition else {
                return .init(progress: nil, text: nil)
            }
            return .init(progress: position / duration, text: timeLeft(video, probedDuration: probedDuration))
        }
        return .init(progress: nil, text: totalRuntime ?? LibraryDisplayMetadata.runtime(seconds: duration))
    }

    static func remainingLabel(minutes: Int) -> String {
        let hours = minutes / 60, remainder = minutes % 60
        let time = hours == 0 ? "\(remainder)m" : (remainder == 0 ? "\(hours)h" : "\(hours)h \(remainder)m")
        return time + " left"
    }

    private func progressPill(_ video: LibraryFolderStore.IndexedVideo) -> some View {
        let timing = Self.playbackTiming(for: video, probedDuration: probedDuration, totalRuntime: totalRuntime)
        return LibraryWidePlaybackStrip(progress: timing.progress, playbackTime: timing.text,
                                        unavailable: !canPlay || !video.isOnline)
    }

}

/// Type and card ellipsis share one unfilled 24×20 visual slot.
struct LibraryCardSlotIcon: View {
    let symbol: String
    let pointSize: CGFloat
    let foreground: Color

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: pointSize, weight: .semibold))
            .foregroundStyle(foreground)
            .frame(width: 24, height: 20)
            .contentShape(Rectangle())
    }
}

/// Both wide cards use the existing darkened lower artwork, without an
/// additional black capsule. Keep the former 22pt layout and 8pt inset.
struct LibraryWidePlaybackStrip: View {
    let progress: Double?
    let playbackTime: String?
    let unavailable: Bool

    var body: some View {
        HStack(spacing: 6) {
            if unavailable {
                Image(systemName: "externaldrive.badge.xmark").font(.system(size: 12))
                Text("Unavailable").font(.system(size: 11))
            } else {
                Image(systemName: "play.fill").font(.system(size: 12, weight: .semibold))
                if let progress { LibraryCardProgressTrack(progress: progress) }
                if let playbackTime {
                    Text(playbackTime).font(.system(size: 11))
                        .lineLimit(1).minimumScaleFactor(0.75)
                }
            }
        }
        .foregroundStyle(.white.opacity(0.88))
        .padding(.horizontal, 8).frame(height: 22)
        .accessibilityHidden(true)
    }
}

/// Magnify only the artwork and embedded title, inside a fixed aperture.
/// Badge/menu/progress overlays, focus ring, and label slot remain stationary.
struct LibraryArtworkViewport<Content: View>: View {
    let size: CGSize
    let hovered: Bool
    let reduceMotion: Bool
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
            .frame(width: size.width, height: size.height)
            .scaleEffect(hovered && !reduceMotion ? 1.02 : 1)
            .frame(width: size.width, height: size.height)
            .clipped()
            .animation(reduceMotion ? .easeInOut(duration: 0.1) : .timingCurve(0.2, 0.8, 0.2, 1, duration: 0.15),
                       value: hovered)
    }
}

private struct LibraryV2CardButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
    }
}

struct LibraryCardProgressTrack: View {
    let progress: Double

    static let width: CGFloat = 36
    static let height: CGFloat = 4

    static func fillWidth(for progress: Double) -> CGFloat {
        guard progress.isFinite, progress > 0 else { return 0 }
        // Give the first visible sliver the shape of a round end cap.
        return max(height, width * min(progress, 1))
    }

    var body: some View {
        ZStack(alignment: .leading) {
            Capsule().fill(.white.opacity(0.28))
            if Self.fillWidth(for: progress) > 0 {
                Capsule().fill(.white).frame(width: Self.fillWidth(for: progress))
            }
        }
        .frame(width: Self.width, height: Self.height)
    }
}
