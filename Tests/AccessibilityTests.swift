// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import XCTest
@testable import Vidp

final class AccessibilityTests: XCTestCase {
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
        XCTAssertEqual(buttons.count, 14)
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
    func testPlaybackSpeedMenuAndControlReflectCurrentSpeed() {
        _ = NSApplication.shared
        let hud = HUDOverlayView(frame: .zero)
        let button = descendants(of: hud).compactMap { $0 as? NSButton }
            .first { $0.accessibilityLabel() == "Playback speed" }

        XCTAssertNotNil(button?.image)
        XCTAssertEqual(button?.accessibilityRole(), .menuButton)
        XCTAssertEqual(button?.toolTip, "Speed: 1x")
        hud.updateSpeedButton(1.75)
        XCTAssertEqual(button?.toolTip, "Speed: 1.75x")
        XCTAssertEqual(button?.accessibilityValue() as? String, "1.75x")

        let menu = hud.makeSpeedMenu(currentSpeed: 1.75)
        XCTAssertEqual(menu.items.map(\.title),
                       ["0.5x", "0.75x", "1x (Normal)", "1.25x", "1.5x", "1.75x", "2x"])
        XCTAssertEqual(menu.items.compactMap { $0.representedObject as? Double },
                       [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0])
        XCTAssertEqual(menu.items.filter { $0.state == .on }.map(\.title), ["1.75x"])
        XCTAssertEqual(hud.makeSpeedMenu(currentSpeed: 1).items.filter { $0.state == .on }.map(\.title),
                       ["1x (Normal)"])
        XCTAssertFalse(hud.makeSpeedMenu(currentSpeed: 1.1).items.contains { $0.state == .on })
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
    func testSettingsFieldsHaveDistinctNames() {
        _ = NSApplication.shared
        let settings = SettingsSidebarView(frame: .zero)
        let controls = descendants(of: settings).filter {
            $0 is NSPopUpButton || $0 is NSColorWell || $0 is NSStepper
                || ($0 as? NSTextField)?.isEditable == true
        }
        let names = controls.compactMap { $0.accessibilityLabel() }
        XCTAssertFalse(controls.isEmpty)
        XCTAssertEqual(names.count, controls.count)
        XCTAssertEqual(Set(names).count, names.count)
    }
}

@MainActor
private final class PlaybackShortcutValidator: NSObject, NSMenuItemValidation {
    var settingsOpen = false
    var activations = 0

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        AppDelegate.settingsAllowPlaybackShortcut(menuItem, settingsOpen: settingsOpen)
    }

    @objc func activate(_ sender: NSMenuItem) {
        activations += 1
    }
}
