// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import XCTest
@testable import Vidp

final class HUDAutoDeleteMenuTests: XCTestCase {
    private func descendants(_ view: NSView) -> [NSView] {
        view.subviews.flatMap { [$0] + descendants($0) }
    }

    @MainActor
    func testEligibleItemUsesSettingsOnlyAndKeepsPersistedToggle() throws {
        _ = NSApplication.shared
        let hud = HUDOverlayView(frame: NSRect(x: 0, y: 0, width: 1000, height: 500))
        hud.setFileLoaded(true)
        defer { hud.setFileLoaded(false) }
        let header = try XCTUnwrap(hud.subviews.first { $0.identifier?.rawValue == "HUDTopBarActions" } as? NSStackView)
        let more = try XCTUnwrap(header.views.first)
        hud.layoutSubtreeIfNeeded()
        XCTAssertTrue(more.isHidden)
        hud.toggleSettingsPopover()
        let initial = try XCTUnwrap(hud.subviews.compactMap { $0 as? HUDSettingsPopover }.first)
        XCTAssertGreaterThanOrEqual(initial.fittedHeight, HUDSettingsPopover.height)
        hud.toggleSettingsPopover()

        hud.autoDeleteEnabled = false
        hud.layoutSubtreeIfNeeded()
        XCTAssertTrue(more.isHidden, "Auto-delete must not force the overflow button")
        XCTAssertTrue(hud.makeAuxiliaryMenu(tracks: []).items.isEmpty)
        hud.toggleSettingsPopover()
        let panel = try XCTUnwrap(hud.subviews.compactMap { $0 as? HUDSettingsPopover }.first)
        panel.layoutSubtreeIfNeeded()
        let toggle = try XCTUnwrap(descendants(panel).compactMap { $0 as? NSSwitch }
            .first { $0.accessibilityLabel() == "Auto-delete after watching" })
        XCTAssertFalse(toggle.isHiddenOrHasHiddenAncestor)
        XCTAssertEqual(toggle.state, .off)
        XCTAssertEqual(panel.frame.height, panel.fittedHeight, accuracy: 0.5)
        XCTAssertGreaterThan(panel.fittedHeight, initial.fittedHeight)
        XCTAssertTrue(panel.nextKeyView?.nextKeyView === toggle)
        XCTAssertEqual(toggle.nextKeyView?.accessibilityLabel(), "Volume Boost")
        XCTAssertEqual(toggle.nextKeyView?.nextKeyView?.accessibilityLabel(), "Playback speed")
        var requests = 0
        hud.onAutoDeleteToggle = { requests += 1; XCTAssertTrue(hud.isSettingsPopoverOpen) }
        toggle.state = .on
        XCTAssertTrue(toggle.sendAction(toggle.action, to: toggle.target))
        XCTAssertEqual(requests, 1)
        XCTAssertEqual(toggle.state, .off, "A click is not a committed rule")
        XCTAssertEqual(hud.autoDeleteEnabled, false)
        hud.autoDeleteEnabled = true
        hud.toggleSettingsPopover()
        hud.toggleSettingsPopover()
        let reopened = try XCTUnwrap(hud.subviews.compactMap { $0 as? HUDSettingsPopover }.first)
        let enabledToggle = try XCTUnwrap(descendants(reopened).compactMap { $0 as? NSSwitch }
            .first { $0.accessibilityLabel() == "Auto-delete after watching" })
        XCTAssertEqual(enabledToggle.state, .on)
        enabledToggle.state = .off
        XCTAssertTrue(enabledToggle.sendAction(enabledToggle.action, to: enabledToggle.target))
        XCTAssertEqual(requests, 2)
        XCTAssertEqual(enabledToggle.state, .on, "Disable remains a persistence request")
        hud.autoDeleteEnabled = nil
        hud.toggleSettingsPopover()
        hud.toggleSettingsPopover()
        let ineligible = try XCTUnwrap(hud.subviews.compactMap { $0 as? HUDSettingsPopover }.first)
        XCTAssertEqual(ineligible.fittedHeight, initial.fittedHeight)
        let hidden = descendants(ineligible).compactMap { $0 as? NSSwitch }
            .first { $0.accessibilityLabel() == "Auto-delete after watching" }
        XCTAssertTrue(hidden == nil || hidden?.isHiddenOrHasHiddenAncestor == true)
        XCTAssertEqual(ineligible.nextKeyView?.nextKeyView?.accessibilityLabel(), "Volume Boost")
        XCTAssertEqual(ineligible.nextKeyView?.nextKeyView?.nextKeyView?.accessibilityLabel(), "Playback speed")
    }

    @MainActor
    func testCompactSettingsScrollsAndOverflowPreservesOnlyTrackSubmenus() throws {
        _ = NSApplication.shared
        let hud = HUDOverlayView(frame: NSRect(x: 0, y: 0, width: 400, height: 190))
        hud.setFileLoaded(true)
        defer { hud.setFileLoaded(false) }
        hud.updateTrackAvailability(audio: true, subtitles: true, subtitlesEnabled: true)
        hud.autoDeleteEnabled = true
        hud.layoutSubtreeIfNeeded()
        let tracks: [[String: Any]] = [
            ["type": "audio", "id": Int64(1), "selected": Int64(1)],
            ["type": "audio", "id": Int64(2)], ["type": "sub", "id": Int64(3)]
        ]
        let menu = hud.makeAuxiliaryMenu(tracks: tracks)
        XCTAssertEqual(menu.items.map(\.title), ["Audio tracks", "Subtitles"])
        XCTAssertEqual(menu.items.first?.submenu?.items.map(\.tag), [1, 2])
        let header = try XCTUnwrap(hud.subviews.first { $0.identifier?.rawValue == "HUDTopBarActions" } as? NSStackView)
        XCTAssertFalse(try XCTUnwrap(header.views.first).isHidden)
        XCTAssertEqual(header.views.dropFirst().first?.isHidden, !HUDTopBarLayout(width: 400, trafficLightsDepth: nil, includesOverflow: true).showsSupport)
        hud.toggleSettingsPopover()
        let panel = try XCTUnwrap(hud.subviews.compactMap { $0 as? HUDSettingsPopover }.first)
        panel.layoutSubtreeIfNeeded()
        XCTAssertLessThan(panel.frame.height, panel.fittedHeight)
        XCTAssertLessThanOrEqual(panel.frame.maxY, hud.bounds.maxY)
        let scroll = try XCTUnwrap(descendants(panel).compactMap { $0 as? NSScrollView }.first)
        XCTAssertTrue(scroll.hasVerticalScroller)
        XCTAssertEqual(try XCTUnwrap(scroll.documentView).frame.height, panel.fittedHeight, accuracy: 0.5)
    }

    @MainActor
    func testSettingsStartsAtTopAndShowsActualControlsAcrossEligibilityAndViewportChanges() throws {
        _ = NSApplication.shared
        let hud = HUDOverlayView(frame: NSRect(x: 0, y: 0, width: 1000, height: 500))
        hud.setFileLoaded(true)
        defer { hud.setFileLoaded(false) }
        hud.toggleSettingsPopover()
        let panel = try XCTUnwrap(hud.subviews.compactMap { $0 as? HUDSettingsPopover }.first)
        func layout() { hud.layoutSubtreeIfNeeded(); panel.layoutSubtreeIfNeeded(); hud.layoutSubtreeIfNeeded(); panel.layoutSubtreeIfNeeded() }
        let outer = try XCTUnwrap(descendants(panel).compactMap { $0 as? NSScrollView }.first)
        let document = try XCTUnwrap(outer.documentView)
        let pip = try XCTUnwrap(descendants(panel).compactMap { $0 as? NSSwitch }.first)
        let speed = try XCTUnwrap(descendants(panel).compactMap { $0 as? NSSegmentedControl }.first)
        let speedTitle = try XCTUnwrap(descendants(panel).compactMap { $0 as? NSTextField }.first { $0.stringValue == "Playback speed" })
        let subtitles = try XCTUnwrap(descendants(panel).compactMap { $0 as? HUDSubtitleSettingsView }.first)
        func frame(_ view: NSView) -> NSRect { view.convert(view.bounds, to: document) }
        func assertFullContent() {
            let visible = outer.documentVisibleRect.insetBy(dx: -1, dy: -1)
            XCTAssertEqual(outer.documentVisibleRect.minY, 0, accuracy: 0.5)
            XCTAssertFalse(outer.hasVerticalScroller)
            for control in [pip, speedTitle, speed, subtitles] as [NSView] {
                XCTAssertTrue(visible.contains(frame(control)), "Native \(type(of: control)) \(frame(control)) clipped by \(visible)")
                XCTAssertGreaterThan(frame(control).height, 10, "Native control must not collapse to hide overflow")
            }
            XCTAssertLessThan(frame(pip).maxY, frame(speedTitle).minY)
            XCTAssertLessThan(frame(speedTitle).maxY, frame(speed).minY)
            XCTAssertLessThan(frame(speed).maxY, frame(subtitles).minY)
        }
        layout(); assertFullContent()
        let baseline = frame(speed)
        hud.autoDeleteEnabled = false
        layout(); assertFullContent()
        let toggle = try XCTUnwrap(descendants(panel).compactMap { $0 as? NSSwitch }
            .first { $0.accessibilityLabel() == "Auto-delete after watching" })
        XCTAssertTrue(outer.documentVisibleRect.insetBy(dx: -1, dy: -1).contains(frame(toggle)))
        XCTAssertGreaterThan(frame(speed).minY, baseline.minY)

        // Simulate the previous video being short and the user scrolling to
        // the bottom; changing eligibility and reopening must not reuse it.
        hud.setFrameSize(NSSize(width: 400, height: 190))
        layout()
        XCTAssertTrue(outer.hasVerticalScroller)
        outer.contentView.scroll(to: NSPoint(x: 0, y: max(0, document.bounds.height - outer.contentView.bounds.height)))
        outer.reflectScrolledClipView(outer.contentView)
        XCTAssertGreaterThan(outer.documentVisibleRect.minY, 0)
        hud.autoDeleteEnabled = nil
        layout()
        XCTAssertEqual(outer.documentVisibleRect.minY, 0, accuracy: 0.5)
        hud.setFrameSize(NSSize(width: 1000, height: 500))
        layout(); assertFullContent()
        XCTAssertEqual(frame(speed).minY, baseline.minY, accuracy: 1, "Hidden row must leave no gap")
        hud.toggleSettingsPopover()
        hud.autoDeleteEnabled = true
        hud.toggleSettingsPopover()
        hud.layoutSubtreeIfNeeded()
        let reopened = try XCTUnwrap(hud.subviews.compactMap { $0 as? HUDSettingsPopover }.first)
        reopened.layoutSubtreeIfNeeded()
        let newScroll = try XCTUnwrap(descendants(reopened).compactMap { $0 as? NSScrollView }.first)
        XCTAssertEqual(newScroll.documentVisibleRect.minY, 0, accuracy: 0.5)
    }

    func testMoreAndTrackMenusShareTrailingEdgeAndHUDGap() {
        let button = NSRect(x: 0, y: 0, width: 36, height: 36), menu = NSSize(width: 170, height: 90)
        for flipped in [false, true] {
            let below = HUDOverlayView.playbackMenuAnchor(bounds: button, flipped: flipped, menuSize: menu, above: false)
            let above = HUDOverlayView.playbackMenuAnchor(bounds: button, flipped: flipped, menuSize: menu, above: true)
            XCTAssertEqual(below.x + menu.width, button.maxX)
            XCTAssertEqual(above.x, below.x)
            XCTAssertEqual(below.y, flipped ? button.maxY + HUDMetrics.smallGap : button.minY - HUDMetrics.smallGap)
            XCTAssertEqual(above.y, flipped ? button.minY - HUDMetrics.smallGap - menu.height : button.maxY + HUDMetrics.smallGap + menu.height)
        }
    }

    @MainActor
    func testMenuGapUsesVisibleGlassRatherThanInsetImageButton() throws {
        _ = NSApplication.shared
        let hud = HUDOverlayView(frame: NSRect(x: 0, y: 0, width: 400, height: 190))
        hud.setFileLoaded(true)
        defer { hud.setFileLoaded(false) }
        hud.autoDeleteEnabled = false
        hud.updateTrackAvailability(audio: true, subtitles: true, subtitlesEnabled: true)
        hud.layoutSubtreeIfNeeded()
        hud.layoutSubtreeIfNeeded()

        func descendants(_ view: NSView) -> [NSView] {
            view.subviews.flatMap { [$0] + descendants($0) }
        }
        let header = try XCTUnwrap(hud.subviews.first { $0.identifier?.rawValue == "HUDTopBarActions" } as? NSStackView)
        let moreSurface = try XCTUnwrap(header.views.first)
        let moreButton = try XCTUnwrap(descendants(moreSurface).compactMap { $0 as? NSButton }.first)
        XCTAssertNotEqual(ObjectIdentifier(moreSurface), ObjectIdentifier(moreButton))
        let moreFrame = moreSurface.convert(moreSurface.bounds, to: hud)
        XCTAssertEqual(moreFrame.height, HUDTopBarLayout.height, accuracy: 0.5)

        let menuSize = hud.makeAuxiliaryMenu(tracks: [["type": "sub", "id": Int64(1)]]).size
        let morePoint = HUDOverlayView.playbackMenuAnchor(bounds: moreSurface.bounds,
            flipped: moreSurface.isFlipped, menuSize: menuSize, above: false)
        let point = moreSurface.convert(morePoint, to: hud)
        XCTAssertEqual(moreFrame.minY - point.y, HUDMetrics.smallGap, accuracy: 0.5)
        XCTAssertEqual(moreFrame.maxX - point.x, menuSize.width, accuracy: 0.5)
    }

}
