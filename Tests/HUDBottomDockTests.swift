// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import XCTest
@testable import Vidp

final class HUDBottomDockTests: XCTestCase {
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
                .first { $0.accessibilityLabel() == "Toggle full screen" })
            let controlRow = try XCTUnwrap(descendants(dock).first {
                $0.identifier?.rawValue == "HUDDockControlRow"
            })
            let scrubberFrame = scrubber.convert(scrubber.bounds, to: dock)
            let controlsFrame = controlRow.convert(controlRow.bounds, to: dock)
            XCTAssertEqual(dock.frame.height, 108, accuracy: 0.2)
            XCTAssertEqual(scrubberFrame.minX, 16, accuracy: 0.2)
            XCTAssertEqual(dock.bounds.maxY - scrubberFrame.maxY, 16, accuracy: 0.2)
            XCTAssertEqual(scrubberFrame.minY - controlsFrame.maxY, 12, accuracy: 0.2)
            XCTAssertEqual(controlsFrame.minY, 16, accuracy: 0.2)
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
            if #available(macOS 26, *) {
                XCTAssertEqual((dock.subviews.first as? NSGlassEffectView)?.cornerRadius, 24)
            } else {
                XCTAssertEqual((dock.subviews.first as? NSVisualEffectView)?.material, .hudWindow)
            }
            if size.height >= 270 {
                XCTAssertFalse(hud.transportStack.frame.intersects(dock.frame),
                               "At \(size), transport \(hud.transportStack.frame) should clear dock \(dock.frame)")
            }
            if size.height == 190 {
                let auxiliary = try XCTUnwrap(hud.subviews.first {
                    $0.identifier?.rawValue == "HUDAuxiliaryActions"
                })
                XCTAssertTrue(auxiliary.isHidden)
                XCTAssertTrue(hud.makeAuxiliaryMenu(tracks: [], currentSpeed: 1, muted: false).items
                    .contains { $0.title == "Picture in Picture" && $0.action != nil })
                var toggled = false
                hud.onFullscreenToggle = { toggled = true }
                fullscreen.performClick(nil)
                XCTAssertTrue(toggled)
            }
        }
    }
}
