// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import XCTest
@testable import Vidp

final class LibraryNavigationTests: XCTestCase {
    func testCardTypePillsAreOnlyForPotentiallyMixedSections() {
        for section: LibraryDestination in [.movies, .tvShows, .otherVideos] { XCTAssertFalse(section.showsCardType) }
        for section: LibraryDestination in [.home, .recentlyAdded, .search, .genres, .folder(1), .needsReview] { XCTAssertTrue(section.showsCardType) }
    }

    func testSidebarSelectionDoesNotCreateHistory() {
        var navigation = LibraryNavigation()
        XCTAssertEqual(navigation.destination, .home)
        navigation.select(.movies)
        navigation.select(.tvShows)
        XCTAssertFalse(navigation.canGoBack)
        XCTAssertFalse(navigation.canGoForward)
    }

    func testDetailNavigationRestoresRootAndResetsOnNewSection() {
        var navigation = LibraryNavigation()
        navigation.select(.tvShows)
        navigation.openDetail(3)
        navigation.select(.tvShows)
        XCTAssertEqual(navigation.detailID, 3)
        navigation.goBack()
        XCTAssertNil(navigation.detailID)
        XCTAssertTrue(navigation.canGoForward)
        navigation.goForward()
        XCTAssertEqual(navigation.detailID, 3)
        navigation.select(.folder(5))
        XCTAssertNil(navigation.detailID)
        XCTAssertFalse(navigation.canGoBack)
    }

    func testFeaturedMovieAndSeriesDetailsAreDistinctAndReturnHome() {
        var navigation = LibraryNavigation()
        navigation.openDetail(.video(3))
        XCTAssertEqual(navigation.detail, .video(3))
        XCTAssertNil(navigation.detailID)
        navigation.goBack()
        XCTAssertNil(navigation.detail)
        XCTAssertEqual(navigation.destination, .home)
        navigation.openDetail(3)
        XCTAssertEqual(navigation.detail, .series(3))
        navigation.goBack()
        XCTAssertNil(navigation.detail)
        XCTAssertEqual(navigation.destination, .home)
    }

    func testRemovedFolderAndEmptyReviewReturnHome() {
        var navigation = LibraryNavigation()
        navigation.select(.folder(5))
        navigation.reconcile(folders: [5], needsReviewCount: 0)
        XCTAssertEqual(navigation.destination, .folder(5))
        navigation.reconcile(folders: [], needsReviewCount: 0)
        XCTAssertEqual(navigation.destination, .home)
        navigation.select(.needsReview)
        navigation.reconcile(folders: [], needsReviewCount: 1)
        XCTAssertEqual(navigation.destination, .needsReview)
        navigation.reconcile(folders: [], needsReviewCount: 0)
        XCTAssertEqual(navigation.destination, .home)
        XCTAssertFalse(LibraryDestination.librarySections(needsReviewCount: 0).contains(.needsReview))
        XCTAssertTrue(LibraryDestination.librarySections(needsReviewCount: 1).contains(.needsReview))
    }
}
