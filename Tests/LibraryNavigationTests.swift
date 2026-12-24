// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import SwiftUI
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

    func testTitleFilterIsOnlyAvailableOnApprovedBrowseDestinations() {
        for section: LibraryDestination in [.movies, .tvShows, .otherVideos, .recentlyAdded, .needsReview, .folder(1)] {
            XCTAssertTrue(section.supportsTitleFilter)
        }
        for section: LibraryDestination in [.home, .search, .genres] {
            XCTAssertFalse(section.supportsTitleFilter)
        }
        XCTAssertEqual(LibraryDestination.movies.titleFilterPlaceholder, "Filter movies")
        XCTAssertEqual(LibraryDestination.tvShows.titleFilterPlaceholder, "Filter TV shows")
    }

    func testTitleFilterMatchesOnlyPartialTitleAndClearShowsAll() {
        var filter = LibraryTitleFilter()
        XCTAssertTrue(filter.matches(title: "Blade Runner"))
        filter.query = "  RUNN  "
        XCTAssertTrue(filter.hasQuery)
        XCTAssertTrue(filter.matches(title: "Blade Runner"))
        XCTAssertTrue(filter.matches(title: "The Running Man"))
        XCTAssertFalse(filter.matches(title: "The Matrix"))
        filter.clear()
        XCTAssertEqual(filter.query, "")
        XCTAssertTrue(filter.matches(title: "The Matrix"))
        XCTAssertFalse(filter.hasQuery)
        filter.query = "runner"
        filter.clear()
        XCTAssertTrue(filter.matches(title: "The Matrix"))
    }

    @MainActor
    func testTitleFilterShortcutRequiresExactModifiersAndNoRepeat() throws {
        func key(_ flags: NSEvent.ModifierFlags, character: String = "f", isRepeat: Bool = false) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                                          timestamp: 0, windowNumber: 0, context: nil, characters: character,
                                          charactersIgnoringModifiers: character, isARepeat: isRepeat, keyCode: 3))
        }
        XCTAssertTrue(LibraryTitleFilterShortcut.matches(try key([.command, .option])))
        XCTAssertFalse(LibraryTitleFilterShortcut.matches(try key([.command])))
        XCTAssertFalse(LibraryTitleFilterShortcut.matches(try key([.command, .option, .shift])))
        XCTAssertFalse(LibraryTitleFilterShortcut.matches(try key([.command, .option], character: "g")))
        XCTAssertFalse(LibraryTitleFilterShortcut.matches(try key([.command, .option], isRepeat: true)))
        func escapeKey(_ flags: NSEvent.ModifierFlags) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                                          timestamp: 0, windowNumber: 0, context: nil, characters: "\u{1b}",
                                          charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        }
        XCTAssertTrue(LibraryTitleFilterShortcut.matchesEscape(try escapeKey([])))
        XCTAssertFalse(LibraryTitleFilterShortcut.matchesEscape(try escapeKey([.shift])))
        XCTAssertFalse(LibraryTitleFilterShortcut.matchesEscape(try key([.command, .option])))
    }

    @MainActor
    func testTitleFilterNativeSearchFieldDoesNotAutofocusAndSupportsClearAndEscape() async throws {
        var query = ""
        var focused = false
        let fieldView = LibraryNativeTitleFilterField(query: Binding(get: { query }, set: { query = $0 }),
                                                       isFocused: Binding(get: { focused }, set: { focused = $0 }))
            .frame(width: 160, height: LibrarySpacing.compactControlHeight)
        let host = NSHostingView(rootView: fieldView)
        host.frame = NSRect(x: 0, y: 0, width: 160, height: 24)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        func findSearchField(_ view: NSView) -> NSSearchField? {
            (view as? NSSearchField) ?? view.subviews.lazy.compactMap(findSearchField).first
        }
        let field = try XCTUnwrap(findSearchField(host))
        // The SwiftUI frame defines the compact row allocation. AppKit owns
        // the regular NSSearchField bezel, whose native height varies by macOS.
        let rowHeight = LibrarySpacing.compactControlHeight
        XCTAssertEqual(host.fittingSize.width, 160, accuracy: 1)
        XCTAssertEqual(host.fittingSize.height, rowHeight, accuracy: 1)
        XCTAssertEqual(field.controlSize, .regular)
        let native = NSSearchField()
        native.controlSize = .regular
        native.placeholderString = "Filter titles"
        let nativeHeight = native.intrinsicContentSize.height
        XCTAssertGreaterThan(nativeHeight, 0)
        XCTAssertLessThanOrEqual(nativeHeight, rowHeight)
        XCTAssertEqual(field.intrinsicContentSize.height, nativeHeight, accuracy: 1)
        let frame = field.convert(field.bounds, to: host)
        XCTAssertEqual(frame.width, 160, accuracy: 1)
        XCTAssertEqual(frame.height, nativeHeight, accuracy: 1)
        XCTAssertEqual(frame.midX, host.bounds.midX, accuracy: 1)
        XCTAssertEqual(frame.midY, host.bounds.midY, accuracy: 1)
        XCTAssertTrue(host.bounds.contains(frame))
        XCTAssertGreaterThanOrEqual(frame.height, field.fittingSize.height - 1)
        XCTAssertFalse(focused)
        XCTAssertTrue(field.sendsSearchStringImmediately)
        XCTAssertFalse(field.sendsWholeSearchString)
        let cell = try XCTUnwrap(field.cell as? NSSearchFieldCell)
        XCTAssertNotNil(cell.searchButtonCell)
        XCTAssertNotNil(cell.cancelButtonCell)
        let delegate = try XCTUnwrap(field.delegate as? LibraryNativeTitleFilterField.Coordinator)
        delegate.controlTextDidBeginEditing(Notification(name: NSControl.textDidBeginEditingNotification, object: field))
        XCTAssertTrue(focused)
        field.stringValue = "blade"
        delegate.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
        XCTAssertEqual(query, "blade")
        field.stringValue = ""
        delegate.searchChanged(field)
        XCTAssertEqual(query, "")
        XCTAssertTrue(focused)
        let editor = NSTextView()
        field.stringValue = "runner"
        delegate.searchChanged(field)
        XCTAssertTrue(delegate.control(field, textView: editor, doCommandBy: #selector(NSResponder.cancelOperation(_:))))
        XCTAssertEqual(query, "")
        XCTAssertTrue(focused)
        XCTAssertTrue(delegate.control(field, textView: editor, doCommandBy: #selector(NSResponder.cancelOperation(_:))))
        XCTAssertFalse(focused)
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
