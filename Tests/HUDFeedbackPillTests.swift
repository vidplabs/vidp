// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import XCTest
@testable import Vidp

final class HUDFeedbackPillTests: XCTestCase {
    @MainActor
    func testRepeatedUpdatesReuseThePillAndRestartItsTimer() async throws {
        _ = NSApplication.shared
        let pill = HUDFeedbackPill(displayTime: 0.3)
        XCTAssertTrue(pill.isHidden)
        pill.present("Volume · 41%", symbol: "speaker.wave.2")
        try await Task.sleep(nanoseconds: 150_000_000)
        pill.present("Volume · 42%", symbol: "speaker.wave.2")
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(pill.displayedText, "Volume · 42%")
        XCTAssertFalse(pill.isHidden, "The first display deadline must not dismiss the update")
        XCTAssertNil(pill.hitTest(.zero))
        try await Task.sleep(nanoseconds: 180_000_000)
        XCTAssertTrue(pill.isHidden)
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
