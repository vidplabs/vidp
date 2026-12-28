// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import GRDB
import VidpLibrary
import SwiftUI
import XCTest
@testable import Vidp

final class LibraryNavigationTests: XCTestCase {
    func testHomeShelfPreviewCapsOnlyOverflowAndKeepsOrder() {
        for count in [0, 1, 5, 9, 10, 11, 100] {
            let all = Array(0..<count)
            let preview = LibraryHomeShelfPreview(all)
            XCTAssertEqual(preview.entries, Array(all.prefix(9)))
            XCTAssertEqual(preview.showsSeeAll, count > 9)
            XCTAssertLessThanOrEqual(preview.entries.count + (preview.showsSeeAll ? 1 : 0), 10)
            XCTAssertEqual(all.count, count, "The destination keeps the full collection")
        }
    }

    @MainActor
    func testHomeSeeAllCardUsesExactPosterFootprintInBothAppearances() throws {
        for scheme in [ColorScheme.light, .dark] {
            let controller = NSHostingController(rootView: LibraryHomeSeeAllCard(sectionTitle: "Movies", action: {})
                .environment(\.colorScheme, scheme))
            let size = controller.sizeThatFits(in: CGSize(width: 1000, height: 1000))
            XCTAssertEqual(size.width, LibraryHomeLayout.posterFootprint.width, accuracy: 1)
            XCTAssertEqual(size.height, LibraryHomeLayout.posterFootprint.height, accuracy: 1)
            controller.view.frame = CGRect(origin: .zero, size: size)
            controller.view.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(controller.view.bitmapImageRepForCachingDisplay(in: controller.view.bounds))
            controller.view.cacheDisplay(in: controller.view.bounds, to: bitmap)
            let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            XCTAssertGreaterThan(data.count, 100)
            if let directory = ProcessInfo.processInfo.environment["VIDP_DESIGN_QA_DIR"] {
                try data.write(to: URL(fileURLWithPath: directory).appendingPathComponent("see-all-\(scheme == .dark ? "dark" : "light").png"))
            }
        }
    }

    func testGenreBrowseIncludesShowMetadataAndSharesMovieSeriesGrouping() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("QA Media")
        let season = folder.appendingPathComponent("QA Show/Season 01")
        try FileManager.default.createDirectory(at: season, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for (index, file) in [
            folder.appendingPathComponent("Aster (2024).mkv"),
            folder.appendingPathComponent("Birch (2025).mkv"),
            season.appendingPathComponent("QA Show S01E01.mkv"),
            season.appendingPathComponent("QA Show S01E02.mkv")
        ].enumerated() {
            try Data(repeating: UInt8(index + 1), count: 1_100_000 + index).write(to: file)
        }
        let database = root.appendingPathComponent("Library.sqlite")
        let store = LibraryFolderStore(databaseURL: database)
        try await store.add(folder)
        _ = try await store.scan()
        let db = try DatabaseQueue(path: database.path)
        try await db.write { connection in
            try connection.execute(sql: "UPDATE item SET genres = ? WHERE title = ?", arguments: ["[\"Drama\",\"Action\"]", "Aster"])
            try connection.execute(sql: "UPDATE item SET genres = ? WHERE title = ?", arguments: ["[\"Comedy\"]", "Birch"])
            try connection.execute(sql: "UPDATE show SET genres = ?", arguments: ["[\"Drama\",\"Science Fiction\"]"])
        }
        let videos = try await store.indexedVideos()
        XCTAssertEqual(videos.count, 4)
        XCTAssertEqual(LibraryV2BrowsePresentation.genreNames(in: []), [])
        XCTAssertEqual(LibraryV2BrowsePresentation.genreNames(in: videos), ["Action", "Comedy", "Drama", "Science Fiction"])
        let drama = videos.filter { LibraryV2BrowsePresentation.matchesGenre("Drama", video: $0) }
        XCTAssertEqual(drama.count, 3)
        let grouped = LibraryPosterEntry.grouped(drama, allVideos: videos)
        XCTAssertEqual(grouped.count, 2, "One movie and one grouped TV show")
        XCTAssertEqual(grouped.filter { $0.video.kind == "movie" }.count, 1)
        XCTAssertEqual(grouped.filter { $0.video.kind == "episode" }.count, 1)
        XCTAssertEqual(videos.filter { LibraryV2BrowsePresentation.matchesGenre("Comedy", video: $0) }.count, 1)
        XCTAssertTrue(videos.filter { LibraryV2BrowsePresentation.matchesGenre(nil, video: $0) }.isEmpty)
    }

    @MainActor
    func testGenreCardsUseSharedPosterFootprintAndWrappingGrid() {
        for scheme in [ColorScheme.light, .dark] {
            let card = NSHostingController(rootView: LibraryNavigationPosterCard(kind: .genre("Science Fiction"), action: {})
                .environment(\.colorScheme, scheme))
            let size = card.sizeThatFits(in: CGSize(width: 1000, height: 1000))
            XCTAssertEqual(size.width, LibraryHomeLayout.posterFootprint.width, accuracy: 1)
            XCTAssertEqual(size.height, LibraryHomeLayout.posterFootprint.height, accuracy: 1)
        }
        func gridHeight(width: CGFloat, count: Int) -> CGFloat {
            let host = NSHostingController(rootView: LibraryPosterGrid {
                ForEach(0..<count, id: \.self) { index in
                    LibraryNavigationPosterCard(kind: .genre("Genre \(index)"), action: {})
                }
            })
            return host.sizeThatFits(in: CGSize(width: width, height: 10_000)).height
        }
        let row = LibraryHomeLayout.posterFootprint.height + LibrarySpacing.cardGap
        XCTAssertEqual(gridHeight(width: 1000, count: 6) - gridHeight(width: 1000, count: 5), row, accuracy: 1)
        XCTAssertEqual(gridHeight(width: 640, count: 4) - gridHeight(width: 640, count: 3), row, accuracy: 1)
    }

    @MainActor
    func testRecentlyAddedPeriodWrapsUsingAvailableWidthWithoutHorizontalShelf() throws {
        func size(width: CGFloat, count: Int) -> CGSize {
            let view = LibraryRecentPeriodGrid(title: "This Week") {
                ForEach(0..<count) { _ in
                    Color.red.frame(width: LibraryHomeLayout.posterFootprint.width,
                                    height: LibraryHomeLayout.posterFootprint.height)
                }
            }
            .environment(\.libraryContentInset, 40)
            let host = NSHostingController(rootView: view)
            return host.sizeThatFits(in: CGSize(width: width, height: 10_000))
        }
        // Five posters fit at 1000 points, three at 640. The same 11
        // entries must expand vertically rather than create a horizontal row.
        let wideOne = size(width: 1000, count: 5)
        let wideTwo = size(width: 1000, count: 10)
        let wideThree = size(width: 1000, count: 11)
        let narrow = size(width: 640, count: 11)
        let row = LibraryHomeLayout.posterFootprint.height + LibrarySpacing.cardGap
        XCTAssertEqual(wideTwo.height - wideOne.height, row, accuracy: 1)
        XCTAssertEqual(wideThree.height - wideTwo.height, row, accuracy: 1)
        XCTAssertEqual(narrow.height - wideThree.height, row, accuracy: 1)
    }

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

    @MainActor
    func testNativeShelfViewportOwnsHorizontalGesturesAtBothEdges() async throws {
        let view = ScrollView(.vertical) {
            VStack(spacing: 20) {
                Text("Page area").frame(maxWidth: .infinity).frame(height: 90)
                LibraryCardShelf(title: "Home Shelf", heading: .headline) {
                    ForEach(0..<12) { _ in Color.red.frame(width: 168, height: 120) }
                }
                LibraryCardShelf(title: "Short Season", heading: .headline) {
                    Color.blue.frame(width: 120, height: 60)
                }
                Color.clear.frame(height: 550)
            }
        }
        .background { LibrarySwipeNavigation(canGoBack: true, canGoForward: true) { _ in } }
        let host = NSHostingView(rootView: view.frame(width: 600, height: 500))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 500),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(100))
        host.layoutSubtreeIfNeeded()
        func descendants<T: NSView>(_ view: NSView, type: T.Type) -> [T] {
            (view as? T).map { [$0] } ?? view.subviews.flatMap { descendants($0, type: type) }
        }
        let router = try XCTUnwrap(descendants(host, type: LibrarySwipeNavigation.Anchor.self).first)
        let markers = descendants(host, type: LibraryShelfSwipeRegion.Marker.self)
        XCTAssertEqual(markers.count, 2)
        let long = try XCTUnwrap(markers.max { $0.bounds.height < $1.bounds.height })
        let short = try XCTUnwrap(markers.min { $0.bounds.height < $1.bounds.height })
        XCTAssertGreaterThan(long.visibleRect.width, 550)
        XCTAssertGreaterThan(short.visibleRect.width, 550, "Short rows also own gestures anywhere in their viewport")
        let longRect = long.bounds.intersection(long.visibleRect)
        let shortRect = short.bounds.intersection(short.visibleRect)
        let left = long.convert(NSPoint(x: longRect.minX + 2, y: longRect.midY), to: nil)
        let right = long.convert(NSPoint(x: longRect.maxX - 2, y: longRect.midY), to: nil)
        let shortPoint = short.convert(NSPoint(x: shortRect.midX, y: shortRect.midY), to: nil)
        let outside = try XCTUnwrap(stride(from: 5.0, to: 500.0, by: 5.0).map { y in
            router.convert(NSPoint(x: router.bounds.midX, y: y), to: nil)
        }.first { !LibraryShelfSwipeRegion.contains($0, in: host) })
        // Modern SwiftUI can host the shelf without any overflowing AppKit
        // NSScrollView, which made the old document-width/ancestor test miss it.
        let nativeScrollViews = descendants(host, type: NSScrollView.self)
        print("Native shelf viewport", longRect.size, "short", shortRect.size,
              "AppKit scroll views", nativeScrollViews.count)
        XCTAssertFalse(LibraryShelfSwipeRegion.contains(outside, in: host))
        for point in [left, right, shortPoint] {
            XCTAssertTrue(LibraryShelfSwipeRegion.contains(point, in: host))
            for delta: CGFloat in [-1, 1] {
                // Previously this branch navigated with no shelf check at all.
                XCTAssertNil(router.routeNativeSwipe(at: point, x: delta, y: 0))
                XCTAssertNil(router.routeScroll(at: point, phase: .mayBegin, x: 0, y: 0))
                XCTAssertNil(router.routeScroll(at: point, phase: .began, x: delta * 40, y: 0))
                XCTAssertNil(router.routeScroll(at: outside, phase: .changed, x: delta * 100, y: 1))
                XCTAssertNil(router.routeNativeSwipe(at: outside, x: delta, y: 0), "Pointer movement does not transfer ownership")
                XCTAssertNil(router.routeScroll(at: outside, phase: .ended, x: 0, y: 0))
                XCTAssertNil(router.routeScroll(at: outside, phase: [], momentumPhase: .began, x: 150, y: 0))
                XCTAssertNil(router.routeNativeSwipe(at: outside, x: delta, y: 0))
                XCTAssertNil(router.routeScroll(at: outside, phase: [], momentumPhase: .ended, x: 0, y: 0))
            }
        }
        XCTAssertEqual(router.routeNativeSwipe(at: outside, x: -1, y: 0), .back)
        XCTAssertEqual(router.routeNativeSwipe(at: outside, x: 1, y: 0), .forward)
        for delta: CGFloat in [-1, 1] {
            XCTAssertNil(router.routeScroll(at: outside, phase: .began, x: 20 * delta, y: 0))
            XCTAssertNil(router.routeScroll(at: left, phase: .changed, x: 80 * delta, y: 0))
            XCTAssertEqual(router.routeScroll(at: right, phase: .ended, x: 0, y: 0), delta > 0 ? .back : .forward)
        }
        XCTAssertNil(router.routeScroll(at: outside, phase: .began, x: 8, y: 50))
        XCTAssertNil(router.routeScroll(at: outside, phase: .ended, x: 8, y: 100), "Vertical scrolling never navigates")
        XCTAssertNil(router.routeScroll(at: outside, phase: .began, x: 90, y: 0))
        XCTAssertNil(router.routeScroll(at: outside, phase: .cancelled, x: 90, y: 0))
    }

    func testTitleFilterIsOnlyAvailableOnApprovedBrowseDestinations() {
        for section: LibraryDestination in [.movies, .tvShows, .otherVideos, .recentlyAdded, .needsReview, .folder(1)] {
            XCTAssertTrue(section.supportsTitleFilter)
        }
        for section: LibraryDestination in [.home, .search, .genres, .settings] {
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

    func testHomeShelfLinksParticipateInHistoryWithoutChangingSidebarRules() {
        for destination in [LibraryDestination.recentlyAdded, .movies, .tvShows, .otherVideos] {
            var navigation = LibraryNavigation()
            navigation.openHomeSection(destination)
            XCTAssertEqual(navigation.destination, destination)
            XCTAssertTrue(navigation.canGoBack)
            navigation.openDetail(.video(7))
            navigation.goBack()
            XCTAssertEqual(navigation.destination, destination)
            XCTAssertNil(navigation.detail)
            navigation.goBack()
            XCTAssertEqual(navigation.destination, .home)
            XCTAssertFalse(navigation.canGoBack)
            XCTAssertTrue(navigation.canGoForward)
            navigation.goForward()
            XCTAssertEqual(navigation.destination, destination)
            XCTAssertNil(navigation.detail)
            navigation.goForward()
            XCTAssertEqual(navigation.detail, .video(7))
            navigation.select(.settings)
            XCTAssertFalse(navigation.canGoBack)
            XCTAssertFalse(navigation.canGoForward)
        }
    }

    func testOpeningAnotherHomeShelfAfterBackDiscardsForwardHistory() {
        var navigation = LibraryNavigation()
        navigation.openHomeSection(.movies)
        navigation.goBack()
        navigation.openHomeSection(.tvShows)
        XCTAssertFalse(navigation.canGoForward)
        navigation.goBack()
        XCTAssertEqual(navigation.destination, .home)
        navigation.resetToHome()
        XCTAssertFalse(navigation.canGoForward)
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
    func testNoFoldersPresentationSharesLayoutContractAcrossLibraryTabs() throws {
        let destinations: [LibraryDestination] = [.home, .search, .recentlyAdded, .movies, .tvShows, .otherVideos, .genres, .needsReview]
        let values = try destinations.map { try XCTUnwrap(LibraryNoFoldersPresentation.forDestination($0, hasFolders: false)) }
        XCTAssertEqual(values.first?.title, "Your Library Is Empty")
        XCTAssertEqual(values.first?.guidance, "Add a folder of local movies or shows to start watching.")
        XCTAssertEqual(Set(values.map(\.title)).count, destinations.count)
        XCTAssertTrue(values.allSatisfy { !$0.symbol.isEmpty && $0.guidance.hasPrefix("Add a folder") })
        for destination in destinations + [.folder(5), .settings] {
            XCTAssertNil(LibraryNoFoldersPresentation.forDestination(destination, hasFolders: true), "A registered empty or offline folder must use normal browse presentation")
        }
        XCTAssertNil(LibraryNoFoldersPresentation.forDestination(.settings, hasFolders: false))
    }

    func testLastFolderRemovalClearsStaleDetailsAndHistoryButKeepsTab() {
        var navigation = LibraryNavigation()
        navigation.select(.movies)
        navigation.openDetail(.video(1))
        navigation.openDetail(.video(2))
        navigation.goBack()
        XCTAssertTrue(navigation.canGoBack)
        XCTAssertTrue(navigation.canGoForward)
        navigation.reconcile(folders: [], needsReviewCount: 0)
        XCTAssertEqual(navigation.destination, .movies)
        XCTAssertNil(navigation.detail)
        XCTAssertFalse(navigation.canGoBack)
        XCTAssertFalse(navigation.canGoForward)
    }

    func testSettingsIsTopLevelFooterDestinationAndClearsDetailHistory() {
        var navigation = LibraryNavigation()
        navigation.select(.movies)
        navigation.openDetail(.video(1))
        navigation.openDetail(.video(2))
        navigation.goBack()
        XCTAssertTrue(navigation.canGoForward)
        navigation.select(.settings)
        XCTAssertEqual(navigation.destination, .settings)
        XCTAssertNil(navigation.detail)
        XCTAssertFalse(navigation.canGoBack)
        XCTAssertFalse(navigation.canGoForward)
        XCTAssertFalse(LibraryDestination.settings.supportsTitleFilter)
        XCTAssertFalse(LibraryDestination.librarySections(needsReviewCount: 1).contains(.settings))
        navigation.openDetail(.video(3))
        XCTAssertNil(navigation.detail)
        navigation.reconcile(folders: [], needsReviewCount: 0)
        XCTAssertEqual(navigation.destination, .settings)
        navigation.select(.home)
        XCTAssertEqual(navigation.destination, .home)
        XCTAssertFalse(navigation.canGoBack)
    }

}
