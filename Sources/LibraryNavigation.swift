// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

enum LibraryDestination: Hashable {
    case search, home, recentlyAdded, movies, tvShows, otherVideos, genres, needsReview, settings
    case folder(Int64)

    var supportsTitleFilter: Bool {
        switch self {
        case .movies, .tvShows, .otherVideos, .recentlyAdded, .needsReview, .folder: true
        case .home, .search, .genres, .settings: false
        }
    }

    var titleFilterPlaceholder: String {
        switch self {
        case .movies: "Filter movies"
        case .tvShows: "Filter TV shows"
        case .otherVideos: "Filter videos"
        default: "Filter titles"
        }
    }

    var showsCardType: Bool {
        switch self {
        case .movies, .tvShows, .otherVideos: false
        default: true
        }
    }

    static func librarySections(needsReviewCount: Int) -> [Self] {
        [.recentlyAdded, .movies, .tvShows, .otherVideos, .genres]
            + (needsReviewCount > 0 ? [.needsReview] : [])
    }
}

enum LibraryDetailDestination: Hashable {
    case series(Int64), video(Int64)
}

/// Top-level sidebar selections never populate the Back/Forward history.
/// History is for details and contextual Home shelf links, not sidebar switching.
struct LibraryNavigation {
    private(set) var destination: LibraryDestination = .home
    private(set) var detail: LibraryDetailDestination?
    var detailID: Int64? {
        if case .series(let id) = detail { return id }
        return nil
    }
    private struct Page {
        let destination: LibraryDestination
        let detail: LibraryDetailDestination?
    }
    private var page: Page { .init(destination: destination, detail: detail) }
    private var backStack: [Page] = []
    private var forwardStack: [Page] = []

    var canGoBack: Bool { !backStack.isEmpty }
    var canGoForward: Bool { !forwardStack.isEmpty }

    mutating func select(_ destination: LibraryDestination) {
        guard destination != self.destination else { return }
        self.destination = destination
        detail = nil
        backStack.removeAll()
        forwardStack.removeAll()
    }

    /// Unlike reselecting an already selected sidebar tab, the explicit
    /// Library Home command always returns to the root and clears history.
    mutating func resetToHome() {
        destination = .home
        detail = nil
        backStack.removeAll()
        forwardStack.removeAll()
    }

    /// A contextual link is different from a sidebar selection: retain Home
    /// in history so trackpad Back and Forward can traverse the link.
    mutating func openHomeSection(_ destination: LibraryDestination) {
        guard self.destination == .home, detail == nil else { return }
        switch destination {
        case .recentlyAdded, .movies, .tvShows, .otherVideos: break
        default: return
        }
        backStack.append(page)
        self.destination = destination
        forwardStack.removeAll()
    }

    mutating func openDetail(_ id: Int64) {
        openDetail(.series(id))
    }

    mutating func openDetail(_ target: LibraryDetailDestination) {
        guard destination != .settings, target != detail else { return }
        backStack.append(page)
        detail = target
        forwardStack.removeAll()
    }

    mutating func goBack() {
        guard let previous = backStack.popLast() else { return }
        forwardStack.append(page)
        destination = previous.destination
        detail = previous.detail
    }

    mutating func goForward() {
        guard let next = forwardStack.popLast() else { return }
        backStack.append(page)
        destination = next.destination
        detail = next.detail
    }

    mutating func reconcile(folders: Set<Int64>, needsReviewCount: Int) {
        switch destination {
        case .folder(let id) where !folders.contains(id):
            select(.home)
        case .needsReview where needsReviewCount == 0:
            select(.home)
        default:
            break
        }
        // When the last folder is removed, details and historical navigation
        // cannot refer to registered media anymore. Preserve the selected tab
        // so it can present its shared first-folder state.
        if folders.isEmpty {
            detail = nil
            backStack.removeAll()
            forwardStack.removeAll()
        }
    }
}
