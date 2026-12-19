// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import XCTest
@testable import Vidp

final class AccessibilityTests: XCTestCase {
    @MainActor
    func testHUDHandCursorOnlyCoversEnabledVisibleControls() {
        let frame = NSRect(x: 0, y: 0, width: 36, height: 24)
        let controls: [NSControl] = [
            PlayerControlButton(frame: frame), ScrubSlider(frame: frame),
            HUDVolumeSlider(frame: frame), HUDPointingSwitch(frame: frame),
            HUDPointingSegments(frame: frame),
        ]
        let parent = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 100))
        for control in controls {
            parent.addSubview(control)
            XCTAssertNotNil(control.hudPointingHandRect)
            control.isEnabled = false
            XCTAssertNil(control.hudPointingHandRect)
            control.isEnabled = true
            control.isHidden = true
            XCTAssertNil(control.hudPointingHandRect)
        }
    }

    @MainActor
    func testHUDSlidersMuteAndTimestampRefreshTheCursorOnMouseMovement() {
        let frame = NSRect(x: 0, y: 0, width: 100, height: 24)
        for control in [ScrubSlider(frame: frame), HUDVolumeSlider(frame: frame), HUDPointingButton(frame: frame), HUDTimeButton()] as [NSControl] {
            control.updateTrackingAreas()
            control.updateTrackingAreas()
            let areas = control.trackingAreas.filter {
                $0.owner === control && $0.options.contains([.cursorUpdate, .mouseMoved, .activeInKeyWindow, .inVisibleRect])
            }
            XCTAssertEqual(areas.count, 1)
        }
    }

    @MainActor
    func testSettingsDismissalRestoresPlaybackFocusAndAutoHide() throws {
        _ = NSApplication.shared
        let rect = NSRect(x: 0, y: 0, width: 800, height: 500)
        let window = NSWindow(contentRect: rect, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let player = SettingsTestPlaybackView(frame: rect)
        let hud = HUDOverlayView(frame: rect)
        window.contentView = player
        player.addSubview(hud)
        hud.setFileLoaded(true)
        defer { hud.setFileLoaded(false) }
        hud.setPaused(false)
        XCTAssertTrue(window.makeFirstResponder(player))

        hud.toggleSettingsPopover()
        XCTAssertTrue(window.firstResponder is HUDSettingsPopover)
        hud.dismissSettingsPopover()
        XCTAssertTrue(window.firstResponder === player)

        // VoiceOver intentionally keeps the HUD visible regardless of focus.
        if !NSWorkspace.shared.isVoiceOverEnabled {
            RunLoop.current.run(until: Date().addingTimeInterval(3.4))
            XCTAssertFalse(hud.controlsVisible)
        }
    }

    @MainActor
    func testSettingsDismissalRestoresGearWhenItHadFocus() throws {
        _ = NSApplication.shared
        let rect = NSRect(x: 0, y: 0, width: 800, height: 500)
        let window = NSWindow(contentRect: rect, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let hud = HUDOverlayView(frame: rect)
        window.contentView = hud
        hud.setFileLoaded(true)
        defer { hud.setFileLoaded(false) }
        hud.revealControls()
        let gear = try XCTUnwrap(descendants(of: hud).compactMap { $0 as? NSButton }
            .first { $0.accessibilityLabel() == "Settings" })
        XCTAssertTrue(window.makeFirstResponder(gear))
        gear.performClick(nil)
        XCTAssertTrue(window.firstResponder is HUDSettingsPopover)
        hud.dismissSettingsPopover()
        XCTAssertTrue(window.firstResponder === gear)
    }

    @MainActor
    func testSettingsKeepUnmodifiedKeysOutOfPlaybackMenu() {
        _ = NSApplication.shared
        let validator = PlaybackShortcutValidator()
        let menu = PlaybackMenu(title: "Playback")
        menu.settingsOpen = { validator.settingsOpen }
        let mainMenu = NSMenu(title: "Main")
        let playbackItem = NSMenuItem(title: "Playback", action: nil, keyEquivalent: "")
        playbackItem.submenu = menu
        mainMenu.addItem(playbackItem)
        let item = NSMenuItem(title: "Play/Pause", action: #selector(PlaybackShortcutValidator.activate(_:)), keyEquivalent: " ")
        item.keyEquivalentModifierMask = []
        item.target = validator
        menu.addItem(item)
        let space = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: " ", charactersIgnoringModifiers: " ",
            isARepeat: false, keyCode: 49)!

        validator.settingsOpen = true
        XCTAssertFalse(mainMenu.performKeyEquivalent(with: space))
        XCTAssertEqual(validator.activations, 0)
        // Shift-arrow seeks must also yield to settings controls.
        item.keyEquivalentModifierMask = .shift
        XCTAssertFalse(validator.validateMenuItem(item))
        // Keep modified commands, such as Command-W, available.
        item.keyEquivalentModifierMask = .command
        XCTAssertTrue(validator.validateMenuItem(item))

        validator.settingsOpen = false
        item.keyEquivalentModifierMask = []
        XCTAssertTrue(mainMenu.performKeyEquivalent(with: space))
        XCTAssertEqual(validator.activations, 1)
    }

    @MainActor
    func testFocusedButtonReceivesSpaceInsteadOfPlayPause() {
        _ = NSApplication.shared
        let validator = PlaybackShortcutValidator()
        var buttonFocused = true
        let menu = PlaybackMenu(title: "Playback")
        menu.focusedButtonTakesSpace = { buttonFocused }
        let mainMenu = NSMenu(title: "Main")
        let playbackItem = NSMenuItem(title: "Playback", action: nil, keyEquivalent: "")
        playbackItem.submenu = menu
        mainMenu.addItem(playbackItem)
        let playPause = NSMenuItem(title: "Play/Pause", action: #selector(PlaybackShortcutValidator.activate(_:)), keyEquivalent: " ")
        playPause.keyEquivalentModifierMask = []
        playPause.target = validator
        menu.addItem(playPause)
        let mute = NSMenuItem(title: "Mute", action: #selector(PlaybackShortcutValidator.activate(_:)), keyEquivalent: "m")
        mute.keyEquivalentModifierMask = []
        mute.target = validator
        menu.addItem(mute)
        func key(_ characters: String, _ keyCode: UInt16) -> NSEvent {
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: 0, context: nil, characters: characters,
                charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode)!
        }

        // A focused button owns Space; other shortcuts keep working.
        XCTAssertFalse(mainMenu.performKeyEquivalent(with: key(" ", 49)))
        XCTAssertEqual(validator.activations, 0)
        XCTAssertTrue(mainMenu.performKeyEquivalent(with: key("m", 46)))
        XCTAssertEqual(validator.activations, 1)

        buttonFocused = false
        XCTAssertTrue(mainMenu.performKeyEquivalent(with: key(" ", 49)))
        XCTAssertEqual(validator.activations, 2)
    }

    @MainActor
    func testPlaybackMenuAdvertisesNewShortcutsAndDisablesThemOnHome() throws {
        let app = NSApplication.shared
        let oldMain = app.mainMenu
        let oldWindows = app.windowsMenu
        let oldHelp = app.helpMenu
        defer {
            app.mainMenu = oldMain
            app.windowsMenu = oldWindows
            app.helpMenu = oldHelp
        }
        let delegate = AppDelegate()
        delegate.setupMainMenu()
        let menu = try XCTUnwrap(app.mainMenu?.items.compactMap(\.submenu).first { $0.title == "Playback" })
        let equivalent = [("Next Video", "n", true), ("Previous Video", "p", true),
                          ("Toggle Player Controls", "h", false), ("Toggle Playlist", "q", false),
                          ("Picture in Picture", "p", false), ("Play/Pause", "k", false),
                          ("Skip Back 10 Seconds", "j", false), ("Skip Forward 10 Seconds", "l", false)]
        for (title, key, shifted) in equivalent {
            let item = try XCTUnwrap(menu.items.first {
                $0.title == title && $0.keyEquivalent.lowercased() == key
            })
            XCTAssertEqual(item.keyEquivalentModifierMask, shifted ? .shift : [])
            XCTAssertFalse(delegate.validateMenuItem(item))
        }
        // Use the real menu bindings with a recorder to check AppKit's matching,
        // including plain P versus Shift+P.
        let validator = PlaybackShortcutValidator()
        for item in menu.items where !item.isSeparatorItem {
            item.target = validator
            item.action = #selector(PlaybackShortcutValidator.activate(_:))
        }
        let root = try XCTUnwrap(app.mainMenu)
        for (typed, flags, code, title) in [
            ("N", NSEvent.ModifierFlags.shift, UInt16(45), "Next Video"),
            ("P", .shift, 35, "Previous Video"),
            ("p", [], 35, "Picture in Picture"),
            ("h", [], 4, "Toggle Player Controls"),
            ("q", [], 12, "Toggle Playlist"),
            ("l", [], 37, "Skip Forward 10 Seconds"),
        ] {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil, characters: typed,
                charactersIgnoringModifiers: typed, isARepeat: false, keyCode: code))
            XCTAssertTrue(root.performKeyEquivalent(with: event), typed)
            XCTAssertEqual(validator.lastTitle, title)
        }
    }

    @MainActor
    func testPlaybackMenuYieldsKeyboardInputToTextEditor() throws {
        _ = NSApplication.shared
        let field = NSTextField()
        field.isEditable = true
        let editor = NSTextView()
        editor.isFieldEditor = true
        XCTAssertTrue(AppDelegate.isEditingText(field))
        XCTAssertTrue(AppDelegate.isEditingText(editor))
        XCTAssertFalse(AppDelegate.isEditingText(NSTextField(labelWithString: "Label")))
        let menu = PlaybackMenu(title: "Playback")
        let validator = PlaybackShortcutValidator()
        var typing = false
        menu.textInputActive = { typing && AppDelegate.isEditingText(editor) }
        let root = NSMenu(title: "Main")
        let parent = NSMenuItem()
        parent.submenu = menu
        root.addItem(parent)
        for (key, typed, flags, code) in [
            ("q", "q", NSEvent.ModifierFlags(), UInt16(12)), ("n", "N", .shift, 45), (" ", " ", [], 49),
        ] {
            let item = NSMenuItem(title: key, action: #selector(PlaybackShortcutValidator.activate(_:)),
                                  keyEquivalent: flags.contains(.shift) ? key.uppercased() : key)
            item.target = validator
            item.keyEquivalentModifierMask = flags
            menu.addItem(item)
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil, characters: typed,
                charactersIgnoringModifiers: typed, isARepeat: false, keyCode: code))
            typing = false
            XCTAssertTrue(root.performKeyEquivalent(with: event), "Failed keyboard match: \(key)")
            typing = true
            XCTAssertFalse(root.performKeyEquivalent(with: event))
        }
        XCTAssertEqual(validator.activations, 3)
    }

    @MainActor
    func testVolumeShortcutRoutesSingleAndRepeatedArrowsExactlyOnce() {
        func event(_ code: UInt16, repeated: Bool = false, type: NSEvent.EventType = .keyDown,
                   modifiers: NSEvent.ModifierFlags = []) -> NSEvent {
            NSEvent.keyEvent(with: type, location: .zero, modifierFlags: modifiers, timestamp: 0,
                             windowNumber: 0, context: nil, characters: "",
                             charactersIgnoringModifiers: "", isARepeat: repeated, keyCode: code)!
        }

        var deltas: [Int] = []
        let adjust: (Int) -> Void = { deltas.append($0) }
        XCTAssertNil(AppDelegate.routeVolumeShortcut(event(126), adjust: adjust))
        XCTAssertNil(AppDelegate.routeVolumeShortcut(event(126, repeated: true), adjust: adjust))
        XCTAssertNil(AppDelegate.routeVolumeShortcut(event(125, repeated: true), adjust: adjust))
        XCTAssertNil(AppDelegate.routeVolumeShortcut(event(125, repeated: true, modifiers: .shift), adjust: adjust))
        for untouched in [event(123), event(126, type: .keyUp), event(126, modifiers: .command),
                          event(126, modifiers: .control), event(126, modifiers: .option)] {
            XCTAssertTrue(AppDelegate.routeVolumeShortcut(untouched, adjust: adjust) === untouched)
        }
        XCTAssertEqual(deltas, [1, 1, -1, -1])
    }

    @MainActor
    private func descendants(of view: NSView) -> [NSView] {
        view.subviews.flatMap { [$0] + descendants(of: $0) }
    }

    @MainActor
    func testPlayerButtonsHaveNamesAndReflectPlaybackState() {
        _ = NSApplication.shared
        let hud = HUDOverlayView(frame: NSRect(x: 0, y: 0, width: 1000, height: 600))
        let buttons = descendants(of: hud).compactMap { $0 as? NSButton }
        XCTAssertEqual(buttons.count, 15)
        XCTAssertFalse(buttons.contains { $0.accessibilityLabel() == "Lock player controls" })
        XCTAssertFalse(buttons.contains { $0.accessibilityLabel() == "Playback speed" })
        XCTAssertTrue(buttons.allSatisfy { !($0.accessibilityLabel() ?? "").isEmpty })
        XCTAssertTrue(buttons.allSatisfy { $0.focusRingType != .none })
        let play = buttons.first { $0.accessibilityLabel() == "Play" }
        let mute = buttons.first { $0.accessibilityLabel() == "Mute" }
        XCTAssertNotNil(play)
        XCTAssertNotNil(mute)
        hud.updatePlayIcon(paused: false)
        hud.updateMuteIcon(muted: true)
        XCTAssertEqual(play?.accessibilityLabel(), "Pause")
        XCTAssertEqual(mute?.accessibilityLabel(), "Unmute")
        hud.updatePlayIcon(paused: true)
        hud.updateMuteIcon(muted: false)
        XCTAssertEqual(play?.accessibilityLabel(), "Play")
        XCTAssertEqual(mute?.accessibilityLabel(), "Mute")
    }

    @MainActor
    func testHUDUsesNativeSurfaceAndUpdatesAccessibilityAppearance() {
        _ = NSApplication.shared
        let button = PlayerControlButton(title: "Test", target: nil, action: nil)
        let surface = HUDOverlayView.HUDControlSurface(button: button, width: 56, height: 40)
        if #available(macOS 26, *) {
            XCTAssertTrue(surface.view is NSGlassEffectView)
            XCTAssertFalse(button.usesHUDVibrancy)
        } else {
            XCTAssertEqual((surface.view as? NSVisualEffectView)?.material, .hudWindow)
            XCTAssertTrue(button.allowsVibrancy)
        }

        surface.updateAccessibility(reduceTransparency: true, increaseContrast: true)
        XCTAssertEqual(surface.view.layer?.backgroundColor, NSColor.black.cgColor)
        XCTAssertEqual(surface.view.layer?.cornerRadius, 20)
        XCTAssertEqual(surface.view.layer?.borderWidth, 2)

        surface.updateAccessibility(reduceTransparency: false, increaseContrast: false)
        XCTAssertNil(surface.view.layer?.backgroundColor)
        XCTAssertEqual(surface.view.layer?.borderWidth, 0)
    }

    @MainActor
    func testPlaybackSpeedSelectionUsesNativeSegments() throws {
        _ = NSApplication.shared
        let popover = HUDSettingsPopover()
        let control = try XCTUnwrap(descendants(of: popover).compactMap { $0 as? NSSegmentedControl }.first)
        XCTAssertEqual(control.accessibilityLabel(), "Playback speed")
        XCTAssertEqual((0..<control.segmentCount).compactMap { control.label(forSegment: $0) },
                       ["0.5x", "1x", "1.25x", "1.5x", "2x"])
        popover.updateSpeed(1.75)
        XCTAssertEqual(control.selectedSegment, -1)
        popover.updateSpeed(0.75)
        XCTAssertEqual(control.selectedSegment, -1)
        popover.updateSpeed(1.25)
        XCTAssertEqual(control.selectedSegment, 2)

        var selected: Double?
        popover.onSpeedChange = { selected = $0 }
        control.selectedSegment = 4
        XCTAssertTrue(control.sendAction(control.action, to: control.target))
        XCTAssertEqual(selected, 2.0)
    }

    @MainActor
    func testUnloadedPlayerControlsAreHidden() {
        _ = NSApplication.shared
        let hud = HUDOverlayView(frame: .zero)
        XCTAssertTrue(hud.isHidden)
        hud.setFileLoaded(true)
        XCTAssertFalse(hud.isHidden)
        hud.setFileLoaded(false)
        XCTAssertTrue(hud.isHidden)
        let slider = descendants(of: hud).compactMap { $0 as? NSSlider }.first
        XCTAssertEqual(slider?.isEnabled, false)
    }

    @MainActor
    func testScrubberDescribesTimeInsteadOfFraction() {
        let slider = ScrubSlider(value: 0.5, minValue: 0, maxValue: 1, target: nil, action: nil)
        XCTAssertEqual(slider.accessibilityValueDescription(), "Unavailable")
        slider.mediaDuration = 180
        // The spoken value is localized; check its shape, then the English wording.
        XCTAssertEqual(
            slider.accessibilityValueDescription(),
            "\(ScrubSlider.spokenTime(90)) of \(ScrubSlider.spokenTime(180))")
        var english = Calendar(identifier: .gregorian)
        english.locale = Locale(identifier: "en_US")
        XCTAssertEqual(ScrubSlider.spokenTime(90, calendar: english), "1 minute, 30 seconds")
        XCTAssertEqual(ScrubSlider.spokenTime(180, calendar: english), "3 minutes")
        XCTAssertEqual(ScrubSlider.spokenTime(3_661, calendar: english), "1 hour, 1 minute, 1 second")
        XCTAssertEqual(ScrubSlider.spokenTime(0, calendar: english), "0 seconds")
        slider.mediaDuration = .nan
        XCTAssertEqual(slider.accessibilityValueDescription(), "Unavailable")
    }

    @MainActor
    func testSettingsAutoPiPUsesNativeAccessibleSwitch() throws {
        _ = NSApplication.shared
        let popover = HUDSettingsPopover()
        let toggle = try XCTUnwrap(descendants(of: popover).compactMap { $0 as? NSSwitch }.first)
        XCTAssertEqual(toggle.accessibilityLabel(), "Auto Picture in Picture")
        XCTAssertTrue(popover.acceptsFirstResponder)
        XCTAssertTrue(popover.nextKeyView === toggle)
        popover.updateAutoPiP(true)
        XCTAssertEqual(toggle.state, .on)
        var enabled: Bool?
        popover.onAutoPiPChange = { enabled = $0 }
        toggle.state = .off
        XCTAssertTrue(toggle.sendAction(toggle.action, to: toggle.target))
        XCTAssertEqual(enabled, false)
    }
}

@MainActor
private final class PlaybackShortcutValidator: NSObject, NSMenuItemValidation {
    var settingsOpen = false
    var activations = 0
    var lastTitle: String?

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        AppDelegate.settingsAllowPlaybackShortcut(menuItem, settingsOpen: settingsOpen)
    }

    @objc func activate(_ sender: NSMenuItem) {
        activations += 1
        lastTitle = sender.title
    }
}

private final class SettingsTestPlaybackView: NSView {
    override var acceptsFirstResponder: Bool { true }
}
