// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import GRDB
import SwiftUI
import VidpLibrary
import XCTest
@testable import Vidp

final class LibraryWindowShellTests: XCTestCase {
    func testRecentlyAddedScheduleRefreshesAtCalendarDayBoundariesNotMinutes() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        let start = try XCTUnwrap(calendar.date(from: DateComponents(year: 2027, month: 3, day: 13, hour: 19, minute: 41)))
        let dates = Array(LibraryRecentDaySchedule(calendar: calendar).entries(from: start, mode: .normal).prefix(4))
        XCTAssertEqual(dates.first, start)
        XCTAssertEqual(dates[1], calendar.date(from: DateComponents(year: 2027, month: 3, day: 14)))
        XCTAssertEqual(dates[2], calendar.date(from: DateComponents(year: 2027, month: 3, day: 15)))
        XCTAssertEqual(dates[2].timeIntervalSince(dates[1]), 23 * 3600)
        XCTAssertEqual(dates[3], calendar.date(from: DateComponents(year: 2027, month: 3, day: 16)))
    }

    @MainActor
    func testNativeSidebarFirstRowClearsWindowControls() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let scanner = LibraryScanActions(store: LibraryFolderStore(databaseURL: root.appendingPathComponent("Library.sqlite")))
        let shell = LibraryWindowShellView(playerContainer: NSView(), scanner: scanner, startLocation: .library) { _ in }
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: LibraryHomeLayout.windowSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.contentView = shell
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.close() }
        func descendants(_ view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap(descendants)
        }
        for width: CGFloat in [1220, 760] {
            window.setContentSize(NSSize(width: width, height: 720))
            for _ in 0..<10 {
                shell.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(30))
            }
            let split = try XCTUnwrap(descendants(shell).compactMap { $0 as? NSSplitView }.first)
            let sidebar = try XCTUnwrap(split.arrangedSubviews.first)
            let controller = try XCTUnwrap(split.delegate as? NSSplitViewController)
            let item = try XCTUnwrap(controller.splitViewItems.first)
            XCTAssertEqual(item.behavior, .sidebar)
            XCTAssertFalse(item.canCollapse, "Native drag must not collapse the Library sidebar")
            XCTAssertFalse(item.isCollapsed)
            XCTAssertEqual(sidebar.bounds.width, 220, accuracy: 1)
            let table = try XCTUnwrap(descendants(sidebar).compactMap { $0 as? NSTableView }.first { $0.numberOfRows > 0 })
            let row = table.convert(table.rect(ofRow: 0), to: nil)
            let close = try XCTUnwrap(window.standardWindowButton(.closeButton))
            let light = close.convert(close.bounds, to: nil)
            let scroll = try XCTUnwrap(table.enclosingScrollView)
            let content = shell.convert(shell.bounds, to: nil)
            print("Native sidebar \(width): first row=\(row), traffic light=\(light), top=\(content.maxY - row.maxY), scroll safe=\(scroll.safeAreaInsets), content inset=\(scroll.contentInsets)")
            XCTAssertFalse(row.intersects(light), "The first sidebar row must not overlap traffic lights")
            XCTAssertLessThanOrEqual(row.maxY, light.minY + 1, "Search must start below the native window controls")
            XCTAssertGreaterThan(row.height, 15)
            if #available(macOS 26, *) {
                let nativeTop = content.maxY - window.contentLayoutRect.maxY
                // The split sidebar can have a different native scroll
                // safe area from the full window titlebar on macOS 26.
                XCTAssertEqual(scroll.contentInsets.top, scroll.safeAreaInsets.top, accuracy: 1,
                    "Use the sidebar's measured native safe area, not a fixed custom gap")
                XCTAssertEqual(content.maxY - row.maxY, nativeTop, accuracy: 1)
            }
            let clip = scroll.contentView.convert(scroll.contentView.bounds, to: nil)
            XCTAssertTrue(clip.intersects(row), "Search is visible in its native scroll clip")
            XCTAssertEqual(scroll.contentInsets.bottom, 44, accuracy: 1, "Footer still reserves native scroll space")
            let chrome = try XCTUnwrap(window.contentView?.superview)
            for x: CGFloat in [45, 192] {
                let windowPoint = NSPoint(x: content.minX + x, y: content.minY + 22)
                let point = chrome.superview?.convert(windowPoint, from: nil) ?? windowPoint
                let hit = try XCTUnwrap(chrome.hitTest(point))
                XCTAssertTrue(hit === shell || hit.isDescendant(of: shell), "Footer actions stay in the native sidebar")
            }
            if let directory = ProcessInfo.processInfo.environment["VIDP_DESIGN_QA_DIR"] {
                let bitmap = try XCTUnwrap(shell.bitmapImageRepForCachingDisplay(in: shell.bounds))
                shell.cacheDisplay(in: shell.bounds, to: bitmap)
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: directory).appendingPathComponent("sidebar-native-top-\(Int(width)).png"))
            }
        }
        // Native controller's collapse policy is also enforced after a
        // restored/collapsed state, hiding for playback, and fullscreen entry.
        let split = try XCTUnwrap(descendants(shell).compactMap { $0 as? NSSplitView }.first)
        let controller = try XCTUnwrap(split.delegate as? NSSplitViewController)
        let item = try XCTUnwrap(controller.splitViewItems.first)
        item.canCollapse = true
        item.isCollapsed = true
        shell.needsLayout = true
        shell.layoutSubtreeIfNeeded()
        shell.setPlaybackActive(true)
        shell.setLibraryFullscreenToolbarSuppressed(true)
        window.setContentSize(NSSize(width: 1360, height: 720))
        shell.setPlaybackActive(false)
        for fullscreen in [true, false] {
            shell.setLibraryFullscreenToolbarSuppressed(fullscreen)
            window.setContentSize(NSSize(width: fullscreen ? 1360 : 1220, height: 720))
            for _ in 0..<20 {
                shell.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(30))
            }
            XCTAssertFalse(item.canCollapse)
            XCTAssertFalse(item.isCollapsed)
            XCTAssertEqual(split.arrangedSubviews[0].bounds.width, 220, accuracy: 1)
        }
    }

    @MainActor
    func testLibraryToolbarSuppressionKeepsFullscreenContentAndWindowedRestorationIndependent() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let scanner = LibraryScanActions(store: LibraryFolderStore(databaseURL: root.appendingPathComponent("Library.sqlite")))
        let shell = LibraryWindowShellView(playerContainer: NSView(), scanner: scanner, startLocation: .library) { _ in }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1220, height: 720),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        defer { window.close() }
        window.isReleasedWhenClosed = false
        window.titlebarAppearsTransparent = true
        window.minSize = NSSize(width: 400, height: 260)
        window.contentView = shell
        let toolbar = try XCTUnwrap(window.toolbar)
        XCTAssertTrue(toolbar.items.isEmpty)
        let originalFrame = window.frame.size
        shell.setLibraryFullscreenToolbarSuppressed(true)
        XCTAssertNil(window.toolbar)
        XCTAssertEqual(window.minSize.width, LibraryHomeLayout.minimumWindowSize.width)
        XCTAssertEqual(window.frame.size, originalFrame)
        shell.showLibrary()
        XCTAssertNil(window.toolbar, "Library navigation must not remount empty fullscreen toolbar")
        shell.setPlaybackActive(true)
        XCTAssertNil(window.toolbar)
        XCTAssertEqual(window.minSize.width, 400)
        shell.setPlaybackActive(false)
        XCTAssertNil(window.toolbar, "Playback ending inside Library fullscreen stays toolbar-free")
        XCTAssertEqual(window.minSize.width, LibraryHomeLayout.minimumWindowSize.width)
        shell.setLibraryFullscreenToolbarSuppressed(false)
        XCTAssertTrue(window.toolbar === toolbar)
        XCTAssertEqual(window.minSize.width, LibraryHomeLayout.minimumWindowSize.width)
        shell.setPlaybackActive(true)
        XCTAssertEqual(window.minSize.width, 400)
        shell.setPlaybackActive(false, deferLibraryToolbar: true)
        shell.setLibraryFullscreenToolbarSuppressed(false)
        XCTAssertNil(window.toolbar, "Deferred player fullscreen exit must still wait for restoration")
        shell.finishDeferredLibraryToolbar()
        XCTAssertTrue(window.toolbar === toolbar)
    }

    @MainActor
    func testPrematureFullscreenFailureAndKeyCallbacksKeepLibraryReturnDeferred() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let scanner = LibraryScanActions(store: LibraryFolderStore(databaseURL: root.appendingPathComponent("Library.sqlite")))
        let shell = LibraryWindowShellView(playerContainer: NSView(), scanner: scanner, startLocation: .library) { _ in }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1220, height: 720),
                              styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = shell
        let toolbar = try XCTUnwrap(window.toolbar)
        let librarySize = window.frame.size
        shell.setPlaybackActive(true)
        shell.setLibraryFullscreenToolbarSuppressed(true)
        // Native exit has already restored the old video-sized frame and
        // cleared its fullscreen style, but didExit has not arrived.
        window.setContentSize(NSSize(width: 1361, height: 766))
        shell.setPlaybackActive(false, deferLibraryToolbar: true)
        window.alphaValue = 0
        var gate = LibraryFullscreenReturnGate()
        let pending = gate.begin()
        XCTAssertFalse(window.styleMask.contains(.fullScreen))
        XCTAssertFalse(gate.maySettleOnFailure)
        XCTAssertTrue(gate.isCurrent(pending))
        // Neither the early failure nor a reentrant key callback can release
        // the deferred toolbar or the hidden native window.
        for _ in 0..<2 {
            XCTAssertFalse(gate.maySettleOnFailure)
            XCTAssertNil(window.toolbar)
            XCTAssertEqual(window.alphaValue, 0)
            XCTAssertTrue(shell.hasDeferredLibraryToolbar)
        }
        // Only didExit restores the Library geometry before toolbar/layout.
        window.setContentSize(librarySize)
        shell.setLibraryFullscreenToolbarSuppressed(false)
        shell.finishDeferredLibraryToolbar()
        shell.layoutSubtreeIfNeeded()
        XCTAssertFalse(gate.maySettleOnFailure, "Keep the guard active during native layout")
        XCTAssertTrue(window.toolbar === toolbar)
        XCTAssertEqual(window.frame.size, librarySize)
        window.alphaValue = 1
        gate.finish()
        XCTAssertTrue(gate.maySettleOnFailure)
        XCTAssertFalse(gate.isCurrent(pending), "Completed return invalidates its watchdog")

        let later = gate.begin()
        XCTAssertFalse(gate.isCurrent(pending), "Older watchdog cannot settle another return")
        XCTAssertTrue(gate.isCurrent(later))
        gate.finish()
        XCTAssertFalse(gate.isCurrent(later))
    }

    @MainActor
    func testFolderRemovalPublishesRefreshWithoutRescan() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("Videos")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data(repeating: 9, count: 1_100_000).write(to: folder.appendingPathComponent("Example Movie (2024).mkv"))
        let store = LibraryFolderStore(databaseURL: root.appendingPathComponent("Library.sqlite"))
        try await store.add(folder)
        _ = try await store.scan()
        let scanner = LibraryScanActions(store: store)
        let initial = try await store.indexedVideos()
        XCTAssertEqual(initial.count, 1)
        let available = try await store.folders()
        let folderID = try XCTUnwrap(available.first?.id)
        try await scanner.removeFolder(folderID)
        XCTAssertEqual(scanner.revision, 1)
        XCTAssertFalse(scanner.isScanning)
        let removed = try await store.indexedVideos()
        XCTAssertTrue(removed.isEmpty)
    }

    @MainActor
    func testHomeFiltersStaleOnlineRowsUsingCurrentFolderAvailability() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("Videos")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data(repeating: 7, count: 1_100_001).write(to: folder.appendingPathComponent("Example Movie (2024).mkv"))
        let store = LibraryFolderStore(databaseURL: root.appendingPathComponent("Library.sqlite"))
        try await store.add(folder)
        _ = try await store.scan()
        let rows = try await store.indexedVideos()
        XCTAssertTrue(try XCTUnwrap(rows.first).isOnline)
        XCTAssertNotNil(LibraryHomeView.featuredVideo(in: rows))
        XCTAssertNil(LibraryHomeView.featuredVideo(in: rows, canPlay: { _ in false }))
        let scanner = LibraryScanActions(store: store)
        scanner.volumeChanged()
        XCTAssertGreaterThanOrEqual(scanner.revision, 1, "Availability refresh is published before asynchronous rescan finishes")
        for _ in 0..<100 {
            if !scanner.isScanning { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(scanner.isScanning)
    }

    @MainActor
    func testLibraryKeepsSameViewAndPlayerWhenPlaybackStartsAndEnds() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let scanner = LibraryScanActions(store: LibraryFolderStore(databaseURL: root.appendingPathComponent("Library.sqlite")))
        let player = NSView()
        let shell = LibraryWindowShellView(playerContainer: player, scanner: scanner, startLocation: .library) { _ in }
        let library = try XCTUnwrap(shell.subviews.last)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1220, height: 720),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.contentView = shell
        defer { window.close() }
        shell.layoutSubtreeIfNeeded()

        func findNativeSplitView(_ view: NSView) -> NSSplitView? {
            if let split = view as? NSSplitView { return split }
            return view.subviews.lazy.compactMap { findNativeSplitView($0) }.first
        }
        let split = try XCTUnwrap(findNativeSplitView(library))
        let sidebar = try XCTUnwrap(split.arrangedSubviews.first)
        let detail = try XCTUnwrap(split.arrangedSubviews.last)
        // Geometry-driven calibration may need a subsequent SwiftUI layout.
        // Allow the actual native allocation to settle before asserting it.
        for _ in 0..<30 {
            let insets = detail.safeAreaInsets
            let viewport = detail.bounds.width - insets.left - insets.right
            if abs(split.bounds.width - viewport - 220) <= 1 { break }
            try await Task.sleep(for: .milliseconds(20))
            shell.layoutSubtreeIfNeeded()
        }
        // The native split can overlay its detail frame on the sidebar and
        // reserve space via safe-area insets (rather than disjoint frames).
        // Test the usable content geometry in either presentation.
        let insets = detail.safeAreaInsets
        let viewport = detail.bounds.width - insets.left - insets.right
        let effectiveSidebarWidth = split.bounds.width - viewport
        let geometry = "sidebar \(sidebar.frame), detail \(detail.frame), detail insets \(insets), split \(split.bounds)"
        print("Library split geometry: \(geometry)")
        if let controller = split.delegate as? NSSplitViewController {
            print("Library native item thickness: \(controller.splitViewItems.map { ($0.minimumThickness, $0.maximumThickness) })")
        }
        XCTAssertEqual(effectiveSidebarWidth, 220, accuracy: 1, geometry)
        let fiveCardWidth = 5 * LibraryHomeLayout.posterCard.width + 4 * LibrarySpacing.cardGap
        XCTAssertGreaterThanOrEqual(viewport - 2 * LibrarySpacing.contentInset, fiveCardWidth - 1, geometry)
        try assertFivePostersFit(width: viewport - 2 * LibrarySpacing.contentInset)
        XCTAssertFalse(library.isHidden)
        XCTAssertTrue(player.isHidden)
        XCTAssertEqual(window.toolbarStyle, .unified)
        XCTAssertEqual(window.minSize.width, LibraryHomeLayout.minimumWindowSize.width)
        XCTAssertGreaterThanOrEqual(window.minSize.height, LibraryHomeLayout.minimumWindowSize.height)
        XCTAssertNotNil(window.toolbar)
        shell.setPlaybackActive(true)
        XCTAssertTrue(shell.isPlaybackActive)
        XCTAssertTrue(library.isHidden)
        XCTAssertFalse(player.isHidden)
        XCTAssertNil(window.toolbar)
        shell.setPlaybackActive(false)
        XCTAssertFalse(shell.isPlaybackActive)
        XCTAssertFalse(library.isHidden)
        XCTAssertTrue(player.isHidden)
        XCTAssertTrue(shell.subviews.last === library)
        XCTAssertTrue(player.superview === shell)
        XCTAssertNotNil(window.toolbar)

        // Calibration must survive restoration of the same shell and ordinary
        // resizing: the detail viewport should continue to reserve the target.
        for width: CGFloat in [1000, 1220] {
            window.setContentSize(NSSize(width: width, height: 720))
            shell.layoutSubtreeIfNeeded()
            for _ in 0..<30 {
                let insets = detail.safeAreaInsets
                let viewport = detail.bounds.width - insets.left - insets.right
                if abs(split.bounds.width - width) <= 1,
                   abs(split.bounds.width - viewport - 220) <= 1 { break }
                try await Task.sleep(for: .milliseconds(20))
                shell.layoutSubtreeIfNeeded()
            }
            let insets = detail.safeAreaInsets
            let viewport = detail.bounds.width - insets.left - insets.right
            let resizeGeometry = "sidebar \(sidebar.frame), detail \(detail.frame), detail insets \(insets), split \(split.bounds)"
            print("Library split resized to \(width): \(resizeGeometry)")
            if let controller = split.delegate as? NSSplitViewController {
                print("Library resized native item thickness: \(controller.splitViewItems.map { ($0.minimumThickness, $0.maximumThickness) })")
            }
            XCTAssertEqual(split.bounds.width, width, accuracy: 1, resizeGeometry)
            XCTAssertEqual(split.bounds.width - viewport, 220, accuracy: 1, resizeGeometry)
        }
    }

    @MainActor
    func testFullscreenReturnDefersNativeLibraryToolbarUntilWindowRestored() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let scanner = LibraryScanActions(store: LibraryFolderStore(databaseURL: root.appendingPathComponent("Library.sqlite")))
        let player = NSView()
        let shell = LibraryWindowShellView(playerContainer: player, scanner: scanner, startLocation: .library) { _ in }
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: LibraryHomeLayout.windowSize),
                              styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = shell
        defer { window.close() }
        XCTAssertNotNil(window.toolbar)
        shell.setPlaybackActive(true)
        XCTAssertNil(window.toolbar)
        let playbackMinimum = window.minSize

        // In fullscreen, changing mode must not mount a toolbar whose native
        // titlebar would be an independent visible window during Space exit.
        shell.setPlaybackActive(false, deferLibraryToolbar: true)
        XCTAssertTrue(shell.hasDeferredLibraryToolbar)
        XCTAssertFalse(shell.isPlaybackActive)
        XCTAssertNil(window.toolbar)
        XCTAssertEqual(window.minSize, playbackMinimum)
        shell.showLibrary()
        XCTAssertNil(window.toolbar, "Explicit Home must not mount the deferred toolbar early")

        window.setContentSize(LibraryHomeLayout.windowSize)
        shell.finishDeferredLibraryToolbar()
        XCTAssertFalse(shell.hasDeferredLibraryToolbar)
        XCTAssertNotNil(window.toolbar)
        XCTAssertEqual(window.minSize.width, LibraryHomeLayout.minimumWindowSize.width)
        let toolbar = window.toolbar
        shell.finishDeferredLibraryToolbar()
        XCTAssertTrue(toolbar === window.toolbar)

        // A new playback request cancels an unfinished Library return.
        shell.setPlaybackActive(true)
        shell.setPlaybackActive(false, deferLibraryToolbar: true)
        shell.setPlaybackActive(true)
        shell.finishDeferredLibraryToolbar()
        XCTAssertTrue(shell.isPlaybackActive)
        XCTAssertFalse(shell.hasDeferredLibraryToolbar)
        XCTAssertNil(window.toolbar)
        shell.setPlaybackActive(false)
        XCTAssertNotNil(window.toolbar, "Ordinary windowed return stays immediate")
    }

    func testClassicSidebarKeepsNativePreferredWidthDuringResize() {
        var calibration = LibrarySidebarWidthCalibration(calibratesNativeChrome: false)
        // macOS 15 uses an inline 220-point sidebar plus a one-point divider.
        // Re-layout can produce transient detail origins that must not shrink it.
        calibration.observe(detailFrame: CGRect(x: 221, y: 0, width: 999, height: 720))
        calibration.observe(detailFrame: CGRect(x: 223, y: 0, width: 777, height: 720))
        calibration.observe(detailFrame: CGRect(x: 218, y: 0, width: 782, height: 720))
        XCTAssertEqual(calibration.preferredWidth, 220)
        calibration.observe(detailFrame: CGRect(x: 228, y: 0, width: 992, height: 720))
        XCTAssertEqual(calibration.preferredWidth, 220)
    }

    func testSidebarCalibrationUsesActualNativeAllocation() {
        var calibration = LibrarySidebarWidthCalibration(calibratesNativeChrome: true)
        XCTAssertEqual(calibration.preferredWidth, 220)
        calibration.observe(detailFrame: CGRect(x: 0, y: 0, width: 100, height: 100))
        calibration.observe(detailFrame: CGRect(x: 228, y: 0, width: 0, height: 720))
        calibration.observe(detailFrame: CGRect(x: 221, y: 0, width: 999, height: 720))
        calibration.observe(detailFrame: CGRect(x: 218, y: 0, width: 1002, height: 720))
        XCTAssertEqual(calibration.preferredWidth, 220)
        calibration.observe(detailFrame: CGRect(x: 228, y: 0, width: 992, height: 720))
        XCTAssertEqual(calibration.preferredWidth, 212)
        calibration.observe(detailFrame: CGRect(x: 220, y: 0, width: 1000, height: 720))
        calibration.observe(detailFrame: CGRect(x: 228, y: 0, width: 992, height: 720))
        XCTAssertEqual(calibration.preferredWidth, 212, "Do not repeatedly shrink the native sidebar")
    }

    @MainActor
    func testHomeGeometryMatchesApprovedPreview() async {
        XCTAssertEqual(LibraryHomeLayout.windowSize, NSSize(width: 1220, height: 720))
        XCTAssertEqual(LibraryHomeLayout.homeHeroHeight, 400)
        XCTAssertEqual(LibraryHomeLayout.minimumWindowSize.width, 760)
        XCTAssertEqual(LibraryHomeLayout.continueCard, CGSize(width: 294, height: 196))
        XCTAssertEqual(LibraryHomeLayout.posterCard, CGSize(width: 168, height: 252))
        XCTAssertEqual(LibraryHomeLayout.posterCard.width / LibraryHomeLayout.posterCard.height,
                       2.0 / 3.0, accuracy: 0.0001)
    }

    @MainActor
    func testContentBackdropUsesNativeWindowMaterial() async throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: LibraryNativeWindowBackdrop())
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        func material(in view: NSView) -> NSVisualEffectView? {
            if let visual = view as? NSVisualEffectView { return visual }
            return view.subviews.lazy.compactMap { material(in: $0) }.first
        }
        let view = try XCTUnwrap(material(in: host))
        XCTAssertEqual(view.material, .windowBackground)
        XCTAssertEqual(view.blendingMode, .behindWindow)
    }

    @MainActor
    func testLibraryBrowseUsesFullViewportAndSharedSectionGap() async throws {
        let page = LibraryBrowseLayout {
            Color(red: 1, green: 0, blue: 0).frame(height: 52)
        } content: {
            VStack(spacing: 0) {
                Color(red: 1, green: 0, blue: 0).frame(height: 28)
                Spacer(minLength: 0)
            }
        }
        let renderer = ImageRenderer(content: page.frame(width: 300, height: 400).background(.white))
        let result = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
        let headerRows = (0..<result.pixelsHigh).filter { y in
            guard let color = result.colorAt(x: result.pixelsWide / 2, y: y)?.usingColorSpace(.deviceRGB) else { return false }
            return color.redComponent > 0.8 && color.greenComponent < 0.3
        }
        XCTAssertEqual(headerRows, Array(16..<68) + Array(104..<132))
        let firstRedColumn = (0..<result.pixelsWide).first { x in
            guard let color = result.colorAt(x: x, y: 35)?.usingColorSpace(.deviceRGB) else { return false }
            return color.redComponent > 0.8 && color.greenComponent < 0.3
        }
        XCTAssertEqual(firstRedColumn, 0)
    }

    @MainActor
    func testBrowseScrollViewportReachesWindowEdge() async throws {
        let page = LibraryBrowseScroll {
            Color.red.frame(height: 300)
        }
        let host = NSHostingView(rootView: page)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 150),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        window.layoutIfNeeded()
        host.layoutSubtreeIfNeeded()

        func scrollView(in view: NSView) -> NSScrollView? {
            (view as? NSScrollView) ?? view.subviews.lazy.compactMap { scrollView(in: $0) }.first
        }
        let scroll = try XCTUnwrap(scrollView(in: host))
        let frame = host.convert(scroll.bounds, from: scroll)
        XCTAssertEqual(frame.minX, 0, accuracy: 0.5)
        XCTAssertEqual(frame.maxX, host.bounds.maxX, accuracy: 0.5)
    }

    func testShelfPagingOnlyShowsArrowsWhereHiddenContentRemains() {
        let fitted = LibraryShelfPaging(offset: 0, content: 350, viewport: 400)
        XCTAssertNil(fitted.target(towardEnd: true))
        XCTAssertNil(fitted.target(towardEnd: false))

        var overflowing = LibraryShelfPaging(offset: 0, content: 1050, viewport: 400)
        XCTAssertEqual(overflowing.target(towardEnd: true), 360)
        XCTAssertNil(overflowing.target(towardEnd: false))

        overflowing.offset = 360
        XCTAssertEqual(overflowing.target(towardEnd: true), 650)
        XCTAssertEqual(overflowing.target(towardEnd: false), 0)

        overflowing.offset = 650
        XCTAssertNil(overflowing.target(towardEnd: true))
        XCTAssertEqual(overflowing.target(towardEnd: false), 290)

        overflowing.viewport = 1100
        XCTAssertNil(overflowing.target(towardEnd: true))
        XCTAssertNil(overflowing.target(towardEnd: false))
    }

    func testRecentlyAddedWindowMovesAcrossMonthAndYearBoundaries() throws {
        let iso = ISO8601DateFormatter()
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        func date(_ value: String) throws -> Date { try XCTUnwrap(iso.date(from: value)) }

        let window = LibraryRecentWindow(now: try date("2027-01-03T12:00:00Z"), calendar: calendar)
        XCTAssertEqual(window.shelf(for: try date("2026-12-27T12:00:00Z")), .thisWeek)
        XCTAssertEqual(window.shelf(for: try date("2026-12-27T11:59:59Z")), .lastMonth)
        XCTAssertEqual(window.shelf(for: try date("2026-12-01T00:00:00Z")), .lastMonth)
        XCTAssertNil(window.shelf(for: try date("2026-11-30T23:59:59Z")))
        XCTAssertNil(window.shelf(for: try date("2027-01-03T12:01:00Z")))

        let shifted = LibraryRecentWindow(now: try date("2027-01-16T12:00:00Z"), calendar: calendar)
        XCTAssertEqual(shifted.shelf(for: try date("2027-01-01T00:00:00Z")), .earlierThisMonth)
        XCTAssertEqual(shifted.shelf(for: try date("2027-01-09T12:00:00Z")), .thisWeek)

        let nextMonth = LibraryRecentWindow(now: try date("2027-02-01T00:00:00Z"), calendar: calendar)
        XCTAssertNil(nextMonth.shelf(for: try date("2026-12-31T23:59:59Z")))
    }

    func testSeriesCardMetadataRanges() {
        XCTAssertEqual(LibraryDisplayMetadata.yearRange([2022, 2019, 2022]), "2019–22")
        XCTAssertEqual(LibraryDisplayMetadata.yearRange([1999, 2001]), "1999–2001")
        XCTAssertEqual(LibraryDisplayMetadata.yearRange([2001, 2009]), "2001–09")
        XCTAssertEqual(LibraryDisplayMetadata.yearRange([2022, 2022]), "2022")
        XCTAssertNil(LibraryDisplayMetadata.yearRange([]))
        XCTAssertEqual(LibraryDisplayMetadata.range([3, 1, 2], prefix: "S"), "S1–S3")
        XCTAssertEqual(LibraryDisplayMetadata.seasonRange([1, 1]), "Season 1")
        XCTAssertEqual(LibraryDisplayMetadata.seasonRange([1, 3]), "S1–S3")
        XCTAssertNil(LibraryDisplayMetadata.seasonRange([]))
        XCTAssertNil(LibraryDisplayMetadata.range([]))
    }

    func testGeneratedPosterStyleIsStableAndVaried() {
        XCTAssertEqual(LibraryPosterStyle.backgroundCount, 5)
        XCTAssertEqual(LibraryPosterStyle(displayTitle: "Example").backgroundIndex, 4)
        XCTAssertEqual(LibraryPosterStyle(displayTitle: "Blade Runner 2049").backgroundIndex, 0)
        XCTAssertEqual(LibraryPosterStyle(displayTitle: "The Matrix").backgroundIndex, 1)
        XCTAssertEqual(LibraryPosterStyle(displayTitle: "  CAFÉ  ").backgroundIndex, 4)
        XCTAssertEqual(LibraryPosterStyle(displayTitle: "").backgroundIndex, 1)
        XCTAssertEqual(LibraryVideoCard.remainingLabel(minutes: 144), "2h 24m left")
        XCTAssertEqual(LibraryVideoCard.remainingLabel(minutes: 18), "18m left")
        XCTAssertEqual(LibraryVideoCard.remainingLabel(minutes: 60), "1h left")
        XCTAssertEqual(LibraryPosterStyle(displayTitle: "Example"), LibraryPosterStyle(displayTitle: " EXAMPLE "))
        let styles = (1...100).map { LibraryPosterStyle(displayTitle: "Title \($0)") }
        XCTAssertEqual(Set(styles.map(\.backgroundIndex)).count, 5)
        XCTAssertEqual(LibraryPosterStyle.darkPalette, [0x242933, 0x242B26, 0x2C2522, 0x232431, 0x292826])
        XCTAssertEqual(LibraryPosterStyle.lightPalette, [0xE4E7EE, 0xE3EAE5, 0xEDE6E3, 0xE4E5F0, 0xEAE9E6])
        XCTAssertEqual(LibraryHomeLayout.posterFootprint, CGSize(width: 168, height: 296))
    }

    func testVideoCardPillFollowsLibraryClassification() {
        XCTAssertEqual(LibraryVideoCard.typeLabel(for: "movie"), "Movie")
        XCTAssertEqual(LibraryVideoCard.typeLabel(for: "episode"), "TV Series")
        XCTAssertEqual(LibraryVideoCard.typeLabel(for: "other"), "Video")
        XCTAssertEqual(LibraryVideoCard.typeLabel(for: nil), "Video")
        XCTAssertEqual(LibraryPortraitStatus.actionTitle(isWatched: false), "Mark as Watched")
        XCTAssertEqual(LibraryPortraitStatus.actionTitle(isWatched: true), "Mark as Unwatched")
        XCTAssertEqual(LibraryPortraitStatus.new.rawValue, "New")
        XCTAssertEqual(LibraryPortraitStatus.watched.rawValue, "Watched")
        XCTAssertEqual(LibraryVideoCard.typeSymbol(for: "movie"), LibraryDestination.movies.sidebarLabel?.symbol)
        XCTAssertEqual(LibraryVideoCard.typeSymbol(for: "episode"), LibraryDestination.tvShows.sidebarLabel?.symbol)
        XCTAssertEqual(LibraryVideoCard.typeSymbol(for: "other"), LibraryDestination.otherVideos.sidebarLabel?.symbol)
    }

    @MainActor
    func testBrowsePosterGridUsesHomePosterSizeAndCardGap() async throws {
        let size = LibraryHomeLayout.posterCard
        let grid = LibraryPosterGrid {
            ForEach(0..<3) { _ in
                Color(red: 1, green: 0, blue: 0).frame(width: size.width, height: size.height)
            }
        }
        let renderer = ImageRenderer(content: grid.frame(width: 430, height: 540, alignment: .topLeading)
            .background(.white))
        let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
        func isRed(_ x: Int, _ y: Int) -> Bool {
            guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { return false }
            return color.redComponent > 0.8 && color.greenComponent < 0.3
        }
        XCTAssertTrue(isRed(80, 120))
        XCTAssertFalse(isRed(187, 120), "The column gap ends at 188")
        XCTAssertTrue(isRed(188, 120))
        XCTAssertFalse(isRed(80, 271), "The row gap ends at 272")
        XCTAssertTrue(isRed(80, 272))
    }

    @MainActor
    func testFivePostersFitWithNativeDividerRounding() throws {
        try assertFivePostersFit(width: 920)
        try assertFivePostersFit(width: 919)
    }

    @MainActor
    private func assertFivePostersFit(width: CGFloat) throws {
        let size = LibraryHomeLayout.posterCard
        let grid = LibraryPosterGrid {
            ForEach(0..<5) { _ in
                Color(red: 1, green: 0, blue: 0).frame(width: size.width, height: size.height)
            }
        }
        let renderer = ImageRenderer(content: grid.frame(width: width, height: 560, alignment: .topLeading).background(.white))
        let image = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
        for column in 0..<5 {
            let x = Int(CGFloat(column) * (size.width + LibrarySpacing.cardGap) + size.width / 2)
            let color = try XCTUnwrap(image.colorAt(x: x, y: 100)?.usingColorSpace(.deviceRGB))
            XCTAssertGreaterThan(color.redComponent, 0.8)
            XCTAssertLessThan(color.greenComponent, 0.3, "Column \(column + 1) must be visible at width \(width)")
        }
    }

    @MainActor
    func testScannedSeriesCollapsesToOnePosterAndBackReturnsToRecentlyAdded() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let media = root.appendingPathComponent("Videos")
        let season = media.appendingPathComponent("Example Show/Season 02")
        try FileManager.default.createDirectory(at: season, withIntermediateDirectories: true)
        let firstSeason = media.appendingPathComponent("Example Show/Season 01")
        try FileManager.default.createDirectory(at: firstSeason, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for (index, target) in [
            season.appendingPathComponent("Example Show S02E07.mkv"),
            season.appendingPathComponent("Example Show S02E03 - Pilot.mkv"),
            firstSeason.appendingPathComponent("Example Show S01E01.mkv"),
            media.appendingPathComponent("Example Movie (2024).mkv")
        ].enumerated() {
            try Data(repeating: UInt8(index), count: 1_100_000 + index).write(to: target)
        }

        let store = LibraryFolderStore(databaseURL: root.appendingPathComponent("Library.sqlite"))
        try await store.add(media)
        _ = try await store.scan()
        let defaultsName = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let session = LibraryPlaybackSession(defaults: defaults, databaseURL: root.appendingPathComponent("Library.sqlite"))
        let initial = try await store.indexedVideos()
        XCTAssertTrue(LibraryPosterEntry.grouped(initial).allSatisfy { $0.portraitStatus == .new })
        let unplayedEpisode = try XCTUnwrap(initial.first { $0.kind == "episode" })
        XCTAssertNil(LibraryEpisodeCard.totalRuntime(for: unplayedEpisode))
        XCTAssertEqual(LibraryEpisodeCard.totalRuntime(for: unplayedEpisode, probed: 3750.94), "1h 3m")
        session.savePosition(path: season.appendingPathComponent("Example Show S02E03 - Pilot.mkv").path,
                             position: 600, duration: 1800)
        await withCheckedContinuation { continuation in session.flush { continuation.resume() } }
        let videos = try await store.indexedVideos()
        XCTAssertEqual(videos.count, 4)
        let posters = LibraryPosterEntry.grouped(videos)
        XCTAssertEqual(posters.count, 2)
        let window = LibraryRecentWindow(now: Date())
        let tabRows = window.entries(from: videos)
        let homeEntries = window.flattenedEntries(from: videos)
        XCTAssertEqual(homeEntries.map(\.id), LibraryRecentWindow.Shelf.allCases.flatMap { tabRows[$0, default: []] }.map(\.id))
        XCTAssertEqual(Set(homeEntries.map(\.id)), Set(posters.map(\.id)))
        let later = try XCTUnwrap(Calendar.current.date(byAdding: .month, value: 3, to: Date()))
        XCTAssertTrue(LibraryRecentWindow(now: later).flattenedEntries(from: videos).isEmpty)
        let show = try XCTUnwrap(posters.first { $0.showTitle != nil })
        XCTAssertEqual(show.showTitle, "Example Show")
        XCTAssertEqual(show.seriesMetadata, ["2 Seasons"])
        XCTAssertNil(show.portraitStatus, "One partially played episode must not label the show New or Watched")

        var titleFilter = LibraryTitleFilter(query: "sHoW")
        for destination: LibraryDestination in [.tvShows, .recentlyAdded, .needsReview, .folder(1)] {
            XCTAssertEqual(titleFilter.entries(posters, for: destination).map(\.id), [show.id])
        }
        for destination: LibraryDestination in [.home, .search, .genres] {
            XCTAssertEqual(titleFilter.entries(posters, for: destination).map(\.id), posters.map(\.id))
        }
        XCTAssertEqual(LibraryRecentWindow.Shelf.allCases.flatMap { titleFilter.entries(tabRows[$0, default: []], for: .recentlyAdded) }.map(\.id), [show.id])
        titleFilter.query = "Pilot"
        XCTAssertTrue(titleFilter.entries(posters, for: .tvShows).isEmpty, "Match grouped show title, not individual episode title")
        titleFilter.query = "movie"
        let movie = try XCTUnwrap(posters.first { $0.video.kind == "movie" })
        XCTAssertEqual(titleFilter.entries(posters, for: .movies).map(\.id), [movie.id])
        titleFilter.clear()
        XCTAssertEqual(titleFilter.entries(posters, for: .recentlyAdded).map(\.id), posters.map(\.id))
        XCTAssertEqual(LibraryPosterEntry.grouped([show.video], allVideos: videos).first?.seriesMetadata, ["2 Seasons"])
        XCTAssertEqual(LibraryPosterEntry.grouped([show.video]).first?.seriesMetadata,
                       show.video.seasonNumber.map { _ in ["1 Season"] })
        guard case .show(let showID) = show.id else { return XCTFail("Expected a series card") }
        let episodes = LibraryPosterEntry.episodes(videos, showID: showID)
        XCTAssertEqual(episodes.map(\.episodeNumber), [1, 3, 7])
        // Every native item-menu surface projects the same exact action target.
        let currentFolders = try await store.folders()
        let episode = try XCTUnwrap(episodes.first { LibraryVideoCard.isInProgress($0) })
        let groupMenu = try XCTUnwrap(LibraryItemActionContext(selection: .show(showID), rows: videos, folders: currentFolders, canPlay: { _ in true }))
        XCTAssertEqual(groupMenu.commands.compactMap(\.action), [.play, .toggleWatched, .getInfo, .copyMetadata, .showInFinder, .notMovieOrShow, .removeFromLibrary, .moveToTrash, .deletePermanently])
        XCTAssertEqual(groupMenu.videos.count, 3)
        XCTAssertEqual(groupMenu.removalTitle, "Remove Show from Library…")
        XCTAssertTrue(groupMenu.commands.first { $0.action == .toggleWatched }?.title.hasPrefix("Mark All Episodes") == true)
        let singleMenu = try XCTUnwrap(LibraryItemActionContext(selection: .video(episode.id, activityID: episode.id), rows: videos, folders: currentFolders, canPlay: { _ in true }))
        XCTAssertEqual(singleMenu.commands.compactMap(\.action), [.play, .startOver, .removeContinueWatching, .toggleWatched, .getInfo, .copyMetadata, .showInFinder, .notMovieOrShow, .removeFromLibrary, .moveToTrash, .deletePermanently])
        XCTAssertEqual(singleMenu.selection.target, .video(episode.id))
        XCTAssertEqual(singleMenu.removalTitle, "Remove from Library…")
        let offlineMenu = try XCTUnwrap(LibraryItemActionContext(selection: .video(episode.id), rows: videos, folders: currentFolders, canPlay: { _ in false }))
        XCTAssertEqual(Set(offlineMenu.commands.filter { $0.action != nil && !$0.enabled }.compactMap(\.action)), [.play, .startOver, .showInFinder, .moveToTrash, .deletePermanently])
        XCTAssertFalse(offlineMenu.snapshot().canReveal)
        XCTAssertTrue(offlineMenu.snapshot().fileRows.contains { $0.label == "File Name" })
        XCTAssertFalse(offlineMenu.snapshot().fileRows.contains { $0.label == "Resolution" })
        let movieMenu = try XCTUnwrap(LibraryItemActionContext(selection: LibraryItemSelection(movie), rows: videos, folders: currentFolders, canPlay: { _ in true }))
        XCTAssertFalse(movieMenu.commands.contains { $0.action == .startOver || $0.action == .removeContinueWatching || $0.action == .ignoreFile })
        XCTAssertEqual(movieMenu.removalTitle, "Remove from Library…")
        XCTAssertEqual(movieMenu.snapshot().detailRows.first { $0.label == "Playback" }?.value, "Unwatched")
        let seasons = LibrarySeriesPage.seasons(for: episodes)
        XCTAssertEqual(seasons.map(\.title), ["Season 1", "Season 2"])
        XCTAssertEqual(seasons.last?.episodes.map(\.episodeNumber), [3, 7])
        let pilot = try XCTUnwrap(episodes.first { $0.episodeNumber == 3 })
        XCTAssertEqual(LibrarySeriesPage.episodeName(pilot), "Pilot")
        XCTAssertEqual(LibrarySeriesPage.episodeNumberLabel(pilot), "Season 2 · Episode 3")
        let untitled = try XCTUnwrap(episodes.first { $0.episodeNumber == 7 })
        XCTAssertNil(LibrarySeriesPage.episodeName(untitled))
        XCTAssertFalse(LibraryVideoCard.isInProgress(untitled))
        XCTAssertTrue(posters.contains { $0.video.kind == "movie" && $0.showTitle == nil })
        let moviePoster = try XCTUnwrap(posters.first { $0.video.kind == "movie" })
        XCTAssertEqual(moviePoster.portraitStatus, .new)
        XCTAssertEqual(moviePoster.detailDestination, .video(moviePoster.video.id))
        XCTAssertEqual(show.detailDestination, .series(showID))

        XCTAssertEqual(LibraryVideoCard.timeLeft(pilot), "20m left")
        XCTAssertEqual(LibrarySeriesPage.episodeCardLabel(pilot), "Episode 3")
        let seriesCard = LibraryVideoCard.continueWatching(video: pilot, title: LibrarySeriesPage.episodeCardLabel(pilot), showType: false, seasonEpisode: true) {}
        let homeCard = LibraryVideoCard.continueWatching(video: pilot) {}
        let seriesImage = try XCTUnwrap(ImageRenderer(content: seriesCard).cgImage)
        let homeImage = try XCTUnwrap(ImageRenderer(content: homeCard).cgImage)
        XCTAssertEqual(seriesImage.width, 294)
        XCTAssertEqual(seriesImage.height, 196)
        func bottomStrip(of image: CGImage) throws -> Data {
            let bottom = try XCTUnwrap(image.cropping(to: CGRect(x: 0, y: 146, width: 294, height: 50)))
            return try XCTUnwrap(NSBitmapImageRep(cgImage: bottom).representation(using: .png, properties: [:]))
        }
        XCTAssertEqual(try bottomStrip(of: seriesImage), try bottomStrip(of: homeImage),
                       "The play icon, progress, and time remaining must render identically")
        var episodeSelection: ([Int64], Bool)?
        let episodeCard = LibraryEpisodeCard(episode: pilot, canPlay: true, markWatched: { episodeSelection = ($0, $1) }) {}
        XCTAssertEqual(episodeCard.actionTitle, "Mark as Watched")
        XCTAssertNil(LibraryEpisodeCard.totalRuntime(for: pilot, probed: 3750.94), "Partial playback retains existing remaining-time presentation")
        XCTAssertEqual(LibraryHeroPlaybackControls.episodeSubtitle(for: pilot), "Pilot")
        // Render the production artwork in both actual hover states. The
        // former below-title preview band stays clear; the existing fixed
        // playback strip must not move or change, even while the title zooms.
        let seasonCard = LibraryVideoCard.continueWatching(video: pilot,
            title: LibrarySeriesPage.episodeCardLabel(pilot), hasMenu: true, showType: false, seasonEpisode: true) {}
        let resting = try XCTUnwrap(ImageRenderer(content: seasonCard.artwork(hovered: false)
            .environment(\.colorScheme, .dark)).cgImage)
        let hovered = try XCTUnwrap(ImageRenderer(content: seasonCard.artwork(hovered: true)
            .environment(\.colorScheme, .dark)).cgImage)
        XCTAssertEqual(resting.width, 294)
        XCTAssertEqual(resting.height, 196)
        XCTAssertEqual(hovered.width, resting.width)
        XCTAssertEqual(hovered.height, resting.height)
        for image in [resting, hovered] {
            let bitmap = NSBitmapImageRep(cgImage: image)
            let brightPreviewPixels = (119..<146).reduce(0) { total, y in
                total + (12..<282).filter { x in
                    guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { return false }
                    return max(color.redComponent, color.greenComponent, color.blueComponent) > 0.45
                }.count
            }
            XCTAssertEqual(brightPreviewPixels, 0, "The former title/audio hover preview band is empty")
        }
        // The bottom controls remain stationary. Crop individual foreground
        // glyph geometry instead of comparing artwork pixels, which subtly zoom.
        func brightControlPixels(_ image: CGImage) -> Set<Int> {
            let bitmap = NSBitmapImageRep(cgImage: image)
            return Set((158..<196).flatMap { y in (12..<250).compactMap { x in
                guard let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB),
                      min(c.redComponent, c.greenComponent, c.blueComponent) > 0.75 else { return nil as Int? }
                return y * 294 + x
            } })
        }
        XCTAssertFalse(brightControlPixels(resting).isEmpty)
        XCTAssertEqual(brightControlPixels(resting), brightControlPixels(hovered))
        XCTAssertEqual(LibraryHeroPlaybackControls.metadataRows(for: pilot).first, ["Season 2 · Episode 3"])
        XCTAssertEqual(LibraryHeroPlaybackControls.metadataRows(for: pilot).last, ["30m", "20m left"])
        episodeCard.toggleWatched()
        XCTAssertEqual(episodeSelection?.0, [pilot.id])
        XCTAssertEqual(episodeSelection?.1, true)
        let episodeImage = try XCTUnwrap(ImageRenderer(content: episodeCard).cgImage)
        XCTAssertEqual(episodeImage.width, homeImage.width)
        XCTAssertEqual(episodeImage.height, homeImage.height)

        try await store.updateContinueWatching(pilot.id, action: .remove)
        let dismissed = try await store.indexedVideos()
        XCTAssertNil(LibraryPosterEntry.grouped(dismissed).first { $0.showTitle != nil }?.portraitStatus)
        let priorEpisode = try XCTUnwrap(LibrarySeriesPage.featuredEpisode(in: LibraryPosterEntry.episodes(dismissed, showID: showID), canPlay: { $0.isOnline }))
        XCTAssertEqual(priorEpisode.id, pilot.id, "Shelf dismissal does not change series detail progression")
        let currentHeroTarget = LibraryHeroWatchedTarget(video: priorEpisode)
        XCTAssertEqual(currentHeroTarget.ids, [pilot.id])
        XCTAssertTrue(currentHeroTarget.nextWatched)
        try await store.setWatched(currentHeroTarget.ids, watched: currentHeroTarget.nextWatched)
        let mixed = try await store.indexedVideos()
        XCTAssertTrue(try XCTUnwrap(mixed.first { $0.id == pilot.id }).isWatched)
        XCTAssertTrue(mixed.filter { $0.showID == showID && $0.id != pilot.id }.allSatisfy { !$0.isWatched })
        XCTAssertEqual(LibrarySeriesPage.featuredEpisode(in: LibraryPosterEntry.episodes(mixed, showID: showID), canPlay: { $0.isOnline })?.id, untitled.id)
        XCTAssertNil(LibraryPosterEntry.grouped(mixed).first { $0.showTitle != nil }?.portraitStatus)
        let scopedShow = try XCTUnwrap(LibraryPosterEntry.grouped([show.video], allVideos: mixed).first)
        XCTAssertEqual(Set(scopedShow.watchedTargetIDs), Set(episodes.map(\.id)))
        let seriesHeroTarget = LibraryHeroWatchedTarget(video: try XCTUnwrap(mixed.first { $0.id == untitled.id }))
        XCTAssertEqual(seriesHeroTarget.ids, [untitled.id])
        XCTAssertEqual(seriesHeroTarget.actionTitle, "Mark as Watched", "The next displayed episode uses its own stored state")
        let movieHeroTarget = LibraryHeroWatchedTarget(video: moviePoster.video)
        XCTAssertEqual(movieHeroTarget.ids, [moviePoster.video.id])
        XCTAssertEqual(movieHeroTarget.actionTitle, "Mark as Watched")
        XCTAssertNil(LibraryHeroPlaybackControls.episodeSubtitle(for: moviePoster.video))
        XCTAssertEqual(LibraryHeroPlaybackControls.metadataRows(for: moviePoster.video), [["2024"]])
        XCTAssertEqual(LibraryHeroPlaybackControls.metadataRows(for: moviePoster.video, probedDuration: 7500), [["2024"], ["2h 5m"]])
        XCTAssertEqual(moviePoster.watchedTargetIDs, [moviePoster.video.id])
        try await store.setWatched(scopedShow.watchedTargetIDs + scopedShow.watchedTargetIDs, watched: true)
        let markedShow = try await store.indexedVideos()
        XCTAssertTrue(markedShow.filter { $0.showID == showID }.allSatisfy { $0.isWatched && $0.resumePosition == 0 })
        XCTAssertEqual(markedShow.first { $0.id == pilot.id }?.lastPlayedAt, pilot.lastPlayedAt)
        XCTAssertFalse(try XCTUnwrap(markedShow.first { $0.id == moviePoster.video.id }).isWatched)
        try await store.setWatched(moviePoster.watchedTargetIDs, watched: true)
        let watched = try await store.indexedVideos()
        XCTAssertTrue(LibraryPosterEntry.grouped(watched).allSatisfy { $0.portraitStatus == .watched })
        let representative = try XCTUnwrap(watched.first { $0.showID == showID })
        let watchedEpisode = try XCTUnwrap(watched.first { $0.id == pilot.id })
        let watchedEpisodeCard = LibraryEpisodeCard(episode: watchedEpisode, canPlay: true, markWatched: { episodeSelection = ($0, $1) }) {}
        XCTAssertEqual(watchedEpisodeCard.actionTitle, "Mark as Unwatched")
        XCTAssertNil(LibraryEpisodeCard.totalRuntime(for: watchedEpisode, probed: 3750.94), "Watched display remains as previously approved")
        watchedEpisodeCard.toggleWatched()
        XCTAssertEqual(episodeSelection?.0, [pilot.id])
        XCTAssertEqual(episodeSelection?.1, false)
        XCTAssertEqual(LibraryHeroWatchedTarget(video: representative).actionTitle, "Mark as Unwatched")
        let watchedMovie = try XCTUnwrap(watched.first { $0.id == moviePoster.video.id })
        XCTAssertEqual(LibraryHeroWatchedTarget(video: watchedMovie).actionTitle, "Mark as Unwatched")
        XCTAssertEqual(LibraryPosterEntry.grouped([representative], allVideos: watched).first?.portraitStatus, .watched)
        try await store.setWatched(scopedShow.watchedTargetIDs, watched: false)
        let unwatchedShow = try await store.indexedVideos()
        XCTAssertTrue(unwatchedShow.filter { $0.showID == showID }.allSatisfy { !$0.isWatched && $0.resumePosition == 0 })
        XCTAssertEqual(unwatchedShow.first { $0.id == pilot.id }?.lastPlayedAt, pilot.lastPlayedAt)
        XCTAssertNil(LibraryPosterEntry.grouped(unwatchedShow).first { $0.showTitle != nil }?.portraitStatus)
        XCTAssertTrue(try XCTUnwrap(unwatchedShow.first { $0.id == moviePoster.video.id }).isWatched)
        try await store.setWatched(moviePoster.watchedTargetIDs, watched: false)
        let unwatched = try await store.indexedVideos()
        XCTAssertEqual(LibraryPosterEntry.grouped(unwatched).first { $0.video.kind == "movie" }?.portraitStatus, .new)


        var navigation = LibraryNavigation()
        navigation.select(.recentlyAdded)
        navigation.openDetail(showID)
        XCTAssertEqual(navigation.detailID, showID)
        navigation.goBack()
        XCTAssertEqual(navigation.destination, .recentlyAdded)
        XCTAssertNil(navigation.detailID)
    }

    @MainActor
    func testImportedEpisodeResumeAppearsInContinueWatching() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let media = root.appendingPathComponent("Videos/Example Show/Season 01")
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = media.appendingPathComponent("Example Show S01E01.mkv")
        let second = media.appendingPathComponent("Example Show S01E02.mkv")
        try Data(repeating: 1, count: 1_100_001).write(to: first)
        try Data(repeating: 2, count: 1_100_002).write(to: second)
        let db = root.appendingPathComponent("Library.sqlite")
        let store = LibraryFolderStore(databaseURL: db)
        try await store.add(root.appendingPathComponent("Videos"))
        _ = try await store.scan()
        let defaultsName = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        defaults.set(450.0, forKey: "pos:" + second.path)
        let session = LibraryPlaybackSession(defaults: defaults, databaseURL: db)
        session.prepare()
        await withCheckedContinuation { continuation in session.flush { continuation.resume() } }
        var videos = try await store.indexedVideos()
        let imported = try XCTUnwrap(videos.first { $0.episodeNumber == 2 })
        XCTAssertEqual(imported.resumePosition, 450)
        XCTAssertNil(imported.lastPlayedAt)
        XCTAssertEqual(LibraryContinueWatchingEntry.entries(from: videos).map(\.video.id), [imported.id])
        XCTAssertEqual(LibrarySeriesProgress(videos).featured()?.id, imported.id)
        XCTAssertTrue(LibraryContinueWatchingEntry.entries(from: videos, canPlay: { _ in false }).isEmpty)
        try await store.updateContinueWatching(imported.id, action: .remove)
        videos = try await store.indexedVideos()
        XCTAssertTrue(LibraryContinueWatchingEntry.entries(from: videos).isEmpty)
        XCTAssertEqual(videos.first { $0.id == imported.id }?.resumePosition, 450)
        // A real, later play of episode 1 must take priority over the undated import.
        session.savePosition(path: first.path, position: 120, duration: 2400)
        await withCheckedContinuation { continuation in session.flush { continuation.resume() } }
        videos = try await store.indexedVideos()
        let played = try XCTUnwrap(videos.first { $0.episodeNumber == 1 })
        XCTAssertEqual(LibraryContinueWatchingEntry.entries(from: videos).map(\.video.id), [played.id])
        XCTAssertEqual(LibrarySeriesProgress(videos).featured()?.id, played.id)
    }

    @MainActor
    func testImportedUndatedEpisodeMarkWatchedAdvancesContinueWatchingAndHero() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let media = root.appendingPathComponent("Videos/Example Show/Season 01")
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = media.appendingPathComponent("Example Show S01E01.mkv")
        let second = media.appendingPathComponent("Example Show S01E02.mkv")
        let third = media.appendingPathComponent("Example Show S01E03.mkv")
        for (i, file) in [first, second, third].enumerated() {
            try Data(repeating: UInt8(i), count: 1_100_000 + i).write(to: file)
        }
        let db = root.appendingPathComponent("Library.sqlite")
        let store = LibraryFolderStore(databaseURL: db)
        try await store.add(root.appendingPathComponent("Videos"))
        _ = try await store.scan()
        let defaultsName = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        defaults.set(450.0, forKey: "pos:" + second.path)
        let session = LibraryPlaybackSession(defaults: defaults, databaseURL: db)
        session.prepare()
        await withCheckedContinuation { continuation in session.flush { continuation.resume() } }
        var videos = try await store.indexedVideos()
        let imported = try XCTUnwrap(videos.first { $0.episodeNumber == 2 })
        XCTAssertEqual(imported.resumePosition, 450)
        XCTAssertNil(imported.lastPlayedAt)
        XCTAssertEqual(LibraryContinueWatchingEntry.entries(from: videos).first?.video.episodeNumber, 2)
        XCTAssertEqual(LibrarySeriesProgress(videos).featured()?.episodeNumber, 2)
        XCTAssertEqual(LibraryHomeView.featuredVideo(in: videos)?.episodeNumber, 2)
        try await store.updateContinueWatching(imported.id, action: .markWatched)
        videos = try await store.indexedVideos()
        let watched = try XCTUnwrap(videos.first { $0.id == imported.id })
        XCTAssertTrue(watched.isWatched)
        XCTAssertEqual(watched.resumePosition, 0)
        XCTAssertNil(watched.lastPlayedAt)
        let queued = try XCTUnwrap(LibraryContinueWatchingEntry.entries(from: videos).first)
        XCTAssertEqual(queued.video.episodeNumber, 3)
        XCTAssertEqual(queued.activity.id, imported.id)
        XCTAssertEqual(LibrarySeriesProgress(videos).featured()?.episodeNumber, 3)
        XCTAssertEqual(LibraryHomeView.featuredVideo(in: videos)?.episodeNumber, 3)
        // Dismissing the queue excludes the show only from Home, not series details.
        try await store.updateContinueWatching(queued.activity.id, action: .remove)
        videos = try await store.indexedVideos()
        XCTAssertTrue(LibraryContinueWatchingEntry.entries(from: videos).isEmpty)
        XCTAssertEqual(LibrarySeriesProgress(videos).featured()?.episodeNumber, 3)
        XCTAssertNil(LibraryHomeView.featuredVideo(in: videos))
        // A real dated play of an older episode must still outrank undated watched evidence.
        session.savePosition(path: first.path, position: 120, duration: 2400)
        await withCheckedContinuation { continuation in session.flush { continuation.resume() } }
        videos = try await store.indexedVideos()
        XCTAssertEqual(LibraryContinueWatchingEntry.entries(from: videos).first?.video.episodeNumber, 1)
        XCTAssertEqual(LibrarySeriesProgress(videos).featured()?.episodeNumber, 1)
        XCTAssertEqual(LibraryHomeView.featuredVideo(in: videos)?.episodeNumber, 1)
        XCTAssertTrue(videos.first { $0.id == imported.id }?.isWatched == true)
    }

    @MainActor
    func testQueuedEpisodeMarkedWatchedSkipsDuplicateCopies() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let media = root.appendingPathComponent("Videos/Example Show/Season 01")
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = media.appendingPathComponent("Example Show S01E01.mkv")
        let secondA = media.appendingPathComponent("Example Show S01E02 1080p.mkv")
        let secondB = media.appendingPathComponent("Example Show S01E02 720p.mkv")
        let third = media.appendingPathComponent("Example Show S01E03.mkv")
        for (i, file) in [first, secondA, secondB, third].enumerated() {
            try Data(repeating: UInt8(i), count: 1_100_000 + i).write(to: file)
        }
        let db = root.appendingPathComponent("Library.sqlite")
        let store = LibraryFolderStore(databaseURL: db)
        try await store.add(root.appendingPathComponent("Videos"))
        _ = try await store.scan()
        let defaultsName = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let session = LibraryPlaybackSession(defaults: defaults, databaseURL: db)
        session.savePosition(path: first.path, position: 2350, duration: 2400)
        await withCheckedContinuation { continuation in session.flush { continuation.resume() } }
        var videos = try await store.indexedVideos()
        XCTAssertEqual(videos.filter { $0.episodeNumber == 2 }.count, 2)
        XCTAssertEqual(Set(videos.compactMap(\.showID)).count, 1)
        let queued = try XCTUnwrap(LibraryContinueWatchingEntry.entries(from: videos).first)
        XCTAssertEqual(queued.video.episodeNumber, 2)
        XCTAssertNil(queued.video.lastPlayedAt)
        XCTAssertEqual(LibraryContinueWatchingEntry.entries(from: videos, canPlay: { $0.episodeNumber != 2 }).first?.video.episodeNumber, 3)
        XCTAssertEqual(LibraryHomeView.featuredVideo(in: videos, canPlay: { $0.episodeNumber != 2 })?.episodeNumber, 3)
        try await store.updateContinueWatching(queued.video.id, action: .markWatched)
        videos = try await store.indexedVideos()
        XCTAssertEqual(videos.filter { $0.episodeNumber == 2 && $0.isWatched }.count, 1)
        XCTAssertEqual(LibraryContinueWatchingEntry.entries(from: videos).first?.video.episodeNumber, 3)
        XCTAssertEqual(LibrarySeriesProgress(videos).featured()?.episodeNumber, 3)
        XCTAssertEqual(LibraryHomeView.featuredVideo(in: videos)?.episodeNumber, 3)
        // Explicit playback of the other copy still resumes that actual file.
        let otherCopy = try XCTUnwrap(videos.first { $0.episodeNumber == 2 && !$0.isWatched })
        let otherURL = root.appendingPathComponent("Videos").appendingPathComponent(otherCopy.relativePath)
        session.savePosition(path: otherURL.path, position: 120, duration: 2400)
        await withCheckedContinuation { continuation in session.flush { continuation.resume() } }
        videos = try await store.indexedVideos()
        XCTAssertEqual(LibraryContinueWatchingEntry.entries(from: videos).first?.video.id, otherCopy.id)
    }

    @MainActor
    func testSeriesContinueWatchingFollowsLatestEpisodeAndNextUnwatched() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let media = root.appendingPathComponent("Videos")
        let season1 = media.appendingPathComponent("Example Show/Season 01")
        let season2 = media.appendingPathComponent("Example Show/Season 02")
        try FileManager.default.createDirectory(at: season1, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: season2, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let e3 = season1.appendingPathComponent("Example Show S01E03.mkv")
        let e4 = season1.appendingPathComponent("Example Show S01E04.mkv")
        let e5 = season2.appendingPathComponent("Example Show S02E01.mkv")
        for (i, file) in [e3, e4, e5].enumerated() {
            try Data(repeating: UInt8(i), count: 1_100_000 + i).write(to: file)
        }
        let db = root.appendingPathComponent("Library.sqlite")
        let store = LibraryFolderStore(databaseURL: db)
        try await store.add(media)
        _ = try await store.scan()
        let defaultsName = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let session = LibraryPlaybackSession(defaults: defaults, databaseURL: db)
        session.savePosition(path: e3.path, position: 1200, duration: 2400)
        await withCheckedContinuation { continuation in session.flush { continuation.resume() } }
        session.savePosition(path: e4.path, position: 600, duration: 2400)
        await withCheckedContinuation { continuation in session.flush { continuation.resume() } }
        var videos = try await store.indexedVideos()
        let episode4 = try XCTUnwrap(videos.first { $0.episodeNumber == 4 })
        let next = try XCTUnwrap(videos.first { $0.seasonNumber == 2 })
        XCTAssertEqual(LibraryContinueWatchingEntry.entries(from: videos).map(\.video.id), [episode4.id])
        XCTAssertEqual(LibrarySeriesProgress(videos).featured()?.id, episode4.id)
        XCTAssertEqual(LibraryHomeView.featuredVideo(in: videos)?.id, episode4.id)
        XCTAssertTrue(LibraryHomeView.visibleContinueWatching(in: videos, hero: episode4).isEmpty)
        let featured = try XCTUnwrap(LibraryHomeView.continueWatchingPresentation(in: videos, hero: episode4).featured)
        XCTAssertEqual(featured.target(for: .remove).id, episode4.id)
        XCTAssertEqual(featured.target(for: .markWatched).id, episode4.id)
        XCTAssertNil(LibraryHomeView.continueWatchingPresentation(in: videos, hero: episode4, canPlay: { _ in false }).featured)
        try await store.updateContinueWatching(featured.target(for: .remove).id, action: .remove)
        videos = try await store.indexedVideos()
        let dismissed = try XCTUnwrap(videos.first { $0.id == episode4.id })
        XCTAssertEqual(dismissed.resumePosition, 600)
        XCTAssertEqual(LibrarySeriesProgress(videos).featured()?.id, episode4.id)
        XCTAssertNil(LibraryHomeView.featuredVideo(in: videos))
        XCTAssertNil(LibraryHomeView.continueWatchingPresentation(in: videos, hero: dismissed).featured)
        session.savePosition(path: e4.path, position: 601, duration: 2400)
        await withCheckedContinuation { continuation in session.flush { continuation.resume() } }
        videos = try await store.indexedVideos()
        XCTAssertEqual(LibraryHomeView.continueWatchingPresentation(in: videos, hero: LibraryHomeView.featuredVideo(in: videos)).featured?.video.id, episode4.id)
        let sameShow = LibraryHomeView.continueWatchingPresentation(in: videos, hero: videos.first { $0.episodeNumber == 3 })
        XCTAssertTrue(sameShow.shelf.isEmpty)
        XCTAssertEqual(sameShow.featured?.video.id, episode4.id, "The same series is represented only once, even with a different hero episode")
        XCTAssertEqual(LibraryHomeView.visibleContinueWatching(in: videos, hero: nil).map(\.video.id), [episode4.id])
        XCTAssertEqual(LibraryHeroPlaybackControls.metadataRows(for: episode4).first, ["Season 1 · Episode 4"])
        XCTAssertEqual(LibraryHeroPlaybackControls.metadataRows(for: episode4).last, ["40m", "30m left"])
        XCTAssertNil(LibraryHeroPlaybackControls.episodeSubtitle(for: episode4))
        XCTAssertEqual(videos.first { $0.episodeNumber == 3 }?.resumePosition, 1200)
        let currentEpisodeMenu = try XCTUnwrap(LibraryHomeView.continueWatchingPresentation(in: videos, hero: LibraryHomeView.featuredVideo(in: videos)).featured)
        try await store.updateContinueWatching(currentEpisodeMenu.target(for: .markWatched).id, action: .markWatched)
        videos = try await store.indexedVideos()
        let queued = try XCTUnwrap(LibraryContinueWatchingEntry.entries(from: videos).first)
        XCTAssertEqual(queued.video.id, next.id)
        XCTAssertEqual(queued.title, next.showTitle)
        XCTAssertEqual(queued.episodeLabel, "S2 E1")
        XCTAssertEqual(queued.activity.id, episode4.id)
        XCTAssertEqual(LibrarySeriesProgress(videos).featured()?.id, next.id)
        XCTAssertEqual(LibraryHomeView.featuredVideo(in: videos)?.id, next.id)
        XCTAssertFalse(LibraryVideoCard.isInProgress(next), "The next episode is a Play action")
        let nextPresentation = LibraryHomeView.continueWatchingPresentation(in: videos, hero: LibraryHomeView.featuredVideo(in: videos))
        XCTAssertTrue(nextPresentation.shelf.isEmpty, "The featured show must not repeat on the shelf, even for Play")
        let nextHeroMenu = try XCTUnwrap(nextPresentation.featured)
        XCTAssertEqual(nextHeroMenu.video.id, next.id)
        XCTAssertEqual(nextHeroMenu.target(for: .remove).id, episode4.id)
        XCTAssertEqual(nextHeroMenu.target(for: .markWatched).id, next.id)
        XCTAssertEqual(queued.target(for: .remove).id, episode4.id)
        XCTAssertEqual(queued.target(for: .markWatched).id, next.id)
        XCTAssertEqual(videos.first { $0.episodeNumber == 3 }?.isWatched, false, "Episode action must not mark the whole show watched")
        XCTAssertEqual(LibraryHeroPlaybackControls.metadataRows(for: next), [["Season 2 · Episode 1"]])
        XCTAssertEqual(LibraryHeroPlaybackControls.metadataRows(for: next, probedDuration: 2400), [["Season 2 · Episode 1"], ["40m"]])
        XCTAssertNil(LibraryHeroPlaybackControls.episodeSubtitle(for: next))
        try await store.updateContinueWatching(nextHeroMenu.target(for: .remove).id, action: .remove)
        videos = try await store.indexedVideos()
        XCTAssertTrue(LibraryContinueWatchingEntry.entries(from: videos).isEmpty)
        XCTAssertEqual(LibrarySeriesProgress(videos).featured()?.id, next.id)
        XCTAssertNil(LibraryHomeView.featuredVideo(in: videos))
        session.savePosition(path: e5.path, position: 120, duration: 2400)
        await withCheckedContinuation { continuation in session.flush { continuation.resume() } }
        videos = try await store.indexedVideos()
        XCTAssertEqual(LibraryContinueWatchingEntry.entries(from: videos).map(\.video.id), [next.id])
        XCTAssertEqual(LibrarySeriesProgress(videos).featured()?.id, next.id)
        try await store.updateContinueWatching(next.id, action: .markWatched)
        videos = try await store.indexedVideos()
        XCTAssertTrue(LibraryContinueWatchingEntry.entries(from: videos).isEmpty)

        // Other series and movies must retain their queue entries.
        let otherFolder = media.appendingPathComponent("Other Show/Season 01")
        try FileManager.default.createDirectory(at: otherFolder, withIntermediateDirectories: true)
        let other = otherFolder.appendingPathComponent("Other Show S01E01.mkv")
        let movie = media.appendingPathComponent("Other Movie (2024).mkv")
        for (index, file) in [other, movie].enumerated() {
            try Data(repeating: UInt8(index + 9), count: 1_100_020 + index).write(to: file)
        }
        _ = try await store.scan()
        for file in [other, movie, e5] {
            session.savePosition(path: file.path, position: 140, duration: 2400)
            await withCheckedContinuation { continuation in session.flush { continuation.resume() } }
        }
        videos = try await store.indexedVideos()
        let otherIDs = Set(videos.filter { $0.relativePath.hasSuffix(other.lastPathComponent) || $0.relativePath.hasSuffix(movie.lastPathComponent) }.map(\.id))
        XCTAssertEqual(otherIDs.count, 2)
        XCTAssertEqual(LibraryHomeView.featuredVideo(in: videos)?.id, next.id)
        let finalPresentation = LibraryHomeView.continueWatchingPresentation(in: videos, hero: LibraryHomeView.featuredVideo(in: videos))
        XCTAssertEqual(Set(finalPresentation.shelf.map(\.video.id)), otherIDs)
        XCTAssertEqual(finalPresentation.featured?.video.id, next.id)
        XCTAssertEqual(LibraryContinueWatchingEntry.entries(from: videos).count, 3, "Presentation does not dismiss any queue records")
    }

    @MainActor
    func testPlaybackReturnRefreshesHeroAfterCheckpointWithoutScan() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let media = root.appendingPathComponent("Videos")
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let older = media.appendingPathComponent("Older Movie (2020).mkv")
        let latest = media.appendingPathComponent("Latest Movie (2024).mkv")
        try Data(repeating: 1, count: 1_100_001).write(to: older)
        try Data(repeating: 2, count: 1_100_002).write(to: latest)
        let db = root.appendingPathComponent("Library.sqlite")
        let defaultsName = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let session = LibraryPlaybackSession(defaults: defaults, databaseURL: db)
        let store = LibraryFolderStore(databaseURL: db)
        try await store.add(media)
        _ = try await store.scan()
        let scanner = LibraryScanActions(store: store)
        let refreshed = expectation(description: "Playback checkpoint is ready for Home")
        let observation = scanner.$playbackRevision.dropFirst().sink { _ in refreshed.fulfill() }
        defer { observation.cancel() }

        session.savePosition(path: older.path, position: 100, duration: 1800)
        session.savePosition(path: latest.path, position: 1590, duration: 1600)
        scanner.reloadAfterPlayback(using: session)
        await fulfillment(of: [refreshed], timeout: 2)

        let videos = try await store.indexedVideos()
        let latestVideo = try XCTUnwrap(videos.first { $0.relativePath == latest.lastPathComponent })
        XCTAssertTrue(latestVideo.isWatched)
        let olderVideo = try XCTUnwrap(videos.first { $0.relativePath == older.lastPathComponent })
        XCTAssertEqual(LibraryHomeView.featuredVideo(in: videos)?.id, olderVideo.id)
        XCTAssertTrue(LibraryHomeView.visibleContinueWatching(in: videos, hero: LibraryHomeView.featuredVideo(in: videos)).isEmpty)
        XCTAssertTrue(LibraryHomeView.visibleContinueWatching(in: videos, hero: olderVideo).isEmpty)
        XCTAssertEqual(LibraryContinueWatchingEntry.entries(from: videos).map(\.video.id), [olderVideo.id], "Display exclusion never dismisses playback state")
        session.savePosition(path: older.path, position: 101, duration: 1800)
        await withCheckedContinuation { continuation in session.flush { continuation.resume() } }
        var refreshedVideos = try await store.indexedVideos()
        let hero = try XCTUnwrap(LibraryHomeView.featuredVideo(in: refreshedVideos))
        XCTAssertEqual(hero.id, olderVideo.id)
        let presentation = LibraryHomeView.continueWatchingPresentation(in: refreshedVideos, hero: hero)
        let featured = try XCTUnwrap(presentation.featured)
        XCTAssertTrue(presentation.shelf.isEmpty)
        XCTAssertEqual(featured.target(for: .remove).id, olderVideo.id)
        XCTAssertEqual(featured.target(for: .markWatched).id, olderVideo.id)
        try await store.updateContinueWatching(featured.target(for: .remove).id, action: .remove)
        refreshedVideos = try await store.indexedVideos()
        let dismissed = try XCTUnwrap(refreshedVideos.first { $0.id == olderVideo.id })
        XCTAssertEqual(dismissed.resumePosition, 101)
        XCTAssertEqual(LibraryHomeView.featuredVideo(in: refreshedVideos)?.id, latestVideo.id)
        XCTAssertNil(LibraryHomeView.featuredVideo(in: [dismissed]))
        XCTAssertNil(LibraryHomeView.continueWatchingPresentation(in: refreshedVideos, hero: dismissed).featured)
        session.savePosition(path: latest.path, position: 120, duration: 1600)
        await withCheckedContinuation { continuation in session.flush { continuation.resume() } }
        session.savePosition(path: older.path, position: 102, duration: 1800)
        await withCheckedContinuation { continuation in session.flush { continuation.resume() } }
        refreshedVideos = try await store.indexedVideos()
        XCTAssertEqual(LibraryHomeView.featuredVideo(in: refreshedVideos)?.id, olderVideo.id)
        let nextEligible = try XCTUnwrap(LibraryHomeView.continueWatchingPresentation(in: refreshedVideos, hero: LibraryHomeView.featuredVideo(in: refreshedVideos)).featured)
        XCTAssertEqual(nextEligible.video.id, olderVideo.id)
        try await store.updateContinueWatching(nextEligible.target(for: .remove).id, action: .remove)
        refreshedVideos = try await store.indexedVideos()
        XCTAssertEqual(LibraryHomeView.featuredVideo(in: refreshedVideos)?.id, latestVideo.id)
        XCTAssertEqual(scanner.revision, 0, "Playback must not trigger a scan")
        XCTAssertFalse(scanner.isScanning)
    }

    @MainActor
    func testTinyPlaybackProgressRendersAsRoundDot() async throws {
        let tiny = 0.01
        XCTAssertEqual(LibraryCardProgressTrack.fillWidth(for: 0), 0)
        XCTAssertEqual(LibraryCardProgressTrack.height, 4)
        XCTAssertEqual(LibraryCardProgressTrack.fillWidth(for: tiny), 4)
        XCTAssertEqual(LibraryCardProgressTrack.fillWidth(for: 0.5), 18)
        XCTAssertEqual(LibraryCardProgressTrack.fillWidth(for: 1), 36)

        let renderer = ImageRenderer(content: LibraryCardProgressTrack(progress: tiny).background(.black))
        renderer.scale = 4
        let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
        func isWhite(_ x: Int, _ y: Int) -> Bool {
            (bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB)?.redComponent ?? 0) > 0.95
        }
        XCTAssertEqual(bitmap.pixelsWide, 36 * 4)
        XCTAssertEqual(bitmap.pixelsHigh, 4 * 4)
        XCTAssertTrue(isWhite(8, 8), "The positive fill must have a visibly white center")
        XCTAssertFalse(isWhite(0, 0), "Its leading corner should stay rounded")
        XCTAssertFalse(isWhite(15, 0), "Its trailing corner should stay rounded")
        XCTAssertFalse(isWhite(19, 8), "A tiny value must not fill beyond the end cap")
        for (progress, expectedWhite) in [(0.0, false), (0.5, false), (1.0, true)] {
            let sample = ImageRenderer(content: LibraryCardProgressTrack(progress: progress).background(.black))
            sample.scale = 4
            let rendered = NSBitmapImageRep(cgImage: try XCTUnwrap(sample.cgImage))
            XCTAssertEqual(rendered.pixelsWide, 36 * 4)
            XCTAssertEqual(rendered.pixelsHigh, 4 * 4)
            let leadingWhite = (rendered.colorAt(x: 8, y: 8)?.usingColorSpace(.deviceRGB)?.redComponent ?? 0) > 0.95
            let trailingWhite = (rendered.colorAt(x: 120, y: 8)?.usingColorSpace(.deviceRGB)?.redComponent ?? 0) > 0.95
            XCTAssertEqual(leadingWhite, progress > 0)
            XCTAssertEqual(trailingWhite, expectedWhite)
            if progress == 0.5 {
                XCTAssertGreaterThan(rendered.colorAt(x: 60, y: 8)?.usingColorSpace(.deviceRGB)?.redComponent ?? 0, 0.95)
                XCTAssertLessThan(rendered.colorAt(x: 80, y: 8)?.usingColorSpace(.deviceRGB)?.redComponent ?? 1, 0.95)
            }
        }
    }

    @MainActor
    func testMissingLatestEpisodeDoesNotChangeSeriesProgressionFromHome() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("Videos")
        let season = folder.appendingPathComponent("Example Show/Season 01")
        try FileManager.default.createDirectory(at: season, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = season.appendingPathComponent("Example Show S01E01.mkv")
        let second = season.appendingPathComponent("Example Show S01E02.mkv")
        let third = season.appendingPathComponent("Example Show S01E03.mkv")
        for (index, file) in [first, second, third].enumerated() {
            try Data(repeating: UInt8(index), count: 1_100_000 + index).write(to: file)
        }
        let db = root.appendingPathComponent("Library.sqlite")
        let store = LibraryFolderStore(databaseURL: db)
        try await store.add(folder)
        let sibling = root.appendingPathComponent("Other Videos")
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: false)
        try await store.add(sibling)
        _ = try await store.scan()
        let defaultsName = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let session = LibraryPlaybackSession(defaults: defaults, databaseURL: db)
        session.savePosition(path: first.path, position: 2350, duration: 2400)
        await withCheckedContinuation { continuation in session.flush { continuation.resume() } }
        session.savePosition(path: second.path, position: 120, duration: 2400)
        await withCheckedContinuation { continuation in session.flush { continuation.resume() } }
        let original = try await store.indexedVideos()
        let episode1 = try XCTUnwrap(original.first { $0.episodeNumber == 1 })
        let episode2 = try XCTUnwrap(original.first { $0.episodeNumber == 2 })
        let episode3 = try XCTUnwrap(original.first { $0.episodeNumber == 3 })
        let showID = try XCTUnwrap(episode2.showID)
        XCTAssertTrue(episode1.isWatched)
        XCTAssertFalse(episode2.isWatched)
        XCTAssertGreaterThan(try XCTUnwrap(episode2.lastPlayedAt), try XCTUnwrap(episode1.lastPlayedAt))
        XCTAssertEqual(LibraryHomeView.featuredVideo(in: original)?.id, episode2.id)
        XCTAssertEqual(LibrarySeriesPage.featuredEpisode(in: original, canPlay: { $0.isOnline })?.id, episode2.id)
        // Folder availability can block every otherwise-present episode.
        XCTAssertEqual(LibrarySeriesPage.featuredEpisode(in: original, canPlay: { _ in false })?.id, episode2.id)
        let saved = try await store.saveTrackMetadata(.init(audio: ["English"], subtitles: [], duration: 2400), for: episode2)
        XCTAssertTrue(saved)

        // A scoped scan cannot rule out a move to another registered folder.
        // Until a complete scan proves absence, retain missing detail records.
        try FileManager.default.removeItem(at: second)
        _ = try await store.scan(episode2.folderID)
        let browse = try await store.indexedVideos()
        let details = try await store.indexedVideos(includingMissingFor: .show(showID))
        XCTAssertEqual(Set(browse.map(\.id)), [episode1.id, episode3.id])
        XCTAssertEqual(Set(details.map(\.id)), [episode1.id, episode2.id, episode3.id])
        let missing = try XCTUnwrap(details.first { $0.id == episode2.id })
        XCTAssertTrue(missing.isMissing)
        XCTAssertEqual(missing.resumePosition, 120)
        XCTAssertEqual(missing.trackMetadata?.audio, ["English"])
        XCTAssertEqual(LibraryHomeView.featuredVideo(in: browse)?.id, episode3.id)
        XCTAssertEqual(LibrarySeriesPage.featuredEpisode(in: details, canPlay: { $0.isOnline })?.id, episode3.id)

        // If a scoped scan finds no playable files, keep cached last-played
        // details until the remaining registered roots can be checked.
        let heldFirst = root.appendingPathComponent("held-first.mkv")
        let heldThird = root.appendingPathComponent("held-third.mkv")
        try FileManager.default.moveItem(at: first, to: heldFirst)
        try FileManager.default.moveItem(at: third, to: heldThird)
        _ = try await store.scan(episode2.folderID)
        let allMissing = try await store.indexedVideos(includingMissingFor: .show(showID))
        XCTAssertEqual(allMissing.count, 3)
        XCTAssertTrue(allMissing.allSatisfy(\.isMissing))
        let fallback = try XCTUnwrap(LibrarySeriesPage.featuredEpisode(in: allMissing, canPlay: { $0.isOnline }))
        XCTAssertEqual(fallback.id, episode2.id)
        XCTAssertEqual(fallback.resumePosition, 120)
        XCTAssertEqual(fallback.trackMetadata?.audio, ["English"])

        // A complete scan now verifies E2 is absent. Returning E1 and E3
        // keeps their identities and progression, but E2's data is purged.
        try FileManager.default.moveItem(at: heldFirst, to: first)
        try FileManager.default.moveItem(at: heldThird, to: third)
        _ = try await store.scan()
        let confirmedBrowse = try await store.indexedVideos()
        let confirmedDetails = try await store.indexedVideos(includingMissingFor: .show(showID))
        XCTAssertEqual(Set(confirmedBrowse.map(\.id)), [episode1.id, episode3.id])
        XCTAssertEqual(Set(confirmedDetails.map(\.id)), [episode1.id, episode3.id])
        XCTAssertTrue(try XCTUnwrap(confirmedDetails.first { $0.id == episode1.id }).isWatched)
        XCTAssertEqual(LibraryHomeView.featuredVideo(in: confirmedBrowse)?.id, episode3.id)
        XCTAssertEqual(LibrarySeriesPage.featuredEpisode(in: confirmedDetails, canPlay: { $0.isOnline })?.id, episode3.id)
        let reader = try DatabaseQueue(path: db.path)
        try await reader.read { connection in
            XCTAssertEqual(try Int.fetchOne(connection, sql: "SELECT count(*) FROM media_file WHERE id = ?", arguments: [episode2.id]), 0)
            XCTAssertEqual(try Int.fetchOne(connection, sql: "SELECT count(*) FROM playback_state WHERE media_file_id = ?", arguments: [episode2.id]), 0)
        }
    }

    @MainActor
    func testUnavailableDetailsRetainKnownMetadataAndRestorePlayback() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("Videos")
        let season = folder.appendingPathComponent("Audit Series/Season 01")
        try FileManager.default.createDirectory(at: season, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let movieURL = folder.appendingPathComponent("Audit Movie (2024).mkv")
        let episodeURL = season.appendingPathComponent("Audit Series S01E01.mkv")
        try Data(repeating: 7, count: 1_100_001).write(to: movieURL)
        try Data(repeating: 8, count: 1_100_002).write(to: episodeURL)
        let db = root.appendingPathComponent("library.sqlite")
        let store = LibraryFolderStore(databaseURL: db)
        try await store.add(folder)
        let sibling = root.appendingPathComponent("Other Videos")
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: false)
        try await store.add(sibling)
        _ = try await store.scan()
        let initial = try await store.indexedVideos()
        let movie = try XCTUnwrap(initial.first { $0.kind == "movie" })
        let episode = try XCTUnwrap(initial.first { $0.kind == "episode" })
        let showID = try XCTUnwrap(episode.showID)
        let defaultsName = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let session = LibraryPlaybackSession(defaults: defaults, databaseURL: db)
        session.savePosition(path: movieURL.path, position: 120, duration: 2400)
        await withCheckedContinuation { continuation in session.flush { continuation.resume() } }
        for row in initial {
            let saved = try await store.saveTrackMetadata(.init(audio: ["English"], subtitles: ["English"], duration: 2400), for: row)
            XCTAssertTrue(saved)
        }
        // Mock an unavailable drive without changing actual mounted volumes.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        process.arguments = [db.path, "UPDATE media_file SET state = 'offline'"]
        try process.run(); process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let offline = try await store.indexedVideos()
        XCTAssertTrue(offline.allSatisfy { !$0.isOnline && !$0.isMissing && $0.mediaDuration == 2400 })
        let offlineMovie = try XCTUnwrap(offline.first { $0.id == movie.id })
        let offlineEpisode = try XCTUnwrap(offline.first { $0.id == episode.id })
        XCTAssertNil(LibraryHomeView.featuredVideo(in: offline))
        XCTAssertEqual(LibraryHomeView.emptyMessage(hasFolders: true, isScanning: false, allFoldersOffline: true), "Your Library folders are offline.")
        XCTAssertEqual(LibraryHomeView.emptyMessage(hasFolders: true, isScanning: false, allFoldersOffline: false), "No videos available.")
        XCTAssertEqual(LibrarySeriesPage.featuredEpisode(in: [offlineEpisode], canPlay: { $0.isOnline })?.id, episode.id)
        XCTAssertEqual(LibraryHeroPlaybackControls.availabilityReason(for: offlineMovie, folderAvailable: false), "Folder is offline")

        func facts(_ row: LibraryFolderStore.IndexedVideo) -> [String] {
            LibraryDisplayMetadata.fileInfo(relativePath: row.relativePath, fileSize: row.fileSize, folderPath: folder.path)
        }
        for row in [offlineMovie, offlineEpisode] {
            XCTAssertEqual(LibraryDetailFacts.fields(fileInfo: facts(row), tracks: row.trackMetadata), [
                .init(label: "Audio", value: "English"),
                .init(label: "Subtitles", value: "English"),
                .init(label: "File", value: facts(row).joined(separator: " · "))
            ])
        }
        func render<V: View>(_ view: V) throws {
            let host = NSHostingView(rootView: view.frame(width: 1000, height: 720))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 720), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.close() }
            host.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            XCTAssertGreaterThan(try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).count, 1000)
        }
        func moviePage(_ row: LibraryFolderStore.IndexedVideo, folderAvailable: Bool) -> some View {
            LibraryMoviePage(video: row, heroHeight: .constant(0), scrollOffset: .constant(0),
                             canPlay: { folderAvailable && $0.isOnline }, play: { _ in XCTFail("Rendering cannot start playback") },
                             back: {}, loadTracks: { _ in nil }, markWatched: { _,_ in }, fileInfo: facts,
                             availabilityReason: { LibraryHeroPlaybackControls.availabilityReason(for: $0, folderAvailable: folderAvailable) })
        }
        func seriesPage(_ row: LibraryFolderStore.IndexedVideo, folderAvailable: Bool) -> some View {
            LibrarySeriesPage(episodes: [row], heroHeight: .constant(0), scrollOffset: .constant(0),
                              canPlay: { folderAvailable && $0.isOnline }, play: { _ in XCTFail("Rendering cannot start playback") },
                              back: {}, loadTracks: { _ in nil }, markWatched: { _,_ in }, fileInfo: facts,
                              availabilityReason: { LibraryHeroPlaybackControls.availabilityReason(for: $0, folderAvailable: folderAvailable) })
        }
        try render(moviePage(offlineMovie, folderAvailable: false))
        try render(seriesPage(offlineEpisode, folderAvailable: false))
        _ = try await store.scan()
        let restored = try await store.indexedVideos()
        XCTAssertTrue(restored.allSatisfy { $0.isOnline && $0.mediaDuration == 2400 })
        let heldMovie = root.appendingPathComponent("held-movie.mkv")
        let heldEpisode = root.appendingPathComponent("held-episode.mkv")
        try FileManager.default.moveItem(at: movieURL, to: heldMovie)
        try FileManager.default.moveItem(at: episodeURL, to: heldEpisode)
        // Incomplete coverage retains cached details for a possible move.
        _ = try await store.scan(movie.folderID)
        let ordinary = try await store.indexedVideos()
        XCTAssertTrue(ordinary.isEmpty, "Missing records must not reappear in ordinary browse")
        let movieDetailRows = try await store.indexedVideos(includingMissingFor: .video(movie.id))
        let seriesDetailRows = try await store.indexedVideos(includingMissingFor: .show(showID))
        XCTAssertEqual(movieDetailRows.map(\.id), [movie.id])
        XCTAssertEqual(seriesDetailRows.map(\.id), [episode.id])
        let missingMovie = try XCTUnwrap(movieDetailRows.first)
        let missingEpisode = try XCTUnwrap(seriesDetailRows.first)
        XCTAssertTrue(missingMovie.isMissing && missingEpisode.isMissing)
        XCTAssertEqual(missingMovie.title, movie.title)
        XCTAssertEqual(missingMovie.resumePosition, 120)
        XCTAssertEqual(missingMovie.trackMetadata?.audio, ["English"])
        XCTAssertEqual(missingEpisode.mediaDuration, 2400)
        XCTAssertEqual(LibraryDetailFacts.fields(fileInfo: facts(missingMovie), tracks: missingMovie.trackMetadata),
                       LibraryDetailFacts.fields(fileInfo: facts(offlineMovie), tracks: offlineMovie.trackMetadata))
        XCTAssertEqual(LibraryDetailFacts.fields(fileInfo: facts(missingEpisode), tracks: missingEpisode.trackMetadata),
                       LibraryDetailFacts.fields(fileInfo: facts(offlineEpisode), tracks: offlineEpisode.trackMetadata))
        XCTAssertEqual(LibraryHeroPlaybackControls.availabilityReason(for: missingMovie, folderAvailable: true), "File is missing")
        XCTAssertEqual(LibrarySeriesPage.featuredEpisode(in: [missingEpisode], canPlay: { $0.isOnline })?.id, episode.id)
        try render(moviePage(missingMovie, folderAvailable: true))
        try render(seriesPage(missingEpisode, folderAvailable: true))
        try FileManager.default.moveItem(at: heldMovie, to: movieURL)
        try FileManager.default.moveItem(at: heldEpisode, to: episodeURL)
        _ = try await store.scan()
        let recovered = try await store.indexedVideos()
        XCTAssertEqual(Set(recovered.map(\.id)), Set(initial.map(\.id)))
        XCTAssertTrue(recovered.allSatisfy { $0.isOnline && !$0.isMissing && $0.mediaDuration == 2400 })
        let recoveredMovie = try XCTUnwrap(recovered.first { $0.id == movie.id })
        XCTAssertEqual(recoveredMovie.resumePosition, 120)
        XCTAssertNil(LibraryHeroPlaybackControls.availabilityReason(for: recoveredMovie, folderAvailable: true))
        try render(moviePage(recoveredMovie, folderAvailable: true))

        // Once every registered folder is scanned and both files are
        // confirmed absent, the old history and cached details must go.
        try FileManager.default.moveItem(at: movieURL, to: heldMovie)
        try FileManager.default.moveItem(at: episodeURL, to: heldEpisode)
        _ = try await store.scan()
        let purged = try await store.indexedVideos()
        let purgedMovie = try await store.indexedVideos(includingMissingFor: .video(movie.id))
        let purgedSeries = try await store.indexedVideos(includingMissingFor: .show(showID))
        XCTAssertTrue(purged.isEmpty)
        XCTAssertTrue(purgedMovie.isEmpty)
        XCTAssertTrue(purgedSeries.isEmpty)
        let reader = try DatabaseQueue(path: db.path)
        try await reader.read { connection in
            XCTAssertEqual(try Int.fetchOne(connection, sql: "SELECT count(*) FROM media_file"), 0)
            XCTAssertEqual(try Int.fetchOne(connection, sql: "SELECT count(*) FROM playback_state"), 0)
        }

        // Returning a proven-absent file is a new import, not an Undo.
        try FileManager.default.moveItem(at: heldMovie, to: movieURL)
        try FileManager.default.moveItem(at: heldEpisode, to: episodeURL)
        _ = try await store.scan()
        let reimported = try await store.indexedVideos()
        XCTAssertEqual(Set(reimported.map(\.relativePath)), Set(initial.map(\.relativePath)))
        XCTAssertTrue(reimported.allSatisfy { $0.isOnline && !$0.isMissing && !$0.isWatched })
        XCTAssertTrue(reimported.allSatisfy { $0.resumePosition == nil && $0.lastPlayedAt == nil && $0.trackMetadata == nil })
    }

    func testTechnicalProbeReadsDurationFromLocalMediaWithoutPlayback() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("two-seconds.wav")
        var bytes = Data()
        func u32(_ value: UInt32) { var v = value.littleEndian; withUnsafeBytes(of: &v) { bytes.append(contentsOf: $0) } }
        func u16(_ value: UInt16) { var v = value.littleEndian; withUnsafeBytes(of: &v) { bytes.append(contentsOf: $0) } }
        let payload = 8000 * 2 * 2
        bytes.append(contentsOf: "RIFF".utf8); u32(UInt32(36 + payload))
        bytes.append(contentsOf: "WAVEfmt ".utf8); u32(16); u16(1); u16(1)
        u32(8000); u32(16000); u16(2); u16(16)
        bytes.append(contentsOf: "data".utf8); u32(UInt32(payload)); bytes.append(Data(count: payload))
        try bytes.write(to: file)
        let result = try XCTUnwrap(LibraryTrackProbe.inspect(file))
        XCTAssertEqual(try XCTUnwrap(result.duration), 2, accuracy: 0.1)
        XCTAssertNil(result.width)
        XCTAssertNil(result.height)
        XCTAssertNil(result.videoCodec)
        let syntheticVideo = root.appendingPathComponent("two-frames.y4m")
        var yuv = Data("YUV4MPEG2 W16 H16 F1:1 Ip A1:1 C420jpeg\n".utf8)
        for _ in 0..<2 {
            yuv.append(Data("FRAME\n".utf8))
            yuv.append(Data(repeating: 128, count: 16 * 16 * 3 / 2))
        }
        try yuv.write(to: syntheticVideo)
        let technical = try XCTUnwrap(LibraryTrackProbe.inspect(syntheticVideo))
        XCTAssertEqual(technical.width, 16)
        XCTAssertEqual(technical.height, 16)
        XCTAssertNotNil(technical.videoCodec)
        XCTAssertNil(technical.hdr)
        let broken = root.appendingPathComponent("broken.mkv")
        try Data("not media".utf8).write(to: broken)
        XCTAssertNil(LibraryTrackProbe.inspect(broken))
    }

    func testHeroFileInfoUsesIndexedFactsAndContainingDirectory() {
        let root = NSHomeDirectory() + "/Desktop"
        let facts = LibraryDisplayMetadata.fileInfo(relativePath: "Movie.mkv", fileSize: 2_400_000_000, folderPath: root)
        XCTAssertEqual(facts, ["MKV", ByteCountFormatter.string(fromByteCount: 2_400_000_000, countStyle: .file), "~/Desktop"])
        let nested = LibraryDisplayMetadata.fileInfo(relativePath: "Show/Season 1/Episode.mp4", fileSize: nil, folderPath: root)
        XCTAssertEqual(nested, ["MP4", "~/Desktop/Show/Season 1"])
        XCTAssertEqual(LibraryDisplayMetadata.fileInfo(relativePath: "Show/Episode.mkv", fileSize: nil, folderPath: "/Volumes/External"), ["MKV", "/Volumes/External/Show"])
        XCTAssertEqual(LibraryDisplayMetadata.fileInfo(relativePath: "Episode.mkv", fileSize: nil, folderPath: nil), ["MKV"])
        XCTAssertEqual(LibraryDisplayMetadata.fileInfo(relativePath: "../Episode.mkv", fileSize: 1, folderPath: root), [])
        XCTAssertEqual(LibraryDisplayMetadata.fileInfo(relativePath: "/Episode.mkv", fileSize: 1, folderPath: root), [])
    }

    func testTechnicalMetadataTrackLabelsAreNotInvented() {
        XCTAssertEqual(LibraryTrackDetails.label(language: "eng"), "English")
        XCTAssertNil(LibraryTrackDetails.label(language: "unknown"))
        XCTAssertNil(LibraryTrackDetails.label(language: "und"))
        XCTAssertNil(LibraryTrackDetails.label(language: "INVALID-TAG"))
        XCTAssertNil(LibraryTrackDetails.label(language: nil))
        XCTAssertEqual(LibraryTrackDetails.unique(["English", "english", "Hindi"]), ["English", "Hindi"])
    }

    @MainActor
    func testHeroButtonKeepsHUDHeightWithMoreSidePadding() async {
        for (title, symbol) in [("Resume", "play.fill"), ("Play", "play.fill"), ("Add Folder", "plus")] {
            let padding: CGFloat = title == "Add Folder" ? 18 : 20
            let button = NSHostingView(rootView: LibraryHeroButton(title: title, symbol: symbol, horizontalPadding: padding, action: {}))
            let text = NSHostingView(rootView: Text(title)
                .font(.system(size: 13, weight: .semibold)))
            let icon = NSHostingView(rootView: Image(systemName: symbol)
                .font(.system(size: symbol == "play.fill" ? 16 : 14, weight: .semibold)))
            XCTAssertLessThan(icon.fittingSize.width, HUDTopBarLayout.supportIconSize, title)
            let expected = text.fittingSize.width + icon.fittingSize.width
                + HUDTopBarLayout.supportGap + 2 * padding
            XCTAssertEqual(button.fittingSize.height, HUDTopBarLayout.height, accuracy: 0.01, title)
            XCTAssertEqual(button.fittingSize.width, expected, accuracy: 1, title)
        }
    }

    @MainActor
    func testInfoButtonMatchesBackButtonSize() async {
        let info = NSHostingView(rootView: LibraryHeroInfoButton(action: {}))
        let back = NSHostingView(rootView: LibrarySeriesBackButton(action: {}))
        XCTAssertEqual(info.fittingSize, NSSize(width: 36, height: 36))
        XCTAssertEqual(info.fittingSize, back.fittingSize)
    }

    @MainActor
    func testShelfArrowsUseTallCapsuleAndOpenChevron() async {
        let button = NSHostingView(rootView: LibraryFloatingChevron(direction: "right", title: "Next", style: .shelf) {})
        XCTAssertEqual(button.fittingSize, NSSize(width: 32, height: 56))
        let path = LibraryShelfChevronShape(pointsRight: true).path(in: CGRect(x: 0, y: 0, width: 12, height: 22))
        let box = path.boundingRect
        let angle = 2 * atan((box.height / 2) / box.width) * 180 / .pi
        XCTAssertEqual(angle, 135, accuracy: 0.01)
    }

    @MainActor
    func testSeriesBackSurfaceRetainsApprovedButtonSize() async {
        let host = NSHostingView(rootView: LibrarySeriesBackButton(action: {}))
        XCTAssertEqual(host.fittingSize, NSSize(width: 36, height: 36))
    }

    @MainActor
    func testPlayerLaunchPreferenceDoesNotHideLibraryAfterReturning() async {
        let player = NSView()
        let scanner = LibraryScanActions()
        let shell = LibraryWindowShellView(playerContainer: player, scanner: scanner, startLocation: .player) { _ in }
        XCTAssertFalse(player.isHidden)
        XCTAssertFalse(shell.isPlaybackActive)
        shell.showLibrary()
        XCTAssertTrue(player.isHidden)
        shell.setPlaybackActive(true)
        shell.setPlaybackActive(false)
        XCTAssertTrue(player.isHidden)
    }

    @MainActor
    func testItemMenuRemovalScopesFollowActualLinkedVersions() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("QA Media")
        let season = folder.appendingPathComponent("QA Show/Season 01")
        try FileManager.default.createDirectory(at: season, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let urls = [
            folder.appendingPathComponent("Aster (2024).mkv"),
            folder.appendingPathComponent("Aster (2024) [720p].mkv"),
            folder.appendingPathComponent("Aster (2024) [1080p].mkv"),
            season.appendingPathComponent("QA Show S01E01.mkv"),
            season.appendingPathComponent("QA Show S01E01 [720p].mkv"),
            season.appendingPathComponent("QA Show S01E02.mkv"),
            folder.appendingPathComponent("Screen Recording 2026-12-25 at 12.00.00.mov")
        ]
        for (index, url) in urls.enumerated() {
            try Data(repeating: UInt8(index + 1), count: 1_100_000 + index).write(to: url)
        }
        let database = root.appendingPathComponent("Library.sqlite")
        let store = LibraryFolderStore(databaseURL: database)
        try await store.add(folder)
        _ = try await store.scan()
        let initial = try await store.indexedVideos()
        let ids = try urls.map { url in try XCTUnwrap(initial.first { $0.relativePath.hasSuffix(url.lastPathComponent) }?.id) }
        let folders = try await store.folders()
        let db = try DatabaseQueue(path: database.path)
        // Seed proven shared item relationships only; the similarly titled
        // third movie deliberately retains its independent item ID.
        try await db.write { connection in
            for (first, second) in [(ids[0], ids[1]), (ids[3], ids[4])] {
                let item = try XCTUnwrap(Int64.fetchOne(connection, sql: "SELECT item_id FROM media_file WHERE id = ?", arguments: [first]))
                try connection.execute(sql: "UPDATE media_file SET item_id = ? WHERE id = ?", arguments: [item, second])
            }
            let independent = try XCTUnwrap(Int64.fetchOne(connection, sql: "SELECT item_id FROM media_file WHERE id = ?", arguments: [ids[2]]))
            let shared = try XCTUnwrap(Int64.fetchOne(connection, sql: "SELECT item_id FROM media_file WHERE id = ?", arguments: [ids[0]]))
            XCTAssertNotEqual(independent, shared)
        }

        func context(_ id: Int64, rows: [LibraryFolderStore.IndexedVideo], activityID: Int64? = nil) throws -> LibraryItemActionContext {
            try XCTUnwrap(LibraryItemActionContext(selection: .video(id, activityID: activityID), rows: rows, folders: folders, canPlay: { $0.isOnline }))
        }
        func assertRemove(_ menu: LibraryItemActionContext, title: String, ignore: Bool, file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertEqual(menu.commands.first { $0.action == .removeFromLibrary }?.title, title, file: file, line: line)
            XCTAssertEqual(menu.commands.first { $0.action == .ignoreFile }?.title, ignore ? "Ignore This File…" : nil, file: file, line: line)
            XCTAssertEqual(menu.commands.suffix(3).map(\.action), [nil, .moveToTrash, .deletePermanently], file: file, line: line)
            XCTAssertEqual(menu.commands.suffix(2).map(\.title), ["Move to Trash", "Delete Permanently…"], file: file, line: line)
            let allAvailable = menu.availableCount == menu.videos.count && menu.videos.allSatisfy { !$0.isMissing && $0.isOnline }
            XCTAssertEqual(menu.commands.suffix(2).map(\.enabled), [allAvailable, allAvailable], file: file, line: line)
        }
        var rows = try await store.indexedVideos()
        for id in [ids[0], ids[1]] {
            let movie = try context(id, rows: rows)
            XCTAssertEqual(movie.exactVideo?.linkedVersionCount, 2)
            assertRemove(movie, title: "Remove Title from Library…", ignore: true)
        }
        assertRemove(try context(ids[2], rows: rows), title: "Remove from Library…", ignore: false)
        assertRemove(try context(ids[5], rows: rows), title: "Remove from Library…", ignore: false)
        let recording = try context(ids[6], rows: rows)
        XCTAssertEqual(recording.exactVideo?.kind, "other")
        assertRemove(recording, title: "Remove from Library…", ignore: false)
        XCTAssertFalse(recording.commands.contains { $0.action == .notMovieOrShow })
        let episode = try context(ids[3], rows: rows)
        assertRemove(episode, title: "Remove Episode from Library…", ignore: true)
        let cwEpisode = try context(ids[3], rows: rows, activityID: ids[5])
        XCTAssertEqual(cwEpisode.selection.target, .video(ids[3]))
        XCTAssertTrue(cwEpisode.commands.contains { $0.action == .removeContinueWatching })
        assertRemove(cwEpisode, title: "Remove Episode from Library…", ignore: true)
        let showID = try XCTUnwrap(episode.exactVideo?.showID)
        let show = try XCTUnwrap(LibraryItemActionContext(selection: .show(showID), rows: rows, folders: folders, canPlay: { $0.isOnline }))
        assertRemove(show, title: "Remove Show from Library…", ignore: false)

        // Actual retained offline and missing variants still have proven
        // links; ordinary browse omits missing rows but the count stays valid.
        try await db.write { connection in
            try connection.execute(sql: "UPDATE media_file SET state = 'offline' WHERE id = ?", arguments: [ids[0]])
            try connection.execute(sql: "UPDATE media_file SET state = 'missing' WHERE id = ?", arguments: [ids[1]])
        }
        rows = try await store.indexedVideos()
        XCTAssertFalse(rows.contains { $0.id == ids[1] })
        let offline = try context(ids[0], rows: rows)
        XCTAssertEqual(offline.exactVideo?.linkedVersionCount, 2)
        assertRemove(offline, title: "Remove Title from Library…", ignore: true)
        XCTAssertFalse(try XCTUnwrap(offline.commands.first { $0.action == .play }).enabled)
        XCTAssertFalse(try XCTUnwrap(offline.commands.first { $0.action == .showInFinder }).enabled)
        let detail = try await store.indexedVideos(includingMissingFor: .video(ids[1]))
        let missing = try context(ids[1], rows: detail)
        XCTAssertTrue(try XCTUnwrap(missing.exactVideo).isMissing)
        assertRemove(missing, title: "Remove Title from Library…", ignore: true)

        // The remaining visible variant becomes a single-file menu after
        // exact-file exclusion, and expands again after restoring it.
        _ = try await store.setUserIgnored(mediaID: ids[1], ignored: true)
        rows = try await store.indexedVideos()
        assertRemove(try context(ids[0], rows: rows), title: "Remove from Library…", ignore: false)
        XCTAssertTrue(rows.contains { $0.id == ids[2] }, "Independent same-title file is not excluded")
        _ = try await store.restoreLibraryVisibility(.file(ids[1]))
        rows = try await store.indexedVideos()
        assertRemove(try context(ids[0], rows: rows), title: "Remove Title from Library…", ignore: true)
    }


    func testPlaybackTimingRejectsInvalidAndOutOfRangeDurations() {
        func duration(_ playback: Double?, _ media: Double?, _ probe: Double?, position: Double? = 54,
                      inProgress: Bool = true) -> Double? {
            LibraryVideoCard.timingDuration(playback: playback, media: media, probed: probe,
                                            position: position, inProgress: inProgress)
        }
        XCTAssertEqual(duration(120, 180, 240), 120)
        XCTAssertEqual(duration(nil, 180, nil), 180)
        XCTAssertEqual(duration(nil, nil, 240), 240)
        XCTAssertEqual(duration(20, 180, nil), 180, "An out-of-range checkpoint duration cannot override actual media duration")
        XCTAssertNil(duration(54, 30, nil))
        XCTAssertNil(duration(nil, nil, nil))
        XCTAssertNil(duration(.infinity, -.infinity, .nan))
        XCTAssertNil(duration(120, 180, nil, position: .infinity))
        XCTAssertNil(duration(Double.greatestFiniteMagnitude, nil, nil))
        XCTAssertEqual(duration(nil, 120, nil, position: nil, inProgress: false), 120)
    }

    @MainActor
    func testContinueWatchingLazilyHydratesLegacyResumeAndNextEpisodeDuration() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let media = root.appendingPathComponent("QA Media")
        let season = media.appendingPathComponent("QA Show/Season 01")
        try FileManager.default.createDirectory(at: season, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // Synthetic 120-second, seekable video: the scanner accepts the
        // normal filename suffix and libmpv identifies the Y4M media header.
        func synthetic(_ path: URL, seconds: Int, fill: UInt8) throws {
            var data = Data("YUV4MPEG2 W128 H128 F1:1 Ip A1:1 C420jpeg\n".utf8)
            let frame = Data(repeating: fill, count: 128 * 128 * 3 / 2)
            for _ in 0..<seconds { data.append(Data("FRAME\n".utf8)); data.append(frame) }
            try data.write(to: path)
        }
        let movie = media.appendingPathComponent("QA Legacy Movie (2024).mkv")
        let e1 = season.appendingPathComponent("QA Show S01E01.mkv")
        let e2 = season.appendingPathComponent("QA Show S01E02.mkv")
        let broken = media.appendingPathComponent("QA Broken (2024).mkv")
        try synthetic(movie, seconds: 120, fill: 70)
        try synthetic(e1, seconds: 60, fill: 80)
        try synthetic(e2, seconds: 90, fill: 90)
        try Data(repeating: 91, count: 1_100_001).write(to: broken)

        let database = root.appendingPathComponent("Library.sqlite")
        let store = LibraryFolderStore(databaseURL: database)
        try await store.add(media)
        _ = try await store.scan()
        let defaultsName = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        defaults.set(54.0, forKey: "pos:" + movie.path)
        let session = LibraryPlaybackSession(defaults: defaults, databaseURL: database)
        session.prepare()
        await withCheckedContinuation { continuation in session.flush { continuation.resume() } }

        let initial = try await store.indexedVideos()
        let legacy = try XCTUnwrap(initial.first { $0.relativePath == movie.lastPathComponent })
        let previous = try XCTUnwrap(initial.first { $0.episodeNumber == 1 && $0.kind == "episode" })
        let next = try XCTUnwrap(initial.first { $0.episodeNumber == 2 && $0.kind == "episode" })
        let bad = try XCTUnwrap(initial.first { $0.relativePath == broken.lastPathComponent })
        XCTAssertEqual(legacy.resumePosition, 54)
        XCTAssertNil(legacy.lastPlayedAt)
        XCTAssertNil(legacy.playbackDuration)
        XCTAssertNil(legacy.mediaDuration)
        XCTAssertEqual(LibraryVideoCard.playbackTiming(for: legacy), .init(progress: nil, text: nil))
        let originalKey = try XCTUnwrap(LibraryContinueWatchingCard.probeKey(for: legacy, canPlay: true))
        XCTAssertNil(LibraryContinueWatchingCard.probeKey(for: legacy, canPlay: false))

        // Exercise the actual visible CW card .task with the same shared
        // loader wired by LibraryWindowShellView, no playback or user files.
        let entry = try XCTUnwrap(LibraryContinueWatchingEntry.entries(from: initial).first { $0.video.id == legacy.id })
        let host = NSHostingView(rootView: LibraryContinueWatchingCard(entry: entry, canPlay: true,
            loadTracks: { await LibraryTrackMetadataLoader.load(for: $0, store: store) },
            updateContinueWatching: { _, _ in XCTFail("Metadata must not change playback actions") },
            play: { XCTFail("Metadata must not start playback") }))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: LibraryHomeLayout.continueCard),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.close() }
        var hydrated: LibraryTrackDetails?
        for _ in 0..<120 {
            hydrated = try await store.cachedTrackMetadata(for: legacy)
            if hydrated?.duration != nil { break }
            try await Task.sleep(for: .milliseconds(25))
            host.layoutSubtreeIfNeeded()
        }
        let actualDuration = try XCTUnwrap(hydrated?.duration)
        XCTAssertEqual(actualDuration, 120, accuracy: 0.5)
        let timing = LibraryVideoCard.playbackTiming(for: legacy, probedDuration: actualDuration)
        XCTAssertEqual(try XCTUnwrap(timing.progress), 54 / 120.0, accuracy: 0.01)
        XCTAssertEqual(timing.text, "2m left")
        XCTAssertNil(LibraryContinueWatchingCard.probeKey(for: legacy, canPlay: true, probedDuration: actualDuration))
        var rows = try await store.indexedVideos()
        let hydratedRow = try XCTUnwrap(rows.first { $0.id == legacy.id })
        XCTAssertEqual(hydratedRow.resumePosition, 54)
        XCTAssertNil(hydratedRow.playbackDuration, "Metadata must not mutate saved playback")
        XCTAssertNil(hydratedRow.lastPlayedAt)
        XCTAssertEqual(LibraryVideoCard.playbackTiming(for: hydratedRow), timing)
        XCTAssertNil(LibraryContinueWatchingCard.probeKey(for: hydratedRow, canPlay: true))
        let cached = await LibraryTrackMetadataLoader.load(for: legacy, store: store, inspect: { _ in
            XCTFail("Same-version duration must use cache, not reopen the media")
            return nil
        })
        XCTAssertEqual(cached?.duration, actualDuration)

        // A queued next episode has no resume. Probe its missing duration,
        // then show total runtime, never a progress bar or 'left'.
        _ = try await store.setWatched([previous.id], watched: true)
        rows = try await store.indexedVideos()
        let queued = try XCTUnwrap(LibraryContinueWatchingEntry.entries(from: rows).first { $0.video.id == next.id })
        XCTAssertEqual(queued.activity.id, previous.id)
        XCTAssertNil(LibraryVideoCard.playbackTiming(for: queued.video).text)
        XCTAssertNotNil(LibraryContinueWatchingCard.probeKey(for: queued.video, canPlay: true))
        let episodeTracks = await LibraryTrackMetadataLoader.load(for: queued.video, store: store)
        XCTAssertEqual(try XCTUnwrap(episodeTracks?.duration), 90, accuracy: 0.5)
        let queuedTiming = LibraryVideoCard.playbackTiming(for: queued.video, probedDuration: episodeTracks?.duration)
        XCTAssertEqual(queuedTiming, .init(progress: nil, text: "2m"))
        XCTAssertNil(LibraryContinueWatchingCard.probeKey(for: queued.video, canPlay: true, probedDuration: episodeTracks?.duration))

        // Failed probe leaves the card honest and does not manufacture cache.
        let failed = await LibraryTrackMetadataLoader.load(for: bad, store: store)
        XCTAssertNil(failed)
        let badCache = try await store.cachedTrackMetadata(for: bad)
        XCTAssertNil(badCache)
        XCTAssertEqual(LibraryVideoCard.playbackTiming(for: bad), .init(progress: nil, text: nil))

        // Replacing the exact file invalidates both DB metadata and the view
        // request key; stale identity cannot be probed/saved as the new file.
        try synthetic(movie, seconds: 121, fill: 71)
        _ = try await store.scan()
        rows = try await store.indexedVideos()
        let replacement = try XCTUnwrap(rows.first { $0.relativePath == movie.lastPathComponent })
        XCTAssertNil(replacement.mediaDuration)
        XCTAssertNotEqual(LibraryContinueWatchingCard.probeKey(for: replacement, canPlay: true), originalKey)
        let stale = await LibraryTrackMetadataLoader.load(for: legacy, store: store, inspect: { _ in
            XCTFail("Old indexed identity must never reach the probe")
            return nil
        })
        XCTAssertNil(stale)

        // Offline/missing rows must never open their media for hydration.
        let db = try DatabaseQueue(path: database.path)
        try await db.write { connection in
            try connection.execute(sql: "UPDATE media_file SET state = 'offline' WHERE id = ?", arguments: [replacement.id])
        }
        rows = try await store.indexedVideos()
        let offline = try XCTUnwrap(rows.first { $0.id == replacement.id })
        XCTAssertNil(LibraryContinueWatchingCard.probeKey(for: offline, canPlay: true))
        let offlineProbe = await LibraryTrackMetadataLoader.load(for: offline, store: store, inspect: { _ in XCTFail("Offline probe"); return nil })
        XCTAssertNil(offlineProbe)
        try await db.write { connection in
            try connection.execute(sql: "UPDATE media_file SET state = 'missing' WHERE id = ?", arguments: [replacement.id])
        }
        let missingRows = try await store.indexedVideos(includingMissingFor: .video(replacement.id))
        let missing = try XCTUnwrap(missingRows.first { $0.id == replacement.id })
        XCTAssertNil(LibraryContinueWatchingCard.probeKey(for: missing, canPlay: true))
        let missingProbe = await LibraryTrackMetadataLoader.load(for: missing, store: store, inspect: { _ in XCTFail("Missing probe"); return nil })
        XCTAssertNil(missingProbe)
    }

}
