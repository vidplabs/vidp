// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import SwiftUI

/// Ephemeral, title-only search within the current supported Library page.
struct LibraryTitleFilter: Equatable {
    var query = ""

    var hasQuery: Bool { !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    mutating func clear() { query = "" }

    func matches(title: String) -> Bool {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty || title.localizedStandardContains(text)
    }

    // Match the title actually rendered by each poster, after grouping and
    // sorting, so a show's representative episode cannot change on filtering.
    func entries(_ entries: [LibraryPosterEntry], for destination: LibraryDestination) -> [LibraryPosterEntry] {
        guard destination.supportsTitleFilter, hasQuery else { return entries }
        return entries.filter { matches(title: $0.showTitle ?? $0.video.title) }
    }
}

/// The always-visible native AppKit search control. macOS supplies its bezel,
/// icons, cancel button and editing behavior just like other native controls.
struct LibraryNativeTitleFilterField: NSViewRepresentable {
    @Binding var query: String
    @Binding var isFocused: Bool
    var placeholder = "Filter titles"

    func makeCoordinator() -> Coordinator { Coordinator(query: $query, isFocused: $isFocused) }

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.controlSize = .regular
        field.placeholderString = placeholder
        field.setAccessibilityLabel("\(placeholder) by title")
        field.sendsSearchStringImmediately = true
        field.sendsWholeSearchString = false
        field.delegate = context.coordinator
        field.target = context.coordinator
        field.action = #selector(Coordinator.searchChanged(_:))
        field.stringValue = query
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        let coordinator = context.coordinator
        coordinator.query = $query
        coordinator.isFocused = $isFocused
        field.placeholderString = placeholder
        field.setAccessibilityLabel("\(placeholder) by title")
        if field.stringValue != query {
            field.stringValue = query
            field.currentEditor()?.string = query
        }
        // Never autofocus on tab entry: only an explicit focus request or a
        // click activates the field editor. Release it on an empty Escape.
        if isFocused && field.currentEditor() == nil {
            DispatchQueue.main.async { [weak field, weak coordinator] in
                guard let field, let coordinator, coordinator.isFocused.wrappedValue,
                      let window = field.window, window.isKeyWindow,
                      !field.isHiddenOrHasHiddenAncestor, field.currentEditor() == nil else { return }
                window.makeFirstResponder(field)
            }
        } else if !isFocused && field.currentEditor() != nil {
            field.window?.makeFirstResponder(nil)
        }
    }

    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var query: Binding<String>
        var isFocused: Binding<Bool>

        init(query: Binding<String>, isFocused: Binding<Bool>) {
            self.query = query
            self.isFocused = isFocused
        }

        @objc func searchChanged(_ field: NSSearchField) {
            if query.wrappedValue != field.stringValue { query.wrappedValue = field.stringValue }
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSSearchField else { return }
            searchChanged(field)
        }

        func controlTextDidBeginEditing(_ notification: Notification) {
            if !isFocused.wrappedValue { isFocused.wrappedValue = true }
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            if isFocused.wrappedValue { isFocused.wrappedValue = false }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            guard commandSelector == #selector(NSResponder.cancelOperation(_:)),
                  let field = control as? NSSearchField else { return false }
            if field.stringValue.isEmpty {
                isFocused.wrappedValue = false
                field.window?.makeFirstResponder(nil)
            } else {
                field.stringValue = ""
                textView.string = ""
                searchChanged(field)
            }
            return true
        }
    }
}

/// A local key equivalent that exists only while a supported Library browse page is displayed.
/// Unlike a global menu item, it cannot intercept the user's playback shortcuts.
struct LibraryTitleFilterShortcut: NSViewRepresentable {
    let isFieldFocused: Bool
    let focus: () -> Void
    let escape: () -> Void

    static func matches(_ event: NSEvent) -> Bool {
        event.type == .keyDown && !event.isARepeat
            && event.modifierFlags.intersection([.command, .option, .control, .shift]) == [.command, .option]
            && event.charactersIgnoringModifiers?.lowercased() == "f"
    }

    static func matchesEscape(_ event: NSEvent) -> Bool {
        event.type == .keyDown && !event.isARepeat && event.keyCode == 53
            && event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
    }

    func makeNSView(context: Context) -> Anchor { Anchor() }

    func updateNSView(_ view: Anchor, context: Context) {
        view.isFieldFocused = isFieldFocused
        view.focus = focus
        view.escape = escape
    }

    static func dismantleNSView(_ view: Anchor, coordinator: ()) { view.stopMonitoring() }

    final class Anchor: NSView {
        var isFieldFocused = false
        var focus: (() -> Void)?
        var escape: (() -> Void)?
        private var monitor: Any?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stopMonitoring()
            if window != nil {
                monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                    guard let self, let window = self.window, event.window === window, window.isKeyWindow,
                          window.attachedSheet == nil, NSApp.modalWindow == nil, !self.isHiddenOrHasHiddenAncestor else { return event }
                    if LibraryTitleFilterShortcut.matches(event), let focus = self.focus {
                        focus()
                        return nil
                    }
                    if self.isFieldFocused, LibraryTitleFilterShortcut.matchesEscape(event), let escape = self.escape {
                        escape()
                        return nil
                    }
                    return event
                }
            }
        }

        func stopMonitoring() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
    }
}
