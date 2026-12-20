// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import XCTest
@testable import Vidp

final class HUDFeedbackPillTests: XCTestCase {
    @MainActor
    func testRepeatedUpdatesReuseThePillAndRestartItsTimer() throws {
        _ = NSApplication.shared
        var scheduled: [Timer] = []
        let pill = HUDFeedbackPill(displayTime: 0.3, scheduleTimer: { scheduled.append($0) })
        XCTAssertTrue(pill.isHidden)
        pill.present("Volume · 41%", symbol: "speaker.wave.2")
        let first = try XCTUnwrap(scheduled.first)
        XCTAssertTrue(first.isValid)
        pill.present("Volume · 42%", symbol: "speaker.wave.2")
        XCTAssertEqual(scheduled.count, 2)
        let latest = try XCTUnwrap(scheduled.last)
        XCTAssertFalse(first === latest)
        XCTAssertFalse(first.isValid)
        XCTAssertTrue(latest.isValid)
        first.fire()
        XCTAssertEqual(pill.displayedText, "Volume · 42%")
        XCTAssertFalse(pill.isHidden, "The first display deadline must not dismiss the update")
        XCTAssertNil(pill.hitTest(.zero))
        latest.fire()
        XCTAssertTrue(pill.isHidden)
    }

    @MainActor
    func testDeferredVideoClickShowsVisibilityFeedback() throws {
        _ = NSApplication.shared
        try XCTSkipIf(NSWorkspace.shared.isVoiceOverEnabled)
        let hud = HUDOverlayView(frame: NSRect(x: 0, y: 0, width: 800, height: 520))
        let click = HUDVideoClick()
        hud.setFileLoaded(true)
        hud.setPaused(true)
        hud.revealControls()
        defer { hud.setFileLoaded(false) }

        let hide = hud.captureVideoClickAction()
        let applied = expectation(description: "Single click toggles after the delay")
        click.schedule(after: 0.02) {
            hide()
            XCTAssertFalse(hud.controlsVisible)
            XCTAssertEqual(hud.stateFeedback.displayedText, "Controls hidden")
            applied.fulfill()
        }
        XCTAssertTrue(hud.controlsVisible)
        XCTAssertTrue(hud.stateFeedback.isHidden)
        wait(for: [applied], timeout: 1)

        hud.stateFeedback.dismiss()
        hide()
        XCTAssertTrue(hud.stateFeedback.isHidden, "A no-op click must not announce a state change")

        hud.captureVideoClickAction()()
        XCTAssertTrue(hud.controlsVisible)
        XCTAssertTrue(hud.isPaused)
        XCTAssertEqual(hud.stateFeedback.displayedText, "Controls shown")
    }

    @MainActor
    func testFeedbackDoesNotRevealHiddenControlsAndClearsOnHome() throws {
        _ = NSApplication.shared
        try XCTSkipIf(NSWorkspace.shared.isVoiceOverEnabled)
        let hud = HUDOverlayView(frame: NSRect(x: 0, y: 0, width: 800, height: 520))
        hud.setFileLoaded(true)
        hud.setPaused(true)
        hud.captureVideoClickAction()()
        XCTAssertFalse(hud.controlsVisible)
        hud.showVolumeIndicator(42)
        XCTAssertEqual(hud.playbackFeedback.displayedText, "Volume · 42%")
        hud.showSkipIndicator(seconds: -10, position: 1448)
        XCTAssertEqual(hud.playbackFeedback.displayedText, "−10s · 00:24:08")
        XCTAssertFalse(hud.controlsVisible)
        XCTAssertFalse(hud.playbackFeedback.isHidden)
        hud.showStateFeedback("Full screen", symbol: "arrow.up.left.and.arrow.down.right")
        XCTAssertFalse(hud.stateFeedback.isHidden)
        hud.setFileLoaded(false)
        XCTAssertTrue(hud.playbackFeedback.isHidden)
        XCTAssertTrue(hud.stateFeedback.isHidden)
    }
}
