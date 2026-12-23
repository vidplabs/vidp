// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import XCTest
@testable import Vidp

final class LibraryNavigationTests: XCTestCase {
    func testPageSwipeRequiresCompletedHorizontalGesture() {
        var swipe = LibraryPageSwipe()
        swipe.begin(allowed: true)
        swipe.add(x: 45, y: 3)
        swipe.add(x: 30, y: 4)
        XCTAssertEqual(swipe.end(), .back)
        XCTAssertNil(swipe.end())
        swipe.begin(allowed: true)
        swipe.add(x: -80, y: 8)
        XCTAssertEqual(swipe.end(), .forward)
        swipe.begin(allowed: true)
        swipe.add(x: 80, y: 65)
        XCTAssertNil(swipe.end())
        swipe.begin(allowed: true)
        swipe.add(x: 90, y: 0)
        XCTAssertNil(swipe.end(cancelled: true))
        swipe.begin(allowed: false)
        swipe.add(x: 100, y: 0)
        XCTAssertNil(swipe.end())
        XCTAssertEqual(LibraryPageSwipe.nativeDirection(x: -1, y: 0), .back)
        XCTAssertEqual(LibraryPageSwipe.nativeDirection(x: 1, y: 0), .forward)
        XCTAssertNil(LibraryPageSwipe.nativeDirection(x: 0, y: 1))
    }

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

    func testExplicitHomeAlwaysClearsDetailAndBackForwardHistory() {
        for destination: LibraryDestination in [.home, .search, .folder(5), .tvShows] {
            var navigation = LibraryNavigation()
            navigation.select(destination)
            navigation.openDetail(.video(1))
            navigation.openDetail(2)
            navigation.goBack()
            XCTAssertTrue(navigation.canGoBack)
            XCTAssertTrue(navigation.canGoForward)
            navigation.resetToHome()
            XCTAssertEqual(navigation.destination, .home)
            XCTAssertNil(navigation.detail)
            XCTAssertFalse(navigation.canGoBack)
            XCTAssertFalse(navigation.canGoForward)
        }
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
