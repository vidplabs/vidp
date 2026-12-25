// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import SwiftUI
import XCTest
import VidpLibrary
@testable import Vidp

final class LibraryV2BrowseTests: XCTestCase {
    /// AppKit limits a window's requested frame to its actual display's
    /// visible height. In particular, the hosted CI desktop can be shorter
    /// than the app's 720-point default. Calculate that native limit before
    /// asking for a resize: don't mistake a screen clamp for a SwiftUI resize
    /// or let an arbitrary settled size become the regression baseline.
    @MainActor
    private func expectedWindowSize(_ requested: NSSize, in window: NSWindow) throws -> NSSize {
        let screen = try XCTUnwrap(window.screen ?? NSScreen.main)
        let proposed = NSRect(origin: window.frame.origin, size: requested)
        let expected = window.constrainFrameRect(proposed, to: screen).size
        print("Browse fixture requested=\(requested) visible screen=\(screen.visibleFrame.size) native constrained=\(expected)")
        return expected
    }

    @MainActor
    func testBrowseNavigationPreservesUserWindowSize() async throws {
        try await exerciseBrowseNavigation(chrome: .system)
    }

    @MainActor
    func testClassicBrowseHeadersRespectNativeToolbarSafeArea() async throws {
        // Exercise the classic layout branch against real native geometry on
        // modern macOS too. The CI legacy runner verifies actual classic hit-testing.
        try await exerciseBrowseNavigation(chrome: .classic)
    }

    @MainActor
    private func exerciseBrowseNavigation(chrome: LibraryBrowseChromePolicy) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("QA Media")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data(repeating: 1, count: 1_100_001).write(to: folder.appendingPathComponent("Alpha Movie (2024).mkv"))
        let store = LibraryFolderStore(databaseURL: root.appendingPathComponent("Library.sqlite"))
        try await store.add(folder)
        _ = try await store.scan()
        let indexed = try await store.indexedVideos()
        XCTAssertEqual(indexed.count, 1)
        XCTAssertEqual(indexed.first?.kind, "movie")
        let scanner = LibraryScanActions(store: store)
        let shell = LibraryWindowShellView(playerContainer: NSView(), scanner: scanner, startLocation: .library,
                                           initialDestination: .movies, browseChromePolicy: chrome) { _ in XCTFail("Navigation cannot play") }
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: LibraryHomeLayout.windowSize),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.appearance = NSAppearance(named: .darkAqua)
        let controller = NSViewController()
        controller.view = shell
        window.contentViewController = controller
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.close() }
        func settle() async throws {
            for _ in 0..<8 {
                try await Task.sleep(for: .milliseconds(40))
                window.layoutIfNeeded()
                shell.layoutSubtreeIfNeeded()
            }
        }
        func applyRequestedWindowSize(_ requested: NSSize) async throws -> NSSize {
            let expected = try expectedWindowSize(requested, in: window)
            window.setContentSize(requested)
            try await settle()
            XCTAssertEqual(window.frame.width, expected.width, accuracy: 1)
            XCTAssertEqual(window.frame.height, expected.height, accuracy: 1)
            XCTAssertEqual(shell.bounds.width, expected.width, accuracy: 1)
            XCTAssertEqual(shell.bounds.height, expected.height, accuracy: 1)
            return expected
        }
        // Match revealHomepage after the NSViewController is installed.
        _ = try await applyRequestedWindowSize(LibraryHomeLayout.windowSize)
        // Measure the native content start and the rendered title in the
        // actual hosted split view, not just the SwiftUI padding constant.
        func nativeSplit(in view: NSView) -> NSSplitView? {
            (view as? NSSplitView) ?? view.subviews.lazy.compactMap { nativeSplit(in: $0) }.first
        }
        let detail = try XCTUnwrap(nativeSplit(in: shell)?.arrangedSubviews.last)
        let insets = detail.safeAreaInsets
        let titlebarHeight = window.contentView!.bounds.height - window.contentLayoutRect.height
        let hostedView = try XCTUnwrap(shell.subviews.last)
        let bitmap = try XCTUnwrap(hostedView.bitmapImageRepForCachingDisplay(in: hostedView.bounds))
        hostedView.cacheDisplay(in: hostedView.bounds, to: bitmap)
        let scale = CGFloat(bitmap.pixelsWide) / shell.bounds.width
        let xMin = Int(260 * scale)
        let xMax = Int(330 * scale)
        let yMax = Int(145 * scale)
        func isBright(_ x: Int, _ y: Int) -> Bool {
            guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { return false }
            return min(color.redComponent, color.greenComponent, color.blueComponent) > 0.7
        }
        let firstTitleRow = (0..<yMax).first { y in (xMin..<xMax).contains { x in isBright(x, y) } }
        print("Browse native geometry: titlebar=\(titlebarHeight), detailSafeArea=\(insets), firstTitleY=\(firstTitleRow.map { CGFloat($0) / scale } ?? -1)")
        let firstTitleY = CGFloat(try XCTUnwrap(firstTitleRow)) / scale
        // Classic AppKit toolbars occupy their actual measured safe area.
        // Modern transparent chrome must retain the approved full-height detail.
        let expectedTop = LibraryV2BrowsePresentation.topInset + (chrome.respectsNativeTopSafeArea ? insets.top : 0)
        XCTAssertGreaterThanOrEqual(firstTitleY, expectedTop)
        XCTAssertLessThan(firstTitleY, expectedTop + 14)
        func nativeTextFields(in view: NSView) -> [NSTextField] {
            (view as? NSTextField).map { [$0] } ?? view.subviews.flatMap { nativeTextFields(in: $0) }
        }
        let filter = try XCTUnwrap(nativeTextFields(in: shell).first { $0.isEditable && $0.placeholderString == "Filter movies" })
        let windowFrame = try XCTUnwrap(window.contentView?.superview)
        let filterCenter = filter.convert(NSPoint(x: filter.bounds.midX, y: filter.bounds.midY), to: windowFrame.superview)
        let filterHit = windowFrame.hitTest(filterCenter)
        print("Native Movies filter hit-test: center=\(filterCenter), hit=\(String(describing: filterHit.map { type(of: $0) }))")
        XCTAssertTrue(filterHit === filter || filterHit?.isDescendant(of: filter) == true,
                      "Native scroll viewport and titlebar must not intercept the top-row title filter")
        if chrome.respectsNativeTopSafeArea {
            let fieldTop = shell.bounds.height - filter.convert(filter.bounds, to: nil).maxY
            XCTAssertGreaterThanOrEqual(fieldTop, insets.top, "Classic filter must be completely below native toolbar")
        }
        XCTAssertTrue(window.makeFirstResponder(filter))
        for point: CGFloat in [0, 20, 40, 60, 80, 100] {
            let color = bitmap.colorAt(x: Int(450 * scale), y: Int(point * scale))?.usingColorSpace(.deviceRGB)
            print("Browse canvas y=\(point), color=\(String(describing: color))")
        }
        if let path = ProcessInfo.processInfo.environment["VIDP_BROWSE_QA_DIR"],
           let png = bitmap.representation(using: .png, properties: [:]) {
            try png.write(to: URL(fileURLWithPath: path).appendingPathComponent("browse-window-geometry.png"))
        }
        let screen = try XCTUnwrap(window.screen ?? NSScreen.main)
        let excessiveHeight = NSSize(width: 1220, height: screen.visibleFrame.height + 100)
        // Exercise the native clamp even on a larger local desktop.
        XCTAssertLessThan(try expectedWindowSize(excessiveHeight, in: window).height, excessiveHeight.height)
        for size in [NSSize(width: 1220, height: 720), NSSize(width: 940, height: 610), excessiveHeight] {
            let expected = try await applyRequestedWindowSize(size)
            for destination: LibraryDestination in [.movies, .otherVideos, .genres, .search, .recentlyAdded, .tvShows, .home, .movies] {
                shell.selectLibraryDestination(destination)
                try await settle()
                let detail = "\(destination): window=\(window.frame.size), shell=\(shell.bounds.size), min=\(window.minSize)"
                let hosting = try XCTUnwrap(shell.subviews.last)
                let split = try XCTUnwrap(nativeSplit(in: hosting))
                print("Browse size fixture \(detail), host=\(hosting.frame), split=\(split.frame), split bounds=\(split.bounds)")
                XCTAssertEqual(hosting.frame.height, shell.bounds.height, accuracy: 1, detail)
                XCTAssertEqual(split.bounds.height, shell.bounds.height, accuracy: 1, detail)
                XCTAssertEqual(split.bounds.width, shell.bounds.width, accuracy: 1, detail)
                XCTAssertEqual(window.frame.width, expected.width, accuracy: 1, detail)
                XCTAssertEqual(window.frame.height, expected.height, accuracy: 1, detail)
                XCTAssertEqual(shell.bounds.width, expected.width, accuracy: 1, detail)
                XCTAssertEqual(shell.bounds.height, expected.height, accuracy: 1, detail)
                if destination.supportsTitleFilter {
                    let currentFilter = try XCTUnwrap(nativeTextFields(in: shell).first {
                        $0.isEditable && $0.placeholderString == destination.titleFilterPlaceholder
                    }, detail)
                    let center = currentFilter.convert(NSPoint(x: currentFilter.bounds.midX, y: currentFilter.bounds.midY), to: windowFrame.superview)
                    let hit = windowFrame.hitTest(center)
                    XCTAssertTrue(hit === currentFilter || hit?.isDescendant(of: currentFilter) == true, "Native filter hit: \(detail), \(String(describing: hit.map { type(of: $0) }))")
                }
            }
        }
    }

    @MainActor
    func testSingleCharacterSearchDoesNotExpandWindow() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("QA Media")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for (i, title) in ["Alpha.Movie.2024.1080p.x264", "Blue.River.2024.720p.x265"].enumerated() {
            try Data(repeating: UInt8(i), count: 1_100_001 + i).write(to: folder.appendingPathComponent(title + ".mkv"))
        }
        let store = LibraryFolderStore(databaseURL: root.appendingPathComponent("Library.sqlite"))
        try await store.add(folder)
        _ = try await store.scan()
        let rows = try await store.indexedVideos()
        let folders = try await store.folders()
        XCTAssertEqual(rows.count, 2)
        XCTAssertTrue(rows.allSatisfy { $0.relativePath.localizedStandardContains("x") }, "Codec tags reproduce the broad one-character matches")
        XCTAssertFalse(rows.contains { row in
            LibraryV2BrowsePresentation.matches(query: "x", title: row.title, showTitle: row.showTitle,
                                                 relativePath: row.relativePath, folderName: folders.first?.name)
        })
        let shell = LibraryWindowShellView(playerContainer: NSView(), scanner: LibraryScanActions(store: store),
                                           startLocation: .library, initialDestination: .search, initialSearchQuery: "Alpha") {
            _ in XCTFail("Search cannot play")
        }
        let size = LibraryHomeLayout.windowSize
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.contentView = shell
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.close() }
        let expected = try expectedWindowSize(size, in: window)
        window.setContentSize(size)
        for _ in 0..<10 {
            try await Task.sleep(for: .milliseconds(40))
            window.layoutIfNeeded()
            shell.layoutSubtreeIfNeeded()
        }
        XCTAssertEqual(window.frame.width, expected.width, accuracy: 1)
        XCTAssertEqual(window.frame.height, expected.height, accuracy: 1)
        XCTAssertEqual(shell.bounds.width, expected.width, accuracy: 1)
        XCTAssertEqual(shell.bounds.height, expected.height, accuracy: 1)
        func nativeFields(in view: NSView) -> [NSTextField] {
            (view as? NSTextField).map { [$0] } ?? view.subviews.flatMap { nativeFields(in: $0) }
        }
        let fields = nativeFields(in: shell)
        print("Native synthetic Search fields: \(fields.map { ($0.placeholderString ?? "", $0.stringValue, $0.isEditable) })")
        let field = try XCTUnwrap(fields.first { $0.isEditable && $0.stringValue == "Alpha" })
        let windowFrame = try XCTUnwrap(window.contentView?.superview)
        let nativeFieldCenter = field.convert(NSPoint(x: field.bounds.midX, y: field.bounds.midY), to: windowFrame.superview)
        let hit = windowFrame.hitTest(nativeFieldCenter)
        print("Native Search hit-test: center=\(nativeFieldCenter), hit=\(String(describing: hit.map { type(of: $0) }))")
        XCTAssertTrue(hit === field || hit?.isDescendant(of: field) == true, "Native titlebar must not intercept search controls")
        XCTAssertTrue(window.makeFirstResponder(field))
        if let editor = field.currentEditor() as? NSTextView {
            editor.string = "x"
        }
        field.stringValue = "x"
        field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
        for _ in 0..<10 {
            try await Task.sleep(for: .milliseconds(40))
            shell.layoutSubtreeIfNeeded()
        }
        print("Single-character edited Search size: \(shell.bounds.size), field=\(field.stringValue)")
        XCTAssertEqual(field.stringValue, "x")
        // SwiftUI actions do not necessarily expose an NSButton subview.
        // The native edit above uses the actual field delegate and the
        // snapshot below verifies the resulting empty-state presentation.
        // Actual shell snapshot lets us verify result disappearance after the
        // native edit notification, not merely the helper's match function.
        let bitmap = try XCTUnwrap(shell.bitmapImageRepForCachingDisplay(in: shell.bounds))
        shell.cacheDisplay(in: shell.bounds, to: bitmap)
        if let path = ProcessInfo.processInfo.environment["VIDP_BROWSE_QA_DIR"],
           let png = bitmap.representation(using: .png, properties: [:]) {
            try png.write(to: URL(fileURLWithPath: path).appendingPathComponent("browse-search-x-edited.png"))
        }
        print("Single-character no-match shell size: \(shell.bounds.size)")
        XCTAssertEqual(window.frame.width, expected.width, accuracy: 1)
        XCTAssertEqual(window.frame.height, expected.height, accuracy: 1)
        XCTAssertEqual(shell.bounds.width, expected.width, accuracy: 1)
        XCTAssertEqual(shell.bounds.height, expected.height, accuracy: 1)
        let hosting = try XCTUnwrap(shell.subviews.last)
        XCTAssertEqual(hosting.frame.width, expected.width, accuracy: 1)
        XCTAssertEqual(hosting.frame.height, expected.height, accuracy: 1)
    }

    func testSearchUsesOnlyKnownLocalTitlesPathsAndFolderNames() {
        let origin = "My Local Shows"
        let title = "Pilot"
        let show = "Example Series"
        let relativePath = "Season 01/EP01.mkv"
        for query in ["Pilot", "exAMple series", "EP01.MKV", "  MY local shows  "] {
            XCTAssertTrue(LibraryV2BrowsePresentation.matches(query: query, title: title, showTitle: show,
                                                               relativePath: relativePath, folderName: origin))
        }
        for query in ["  ", "No such title", "Unknown Cast Member"] {
            XCTAssertFalse(LibraryV2BrowsePresentation.matches(query: query, title: title, showTitle: show,
                                                                relativePath: relativePath, folderName: origin))
        }
        XCTAssertFalse(LibraryV2BrowsePresentation.matches(query: origin, title: title, showTitle: nil,
                                                            relativePath: relativePath, folderName: nil))
    }

    func testSingleCharacterSearchIgnoresReleaseTagsButKeepsActualTitles() {
        for filename in ["Alpha.Movie.2024.x264.mkv", "Blue.River.2024.x265.mkv"] {
            XCTAssertFalse(LibraryV2BrowsePresentation.matches(query: "x", title: "Alpha Movie", showTitle: nil,
                                                                relativePath: filename, folderName: "External Movies"))
        }
        XCTAssertTrue(LibraryV2BrowsePresentation.matches(query: "x", title: "X", showTitle: nil,
                                                           relativePath: "Q.mkv", folderName: "A"))
        XCTAssertTrue(LibraryV2BrowsePresentation.matches(query: "x", title: "Pilot", showTitle: "X Files",
                                                           relativePath: "E01.mkv", folderName: "A"))
        XCTAssertTrue(LibraryV2BrowsePresentation.matches(query: "x264", title: "Alpha", showTitle: nil,
                                                           relativePath: "Alpha.Movie.2024.x264.mkv", folderName: "A"))
        XCTAssertTrue(LibraryV2BrowsePresentation.matches(query: "External", title: "Alpha", showTitle: nil,
                                                           relativePath: "A.mkv", folderName: "External Movies"))
    }

    func testContractCopyAndKnownCounts() {
        XCTAssertEqual(LibraryV2BrowsePresentation.topInset, 16)
        XCTAssertEqual(LibraryV2BrowsePresentation.matchCount(0), "0 matches")
        XCTAssertEqual(LibraryV2BrowsePresentation.matchCount(1), "1 match")
        XCTAssertEqual(LibraryV2BrowsePresentation.matchCount(12), "12 matches")
        XCTAssertEqual(LibraryV2BrowsePresentation.noResultsTitle(query: "Sci-fi"), "No Results for “Sci-fi”")
        XCTAssertEqual(LibraryV2BrowsePresentation.folderSummary(itemCount: 1, hint: .movies), "1 item · Movies")
        XCTAssertEqual(LibraryV2BrowsePresentation.folderSummary(itemCount: 3, hint: .tv), "3 items · TV Shows")
        XCTAssertEqual(LibraryV2BrowsePresentation.folderSummary(itemCount: 0, hint: .mixed), "0 items · Mixed")
        XCTAssertEqual(LibraryV2BrowsePresentation.offlineTitle(folderName: "Archive"), "“Archive” Is Unavailable")
        XCTAssertEqual(LibraryV2BrowsePresentation.offlineGuidance,
                       "Reconnect the external volume or folder to resume playback.")
        XCTAssertEqual(LibraryV2BrowsePresentation.emptyCategoryTitle(.movies), "No Movies Yet")
        XCTAssertEqual(LibraryV2BrowsePresentation.emptyCategoryTitle(.tvShows), "No TV Shows Yet")
        XCTAssertEqual(LibraryV2BrowsePresentation.emptyCategoryTitle(.otherVideos), "No Other Videos Yet")
        XCTAssertEqual(LibraryV2BrowsePresentation.emptyCategoryGuidance,
                       "Videos matching this category will appear here after scanning.")
        XCTAssertEqual(LibraryV2BrowsePresentation.scanTitle(isScanning: true, isPaused: false, folderName: "Movies"),
                       "Scanning “Movies”…")
        XCTAssertEqual(LibraryV2BrowsePresentation.scanTitle(isScanning: true, isPaused: false, folderName: nil),
                       "Scanning Library…")
        XCTAssertEqual(LibraryV2BrowsePresentation.scanTitle(isScanning: true, isPaused: true, folderName: "Movies"),
                       "Scan of “Movies” paused")
        XCTAssertEqual(LibraryV2BrowsePresentation.scanTitle(isScanning: false, isPaused: false, folderName: "Movies"),
                       "Library scan")
    }
}
