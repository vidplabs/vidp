// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

enum LibraryDestination: Hashable {
    case search, home, recentlyAdded, movies, tvShows, otherVideos, genres, needsReview
    case folder(Int64)

    static func librarySections(needsReviewCount: Int) -> [Self] {
        [.recentlyAdded, .movies, .tvShows, .otherVideos, .genres]
            + (needsReviewCount > 0 ? [.needsReview] : [])
    }
}

/// Top-level sidebar selections never populate the Back/Forward history.
/// History is for navigation within the current sidebar destination.
struct LibraryNavigation {
    private(set) var destination: LibraryDestination = .home
    private(set) var detailID: Int64?
    private var backStack: [Int64?] = []
    private var forwardStack: [Int64?] = []

    var canGoBack: Bool { !backStack.isEmpty }
    var canGoForward: Bool { !forwardStack.isEmpty }

    mutating func select(_ destination: LibraryDestination) {
        guard destination != self.destination else { return }
        self.destination = destination
        detailID = nil
        backStack.removeAll()
        forwardStack.removeAll()
    }

    /// Unlike reselecting an already selected sidebar tab, the explicit
    /// Library Home command always returns to the root and clears history.
    mutating func resetToHome() {
        destination = .home
        detailID = nil
        backStack.removeAll()
        forwardStack.removeAll()
    }

    mutating func openDetail(_ id: Int64) {
        guard id != detailID else { return }
        backStack.append(detailID)
        detailID = id
        forwardStack.removeAll()
    }

    mutating func goBack() {
        guard !backStack.isEmpty else { return }
        forwardStack.append(detailID)
        detailID = backStack.removeLast()
    }

    mutating func goForward() {
        guard !forwardStack.isEmpty else { return }
        backStack.append(detailID)
        detailID = forwardStack.removeLast()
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
    }
}
