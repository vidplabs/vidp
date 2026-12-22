// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import SwiftUI

/// One completed, predominantly horizontal page gesture. Momentum and cancelled
/// gestures must never navigate, nor may a gesture leak into the next page.
struct LibraryPageSwipe {
    enum Direction: Equatable { case back, forward }

    private var x: CGFloat = 0
    private var y: CGFloat = 0
    private var tracking = false

    mutating func begin(allowed: Bool) {
        x = 0; y = 0; tracking = allowed
    }

    mutating func add(x: CGFloat, y: CGFloat) {
        guard tracking else { return }
        self.x += x; self.y += abs(y)
    }

    mutating func end(cancelled: Bool = false) -> Direction? {
        defer { begin(allowed: false) }
        guard tracking, !cancelled, abs(x) >= 60, abs(x) > y * 1.5 else { return nil }
        return x > 0 ? .back : .forward
    }

    static func nativeDirection(x: CGFloat, y: CGFloat) -> Direction? {
        guard abs(x) > abs(y) else { return nil }
        // AppKit swipe events use -1 for right and +1 for left.
        return x < 0 ? .back : .forward
    }
}

/// Monitors only the Library detail viewport in its own key window. The native
/// horizontal shelf scroll views always keep their scroll events.
struct LibrarySwipeNavigation: NSViewRepresentable {
    let canGoBack: Bool
    let canGoForward: Bool
    let navigate: (LibraryPageSwipe.Direction) -> Void

    func makeNSView(context: Context) -> Anchor { Anchor() }

    func updateNSView(_ view: Anchor, context: Context) {
        view.canGoBack = canGoBack
        view.canGoForward = canGoForward
        view.navigate = navigate
    }

    static func dismantleNSView(_ view: Anchor, coordinator: ()) { view.stopMonitoring() }

    final class Anchor: NSView {
        var canGoBack = false
        var canGoForward = false
        var navigate: ((LibraryPageSwipe.Direction) -> Void)?
        private var monitor: Any?
        private var swipe = LibraryPageSwipe()

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stopMonitoring()
            if window != nil {
                monitor = NSEvent.addLocalMonitorForEvents(matching: [.swipe, .scrollWheel]) { [weak self] event in
                    guard let self else { return event }
                    return self.handle(event)
                }
            }
        }

        func stopMonitoring() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            swipe.begin(allowed: false)
        }

        private func handle(_ event: NSEvent) -> NSEvent? {
            guard let window, event.window === window, window.isKeyWindow,
                  window.attachedSheet == nil, !isHiddenOrHasHiddenAncestor,
                  canGoBack || canGoForward else {
                swipe.begin(allowed: false)
                return event
            }
            let inside = bounds.contains(convert(event.locationInWindow, from: nil))
            if event.type == .swipe {
                guard inside, let direction = LibraryPageSwipe.nativeDirection(x: event.deltaX, y: event.deltaY) else { return event }
                return perform(direction) ? nil : event
            }
            guard event.hasPreciseScrollingDeltas, event.momentumPhase.isEmpty,
                  NSEvent.isSwipeTrackingFromScrollEventsEnabled else { return event }
            if event.phase.contains(.began) {
                swipe.begin(allowed: inside && !overHorizontalScrollView(event, window: window))
            }
            if event.phase.contains(.cancelled) {
                _ = swipe.end(cancelled: true)
                return event
            }
            swipe.add(x: event.scrollingDeltaX, y: event.scrollingDeltaY)
            if event.phase.contains(.ended), let direction = swipe.end(), perform(direction) { return nil }
            return event
        }

        private func perform(_ direction: LibraryPageSwipe.Direction) -> Bool {
            guard direction == .back ? canGoBack : canGoForward else { return false }
            navigate?(direction)
            return true
        }

        private func overHorizontalScrollView(_ event: NSEvent, window: NSWindow) -> Bool {
            guard let root = window.contentView else { return false }
            let point = root.superview?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow
            var hit = root.hitTest(point)
            while let candidate = hit {
                if let scroll = candidate as? NSScrollView,
                   let document = scroll.documentView,
                   document.frame.width > scroll.contentView.bounds.width + 1 {
                    return true
                }
                hit = candidate.superview
            }
            return false
        }
    }
}
