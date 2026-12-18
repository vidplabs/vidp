// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit

extension NSControl {
    var hudPointingHandRect: NSRect? {
        guard isEnabled, !isHiddenOrHasHiddenAncestor, !visibleRect.isEmpty else { return nil }
        return visibleRect
    }

    func addHUDPointingHandCursorRect() {
        if let rect = hudPointingHandRect {
            addCursorRect(rect, cursor: .pointingHand)
        }
    }
}

class HUDPointingSlider: NSSlider {
    private var pointingArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let pointingArea { removeTrackingArea(pointingArea) }
        // Use the slider's cursor event rather than a competing cursor rectangle.
        let area = NSTrackingArea(rect: .zero,
                                  options: [.cursorUpdate, .activeInKeyWindow, .inVisibleRect],
                                  owner: self)
        addTrackingArea(area)
        pointingArea = area
    }

    override func cursorUpdate(with event: NSEvent) {
        if let pointingArea, event.trackingArea === pointingArea {
            (hudPointingHandRect == nil ? NSCursor.arrow : .pointingHand).set()
        } else {
            super.cursorUpdate(with: event)
        }
    }
}

final class HUDPointingSwitch: NSSwitch {
    override func resetCursorRects() {
        super.resetCursorRects()
        addHUDPointingHandCursorRect()
    }
}

final class HUDPointingSegments: NSSegmentedControl {
    override func resetCursorRects() {
        super.resetCursorRects()
        addHUDPointingHandCursorRect()
    }
}
