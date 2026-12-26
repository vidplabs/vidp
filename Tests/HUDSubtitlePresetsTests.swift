// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import XCTest
@testable import Vidp

final class HUDSubtitlePresetsTests: XCTestCase {
    @MainActor
    func testNativePresetControlsHaveExpectedOptionsAndLabels() {
        _ = NSApplication.shared
        let view = HUDSubtitleSettingsView()
        let controls = view.keyboardControls
        XCTAssertTrue(view.resetButton.isBordered)
        XCTAssertEqual(view.resetButton.bezelStyle, .roundRect)
        XCTAssertEqual(view.resetButton.focusRingType, .exterior)
        XCTAssertEqual(controls.count, 9)
        XCTAssertEqual(controls.compactMap { $0.accessibilityLabel() },
                       ["Font", "Colour", "Size", "Italic", "Bold",
                        "Border colour", "Border width", "Shadow", "Shadow width"])
        let segments = controls.compactMap { $0 as? NSSegmentedControl }
        let actual = segments.map { segment in
            (0..<segment.segmentCount).compactMap { segment.label(forSegment: $0) }
        }
        XCTAssertEqual(actual, [["Sans", "Display", "Mono"], ["White", "Yellow", "Blue", "Coral"],
                                ["S", "M", "L", "XL"], ["Black", "Slate", "None"],
                                ["1 px", "2 px", "3 px"], ["None", "Soft", "Drop"],
                                ["1 px", "2 px", "4 px"]])
    }

    @MainActor
    func testKeyboardCycleIncludesSubtitlePresetsAndReturnsToAutoPiP() throws {
        _ = NSApplication.shared
        let panel = HUDSettingsPopover()
        var view = try XCTUnwrap(panel.nextKeyView)
        var labels: [String] = []
        for _ in 0..<13 {
            labels.append(view.accessibilityLabel() ?? "")
            XCTAssertEqual((view as? NSControl)?.controlSize, .small)
            let control = try XCTUnwrap(view as? NSControl)
            control.updateTrackingAreas()
            control.updateTrackingAreas()
            let options: NSTrackingArea.Options = [.cursorUpdate, .mouseMoved, .activeInKeyWindow, .inVisibleRect]
            XCTAssertEqual(control.trackingAreas.filter {
                $0.owner === control && $0.options.contains(options)
            }.count, 1, "Missing shared cursor tracking for \(control.accessibilityLabel() ?? "")")
            view = try XCTUnwrap(view.nextKeyView)
        }
        XCTAssertEqual(labels, ["Auto Picture in Picture", "Volume Boost", "Playback speed", "Reset Subtitle Appearance", "Font", "Colour", "Size",
                                "Italic", "Bold", "Border colour", "Border width", "Shadow", "Shadow width"])
        XCTAssertTrue(view === panel.nextKeyView)
    }

    func testResetOnlyRestoresSubtitleAppearanceDefaults() throws {
        let suite = "HUDSubtitlePresetsTests.\(UUID())"
        let settings = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { settings.removePersistentDomain(forName: suite) }
        AppSettings.registerDefaults(in: settings)
        XCTAssertTrue(AppSettings.subtitleAppearanceIsDefault(in: settings))
        settings.set("Menlo", forKey: "subFontName")
        settings.set(46.0, forKey: "subFontSize")
        settings.set("Soft", forKey: "subShadowStyle")
        settings.set(4.0, forKey: "subShadowOffset")
        settings.set(false, forKey: "autoPictureInPicture")
        XCTAssertFalse(AppSettings.subtitleAppearanceIsDefault(in: settings))
        AppSettings.resetSubtitleAppearance(in: settings)
        XCTAssertTrue(AppSettings.subtitleAppearanceIsDefault(in: settings))
        XCTAssertEqual(settings.double(forKey: "subFontSize"), 30)
        XCTAssertNil(settings.string(forKey: "subShadowStyle"))
        XCTAssertFalse(settings.bool(forKey: "autoPictureInPicture"))
    }

    func testDisabledEffectsIgnoreWidthChangesAndKeepPreviousWidth() throws {
        let suite = "HUDSubtitleWidthTests.\(UUID())"
        let settings = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { settings.removePersistentDomain(forName: suite) }
        AppSettings.registerDefaults(in: settings)
        AppSettings.resetSubtitleAppearance(in: settings)

        AppSettings.setSubShadowOffset(2, in: settings)
        XCTAssertEqual(AppSettings.shadowStyle(in: settings), .none)
        XCTAssertEqual(settings.double(forKey: "subShadowOffset"), 0)
        settings.set("Soft", forKey: "subShadowStyle")
        AppSettings.setSubShadowOffset(2, in: settings)
        XCTAssertEqual(settings.double(forKey: "subShadowOffset"), 2)
        settings.set("None", forKey: "subShadowStyle")
        AppSettings.setSubShadowOffset(4, in: settings)
        XCTAssertEqual(AppSettings.shadowStyle(in: settings), .none)
        XCTAssertEqual(settings.double(forKey: "subShadowOffset"), 2)

        AppSettings.setSubBorderSize(2, in: settings)
        settings.set(HUDSubtitlePresets.borderColors[2], forKey: "subBorderColor")
        XCTAssertFalse(AppSettings.allowsSubtitleBorderWidth(in: settings))
        AppSettings.setSubBorderSize(1, in: settings)
        XCTAssertEqual(settings.double(forKey: "subBorderSize"), 2)
        settings.set(HUDSubtitlePresets.borderColors[1], forKey: "subBorderColor")
        XCTAssertTrue(AppSettings.allowsSubtitleBorderWidth(in: settings))
        AppSettings.setSubBorderSize(1, in: settings)
        XCTAssertEqual(settings.double(forKey: "subBorderSize"), 1)
    }

    func testLegacyZeroWidthStaysOffUntilChoosingABorderColour() throws {
        let suite = "HUDLegacyBorderTests.\(UUID())"
        let settings = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { settings.removePersistentDomain(forName: suite) }
        AppSettings.registerDefaults(in: settings)
        settings.set(0.0, forKey: "subBorderSize")
        XCTAssertFalse(AppSettings.allowsSubtitleBorderWidth(in: settings))
        AppSettings.setSubBorderSize(2, in: settings)
        XCTAssertEqual(settings.double(forKey: "subBorderSize"), 0)
        AppSettings.setSubBorderColor(HUDSubtitlePresets.borderColors[1], in: settings)
        XCTAssertTrue(AppSettings.allowsSubtitleBorderWidth(in: settings))
        XCTAssertEqual(settings.double(forKey: "subBorderSize"), 1)
    }

    func testSubtitleShadowOptionsKeepWidthAndHaveDistinctOpacity() {
        typealias Shadow = HUDSubtitlePresets.Shadow
        XCTAssertEqual(Shadow.none.effectiveOffset(4), 0)
        XCTAssertEqual(Shadow.soft.effectiveOffset(4), 4)
        XCTAssertEqual(Shadow.drop.effectiveOffset(4), 4)
        XCTAssertEqual(AppSettings.color(fromMPV: Shadow.none.mpvColor)?.alphaComponent, 0)
        XCTAssertNotEqual(Shadow.soft.mpvColor, Shadow.drop.mpvColor)
        XCTAssertEqual(HUDSubtitlePresets.colorIndex("1/1/1/1", in: HUDSubtitlePresets.colors), 0)
    }
}
