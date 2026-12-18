// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import XCTest
@testable import Vidp

final class HUDLayoutShellTests: XCTestCase {
    @MainActor
    func testTransportAndScrimsFitRegularAndPortraitWindows() throws {
        _ = NSApplication.shared
        for width: CGFloat in [320, 424, 1000] {
            let root = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 500))
            let hud = HUDOverlayView(frame: root.bounds)
            root.addSubview(hud)
            NSLayoutConstraint.activate([
                hud.leadingAnchor.constraint(equalTo: root.leadingAnchor),
                hud.trailingAnchor.constraint(equalTo: root.trailingAnchor),
                hud.topAnchor.constraint(equalTo: root.topAnchor),
                hud.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            ])
            hud.setFileLoaded(true)
            hud.setPaused(true)
            root.layoutSubtreeIfNeeded()
            let scrims = hud.subviews.compactMap { $0 as? HUDScrimView }
            XCTAssertEqual(scrims.count, 2)
            XCTAssertEqual(scrims.last?.frame.minY, 0)
            XCTAssertEqual(scrims.first?.frame.maxY, 500)
            for scrim in scrims {
                XCTAssertNil(scrim.hitTest(NSPoint(x: 1, y: 1)))
                XCTAssertEqual(scrim.frame.width, width, accuracy: 0.1)
            }

            let controls = hud.transportStack.arrangedSubviews
            XCTAssertEqual(controls.map { $0.frame.width }, [56, 80, 56])
            XCTAssertEqual(hud.transportStack.spacing, 24)
            XCTAssertEqual(hud.transportStack.frame.midX, width / 2, accuracy: 0.1)

            let rows = hud.subviews.compactMap { $0 as? NSStackView }
            let left = try XCTUnwrap(rows.first { $0.views.count == 2 })
            let right = try XCTUnwrap(rows.first { $0.views.count == 5 })
            XCTAssertEqual(left.frame.minX, 28, accuracy: 0.1)
            XCTAssertEqual(right.frame.maxX, width - 28, accuracy: 0.1)
            XCTAssertGreaterThanOrEqual(right.frame.minX - left.frame.maxX, 8 - 0.1)
            XCTAssertEqual(left.views[1].isHidden, width == 320)
            hud.setFileLoaded(false)
        }
    }

    @MainActor
    func testPausedHUDCanHideAndRevealWithoutChangingPlayback() throws {
        _ = NSApplication.shared
        try XCTSkipIf(NSWorkspace.shared.isVoiceOverEnabled, "VoiceOver keeps the HUD visible")
        let hud = HUDOverlayView(frame: NSRect(x: 0, y: 0, width: 800, height: 450))
        hud.setFileLoaded(true)
        hud.setPaused(true)
        XCTAssertTrue(hud.controlsVisible)
        hud.toggleControlsFromVideoClick()
        XCTAssertFalse(hud.controlsVisible)
        XCTAssertTrue(hud.isPaused)
        hud.toggleControlsFromVideoClick()
        XCTAssertTrue(hud.controlsVisible)
        XCTAssertTrue(hud.isPaused)
        hud.setFileLoaded(false)
        XCTAssertFalse(hud.controlsVisible)
    }

    @MainActor
    func testSecondClickCancelsDeferredSingleClick() {
        let click = HUDVideoClick()
        let cancelled = expectation(description: "Double-click does not toggle the HUD")
        cancelled.isInverted = true
        click.schedule(after: 0.02) { cancelled.fulfill() }
        click.cancel()
        let single = expectation(description: "Single click toggles after the double-click interval")
        click.schedule(after: 0.02) { single.fulfill() }
        wait(for: [single, cancelled], timeout: 0.15)
    }
}
