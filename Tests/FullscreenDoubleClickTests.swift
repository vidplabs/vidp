// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import XCTest
@testable import Vidp

final class FullscreenDoubleClickTests: XCTestCase {
    func testFullscreenOpeningVisibilityRejectsStaleTimeouts() {
        var gate = FullscreenOpeningVisibilityGate()
        XCTAssertFalse(gate.isHidden)
        let first = gate.begin()
        XCTAssertTrue(gate.isHidden)
        let second = gate.begin()
        XCTAssertFalse(gate.isCurrent(first))
        XCTAssertTrue(gate.isCurrent(second))
        XCTAssertTrue(gate.finish())
        XCTAssertFalse(gate.isCurrent(second))
        XCTAssertFalse(gate.isHidden)
        XCTAssertFalse(gate.finish())
    }

    func testPlaybackOpenPresentationOnlyAppliesOncePerExplicitOpen() {
        var preference = PlaybackOpeningPresentation()
        preference.begin(fullscreen: true, advancingPlaylist: false)
        XCTAssertTrue(preference.takeToggle(isFullscreen: false, isPiPActive: false))
        XCTAssertFalse(preference.takeToggle(isFullscreen: false, isPiPActive: false))
        preference.begin(fullscreen: true, advancingPlaylist: false)
        XCTAssertFalse(preference.takeToggle(isFullscreen: true, isPiPActive: false))
        preference.begin(fullscreen: false, advancingPlaylist: false)
        XCTAssertTrue(preference.takeToggle(isFullscreen: true, isPiPActive: false))
        preference.begin(fullscreen: false, advancingPlaylist: false)
        XCTAssertFalse(preference.takeToggle(isFullscreen: false, isPiPActive: false))
    }

    func testManualFullscreenChoiceWinsOverPendingOpeningPreference() {
        var preference = PlaybackOpeningPresentation()
        // Default windowed, user enters fullscreen while file size is pending.
        preference.begin(fullscreen: false, advancingPlaylist: false)
        preference.nativeTransitionWillBegin()
        XCTAssertFalse(preference.takeToggle(isFullscreen: true, isPiPActive: false))
        // The same pending preference cannot reverse a manual exit.
        preference.begin(fullscreen: true, advancingPlaylist: false)
        preference.nativeTransitionWillBegin()
        XCTAssertFalse(preference.takeToggle(isFullscreen: false, isPiPActive: false))
        // A no-dimensions fallback also cannot consume the cancelled request.
        XCTAssertFalse(preference.takeToggle(isFullscreen: false, isPiPActive: false))
        // A fresh explicit open still applies its own preference normally.
        preference.begin(fullscreen: true, advancingPlaylist: false)
        XCTAssertTrue(preference.takeToggle(isFullscreen: false, isPiPActive: false))
        preference.nativeTransitionWillBegin()
        XCTAssertFalse(preference.takeToggle(isFullscreen: true, isPiPActive: false))
    }

    func testPlaybackOpenPresentationPreservesViewAcrossQueueAndCancellation() {
        var preference = PlaybackOpeningPresentation()
        preference.begin(fullscreen: true, advancingPlaylist: false)
        preference.begin(fullscreen: true, advancingPlaylist: true)
        XCTAssertFalse(preference.takeToggle(isFullscreen: false, isPiPActive: false))
        preference.begin(fullscreen: false, advancingPlaylist: true)
        XCTAssertFalse(preference.takeToggle(isFullscreen: true, isPiPActive: false))
        preference.begin(fullscreen: true, advancingPlaylist: false)
        preference.cancel()
        XCTAssertFalse(preference.takeToggle(isFullscreen: false, isPiPActive: false))
        preference.begin(fullscreen: true, advancingPlaylist: false)
        XCTAssertFalse(preference.takeToggle(isFullscreen: false, isPiPActive: true))
        XCTAssertFalse(preference.takeToggle(isFullscreen: false, isPiPActive: false))
    }

    @MainActor
    func testOnlyAnUnmodifiedDoubleClickOnVideoTogglesFullscreen() throws {
        _ = NSApplication.shared
        func click(_ count: Int, modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(
                with: .leftMouseDown, location: .zero, modifierFlags: modifiers,
                timestamp: 0, windowNumber: 0, context: nil, eventNumber: 1,
                clickCount: count, pressure: 1
            ))
        }

        var toggles = 0
        let single = try click(1)
        let double = try click(2)
        let triple = try click(3)
        let modified = try click(2, modifiers: .control)
        for event in [single, triple, modified] {
            XCTAssertTrue(AppDelegate.routeFullscreenDoubleClick(
                event, isOnVideo: { true }, toggle: { toggles += 1 }
            ) === event)
        }
        XCTAssertTrue(AppDelegate.routeFullscreenDoubleClick(
            double, isOnVideo: { false }, toggle: { toggles += 1 }
        ) === double)
        XCTAssertEqual(toggles, 0)

        XCTAssertNil(AppDelegate.routeFullscreenDoubleClick(
            double, isOnVideo: { true }, toggle: { toggles += 1 }
        ))
        XCTAssertEqual(toggles, 1)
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
