// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import SwiftUI
import XCTest
import VidpLibrary
@testable import Vidp

final class LibraryV2BrowseTests: XCTestCase {
    @MainActor
    func testFirstFolderStateHidesBrowseControlsAndRestoresThemAfterRegistration() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("Empty QA Folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryFolderStore(databaseURL: root.appendingPathComponent("Library.sqlite"))
        let scanner = LibraryScanActions(store: store)
        let shell = LibraryWindowShellView(playerContainer: NSView(), scanner: scanner, startLocation: .library) { _ in XCTFail("Empty state cannot play") }
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: LibraryHomeLayout.windowSize),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = shell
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
        func fields(_ view: NSView) -> [NSTextField] {
            (view as? NSTextField).map { [$0] } ?? view.subviews.flatMap { fields($0) }
        }
        func browseFields() -> [NSTextField] { fields(shell).filter(\.isEditable) }
        let tabs: [LibraryDestination] = [.home, .search, .recentlyAdded, .movies, .tvShows, .otherVideos, .genres]
        for destination in tabs {
            shell.selectLibraryDestination(destination)
            try await settle()
            XCTAssertTrue(browseFields().isEmpty, "No browse fields before adding a folder: \(destination)")
            if let path = ProcessInfo.processInfo.environment["VIDP_BROWSE_QA_DIR"] {
                let bitmap = try XCTUnwrap(shell.bitmapImageRepForCachingDisplay(in: shell.bounds))
                shell.cacheDisplay(in: shell.bounds, to: bitmap)
                try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path).appendingPathComponent("no-folders-\(destination).png"))
            }
        }
        shell.selectLibraryDestination(.recentlyAdded)
        try await settle()
        try await store.add(folder)
        scanner.scan()
        for _ in 0..<40 {
            try await settle()
            if !browseFields().isEmpty { break }
        }
        XCTAssertTrue(browseFields().contains { $0.placeholderString == LibraryDestination.recentlyAdded.titleFilterPlaceholder }, "An added but empty folder restores Recently Added's normal header")
        let registered = try await store.folders()
        let folderID = try XCTUnwrap(registered.first?.id)
        try await scanner.removeFolder(folderID)
        for _ in 0..<40 {
            try await settle()
            if browseFields().isEmpty { break }
        }
        XCTAssertTrue(browseFields().isEmpty, "Removing the last folder hides the normal browse header again")
    }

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
    func testSearchScrollSurvivesSameQueryWatchedRefresh() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("QA Movies")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for index in 1...36 {
            try Data(repeating: UInt8(index), count: 1_100_000 + index)
                .write(to: folder.appendingPathComponent("QA Film \(index) (2024).mkv"))
        }
        let store = LibraryFolderStore(databaseURL: root.appendingPathComponent("Library.sqlite"))
        try await store.add(folder)
        _ = try await store.scan()
        let indexed = try await store.indexedVideos()
        XCTAssertEqual(indexed.count, 36)
        let scanner = LibraryScanActions(store: store)
        let shell = LibraryWindowShellView(playerContainer: NSView(), scanner: scanner,
            startLocation: .library, initialDestination: .search, initialSearchQuery: "QA Film") { _ in
                XCTFail("Search fixture cannot play")
            }
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: LibraryHomeLayout.windowSize),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = shell
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.close() }

        func resultScroll(in view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView, scroll.bounds.width > 350,
               let document = scroll.documentView, document.bounds.height > scroll.contentView.bounds.height + 300 {
                return scroll
            }
            return view.subviews.lazy.compactMap { resultScroll(in: $0) }.first
        }
        func settle() async throws {
            try await Task.sleep(for: .milliseconds(40))
            window.layoutIfNeeded()
            shell.layoutSubtreeIfNeeded()
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while resultScroll(in: shell) == nil && ContinuousClock.now < deadline { try await settle() }
        let initial = try XCTUnwrap(resultScroll(in: shell))
        for _ in 0..<4 { try await settle() }
        let document = try XCTUnwrap(initial.documentView)
        let clip = initial.contentView
        let origin = clip.bounds.origin
        clip.scroll(to: CGPoint(x: origin.x, y: origin.y + (document.isFlipped ? 400 : -400)))
        initial.reflectScrolledClipView(clip)
        for _ in 0..<4 { try await settle() }
        let scrolledY = clip.bounds.minY
        XCTAssertGreaterThan(abs(scrolledY - origin.y), 150)
        try await store.setWatched([indexed[20].id], watched: true)
        scanner.publishLibraryItemChange()
        for _ in 0..<20 { try await settle() }
        let refreshed = try XCTUnwrap(resultScroll(in: shell))
        XCTAssertTrue(refreshed === initial, "Same-query refresh must keep the native result scroller mounted")
        XCTAssertEqual(refreshed.contentView.bounds.minY, scrolledY, accuracy: 2, "Watched refresh must preserve the visible scroll position")

        let suiteName = "Vidp.SearchScroll." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let session = LibraryPlaybackSession(defaults: defaults, databaseURL: root.appendingPathComponent("Library.sqlite"))
        let priorPlaybackRevision = scanner.playbackRevision
        scanner.reloadAfterPlayback(using: session)
        let playbackDeadline = ContinuousClock.now + .seconds(5)
        while scanner.playbackRevision == priorPlaybackRevision && ContinuousClock.now < playbackDeadline { try await settle() }
        XCTAssertGreaterThan(scanner.playbackRevision, priorPlaybackRevision)
        for _ in 0..<20 { try await settle() }
        let afterPlayback = try XCTUnwrap(resultScroll(in: shell))
        XCTAssertTrue(afterPlayback === initial, "Playback-only refresh must also keep the result scroller mounted")
        XCTAssertEqual(afterPlayback.contentView.bounds.minY, scrolledY, accuracy: 2)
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

    @MainActor
    func testPinnedSearchAndTitleFilterRetainEditorThroughNativeKeystrokes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("QA Media")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for i in 1...12 {
            try Data(repeating: UInt8(i), count: 1_100_000 + i).write(to: folder.appendingPathComponent("Alpha Film \(i) (2024).mkv"))
        }
        let store = LibraryFolderStore(databaseURL: root.appendingPathComponent("Library.sqlite"))
        try await store.add(folder); _ = try await store.scan()
        let scanner = LibraryScanActions(store: store)
        let registered = try await store.folders()
        let folderID = try XCTUnwrap(registered.first?.id)
        func fields(_ view: NSView) -> [NSTextField] {
            (view as? NSTextField).map { [$0] } ?? view.subviews.flatMap { fields($0) }
        }
        for chrome: LibraryBrowseChromePolicy in [.system, .classic] {
            for destination: LibraryDestination in [.search, .movies, .tvShows, .otherVideos, .folder(folderID), .recentlyAdded] {
                let shell = LibraryWindowShellView(playerContainer: NSView(), scanner: scanner,
                    initialDestination: destination, browseChromePolicy: chrome) { _ in XCTFail("Typing cannot play") }
                let window = NSWindow(contentRect: NSRect(origin: .zero, size: LibraryHomeLayout.windowSize),
                    styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false; window.titleVisibility = .hidden; window.titlebarAppearsTransparent = true
                window.contentView = shell; window.setContentSize(LibraryHomeLayout.windowSize)
                window.alphaValue = 0; window.orderBack(nil)
                defer { window.close() }
                func settle() async throws { for _ in 0..<5 { shell.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(30)) } }
                try await settle()
                let placeholder = destination == .search ? "Search titles, folders, and filenames" : destination.titleFilterPlaceholder
                func currentField() throws -> NSTextField { try XCTUnwrap(fields(shell).first { $0.isEditable && $0.placeholderString == placeholder }) }
                let field = try currentField()
                if destination == .recentlyAdded {
                    XCTAssertNil(field.enclosingScrollView, "The Recently Added title filter belongs to the pinned header, not a period grid")
                }
                let chromeView = try XCTUnwrap(window.contentView?.superview)
                let center = field.convert(NSPoint(x: field.bounds.midX, y: field.bounds.midY), to: chromeView.superview)
                XCTAssertTrue(chromeView.hitTest(center) === field || chromeView.hitTest(center)?.isDescendant(of: field) == true)
                XCTAssertTrue(window.makeFirstResponder(field))
                let startingEditor = try XCTUnwrap(field.currentEditor() as? NSTextView)
                func sendKey(_ key: String, _ code: UInt16) throws {
                    let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                        windowNumber: window.windowNumber, context: nil, characters: key, charactersIgnoringModifiers: key,
                        isARepeat: false, keyCode: code))
                    window.sendEvent(event)
                }
                for (key, code, expected) in [("a", UInt16(0), "a"), ("l", 37, "al"), ("p", 35, "alp"),
                                              ("x", 7, "alpx"), ("\u{7f}", 51, "alp"), ("\u{7f}", 51, "al"),
                                              ("\u{7f}", 51, "a"), ("\u{7f}", 51, ""), ("a", 0, "a")] {
                    try sendKey(key, code)
                    try await settle()
                    let current = try currentField()
                    let editor = current.currentEditor() as? NSTextView
                    print("Header edit \(destination): expected \(expected), value \(current.stringValue), editing \(editor != nil)")
                    XCTAssertEqual(current.stringValue, expected)
                    XCTAssertTrue(current === field, "Query updates must not recreate the pinned header field")
                    XCTAssertTrue(editor === startingEditor && window.firstResponder === startingEditor, "Actual field editing must survive the results changing")
                }
                // Clear X when the visible results are empty. Dispatch a
                // native click, not a direct assignment to the model.
                try sendKey("x", 7); try await settle()
                let filter = try currentField()
                XCTAssertEqual(filter.stringValue, "ax")
                let clearPoint: NSPoint
                if let searchField = filter as? NSSearchField, let cell = searchField.cell as? NSSearchFieldCell {
                    let rect = cell.cancelButtonRect(forBounds: searchField.bounds)
                    clearPoint = searchField.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
                } else {
                    // Native global field ends immediately before its 12pt
                    // spacing and the clear icon in the Search capsule.
                    let rect = filter.convert(filter.bounds, to: nil)
                    clearPoint = NSPoint(x: rect.maxX + LibrarySpacing.controlGap + 8, y: rect.midY)
                }
                func mouseEvent(_ type: NSEvent.EventType, at point: NSPoint) throws -> NSEvent {
                    try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                }
                let clearHit = try XCTUnwrap(chromeView.hitTest(chromeView.superview?.convert(clearPoint, from: nil) ?? clearPoint))
                XCTAssertTrue(clearHit === shell || clearHit.isDescendant(of: shell))
                print("Clear hit \(destination): \(type(of: clearHit)), point \(clearPoint), key window \(window.isKeyWindow)")
                if let nativeButton = clearHit as? NSButton {
                    // Native clear target (not the search model) owns the action.
                    nativeButton.performClick(nil)
                } else {
                    // An invisible test window can become key within its own
                    // process without activating another app or showing UI.
                    window.makeKey()
                    try await settle()
                    print("Global Search offscreen key=\(window.isKeyWindow), AX=\(String(describing: window.accessibilityHitTest(window.convertPoint(toScreen: clearPoint))))")
                    NSApp.postEvent(try mouseEvent(.leftMouseUp, at: clearPoint), atStart: true)
                    window.sendEvent(try mouseEvent(.leftMouseDown, at: clearPoint))
                    window.sendEvent(try mouseEvent(.leftMouseUp, at: clearPoint))
                }
                try await settle()
                XCTAssertEqual(try currentField().stringValue, "", "Clear button must reopen the full result list")
                XCTAssertTrue(window.makeFirstResponder(try currentField()))
                try sendKey("a", 0); try await settle()
                XCTAssertEqual(try currentField().stringValue, "a", "Refocus after clearing must accept native keystrokes")
            }
        }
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

    @MainActor
    func testFolderAndSearchHeadersUseEqualNativeLayoutGaps() throws {
        for (destination, hasFeedback) in [(LibraryDestination.folder(42), false), (.folder(42), true), (.search, false), (.recentlyAdded, false)] {
            // This is the actual browse layout used by folder and search routes, with
            // fixed synthetic blocks in place of the real header/banner/grid.
            let host = NSHostingView(rootView: LibraryBrowseLayout(spacing: LibraryV2BrowsePresentation.headerGap(for: destination)) {
                VStack(spacing: LibrarySpacing.headingGap) {
                    Color.red.frame(height: 20)
                    if hasFeedback { Color.green.frame(height: 12) }
                }
            } content: {
                Color.blue.frame(height: 20)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }.background(Color.black).environment(\.colorScheme, .dark))
            host.frame = CGRect(x: 0, y: 0, width: 300, height: 180)
            host.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            var marks: [(first: Int, last: Int)] = []
            for y in 0..<bitmap.pixelsHigh {
                guard let color = bitmap.colorAt(x: bitmap.pixelsWide / 2, y: y)?.usingColorSpace(.deviceRGB),
                      max(color.redComponent, color.greenComponent, color.blueComponent) > 0.5 else { continue }
                if let last = marks.last, y == last.last + 1 { marks[marks.count - 1].last = y }
                else { marks.append((y, y)) }
            }
            XCTAssertEqual(marks.count, hasFeedback ? 3 : 2)
            let scale = CGFloat(bitmap.pixelsHigh) / host.bounds.height
            XCTAssertEqual(CGFloat(try XCTUnwrap(marks.first).first) / scale, 16, accuracy: 1)
            for (before, after) in zip(marks, marks.dropFirst()) {
                XCTAssertEqual(CGFloat(after.first - before.last - 1) / scale, 16, accuracy: 1,
                               "Search and folder headers and the optional scan banner have 16pt native gaps")
            }
        }
    }

    func testContractCopyAndKnownCounts() {
        XCTAssertEqual(LibraryHeadingTypography.tabSize, 16)
        XCTAssertEqual(LibraryHeadingTypography.sectionSize, 18)
        XCTAssertEqual(LibraryHeadingTypography.tabTracking, -0.16, accuracy: 0.001)
        XCTAssertEqual(LibraryHeadingTypography.sectionTracking, -0.18, accuracy: 0.001)
        XCTAssertEqual(LibraryV2BrowsePresentation.topInset, 16)
        XCTAssertEqual(LibraryV2BrowsePresentation.headerGap(for: .folder(42)), 16)
        XCTAssertEqual(LibraryV2BrowsePresentation.headerGap(for: .folder(43)), 16)
        XCTAssertEqual(LibraryV2BrowsePresentation.headerGap(for: .search), 16)
        XCTAssertEqual(LibraryV2BrowsePresentation.headerGap(for: .movies), 16)
        XCTAssertEqual(LibraryV2BrowsePresentation.headerGap(for: .recentlyAdded), 16)
        XCTAssertEqual(LibrarySpacing.sectionGap, 36, "Folder header and scan banner spacing must not change section spacing elsewhere")
        XCTAssertEqual(LibraryV2BrowsePresentation.matchCount(0), "0 matches")
        XCTAssertEqual(LibraryV2BrowsePresentation.matchCount(1), "1 match")
        XCTAssertEqual(LibraryV2BrowsePresentation.matchCount(12), "12 matches")
        XCTAssertEqual(LibraryV2BrowsePresentation.noResultsTitle(query: "Sci-fi"), "No Results for “Sci-fi”")
        XCTAssertEqual(LibraryV2BrowsePresentation.folderSummary(itemCount: 1, hint: .movies), "1 item · Movies")
        let size = try! XCTUnwrap(LibraryV2BrowsePresentation.sizeLabel(1_000_000_000))
        XCTAssertEqual(LibraryV2BrowsePresentation.folderSummary(itemCount: 1, totalBytes: 1_000_000_000, hint: .movies), "1 item · \(size) · Movies")
        XCTAssertEqual(LibraryV2BrowsePresentation.settingsFolderSummary(.init(sizes: [1_000_000_000])), "1 video · \(size)")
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
