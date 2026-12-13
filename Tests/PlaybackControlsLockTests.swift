// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import XCTest
@testable import Vidp

final class PlaybackControlsLockTests: XCTestCase {
    @MainActor
    func testLockHidesHUDThroughKeyboardPlaybackChangesAndPlaylistLoads() throws {
        _ = NSApplication.shared
        let hud = HUDOverlayView(frame: NSRect(x: 0, y: 0, width: 800, height: 450))
        hud.setFileLoaded(true)
        hud.revealControls()
        func descendants(_ view: NSView) -> [NSView] {
            view.subviews.flatMap { [$0] + descendants($0) }
        }
        let controls = descendants(hud).compactMap { $0 as? NSControl }
        let button = try XCTUnwrap(controls.compactMap { $0 as? NSButton }
            .first { $0.accessibilityLabel() == "Lock Controls" })
        let scrubber = try XCTUnwrap(controls.first { $0 is ScrubSlider })
        let pip = try XCTUnwrap(controls.compactMap { $0 as? NSButton }
            .first { $0.accessibilityLabel() == "Toggle Picture in Picture" })
        hud.layoutSubtreeIfNeeded()
        let lockFrame = hud.convert(button.bounds, from: button)
        let pipFrame = hud.convert(pip.bounds, from: pip)
        XCTAssertEqual(lockFrame.midY, pipFrame.midY, accuracy: 1)
        XCTAssertEqual(lockFrame.minX - pipFrame.maxX, 12, accuracy: 1)

        hud.setControlsLocked(true)
        hud.layoutSubtreeIfNeeded()
        XCTAssertEqual(hud.convert(button.bounds, from: button), lockFrame)
        XCTAssertEqual(button.accessibilityLabel(), "Unlock Controls")
        XCTAssertEqual(button.accessibilityValue() as? String, "Locked")
        XCTAssertFalse(button.isHiddenOrHasHiddenAncestor)
        XCTAssertTrue(scrubber.isHiddenOrHasHiddenAncestor)
        for control in controls where control !== button {
            XCTAssertTrue(control.isHiddenOrHasHiddenAncestor, "\(control)")
        }

        hud.setPaused(true)
        hud.setPaused(false)
        hud.revealControls()
        XCTAssertTrue(scrubber.isHiddenOrHasHiddenAncestor)
        hud.setFileLoaded(false, preserveLock: true)
        hud.setFileLoaded(true)
        XCTAssertTrue(hud.controlsLocked)
        XCTAssertTrue(scrubber.isHiddenOrHasHiddenAncestor)

        hud.setControlsLocked(false)
        XCTAssertFalse(scrubber.isHiddenOrHasHiddenAncestor)
        XCTAssertEqual(button.accessibilityLabel(), "Lock Controls")
        XCTAssertEqual(button.accessibilityValue() as? String, "Unlocked")

        hud.setControlsLocked(true)
        hud.setFileLoaded(false)
        XCTAssertFalse(hud.controlsLocked)
    }

    @MainActor
    func testLockIconExpiryHidesCursorOnlyOverPlayer() throws {
        _ = NSApplication.shared
        let hud = HUDOverlayView(frame: NSRect(x: 0, y: 0, width: 800, height: 450))
        hud.setFileLoaded(true)
        hud.revealControls()
        var hides = 0
        let hideCursor = { hides += 1 }

        hud.expireLockedIcon(pointerInsidePlayer: true, hideCursor: hideCursor)
        XCTAssertEqual(hides, 0)

        hud.setControlsLocked(true)
        func lockButton(in view: NSView) -> NSButton? {
            if let button = view as? NSButton, button.accessibilityLabel() == "Unlock Controls" {
                return button
            }
            return view.subviews.lazy.compactMap { lockButton(in: $0) }.first
        }
        let button = try XCTUnwrap(lockButton(in: hud))
        hud.expireLockedIcon(pointerInsidePlayer: false, hideCursor: hideCursor)
        XCTAssertTrue(button.isHiddenOrHasHiddenAncestor)
        XCTAssertEqual(hides, 0)

        hud.showLockedIcon()
        XCTAssertFalse(button.isHiddenOrHasHiddenAncestor)
        hud.expireLockedIcon(pointerInsidePlayer: true, hideCursor: hideCursor)
        XCTAssertTrue(button.isHiddenOrHasHiddenAncestor)
        XCTAssertEqual(hides, 1)
        hud.setFileLoaded(false)
    }

    @MainActor
    func testLockedPointerBlocksDoubleClickDragAndScrollButNotUnlockOrKeys() throws {
        func pointer(_ type: NSEvent.EventType, count: Int = 1) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: 0, context: nil, eventNumber: 1, clickCount: count, pressure: 1
            ))
        }
        let double = try pointer(.leftMouseDown, count: 2)
        let drag = try pointer(.leftMouseDragged)
        let scroll = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil, units: .line, wheelCount: 1,
            wheel1: 1, wheel2: 0, wheel3: 0
        ).flatMap(NSEvent.init(cgEvent:)))
        let key = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.command], timestamp: 0,
            windowNumber: 0, context: nil, characters: "l", charactersIgnoringModifiers: "l",
            isARepeat: false, keyCode: 37
        ))
        var flashes = 0
        for event in [double, drag, scroll] {
            XCTAssertNil(AppDelegate.routeLockedPlaybackPointer(event, onUnlock: false) { flashes += 1 })
        }
        XCTAssertEqual(flashes, 1)
        for event in [try pointer(.leftMouseDown), try pointer(.leftMouseUp)] {
            XCTAssertTrue(AppDelegate.routeLockedPlaybackPointer(event, onUnlock: true) {} === event)
        }
        XCTAssertTrue(AppDelegate.routeLockedPlaybackPointer(key, onUnlock: false) {} === key)
    }
}
