// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import XCTest
@testable import Vidp

final class FullscreenDoubleClickTests: XCTestCase {
    @MainActor
    private func click(_ count: Int, modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: .zero, modifierFlags: modifiers,
            timestamp: 0, windowNumber: 0, context: nil, eventNumber: count,
            clickCount: count, pressure: 1
        ))
    }

    @MainActor
    func testDoubleClickKeepsVideoTargetWhenFirstClickRevealsPlayButton() throws {
        _ = NSApplication.shared
        var sequence = FullscreenClickSequence()
        XCTAssertFalse(sequence.shouldToggle(for: try click(1), isPlaybackActive: true, startsOnVideo: true))
        // The first click passed through and revealed Play under the pointer.
        // The next click is consumed by fullscreen, not delivered to Play.
        XCTAssertTrue(sequence.shouldToggle(for: try click(2), isPlaybackActive: true, startsOnVideo: false))
        XCTAssertFalse(sequence.shouldToggle(for: try click(3), isPlaybackActive: true, startsOnVideo: true))
    }

    @MainActor
    func testDoubleClickStartingOnVisibleControlsDoesNotToggle() throws {
        _ = NSApplication.shared
        var sequence = FullscreenClickSequence()
        XCTAssertFalse(sequence.shouldToggle(for: try click(1), isPlaybackActive: true, startsOnVideo: false))
        XCTAssertFalse(sequence.shouldToggle(for: try click(2), isPlaybackActive: true, startsOnVideo: false))
    }

    @MainActor
    func testReturningHomeBetweenClicksCancelsTheGesture() throws {
        _ = NSApplication.shared
        var sequence = FullscreenClickSequence()
        XCTAssertFalse(sequence.shouldToggle(for: try click(1), isPlaybackActive: true, startsOnVideo: true))
        XCTAssertFalse(sequence.shouldToggle(for: try click(2), isPlaybackActive: false, startsOnVideo: true))
        XCTAssertFalse(sequence.shouldToggle(for: try click(2), isPlaybackActive: true, startsOnVideo: false))
        XCTAssertFalse(sequence.shouldToggle(for: try click(1), isPlaybackActive: false, startsOnVideo: true))
        XCTAssertFalse(sequence.shouldToggle(for: try click(2), isPlaybackActive: false, startsOnVideo: true))
    }

    @MainActor
    func testModifiedClickCancelsTheGesture() throws {
        _ = NSApplication.shared
        var sequence = FullscreenClickSequence()
        XCTAssertFalse(sequence.shouldToggle(for: try click(1), isPlaybackActive: true, startsOnVideo: true))
        XCTAssertFalse(sequence.shouldToggle(
            for: try click(2, modifiers: .control), isPlaybackActive: true, startsOnVideo: true
        ))
        XCTAssertFalse(sequence.shouldToggle(for: try click(2), isPlaybackActive: true, startsOnVideo: false))
    }

    @MainActor
    func testHUDBackgroundButNotButtonsOrScrubberAcceptsFullscreenClicks() throws {
        _ = NSApplication.shared
        let hud = HUDOverlayView(frame: NSRect(x: 0, y: 0, width: 1000, height: 650))
        let label = NSTextField(labelWithString: "Video Title")
        hud.addSubview(label)
        func descendants(_ view: NSView) -> [NSView] {
            view.subviews.flatMap { [$0] + descendants($0) }
        }

        XCTAssertTrue(hud.isVideoBackgroundHit(hud))
        XCTAssertTrue(hud.isVideoBackgroundHit(label))
        let button = try XCTUnwrap(descendants(hud).compactMap { $0 as? PlayerControlButton }.first)
        let scrubber = try XCTUnwrap(descendants(hud).compactMap { $0 as? ScrubSlider }.first)
        XCTAssertFalse(hud.isVideoBackgroundHit(button))
        XCTAssertFalse(hud.isVideoBackgroundHit(scrubber))
        XCTAssertFalse(hud.isVideoBackgroundHit(NSView()))
    }
}
