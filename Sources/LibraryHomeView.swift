// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import SwiftUI
import VidpLibrary

/// The geometry approved in the LIB-005 visual preview. Keep the hero,
/// Continue Watching and poster shelves at their distinct original ratios.
enum LibraryHomeLayout {
    static let windowSize = NSSize(width: 1220, height: 720)
    static let minimumWindowSize = NSSize(width: 700, height: 510)
    static let heroRatio: CGFloat = 16.0 / 9.0
    static let continueCard = CGSize(width: 294, height: 196)
    static let posterCard = CGSize(width: 168, height: 252)
}

/// Shared margins and gaps for Library content. Native chrome and
/// full-bleed artwork keep their own geometry.
enum LibrarySpacing {
    static let contentInset: CGFloat = 40
    static let verticalInset: CGFloat = 16
    static let sectionGap: CGFloat = 24
    static let headingGap: CGFloat = 16
    static let cardGap: CGFloat = 20
    static let controlGap: CGFloat = 12
    static let compactControlHeight: CGFloat = 24
    static let compactControlLabelHeight: CGFloat = 16
}

/// Portrait status is conservative: playback history, not shelf visibility,
/// distinguishes a genuinely new title from a partially played one.
enum LibraryPortraitStatus: String {
    case new = "New"
    case watched = "Watched"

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
                        groupedStatus: LibraryPortraitStatus.status(for: episodesByShow[showID] ?? [video]),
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

    var body: some View {
        ZStack {
            if let posterStyle {
                posterStyle.heroBackground
                LinearGradient(colors: [.black.opacity(0.4), .clear],
                               startPoint: .bottomLeading, endPoint: .bottomTrailing)
            } else {
                LinearGradient(colors: [Color(red: 0.19, green: 0.27, blue: 0.30),
                                        Color(nsColor: .windowBackgroundColor)],
                               startPoint: .topTrailing, endPoint: .bottomLeading)
                LinearGradient(colors: [.black.opacity(0.72), .clear],
                               startPoint: .bottomLeading, endPoint: .topTrailing)
            }
        }
        .clipped()
        .accessibilityHidden(true)
    }
}

struct LibraryHomeView: View {
    let videos: [LibraryFolderStore.IndexedVideo]
    let hasFolders: Bool
    let canAddFolder: Bool
    @Binding var heroHeight: CGFloat
    @Binding var scrollOffset: CGFloat
    let play: (LibraryFolderStore.IndexedVideo) -> Void
    let addFolder: () -> Void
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
        let lastPlayed = videos.lazy.filter { eligible($0) && $0.lastPlayedAt != nil }.max { lhs, rhs in
            let left = lhs.lastPlayedAt ?? .distantPast, right = rhs.lastPlayedAt ?? .distantPast
            return left == right ? lhs.id < rhs.id : left < right
        }
        guard let selected = lastPlayed ?? videos.first(where: eligible) else { return nil }
        if selected.kind == "episode", let showID = selected.showID,
           let featured = progressByShow[showID]?.featured(canPlay: eligible) {
            return featured
        }
        return selected
    }

    var body: some View {
        let presentation = Self.continueWatchingPresentation(in: videos, hero: hero, canPlay: canPlay)
        let watching = presentation.shelf
        LibraryHeroPage(heroHeight: $heroHeight, scrollOffset: $scrollOffset, posterStyle: hero.map(LibraryPosterStyle.init(video:))) {
            LibraryHeroCopy(title: hero?.showTitle ?? hero?.title ?? "Your Library", subtitle: hero.flatMap(LibraryHeroPlaybackControls.episodeSubtitle(for:)),
                            posterStyle: hero.map(LibraryPosterStyle.init(video:))) {
                if let hero {
                    LibraryHeroPlaybackControls(video: hero, play: play, info: { openInfo(hero) }, canPlay: canPlay(hero), loadTracks: loadTracks,
                                                continueWatchingEntry: presentation.featured, updateContinueWatching: updateContinueWatching,
                                                watchedTarget: LibraryHeroWatchedTarget(video: hero),
                                                markWatched: markPortraitWatched, fileInfo: fileInfo(hero))
                } else {
                    Text(Self.emptyMessage(hasFolders: hasFolders, isScanning: isScanning, allFoldersOffline: allFoldersOffline))
                        .font(.subheadline).foregroundStyle(.secondary)
                    if !hasFolders {
                        LibraryHeroButton(title: "Add Folder", symbol: "plus", action: addFolder).disabled(!canAddFolder)
                    }
                }
            }
        } top: {
            EmptyView()
        } shelves: {
            LibraryCardShelf(title: "Continue Watching", heading: .system(size: 19, weight: .bold),
                             emptyMessage: watching.isEmpty ? "Videos you start watching appear here." : nil) {
                ForEach(watching) { entry in
                    LibraryVideoCard.continueWatching(video: entry.video, title: entry.title, episodeLabel: entry.episodeLabel, hasMenu: true, canPlay: canPlay(entry.video)) { play(entry.video) }
                        .overlay(alignment: .bottomTrailing) {
                            LibraryContinueWatchingMenu(title: entry.title ?? entry.video.title, select: { action in
                                updateContinueWatching(entry.target(for: action), action)
                            })
                            .padding(.trailing, 12)
                            .padding(.bottom, 8)
                        }
                }
            }
            TimelineView(.everyMinute) { context in
                let entries = LibraryRecentWindow(now: context.date).flattenedEntries(from: videos)
                posterShelf("Recently Added", entries: entries, emptyMessage: "No recent additions.", destination: .recentlyAdded)
            }
            posterShelf("Movies", entries: LibraryPosterEntry.grouped(videos.filter { $0.kind == "movie" }),
                        emptyMessage: "No movies yet.", destination: .movies)
            posterShelf("TV Series", entries: LibraryPosterEntry.grouped(videos.filter { $0.kind == "episode" }),
                        emptyMessage: "No TV series yet.", destination: .tvShows)
            posterShelf("Other Videos", entries: LibraryPosterEntry.grouped(videos.filter { $0.kind == "other" }),
                        emptyMessage: "No other videos yet.", destination: .otherVideos)
        }
    }

    private func posterShelf(_ title: String, entries: [LibraryPosterEntry], emptyMessage: String, destination: LibraryDestination) -> some View {
        LibraryCardShelf(title: title, heading: .title2.bold(), emptyMessage: entries.isEmpty ? emptyMessage : nil,
                         openSection: { openDestination(destination) }) {
            ForEach(entries) { entry in
                LibraryPortraitCard(entry: entry, showType: destination.showsCardType, canPlay: canPlay(entry.video),
                                    markWatched: markPortraitWatched) { openPoster(entry) }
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
    var onMenuOpen: (Bool) -> Void = { _ in }
    var heroStyle = false
    @State private var presenter = Presenter()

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
            onMenuOpen(true)
            presenter.open(portraitActionTitle: portraitActionTitle, select: select)
            onMenuOpen(false)
        } label: {
            if heroStyle {
                Image(systemName: "ellipsis")
                    .font(.system(size: 16, weight: .regular))
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .contentShape(Circle())
            } else {
                Image(systemName: "ellipsis")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 24, height: 20)
                    .contentShape(Rectangle())
            }
        }
        .buttonStyle(.plain)
        .background(Anchor(presenter: presenter).allowsHitTesting(false))
        .libraryActionCursor()
        .accessibilityLabel("More options for \(title)")
    }

    @MainActor
    final class Presenter: NSObject {
        weak var anchor: NSView?
        private var select: ((LibraryFolderStore.ContinueWatchingAction) -> Void)?

        func open(portraitActionTitle: String? = nil, select: @escaping (LibraryFolderStore.ContinueWatchingAction) -> Void) {
            guard let anchor, anchor.window != nil else { return }
            self.select = select
            defer { self.select = nil }
            let menu = NSMenu()
            let options = portraitActionTitle.map { [(1, $0)] } ?? [(0, "Remove from Continue Watching"), (1, "Mark as Watched")]
            for (tag, label) in options {
                let item = NSMenuItem(title: label, action: #selector(chosen(_:)), keyEquivalent: "")
                item.target = self
                item.tag = tag
                menu.addItem(item)
            }
            let size = menu.size
            let gap: CGFloat = 4
            let top = anchor.isFlipped ? anchor.bounds.minY - gap - size.height : anchor.bounds.maxY + gap + size.height
            menu.popUp(positioning: nil, at: NSPoint(x: anchor.bounds.maxX - size.width, y: top), in: anchor)
        }

        @objc private func chosen(_ item: NSMenuItem) {
            select?(item.tag == 0 ? .remove : .markWatched)
        }
    }

    private struct Anchor: NSViewRepresentable {
        let presenter: Presenter
        func makeNSView(context: Context) -> NSView {
            let view = NSView()
            presenter.anchor = view
            return view
        }
        func updateNSView(_ view: NSView, context: Context) { presenter.anchor = view }
    }
}

struct LibraryHeroPage<Hero: View, Top: View, Shelves: View>: View {
    @Binding var heroHeight: CGFloat
    @Binding var scrollOffset: CGFloat
    var posterStyle: LibraryPosterStyle? = nil
    @ViewBuilder let hero: () -> Hero
    @ViewBuilder let top: () -> Top
    @ViewBuilder let shelves: () -> Shelves

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Color.clear
                    .aspectRatio(LibraryHomeLayout.heroRatio, contentMode: .fit)
                    .background { LibraryHeroArtwork(posterStyle: posterStyle) }
                    .overlay(alignment: .bottomLeading, content: hero)
                    .overlay(alignment: .topLeading, content: top)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { heroHeight = $0 }
                VStack(alignment: .leading, spacing: LibrarySpacing.sectionGap, content: shelves)
                    .padding(.vertical, LibrarySpacing.verticalInset)
            }
        }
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

    var body: some View {
        VStack(alignment: .leading, spacing: LibrarySpacing.controlGap) {
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(posterStyle?.titleFont(size: 43) ?? .system(size: 43, weight: .bold)).lineLimit(2).minimumScaleFactor(0.7)
                if let subtitle {
                    Text(subtitle).font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .frame(maxWidth: 560, alignment: .leading)
                }
            }
            content()
        }
        .environment(\.colorScheme, .dark)
        .padding(.horizontal, LibrarySpacing.contentInset).padding(.bottom, LibrarySpacing.sectionGap)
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
        return [yearRange(years), seasonRange(seasons)].compactMap { $0 }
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

    var body: some View {
        LibraryContinueWatchingMenu(title: target.title, select: { _ in
            markWatched(target.ids, target.nextWatched)
        }, portraitActionTitle: target.actionTitle, heroStyle: true)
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
    @State private var loadedTracks: (key: String, details: LibraryTrackDetails)?
    private var trackKey: String {
        "\(video.id):\(video.folderID):\(video.relativePath):\(video.isOnline):\(video.fileSize ?? -1):\(video.fileModifiedAt ?? -1):\(video.fileFingerprint?.base64EncodedString() ?? "-"):\(canPlay)"
    }
    private var tracks: LibraryTrackDetails? {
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
                      LibraryVideoCard.isInProgress(video) ? LibraryVideoCard.timeLeft(video) : nil].compactMap { $0 }
        return [identity, timing].filter { !$0.isEmpty }
    }

    private func trackRow(_ label: String, values: [String]) -> Text {
        Text(label + " ").fontWeight(.semibold).foregroundColor(.primary)
        + Text(values.joined(separator: ", ")).foregroundColor(.secondary)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: LibrarySpacing.controlGap) {
            let metadataRows = Self.metadataRows(for: video, probedDuration: tracks?.duration)
            let audio = tracks?.audio ?? []
            let subtitles = tracks?.subtitles ?? []
            if !metadataRows.isEmpty || !audio.isEmpty || !subtitles.isEmpty || !fileInfo.isEmpty || unavailableReason != nil {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(metadataRows.enumerated()), id: \.offset) { _, row in
                        Text(row.joined(separator: " · "))
                    }
                    if !audio.isEmpty { trackRow("Audio:", values: audio) }
                    if !subtitles.isEmpty { trackRow("Subtitles:", values: subtitles) }
                    if !fileInfo.isEmpty { Text(fileInfo.joined(separator: " · ")) }
                    if let unavailableReason { Text(unavailableReason) }
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 560, alignment: .leading)
            }
            HStack(spacing: LibrarySpacing.controlGap) {
                LibraryHeroButton(title: LibraryVideoCard.isInProgress(video) ? "Resume" : "Play", symbol: "play.fill", horizontalPadding: 24) { play(video) }
                    .disabled(!canPlay || !video.isOnline)
                if let info {
                    LibraryHeroInfoButton(action: info)
                }
                if let entry = continueWatchingEntry, let updateContinueWatching {
                    LibraryContinueWatchingMenu(title: entry.title ?? entry.video.title,
                                                select: { action in updateContinueWatching(entry.target(for: action), action) },
                                                heroStyle: true)
                } else if let watchedTarget, let markWatched {
                    LibraryHeroWatchedMenu(target: watchedTarget, markWatched: markWatched)
                }
            }
        }
        .task(id: trackKey) {
            guard let loadTracks, canPlay, video.isOnline else { return }
            let key = trackKey
            if let result = await loadTracks(video), !Task.isCancelled {
                loadedTracks = (key, result)
            }
        }
    }
}

struct LibraryHeroInfoButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "info.circle")
                .font(.system(size: 16, weight: .regular))
                .foregroundStyle(.white)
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
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: HUDTopBarLayout.supportGap) {
                Image(systemName: symbol)
                    .font(.system(size: symbol == "play.fill" ? 16 : 14, weight: .semibold))
                    .accessibilityHidden(true)
                Text(title)
                    .font(.system(size: 15, weight: .semibold))
            }
            .padding(.horizontal, horizontalPadding)
            .frame(height: HUDTopBarLayout.height)
            .foregroundStyle(.black)
            .background(.white, in: Capsule())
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
        guard remaining > 1 else { return nil }
        // Keep a little context from the current page visible.
        let step = max(1, viewport - LibrarySpacing.contentInset)
        return towardEnd ? min(end, current + step) : max(0, current - step)
    }
}

struct LibraryCardShelf<Content: View>: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var position = ScrollPosition()
    @State private var paging = LibraryShelfPaging()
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
                            Text(title).font(heading)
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
                    Text(title).font(heading)
                }
        }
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
                .padding(.horizontal, LibrarySpacing.contentInset)
            } else {
                headingContent.padding(.horizontal, LibrarySpacing.contentInset)
            }
            if let emptyMessage {
                VStack(alignment: .leading, spacing: LibrarySpacing.controlGap) {
                    Text(emptyMessage).foregroundStyle(.secondary)
                    if let emptyAction { emptyAction }
                }
                .padding(.horizontal, LibrarySpacing.contentInset)
            } else {
                ScrollView(.horizontal) {
                    LazyHStack(alignment: .top, spacing: LibrarySpacing.cardGap, content: content)
                        .padding(.horizontal, LibrarySpacing.contentInset)
                }
                .scrollIndicators(.hidden)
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

    func entries(from videos: [LibraryFolderStore.IndexedVideo]) -> [Shelf: [LibraryPosterEntry]] {
        let sorted = videos.filter { shelf(for: $0.recentAddedAt) != nil }.sorted { lhs, rhs in
            lhs.recentAddedAt == rhs.recentAddedAt ? lhs.id > rhs.id : lhs.recentAddedAt > rhs.recentAddedAt
        }
        var rows: [Shelf: [LibraryPosterEntry]] = [:]
        for entry in LibraryPosterEntry.grouped(sorted, allVideos: videos) {
            if let shelf = shelf(for: entry.video.recentAddedAt) { rows[shelf, default: []].append(entry) }
        }
        return rows
    }

    func flattenedEntries(from videos: [LibraryFolderStore.IndexedVideo]) -> [LibraryPosterEntry] {
        let rows = entries(from: videos)
        return Shelf.allCases.flatMap { rows[$0, default: []] }
    }
}

struct LibraryRecentlyAddedView: View {
    let videos: [LibraryFolderStore.IndexedVideo]
    let canPlay: (LibraryFolderStore.IndexedVideo) -> Bool
    let play: (LibraryFolderStore.IndexedVideo) -> Void
    let openPoster: (LibraryPosterEntry) -> Void
    let markPortraitWatched: ([Int64], Bool) -> Void
    var titleFilter = LibraryTitleFilter()
    var filterField: AnyView? = nil
    var emptyLibraryAction: AnyView? = nil

    var body: some View {
        TimelineView(.everyMinute) { context in
            let rows = LibraryRecentWindow(now: context.date).entries(from: videos)
            ScrollView {
                VStack(alignment: .leading, spacing: LibrarySpacing.sectionGap) {
                    ForEach(LibraryRecentWindow.Shelf.allCases) { shelf in
                        let original = rows[shelf, default: []]
                        let entries = titleFilter.entries(original, for: .recentlyAdded)
                        let emptyMessage: String = !original.isEmpty && titleFilter.hasQuery
                            ? "No matching titles in this period."
                            : (shelf == .thisWeek && emptyLibraryAction != nil ? "Add a folder to bring in more videos." : "No additions in this period.")
                        LibraryCardShelf(title: shelf.rawValue, heading: .title2.bold(),
                                         emptyMessage: entries.isEmpty ? emptyMessage : nil,
                                         trailingHeader: shelf == .thisWeek ? filterField : nil,
                                         emptyAction: shelf == .thisWeek ? emptyLibraryAction : nil) {
                            ForEach(entries) { entry in
                                LibraryPortraitCard(entry: entry, canPlay: canPlay(entry.video),
                                                    markWatched: markPortraitWatched) { openPoster(entry) }
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, LibrarySpacing.verticalInset)
            }
        }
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
                                                markWatched: markWatched, fileInfo: fileInfo(episode), unavailableReason: availabilityReason(episode))
                } else {
                    Text("No episodes available")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            }
        } top: {
            LibrarySeriesBackButton(action: back)
                .padding(.leading, LibrarySpacing.contentInset)
                .padding(.top, LibrarySpacing.sectionGap)
        } shelves: {
            ForEach(Self.seasons(for: episodes)) { season in
                LibraryCardShelf(title: season.title, heading: .system(size: 19, weight: .bold)) {
                    ForEach(season.episodes) { episode in
                        LibraryEpisodeCard(episode: episode, canPlay: canPlay(episode),
                                           markWatched: markWatched, loadTracks: loadTracks) { play(episode) }
                    }
                }
            }
        }
    }
}

/// Hover-only details fit between the unchanged centered episode label and
/// the playback controls. Use only the two requested preview rows.
struct LibraryEpisodeHoverDetails: View {
    let rows: [String]
    let cardSize: CGSize
    let centerTitleHeight: CGFloat

    static let rowHeight: CGFloat = 14
    static let rowGap: CGFloat = 2
    // The control strip starts at 40pt, but the play pill lies 12pt above
    // the bottom; position text in the strip's clear upper area.
    static let bottomInset: CGFloat = 34

    static func visibleRows(_ rows: [String], cardSize: CGSize, centerTitleHeight: CGFloat) -> [String] {
        guard centerTitleHeight > 0, cardSize.width > 26 else { return [] }
        // The existing title has 22pt bottom padding; its center is 11pt
        // above card center. Reserve 6pt above the details to prevent overlap.
        let titleBottom = (cardSize.height - 22) / 2 + centerTitleHeight / 2
        let available = max(0, cardSize.height - bottomInset - titleBottom - 6)
        let count = Int(floor((available + rowGap) / (rowHeight + rowGap)))
        return Array(rows.prefix(min(2, count)))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Self.rowGap) {
            ForEach(Array(Self.visibleRows(rows, cardSize: cardSize, centerTitleHeight: centerTitleHeight).enumerated()), id: \.offset) { _, row in
                rowText(row)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .environment(\.colorScheme, .dark)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(height: Self.rowHeight, alignment: .leading)
                    .help(row)
                    .accessibilityLabel(row)
            }
        }
        .padding(.horizontal, 13)
        .padding(.bottom, Self.bottomInset)
    }

    private func rowText(_ row: String) -> Text {
        let prefix = "Audio: "
        if row.hasPrefix(prefix) {
            return Text(prefix).fontWeight(.semibold).foregroundColor(.primary)
            + Text(String(row.dropFirst(prefix.count))).foregroundColor(.secondary)
        }
        return Text(row)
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
    @State private var loadedTracks: (key: String, details: LibraryTrackDetails)?
    @State private var loadingKey: String?
    @State private var hovered = false

    private var versionKey: String {
        "\(episode.id):\(episode.folderID):\(episode.relativePath):\(episode.fileSize ?? -1):\(episode.fileModifiedAt ?? -1):\(episode.fileFingerprint?.base64EncodedString() ?? "-"):\(episode.isOnline):\(canPlay)"
    }

    static func totalRuntime(for episode: LibraryFolderStore.IndexedVideo, probed: Double? = nil) -> String? {
        guard !episode.isWatched, episode.lastPlayedAt == nil, (episode.resumePosition ?? 0) == 0 else { return nil }
        return LibraryDisplayMetadata.runtime(seconds: episode.mediaDuration ?? episode.playbackDuration ?? probed)
    }

    private var tracks: LibraryTrackDetails? {
        if let loadedTracks, loadedTracks.key == versionKey { return loadedTracks.details }
        return episode.trackMetadata
    }

    private var totalRuntime: String? {
        Self.totalRuntime(for: episode, probed: tracks?.duration)
    }

    static func hoverRows(for episode: LibraryFolderStore.IndexedVideo, tracks: LibraryTrackDetails?, hovered: Bool) -> [String] {
        guard hovered else { return [] }
        let audio = tracks?.audio ?? []
        return [LibraryHeroPlaybackControls.episodeSubtitle(for: episode),
                audio.isEmpty ? nil : "Audio: " + audio.joined(separator: ", ")].compactMap { $0 }
    }

    @MainActor
    private func loadMetadata() async {
        guard canPlay, episode.isOnline, let loadTracks else { return }
        let key = versionKey
        guard loadingKey != key else { return }
        loadingKey = key
        defer { if loadingKey == key { loadingKey = nil } }
        if let details = await loadTracks(episode), !Task.isCancelled {
            loadedTracks = (key, details)
        }
    }

    var actionTitle: String { LibraryPortraitStatus.actionTitle(isWatched: episode.isWatched) }

    func toggleWatched() { markWatched([episode.id], !episode.isWatched) }

    var body: some View {
        LibraryVideoCard.continueWatching(video: episode, title: LibrarySeriesPage.episodeCardLabel(episode),
                                          hasMenu: true, showType: false, canPlay: canPlay,
                                          totalRuntime: totalRuntime,
                                          episodeHoverRows: Self.hoverRows(for: episode, tracks: tracks, hovered: hovered), action: play)
            .overlay(alignment: .bottomTrailing) {
                LibraryContinueWatchingMenu(title: LibrarySeriesPage.episodeCardLabel(episode),
                                            select: { _ in toggleWatched() }, portraitActionTitle: actionTitle)
                    .padding(.trailing, 12)
                    .padding(.bottom, 8)
            }
            .onHover { hovered = $0 }
            .task(id: versionKey) {
                guard !episode.isWatched, episode.lastPlayedAt == nil,
                      (episode.resumePosition ?? 0) == 0, totalRuntime == nil else { return }
                await loadMetadata()
            }
            .task(id: hovered ? versionKey : nil) {
                guard hovered, tracks == nil else { return }
                await loadMetadata()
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

    var body: some View {
        LibraryHeroPage(heroHeight: $heroHeight, scrollOffset: $scrollOffset, posterStyle: video.map(LibraryPosterStyle.init(video:))) {
            LibraryHeroCopy(title: video?.title ?? "Video unavailable", posterStyle: video.map(LibraryPosterStyle.init(video:))) {
                if let video {
                    LibraryHeroPlaybackControls(video: video, play: play, canPlay: canPlay(video), loadTracks: loadTracks,
                                                watchedTarget: LibraryHeroWatchedTarget(video: video),
                                                markWatched: markWatched, fileInfo: fileInfo(video), unavailableReason: availabilityReason(video))
                }
            }
        } top: {
            LibrarySeriesBackButton(action: back)
                .padding(.leading, LibrarySpacing.contentInset)
                .padding(.top, LibrarySpacing.sectionGap)
        } shelves: {
            EmptyView()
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
    let markWatched: ([Int64], Bool) -> Void
    let action: () -> Void
    @State private var hovered = false
    @State private var menuOpen = false
    @State private var confirmSeries = false
    @State private var pendingWatched = true
    @FocusState private var focused: Focus?
    private enum Focus: Hashable { case poster, menu }
    private var nextWatched: Bool { entry.portraitStatus != .watched }
    private var actionTitle: String { LibraryPortraitStatus.actionTitle(isWatched: !nextWatched) }

    var body: some View {
        LibraryVideoCard(video: entry.video, showTitle: entry.showTitle, seriesMetadata: entry.seriesMetadata,
                         portraitStatus: entry.portraitStatus, showType: showType, canPlay: canPlay, action: action)
            .focused($focused, equals: .poster)
            .accessibilityAction(named: Text(actionTitle), mark)
            .overlay(alignment: .bottomTrailing) {
                if hovered || focused != nil || menuOpen {
                    LibraryContinueWatchingMenu(title: entry.showTitle ?? entry.video.title,
                                                select: { _ in mark() }, portraitActionTitle: actionTitle,
                                                onMenuOpen: { menuOpen = $0 })
                        .focused($focused, equals: .menu)
                        .padding(.trailing, 12)
                        .padding(.bottom, 8)
                }
            }
            .onHover { hovered = $0 }
            .alert(pendingWatched ? "Mark all episodes as watched?" : "Mark all episodes as unwatched?", isPresented: $confirmSeries) {
                Button("Cancel", role: .cancel) {}
                Button(pendingWatched ? "Mark as Watched" : "Mark as Unwatched") { markWatched(entry.watchedTargetIDs, pendingWatched) }
            } message: {
                Text("Mark all \(entry.watchedTargetIDs.count) library episodes of \(entry.showTitle ?? entry.video.title) as \(pendingWatched ? "watched" : "unwatched")? Resume positions will be cleared, but playback history is kept.")
            }
    }

    private func mark() {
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
    // nil for all non-episode cards; empty means episode card not hovered.
    var episodeHoverRows: [String]? = nil
    let action: () -> Void
    @State private var centerTitleHeight: CGFloat = 0

    private var size: CGSize { wide ? LibraryHomeLayout.continueCard : LibraryHomeLayout.posterCard }

    private var title: String { titleOverride ?? showTitle ?? video.title }

    static func continueWatching(video: LibraryFolderStore.IndexedVideo, title: String? = nil,
                                 episodeLabel: String? = nil, hasMenu: Bool = false,
                                 showType: Bool = true, canPlay: Bool = true, totalRuntime: String? = nil,
                                 episodeHoverRows: [String]? = nil, action: @escaping () -> Void) -> Self {
        Self(video: video, wide: true, showProgress: true, titleOverride: title,
             episodeLabel: episodeLabel, hasMenu: hasMenu, showType: showType, canPlay: canPlay, totalRuntime: totalRuntime,
             episodeHoverRows: episodeHoverRows, action: action)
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
        Text(title).font(posterStyle.titleFont(size: wide ? 19 : 18))
            .foregroundStyle(.white)
            .lineLimit(wide ? 3 : 5)
            .minimumScaleFactor(0.75)
    }

    var body: some View {
        Button(action: action) {
            ZStack(alignment: .bottomLeading) {
                posterStyle.background
                VStack(spacing: 6) {
                    if episodeHoverRows != nil {
                        titleText.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { centerTitleHeight = $0 }
                    } else {
                        titleText
                    }
                    if !wide {
                        let metadata = seriesMetadata ?? LibraryDisplayMetadata.yearAndGenres(video, includeGenres: false)
                        if !metadata.isEmpty {
                            Text(metadata.joined(separator: " · "))
                                .font(.caption)
                                .foregroundStyle(.white.opacity(0.8))
                                .lineLimit(2)
                        }
                    }
                }
                .multilineTextAlignment(.center)
                .padding(.horizontal, 16).padding(.bottom, showProgress ? 22 : 0)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                if showProgress {
                    Rectangle().fill(.regularMaterial)
                        .environment(\.colorScheme, .dark)
                        .mask(LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom))
                        .frame(height: 40).allowsHitTesting(false)
                    if let episodeHoverRows, !episodeHoverRows.isEmpty {
                        LibraryEpisodeHoverDetails(rows: episodeHoverRows, cardSize: size, centerTitleHeight: centerTitleHeight)
                    }
                    progressPill(video).padding(.leading, 13).padding(.trailing, hasMenu ? 44 : 13).padding(.bottom, 12)
                }
            }
            .frame(width: size.width, height: size.height)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(alignment: .topTrailing) {
                if wide && showType {
                    typeBadgePill { typeBadgeSymbol(Self.typeSymbol(for: video.kind)) }
                        .padding(8)
                        .accessibilityHidden(true)
                        .allowsHitTesting(false)
                } else if !wide {
                    HStack(spacing: 6) {
                        if showType {
                            typeBadgePill { typeBadgeSymbol(Self.typeSymbol(for: video.kind)) }
                        }
                        if let portraitStatus {
                            typeBadgePill {
                                Text(portraitStatus.rawValue)
                            }
                        }
                    }
                    .padding(8)
                    .accessibilityHidden(true)
                    .allowsHitTesting(false)
                }
            }
            .overlay {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(Color.primary.opacity(0.16), lineWidth: 1)
                    .allowsHitTesting(false)
            }
            .contentShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .libraryActionCursor()
        .disabled(!opensDetails && (!canPlay || !video.isOnline))
        .accessibilityLabel(([title, episodeLabel, showType ? typeLabel : nil, wide ? nil : portraitStatus?.rawValue].compactMap { $0 } +
                             LibraryEpisodeHoverDetails.visibleRows(episodeHoverRows ?? [], cardSize: size, centerTitleHeight: centerTitleHeight)).joined(separator: ", "))
        .accessibilityHint(opensDetails ? (showTitle != nil ? "Opens episodes" : "Opens details") : "Plays video")
    }

    private func typeBadgePill<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.primary)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(.regularMaterial, in: Capsule())
    }

    private func typeBadgeSymbol(_ name: String) -> some View {
        // Reserve the original caption text's line height rather than allowing
        // different symbol metrics to enlarge or shrink the existing pill.
        Text("I").hidden()
            .frame(width: 12)
            .overlay { Image(systemName: name).font(.system(size: 10, weight: .semibold)) }
    }

    private var opensDetails: Bool { !wide && (showTitle != nil || video.kind == "movie") }

    static func isInProgress(_ video: LibraryFolderStore.IndexedVideo) -> Bool {
        !video.isWatched && (video.resumePosition ?? 0) > 0
    }

    static func timeLeft(_ video: LibraryFolderStore.IndexedVideo) -> String? {
        guard let duration = video.playbackDuration, let position = video.resumePosition,
              duration.isFinite, position.isFinite, duration > 0, position >= 0, duration > position else { return nil }
        let minutes = ceil((duration - position) / 60)
        guard minutes < Double(Int.max) else { return nil }
        return "\(Int(minutes)) min left"
    }

    private func progressPill(_ video: LibraryFolderStore.IndexedVideo) -> some View {
        let duration = video.playbackDuration ?? 0
        let position = video.resumePosition ?? 0
        let progress = duration.isFinite && position.isFinite && duration > 0 ? min(1, max(0, position / duration)) : 0
        return HStack(spacing: 6) {
            Image(systemName: "play.fill").font(.system(size: 10, weight: .semibold))
            LibraryCardProgressTrack(progress: progress)
            let label = [episodeLabel, totalRuntime ?? Self.timeLeft(video)].compactMap { $0 }.joined(separator: " · ")
            if !label.isEmpty {
                Text(label).font(.caption).monospacedDigit().foregroundStyle(.white.opacity(0.88))
                    .lineLimit(1).minimumScaleFactor(0.75)
            }
        }
        .foregroundStyle(.white)
        .accessibilityHidden(true)
    }
}

struct LibraryCardProgressTrack: View {
    let progress: Double

    static let width: CGFloat = 38
    static let height: CGFloat = 5

    static func fillWidth(for progress: Double) -> CGFloat {
        guard progress.isFinite, progress > 0 else { return 0 }
        // Give the first visible sliver the shape of a round end cap.
        return max(height, width * min(progress, 1))
    }

    var body: some View {
        ZStack(alignment: .leading) {
            Capsule().fill(.white.opacity(0.32))
            if Self.fillWidth(for: progress) > 0 {
                Capsule().fill(.white).frame(width: Self.fillWidth(for: progress))
            }
        }
        .frame(width: Self.width, height: Self.height)
    }
}
