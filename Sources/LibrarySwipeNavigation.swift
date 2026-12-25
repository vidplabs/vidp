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

/// Native geometry marker for the entire visible horizontal shelf viewport.
/// SwiftUI may hit-test an overlay or a hosting view instead of the underlying
/// NSScrollView (and short rows have no horizontal document overflow at all).
/// The marker never intercepts input and is clipped by enclosing scroll views.
struct LibraryShelfSwipeRegion: NSViewRepresentable {
    func makeNSView(context: Context) -> Marker { Marker() }
    func updateNSView(_ view: Marker, context: Context) {}

    final class Marker: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    static func contains(_ windowPoint: NSPoint, in view: NSView) -> Bool {
        guard !view.isHiddenOrHasHiddenAncestor else { return false }
        if view is Marker {
            return view.bounds.intersection(view.visibleRect).contains(view.convert(windowPoint, from: nil))
        }
        return view.subviews.contains { contains(windowPoint, in: $0) }
    }
}

/// Owns a phased gesture from its beginning, not from its current pointer or
/// scroll offset. A horizontal shelf keeps its gesture even at either edge.
struct LibrarySwipeGesture {
    enum Origin { case page, shelf, outside }
    private var origin: Origin?
    private var provisional = false
    private var momentum = false
    private var swipe = LibraryPageSwipe()

    mutating func reset() {
        origin = nil; provisional = false; momentum = false
        swipe.begin(allowed: false)
    }

    mutating func scroll(phase: NSEvent.Phase, momentumPhase: NSEvent.Phase,
                         start: @autoclosure () -> Origin, x: CGFloat, y: CGFloat) -> LibraryPageSwipe.Direction? {
        if !momentumPhase.isEmpty {
            if momentumPhase.contains(.began) || momentumPhase.contains(.changed) { momentum = true }
            if momentumPhase.contains(.ended) || momentumPhase.contains(.cancelled) { momentum = false }
            return nil
        }
        if phase.contains(.mayBegin) {
            reset()
            origin = start()
            provisional = true
        }
        if phase.contains(.began) {
            if !provisional {
                reset()
                origin = start()
            }
            provisional = false
            swipe.begin(allowed: origin == .page)
        }
        if phase.contains(.cancelled) {
            reset()
            return nil
        }
        swipe.add(x: x, y: y)
        if phase.contains(.ended) {
            let direction = swipe.end()
            origin = nil; provisional = false
            return direction
        }
        return nil
    }

    func nativeSwipe(at start: Origin, x: CGFloat, y: CGFloat) -> LibraryPageSwipe.Direction? {
        // A native swipe may accompany an active scroll gesture. Never count
        // both routes, or let an active shelf gesture become page navigation.
        guard origin == nil, !momentum, start == .page else { return nil }
        return LibraryPageSwipe.nativeDirection(x: x, y: y)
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
        private var gesture = LibrarySwipeGesture()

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
            gesture.reset()
        }

        private func handle(_ event: NSEvent) -> NSEvent? {
            guard let window, event.window === window, window.isKeyWindow,
                  window.attachedSheet == nil, !isHiddenOrHasHiddenAncestor,
                  canGoBack || canGoForward else {
                gesture.reset()
                return event
            }
            let point = event.locationInWindow
            if event.type == .swipe {
                guard let direction = routeNativeSwipe(at: point, x: event.deltaX, y: event.deltaY) else { return event }
                return perform(direction) ? nil : event
            }
            guard event.hasPreciseScrollingDeltas,
                  NSEvent.isSwipeTrackingFromScrollEventsEnabled else { return event }
            if let direction = routeScroll(at: point, phase: event.phase, momentumPhase: event.momentumPhase,
                                           x: event.scrollingDeltaX, y: event.scrollingDeltaY), perform(direction) { return nil }
            return event
        }

        func routeNativeSwipe(at point: NSPoint, x: CGFloat, y: CGFloat) -> LibraryPageSwipe.Direction? {
            gesture.nativeSwipe(at: origin(at: point), x: x, y: y)
        }

        func routeScroll(at point: NSPoint, phase: NSEvent.Phase, momentumPhase: NSEvent.Phase = [],
                         x: CGFloat, y: CGFloat) -> LibraryPageSwipe.Direction? {
            gesture.scroll(phase: phase, momentumPhase: momentumPhase, start: origin(at: point), x: x, y: y)
        }

        private func origin(at point: NSPoint) -> LibrarySwipeGesture.Origin {
            guard bounds.contains(convert(point, from: nil)), let root = window?.contentView else { return .outside }
            return LibraryShelfSwipeRegion.contains(point, in: root) ? .shelf : .page
        }

        private func perform(_ direction: LibraryPageSwipe.Direction) -> Bool {
            guard direction == .back ? canGoBack : canGoForward else { return false }
            navigate?(direction)
            return true
        }

    }
}
