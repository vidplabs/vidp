// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import XCTest
@testable import Vidp

final class HUDBottomDockTests: XCTestCase {
    @MainActor
    func testTintedControlKeepsOpaqueBackingWithReduceTransparency() throws {
        _ = NSApplication.shared
        let surface = HUDOverlayView.HUDControlSurface(
            button: PlayerControlButton(frame: .zero), width: 100, height: 36)
        let tint = NSColor(srgbRed: 62.0 / 255, green: 144.0 / 255, blue: 1, alpha: 0.30)
        surface.setBackgroundTint(tint)
        surface.updateAccessibility(reduceTransparency: true, increaseContrast: false)
        let backing = try XCTUnwrap(surface.view.layer?.backgroundColor)
        let color = try XCTUnwrap(NSColor(cgColor: backing)?.usingColorSpace(.sRGB))
        XCTAssertEqual(color.alphaComponent, 1, accuracy: 0.001)
        XCTAssertEqual(color.blueComponent, 0.30, accuracy: 0.001)
        surface.updateAccessibility(reduceTransparency: false, increaseContrast: false)
        if #available(macOS 26, *) {
            XCTAssertNil(surface.view.layer?.backgroundColor)
            let glass = try XCTUnwrap(surface.view as? NSGlassEffectView)
            XCTAssertEqual(glass.tintColor, tint)
        } else {
            let alpha = try XCTUnwrap(surface.view.layer?.backgroundColor?.alpha)
            XCTAssertEqual(alpha, 0.30, accuracy: 0.001)
        }
    }

    @MainActor
    func testEndTimeDefaultsToTotalAndPersistsWithAccessibleMode() throws {
        _ = NSApplication.shared
        let suite = "HUDTimeButtonTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let button = HUDTimeButton(defaults: defaults)
        button.update(position: 100, duration: 200)
        XCTAssertEqual(button.title, "00:03:20")
        XCTAssertEqual(button.accessibilityLabel(), "Total duration")
        button.performClick(nil)
        XCTAssertEqual(button.title, "-00:01:40")
        XCTAssertEqual(button.accessibilityLabel(), "Remaining time")
        let reopened = HUDTimeButton(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        reopened.update(position: 190, duration: 200)
        XCTAssertEqual(reopened.title, "-00:00:10")
        reopened.performClick(nil)
        XCTAssertEqual(reopened.title, "00:03:20")
    }

    func testBufferUsesEndTimestampAndIgnoresUnavailableData() {
        XCTAssertEqual(HUDBufferedSliderCell.bufferedFraction(150, position: 100, duration: 200), 0.75)
        XCTAssertEqual(HUDBufferedSliderCell.bufferedFraction(201, position: 100, duration: 200), 1)
        XCTAssertNil(HUDBufferedSliderCell.bufferedFraction(nil, position: 100, duration: 200))
        XCTAssertNil(HUDBufferedSliderCell.bufferedFraction(.infinity, position: 100, duration: 200))
        XCTAssertNil(HUDBufferedSliderCell.bufferedFraction(90, position: 100, duration: 200))
        XCTAssertNil(HUDBufferedSliderCell.bufferedFraction(20, position: 0, duration: 0))
    }

    @MainActor
    func testDockInsetsAndControlsInRegularAndShortWindows() throws {
        _ = NSApplication.shared
        for size in [NSSize(width: 800, height: 500), NSSize(width: 480, height: 270),
                     NSSize(width: 800, height: 190)] {
            let hud = HUDOverlayView(frame: NSRect(origin: .zero, size: size))
            hud.setFileLoaded(true)
            defer { hud.setFileLoaded(false) }
            hud.setPaused(true)
            hud.layoutSubtreeIfNeeded()
            hud.layoutSubtreeIfNeeded()

            func descendants(_ parent: NSView) -> [NSView] {
                parent.subviews.flatMap { [$0] + descendants($0) }
            }
            let dock = try XCTUnwrap(hud.subviews.compactMap { $0 as? HUDBottomDock }.first)
            let slider = try XCTUnwrap(descendants(dock).compactMap { $0 as? ScrubSlider }.first)
            let scrubber = try XCTUnwrap(slider.superview)
            let fullscreen = try XCTUnwrap(descendants(dock).compactMap { $0 as? NSButton }
                .first { $0.accessibilityLabel() == "Enter full screen" })
            let controlRow = try XCTUnwrap(descendants(dock).first {
                $0.identifier?.rawValue == "HUDDockControlRow"
            })
            let scrubberFrame = scrubber.convert(scrubber.bounds, to: dock)
            let controlsFrame = controlRow.convert(controlRow.bounds, to: dock)
            XCTAssertEqual(dock.frame.height, 72, accuracy: 0.2)
            XCTAssertEqual(scrubberFrame.minX, 0, accuracy: 0.2)
            XCTAssertEqual(dock.bounds.maxY - scrubberFrame.maxY, 0, accuracy: 0.2)
            XCTAssertEqual(scrubberFrame.minY - controlsFrame.maxY, 12, accuracy: 0.2)
            XCTAssertEqual(controlsFrame.minY, 0, accuracy: 0.2)
            XCTAssertGreaterThan(slider.bounds.width, 50)
            let cell = try XCTUnwrap(slider.cell as? HUDBufferedSliderCell)
            slider.setBufferedEnd(150, position: 100, duration: 200)
            XCTAssertEqual(cell.bufferedFraction, 0.75)
            slider.setBufferedEnd(nil, position: 100, duration: 200)
            XCTAssertNil(cell.bufferedFraction)
            XCTAssertEqual(slider.minValue, 0)
            XCTAssertEqual(slider.maxValue, 1)
            XCTAssertNotNil(slider.action)
            XCTAssertTrue(slider.target === hud)
            XCTAssertEqual(dock.subviews.count, 2)
            XCTAssertTrue(scrubber.superview === dock)
            XCTAssertTrue(controlRow.superview === dock)
            XCTAssertEqual(scrubberFrame.maxX, dock.bounds.maxX, accuracy: 0.2)
            if size.height >= 270 {
                XCTAssertFalse(hud.transportStack.frame.intersects(dock.frame),
                               "At \(size), transport \(hud.transportStack.frame) should clear dock \(dock.frame)")
            }
            if size.height == 190 {
                XCTAssertNil(hud.subviews.first { $0.identifier?.rawValue == "HUDAuxiliaryActions" })
                let pip = try XCTUnwrap(descendants(dock).compactMap { $0 as? NSButton }
                    .first { $0.accessibilityLabel() == "Toggle Picture in Picture" })
                XCTAssertFalse(pip.isHiddenOrHasHiddenAncestor)
                var pipToggled = false
                hud.onPiPToggle = { pipToggled = true }
                pip.performClick(nil)
                XCTAssertTrue(pipToggled)
                var toggled = false
                hud.onFullscreenToggle = { toggled = true }
                fullscreen.performClick(nil)
                XCTAssertTrue(toggled)
            }
        }
    }

    func testSleepInvalidatesScrubResumeWithoutChangingNormalScrubs() {
        var intent = HUDScrubResumeIntent()
        intent.begin(wasPlaying: true)
        intent.invalidate() // sleep while slider tracking is held
        XCTAssertFalse(intent.takeResume()) // mouse release after wake
        XCTAssertFalse(intent.takeResume()) // duplicate late release

        intent.begin(wasPlaying: true)
        XCTAssertTrue(intent.takeResume()) // fresh scrub resumes normally
        XCTAssertFalse(intent.takeResume())
        intent.begin(wasPlaying: false)
        XCTAssertFalse(intent.takeResume()) // already paused stays paused
        intent.begin(wasPlaying: true)
        intent.invalidate() // previous file's late mouse-up
        XCTAssertFalse(intent.takeResume())
    }

    func testVolumeBoostCarriesOnlyWithinCurrentQueue() {
        var policy = PlayerVolumePolicy()
        XCTAssertEqual(policy.clamped(150), 100)
        policy.boostEnabled = true
        XCTAssertEqual(policy.clamped(175), 175)
        XCTAssertEqual(policy.clamped(999), 200)
        XCTAssertEqual(policy.clamped(50), 50)
        XCTAssertEqual(PlayerVolumePolicy.globalLevel(175), 100)
        XCTAssertEqual(PlayerVolumePolicy.globalLevel(50), 50)
        XCTAssertFalse(policy.beginPlayback(continuingQueue: true))
        XCTAssertTrue(policy.boostEnabled)
        XCTAssertEqual(policy.clamped(175), 175)
        XCTAssertFalse(policy.beginPlayback(continuingQueue: true))
        XCTAssertEqual(policy.maximum, 200)
        XCTAssertTrue(policy.beginPlayback(continuingQueue: false))
        XCTAssertFalse(policy.boostEnabled)
        XCTAssertEqual(policy.clamped(175), 100)
    }

    @MainActor
    func testVolumeBoostSwitchAndSliderUseExtendedRange() throws {
        _ = NSApplication.shared
        let panel = HUDSettingsPopover()
        func descendants(_ view: NSView) -> [NSView] {
            view.subviews.flatMap { [$0] + descendants($0) }
        }
        let boost = try XCTUnwrap(descendants(panel).compactMap { $0 as? NSSwitch }
            .first { $0.accessibilityLabel() == "Volume Boost" })
        XCTAssertEqual(boost.state, .off)
        var requested: Bool?
        panel.onVolumeBoostChange = { requested = $0 }
        boost.state = .on
        XCTAssertTrue(boost.sendAction(boost.action, to: boost.target))
        XCTAssertEqual(requested, true)
        panel.updateVolumeBoost(false)
        XCTAssertEqual(boost.state, .off)
        let slider = HUDVolumeSlider(value: 100, minValue: 0, maxValue: 100, target: nil, action: nil)
        slider.update(level: 175, muted: false, maximum: 200)
        XCTAssertEqual(slider.maxValue, 200)
        XCTAssertEqual(slider.doubleValue, 175)
        slider.update(level: 175, muted: true, maximum: 200)
        XCTAssertEqual(slider.doubleValue, 0)
        XCTAssertEqual(slider.accessibilityValueDescription(), "Muted. 175 percent when unmuted.")
        slider.update(level: 175, muted: false)
        XCTAssertEqual(slider.maxValue, 100)
        XCTAssertEqual(slider.doubleValue, 100)
    }

    @MainActor
    func testPlaybackActionsMoveToDockAndVolumeReflectsMuteAndLevel() throws {
        _ = NSApplication.shared
        let hud = HUDOverlayView(frame: NSRect(x: 0, y: 0, width: 800, height: 500))
        hud.setFileLoaded(true)
        defer { hud.setFileLoaded(false) }
        hud.setPaused(true)
        hud.layoutSubtreeIfNeeded()
        func descendants(_ view: NSView) -> [NSView] {
            view.subviews.flatMap { [$0] + descendants($0) }
        }
        let views = descendants(hud)
        let left = try XCTUnwrap(views.first { $0.identifier?.rawValue == "HUDDockLeft" } as? NSStackView)
        let right = try XCTUnwrap(views.first { $0.identifier?.rawValue == "HUDDockRight" } as? NSStackView)
        let capsule = try XCTUnwrap(left.arrangedSubviews.first)
        let slider = try XCTUnwrap(descendants(capsule).compactMap { $0 as? HUDVolumeSlider }.first)
        let mute = try XCTUnwrap(descendants(capsule).compactMap { $0 as? NSButton }.first)
        XCTAssertEqual(capsule.frame.height, 36, accuracy: 0.1)
        XCTAssertEqual(capsule.frame.width, 150, accuracy: 0.1)
        // Auto Layout constrains alignment rects. macOS 15 gives NSSlider a
        // wider view frame than the constrained rect to accommodate its chrome.
        let muteFrame = try XCTUnwrap(mute.superview).convert(mute.alignmentRect(forFrame: mute.frame), to: capsule)
        let sliderFrame = try XCTUnwrap(slider.superview).convert(slider.alignmentRect(forFrame: slider.frame), to: capsule)
        XCTAssertEqual(sliderFrame.width, 96, accuracy: 0.1)
        XCTAssertEqual(muteFrame.minX, HUDMetrics.capsulePadding, accuracy: 0.1)
        XCTAssertEqual(capsule.bounds.maxX - sliderFrame.maxX, HUDMetrics.capsulePadding, accuracy: 0.1)
        XCTAssertEqual(slider.accessibilityLabel(), "Volume")
        XCTAssertEqual(slider.trackFillColor, .white)
        XCTAssertNotNil(slider.toolTip)
        XCTAssertNotNil(slider.action)
        XCTAssertTrue(slider.target === hud)
        hud.updateDockVolume(63, muted: false)
        XCTAssertEqual(slider.doubleValue, 63)
        XCTAssertEqual(mute.accessibilityLabel(), "Mute")
        hud.updateDockVolume(63, muted: true)
        XCTAssertEqual(slider.doubleValue, 0)
        XCTAssertEqual(slider.accessibilityValueDescription(), "Muted. 63 percent when unmuted.")
        XCTAssertEqual(mute.accessibilityLabel(), "Unmute")
        hud.updateDockVolume(63, muted: false)
        XCTAssertEqual(slider.doubleValue, 63)
        let next = try XCTUnwrap(left.arrangedSubviews.dropFirst().first)
        XCTAssertTrue(next.isHidden)
        XCTAssertTrue(descendants(next).compactMap { $0 as? NSTextField }.contains { $0.stringValue == "Next" })
        let buttons = right.arrangedSubviews.filter { !$0.isHidden }.compactMap { surface in
            descendants(surface).compactMap { $0 as? NSButton }.first
        }
        XCTAssertEqual(buttons.compactMap { $0.accessibilityLabel() },
                       ["Settings", "Toggle Picture in Picture", "Enter full screen"])
        for surface in right.arrangedSubviews { XCTAssertEqual(surface.frame.height, 36, accuracy: 0.1) }
        XCTAssertNotNil(buttons.last?.image)
        XCTAssertTrue(buttons.allSatisfy { $0.focusRingType != .none })
        XCTAssertTrue(slider.acceptsFirstResponder)
        hud.updateFullscreenControl(isFullscreen: true)
        XCTAssertNotNil(buttons.last?.image)
        XCTAssertEqual(buttons.last?.toolTip, "Exit full screen")
    }


    @MainActor
    func testTimelineIgnoresRetiredCustomColor() throws {
        _ = NSApplication.shared
        let defaults = UserDefaults.standard
        let domain = UserDefaults.argumentDomain
        let previous = defaults.volatileDomain(forName: domain)
        defer {
            defaults.removeVolatileDomain(forName: domain)
            if !previous.isEmpty { defaults.setVolatileDomain(previous, forName: domain) }
        }
        func setColor(_ color: String) {
            defaults.removeVolatileDomain(forName: domain)
            var values = previous
            values["progressColor"] = color
            defaults.setVolatileDomain(values, forName: domain)
            NotificationCenter.default.post(name: .appSettingsDidChange, object: nil)
        }
        func descendants(_ view: NSView) -> [NSView] {
            view.subviews.flatMap { [$0] + descendants($0) }
        }
        setColor("")
        let hud = HUDOverlayView(frame: NSRect(x: 0, y: 0, width: 800, height: 500))
        let sliders = descendants(hud).compactMap { $0 as? NSSlider }
        let timeline = try XCTUnwrap(sliders.first { $0 is ScrubSlider })
        let volume = try XCTUnwrap(sliders.first { $0 is HUDVolumeSlider })
        XCTAssertEqual(timeline.trackFillColor, .white)
        XCTAssertEqual(volume.trackFillColor, .white)
        setColor("1.0/0.0/0.0/1.0")
        XCTAssertEqual(timeline.trackFillColor, .white)
        XCTAssertEqual(volume.trackFillColor, .white)
        setColor("")
        XCTAssertEqual(timeline.trackFillColor, .white)
    }


    @MainActor
    func testSettingsGearOpensAnchoredPopoverWithoutResizingPlayer() throws {
        _ = NSApplication.shared
        let hud = HUDOverlayView(frame: NSRect(x: 0, y: 0, width: 800, height: 500))
        hud.setFileLoaded(true)
        defer { hud.setFileLoaded(false) }
        hud.setPaused(true)
        hud.layoutSubtreeIfNeeded()
        func descendants(_ view: NSView) -> [NSView] {
            view.subviews.flatMap { [$0] + descendants($0) }
        }
        let gear = try XCTUnwrap(descendants(hud).compactMap { $0 as? NSButton }
            .first { $0.accessibilityLabel() == "Settings" })
        let before = hud.frame
        gear.performClick(nil)
        hud.layoutSubtreeIfNeeded()
        let popover = try XCTUnwrap(hud.subviews.compactMap { $0 as? HUDSettingsPopover }.first)
        let gearSurface = try XCTUnwrap(descendants(hud).first { $0.identifier?.rawValue == "HUDDockSettings" })
        let gearFrame = gearSurface.convert(gearSurface.bounds, to: hud)
        XCTAssertEqual(gearFrame.height, 36, accuracy: 0.1)
        XCTAssertEqual(hud.frame, before)
        XCTAssertEqual(popover.frame.width, 320, accuracy: 0.1)
        XCTAssertEqual(popover.frame.minY - gearFrame.maxY, 12, accuracy: 0.1)
        XCTAssertEqual(popover.frame.maxX, gearFrame.maxX, accuracy: 0.1)
        XCTAssertTrue(hud.isSettingsPopoverOpen)
        gear.performClick(nil)
        XCTAssertFalse(hud.isSettingsPopoverOpen)
        XCTAssertNil(popover.superview)
    }

    @MainActor
    func testAvailableTrackPillsAreLabelledAndSubtitleStateChanges() throws {
        _ = NSApplication.shared
        let hud = HUDOverlayView(frame: NSRect(x: 0, y: 0, width: 800, height: 500))
        hud.setFileLoaded(true)
        defer { hud.setFileLoaded(false) }
        hud.updateTrackAvailability(audio: true, subtitles: true, subtitlesEnabled: true)
        hud.layoutSubtreeIfNeeded()
        hud.layoutSubtreeIfNeeded()
        func descendants(_ view: NSView) -> [NSView] {
            view.subviews.flatMap { [$0] + descendants($0) }
        }
        let right = try XCTUnwrap(descendants(hud).first { $0.identifier?.rawValue == "HUDDockRight" } as? NSStackView)
        let buttons = right.arrangedSubviews.compactMap { shell in
            descendants(shell).compactMap { $0 as? NSButton }.first
        }
        XCTAssertEqual(buttons.compactMap { $0.accessibilityLabel() },
                       ["Audio tracks", "Subtitles", "Settings", "Toggle Picture in Picture", "Enter full screen"])
        XCTAssertFalse(right.arrangedSubviews[0].isHidden)
        XCTAssertFalse(right.arrangedSubviews[1].isHidden)
        XCTAssertEqual(right.arrangedSubviews[1].frame.height, 36, accuracy: 0.1)
        XCTAssertEqual(buttons[1].accessibilityValue() as? String, "On")
        hud.updateTrackAvailability(audio: true, subtitles: true, subtitlesEnabled: false)
        XCTAssertEqual(buttons[1].accessibilityValue() as? String, "Off")

        hud.frame.size.width = 400
        hud.needsLayout = true
        hud.layoutSubtreeIfNeeded()
        hud.layoutSubtreeIfNeeded()
        XCTAssertTrue(right.arrangedSubviews[0].isHidden)
        XCTAssertTrue(right.arrangedSubviews[1].isHidden)
        let header = try XCTUnwrap(hud.subviews.first { $0.identifier?.rawValue == "HUDTopBarActions" } as? NSStackView)
        XCTAssertFalse(try XCTUnwrap(header.arrangedSubviews.first).isHidden)
    }

}
