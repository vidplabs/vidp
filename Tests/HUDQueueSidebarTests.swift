// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import XCTest
@testable import Vidp

final class HUDQueueSidebarTests: XCTestCase {
    @MainActor
    func testDockQueueShowsCurrentItemAndRoutesUpcomingSelectionAndClose() throws {
        _ = NSApplication.shared
        let bounds = NSRect(x:0,y:0,width:800,height:560)
        let hud = HUDOverlayView(frame: bounds)
        let first = "/fake/Video 1.mp4"
        let second = "/fake/Video 2.mp4"
        let snapshot = HUDQueueSnapshot(paths: [first, second], currentPath: first)
        hud.queueSnapshot = { snapshot }
        var selected: String?
        hud.onQueueSelection = { selected = $0 }
        hud.setFileLoaded(true)
        defer { hud.setFileLoaded(false) }
        hud.revealControls()
        hud.layoutSubtreeIfNeeded()
        func children(_ view: NSView) -> [NSView] {
            view.subviews.flatMap { [$0] + children($0) }
        }
        let dock = try XCTUnwrap(children(hud).first { $0.identifier?.rawValue == "HUDDockLeft" })
        let queue = try XCTUnwrap(children(dock).compactMap { $0 as? NSButton }
            .first { $0.accessibilityLabel() == "Playlist" })
        XCTAssertFalse(queue.isHiddenOrHasHiddenAncestor)
        XCTAssertEqual(queue.toolTip, "Playlist")
        queue.performClick(nil)
        let sidebar = try XCTUnwrap(hud.subviews.compactMap { $0 as? HUDQueueSidebar }.first)
        XCTAssertEqual(sidebar.accessibilityLabel(), "Playlist")
        XCTAssertTrue(children(sidebar).contains { $0.accessibilityLabel() == "2 items in playlist" })
        let panelDock = try XCTUnwrap(hud.subviews.compactMap { $0 as? HUDBottomDock }.first)
        XCTAssertGreaterThan(sidebar.frame.minY - panelDock.frame.maxY, 16)
        let coffee = try XCTUnwrap(children(hud).compactMap { $0 as? NSButton }
            .first { $0.accessibilityLabel() == "Support on Buy Me a Coffee" })
        let rowBottom = coffee.convert(coffee.bounds, to: hud).minY
        XCTAssertEqual(rowBottom - sidebar.frame.maxY, 16, accuracy: 0.1)
        XCTAssertLessThan(sidebar.frame.height, 170)
        XCTAssertGreaterThan(sidebar.frame.height, 116)
        sidebar.layoutSubtreeIfNeeded()
        let scroll = try XCTUnwrap(children(sidebar).compactMap { $0 as? NSScrollView }.first)
        XCTAssertGreaterThanOrEqual(scroll.contentView.bounds.height, 92)
        XCTAssertEqual(scroll.documentView?.frame.height, 92)
        let buttons = children(sidebar).compactMap { $0 as? NSButton }
        let current = try XCTUnwrap(buttons.first { $0.accessibilityLabel() == "Video 1" })
        XCTAssertEqual(current.accessibilityValue() as? String, "Playing now")
        XCTAssertFalse(current.isEnabled)
        let next = try XCTUnwrap(buttons.first { $0.accessibilityLabel() == "Video 2" })
        XCTAssertFalse(current.isBordered)
        XCTAssertFalse(next.isBordered)
        XCTAssertNotEqual(current.layer?.backgroundColor, next.layer?.backgroundColor)
        XCTAssertEqual(next.frame.width, scroll.contentView.bounds.width, accuracy: 0.1)
        next.performClick(nil)
        XCTAssertEqual(selected, second)
        let close = try XCTUnwrap(buttons.first { $0.accessibilityLabel() == "Close playlist" })
        close.performClick(nil)
        XCTAssertFalse(hud.isQueueOpen)
        XCTAssertNil(sidebar.superview)
    }

    @MainActor
    func testReopenedQueueStartsWithFreshFallbackAndRejectsSupersededLabels() throws {
        _ = NSApplication.shared
        let hud = HUDOverlayView(frame: NSRect(x: 0, y: 0, width: 800, height: 560))
        let current = "/fake/Current.mp4", upcoming = "/fake/Replacement.mp4"
        let presentation = HUDQueueMetadataPresentation()
        var generation = UUID()
        let old = MediaNameParser.parse(filename: "Old Library Title (2021).mp4")
        let new = MediaNameParser.parse(filename: "New Library Title (2026).mp4")
        func snapshot() -> HUDQueueSnapshot {
            HUDQueueSnapshot(paths: [current, upcoming], currentPath: current, indexedMetadata: presentation.values)
        }
        hud.queueSnapshot = {
            generation = presentation.begin()
            return snapshot()
        }
        hud.onQueueDismiss = { presentation.invalidate() }
        hud.setFileLoaded(true)
        defer { hud.setFileLoaded(false) }
        hud.revealControls()
        hud.layoutSubtreeIfNeeded()
        func labels(_ view: NSView) -> [String] {
            view.subviews.flatMap { child in [child.accessibilityLabel()].compactMap { $0 } + labels(child) }
        }
        func sidebarLabels() throws -> [String] {
            labels(try XCTUnwrap(hud.subviews.compactMap { $0 as? HUDQueueSidebar }.first))
        }
        hud.toggleQueueSidebar()
        let first = generation
        XCTAssertTrue(presentation.resolve([upcoming: old], generation: first))
        hud.updateQueueSnapshot(snapshot())
        XCTAssertTrue(try sidebarLabels().contains("Old Library Title"))
        hud.dismissQueueSidebar()
        XCTAssertTrue(presentation.values.isEmpty)
        hud.toggleQueueSidebar()
        XCTAssertTrue(try sidebarLabels().contains("Replacement"))
        XCTAssertFalse(try sidebarLabels().contains("Old Library Title"))
        XCTAssertFalse(presentation.resolve([upcoming: old], generation: first))
        XCTAssertTrue(presentation.resolve([upcoming: new], generation: generation))
        hud.updateQueueSnapshot(snapshot())
        XCTAssertTrue(try sidebarLabels().contains("New Library Title"))
    }

    @MainActor
    func testKeyboardPanelsRevealHUDAndEscapeClosesTheOpenPanel() throws {
        _ = NSApplication.shared
        try XCTSkipIf(NSWorkspace.shared.isVoiceOverEnabled)
        let hud = HUDOverlayView(frame: NSRect(x: 0, y: 0, width: 800, height: 560))
        hud.queueSnapshot = { HUDQueueSnapshot(paths: ["/fake/A.mp4"], currentPath: "/fake/A.mp4") }
        XCTAssertFalse(hud.dismissKeyboardPanel())
        hud.setFileLoaded(true)
        defer { hud.setFileLoaded(false) }
        hud.setPaused(true)
        hud.toggleHUDVisibility()
        XCTAssertFalse(hud.controlsVisible)
        hud.toggleQueueSidebar()
        XCTAssertTrue(hud.controlsVisible)
        XCTAssertTrue(hud.isQueueOpen)
        XCTAssertTrue(hud.dismissKeyboardPanel())
        XCTAssertFalse(hud.isQueueOpen)
        hud.toggleSettingsPopover()
        XCTAssertTrue(hud.isSettingsPopoverOpen)
        XCTAssertTrue(hud.dismissKeyboardPanel())
        XCTAssertFalse(hud.isSettingsPopoverOpen)
        XCTAssertFalse(hud.dismissKeyboardPanel())
    }

    @MainActor
    func testLongQueueUsesAvailableHeightAndScrolls() throws {
        _ = NSApplication.shared
        let sidebar = HUDQueueSidebar()
        let files = (1...20).map { "/fake/Video \($0).mp4" }
        let available = try XCTUnwrap(HUDQueueSidebar.frame(
            in: NSRect(x: 0, y: 0, width: 800, height: 560), headerBottom: 496, dockTop: 100))
        sidebar.update(HUDQueueSnapshot(paths: files, currentPath: files[0]), currentDuration: nil)
        sidebar.frame = sidebar.fittedFrame(in: available)
        sidebar.layoutSubtreeIfNeeded()
        func children(_ view: NSView) -> [NSView] {
            view.subviews.flatMap { [$0] + children($0) }
        }
        let scroll = try XCTUnwrap(children(sidebar).compactMap { $0 as? NSScrollView }.first)
        let document = try XCTUnwrap(scroll.documentView)
        XCTAssertEqual(sidebar.frame, available)
        XCTAssertGreaterThan(document.frame.height, scroll.contentView.bounds.height)
    }

    @MainActor
    func testRowsShowPartialAndLiveProgressWithoutADoneBadge() throws {
        _ = NSApplication.shared
        let sidebar = HUDQueueSidebar()
        let files = (1...3).map { "/fake/Video \($0).mp4" }
        sidebar.update(HUDQueueSnapshot(paths: files, currentPath: files[1], progress: [files[0]: 0.8]),
                       currentDuration: 100)
        sidebar.updatePlayingProgress(position: 25, duration: 100)
        sidebar.frame = sidebar.fittedFrame(in: NSRect(x: 0, y: 0, width: 320, height: 420))
        sidebar.layoutSubtreeIfNeeded()
        func children(_ view: NSView) -> [NSView] {
            view.subviews.flatMap { [$0] + children($0) }
        }
        let lines = children(sidebar).compactMap { $0 as? HUDQueueSidebar.QueueProgressLine }
        XCTAssertEqual(lines.count, 3)
        XCTAssertEqual(lines[0].fraction, 0.8)
        XCTAssertEqual(lines[1].fraction, 0.25)
        XCTAssertTrue(lines[2].isHidden)
        let row = try XCTUnwrap(lines[0].superview as? NSButton)
        XCTAssertEqual(row.accessibilityLabel(), "Video 1")
        XCTAssertEqual(row.accessibilityValue() as? String, "Earlier, 80% played")
        let bottomGap = row.isFlipped ? row.bounds.maxY - lines[0].frame.maxY : lines[0].frame.minY - row.bounds.minY
        XCTAssertEqual(bottomGap, 0, accuracy: 0.1)
        XCTAssertEqual(lines[0].frame.minX - row.bounds.minX, 8, accuracy: 0.1)
        XCTAssertEqual(row.bounds.maxX - lines[0].frame.maxX, 8, accuracy: 0.1)
        XCTAssertNil(lines[0].hitTest(.zero))
    }

    func testQueueDoesNotOverlapHUDInShortWindows() {
        XCTAssertNil(HUDQueueSidebar.frame(in: NSRect(x:0,y:0,width:800,height:190), headerBottom: 125, dockTop: 80))
        let shifted = HUDQueueSidebar.frame(in: NSRect(x:0,y:0,width:800,height:560),
                                             headerBottom: 470, dockTop: 96)
        XCTAssertEqual(shifted?.minY, 112)
        XCTAssertEqual(shifted?.maxY, 454)
        XCTAssertEqual(HUDQueueSidebar.durationLabel(3723), "1:02:03")
        XCTAssertEqual(HUDQueueSidebar.durationLabel(83), "1:23")
        XCTAssertNil(HUDQueueSidebar.durationLabel(.infinity))
    }
}
