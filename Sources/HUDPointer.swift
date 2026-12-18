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

/// Reassert the hand as the pointer moves, not only when AppKit enters or
/// invalidates its tracking regions.
private final class HUDControlHover {
    private var area: NSTrackingArea?

    func install(on control: NSControl) {
        if let area { control.removeTrackingArea(area) }
        let area = NSTrackingArea(rect: .zero,
                                  options: [.cursorUpdate, .mouseMoved, .activeInKeyWindow, .inVisibleRect],
                                  owner: control)
        control.addTrackingArea(area)
        self.area = area
    }

    func update(_ event: NSEvent, for control: NSControl) -> Bool {
        guard let area else { return false }
        if event.type == .cursorUpdate {
            guard event.trackingArea === area else { return false }
        } else {
            guard event.type == .mouseMoved,
                  control.visibleRect.contains(control.convert(event.locationInWindow, from: nil)) else { return false }
        }
        (control.hudPointingHandRect == nil ? NSCursor.arrow : .pointingHand).set()
        return true
    }
}

class HUDPointingSlider: NSSlider {
    private let hover = HUDControlHover()

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        hover.install(on: self)
    }

    override func cursorUpdate(with event: NSEvent) {
        if !hover.update(event, for: self) { super.cursorUpdate(with: event) }
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        _ = hover.update(event, for: self)
    }
}

class HUDPointingButton: PlayerControlButton {
    private let hover = HUDControlHover()
    override var usesHUDCursorRect: Bool { false }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        hover.install(on: self)
    }

    override func cursorUpdate(with event: NSEvent) {
        if !hover.update(event, for: self) { super.cursorUpdate(with: event) }
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        _ = hover.update(event, for: self)
    }
}

final class HUDPointingSwitch: NSSwitch {
    private let hover = HUDControlHover()

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        hover.install(on: self)
    }

    override func cursorUpdate(with event: NSEvent) {
        if !hover.update(event, for: self) { super.cursorUpdate(with: event) }
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        _ = hover.update(event, for: self)
    }
}

final class HUDPointingSegments: NSSegmentedControl {
    private let hover = HUDControlHover()

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        hover.install(on: self)
    }

    override func cursorUpdate(with event: NSEvent) {
        if !hover.update(event, for: self) { super.cursorUpdate(with: event) }
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        _ = hover.update(event, for: self)
    }
}
