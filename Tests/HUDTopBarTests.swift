// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import XCTest
@testable import Vidp

final class HUDTopBarTests: XCTestCase {
    func testMetadataParsesExplicitEpisodeTitleWithoutInventingOne() {
        let series = MediaNameParser.parse(filename: "Example.Show.2025.S02E03 - The Return.mkv")
        XCTAssertEqual(series.title, "Example Show")
        XCTAssertEqual(series.year, 2025)
        XCTAssertEqual(series.season, 2)
        XCTAssertEqual(series.episode, 3)
        XCTAssertEqual(series.episodeTitle, "The Return")
        XCTAssertNil(MediaNameParser.parse(filename: "Example.Show.S02E03.1080p.WEB-DL.mkv").episodeTitle)
        XCTAssertNil(MediaNameParser.parse(filename: "Example.Movie.2024.mkv").episode)
    }

    @MainActor
    func testCapsuleUsesOnlyAvailableMetadataAndIsClickThrough() {
        _ = NSApplication.shared
        let capsule = HUDMetadataCapsule()
        capsule.setMedia(MediaNameParser.parse(filename: "Example.Show.2025.S02E03 - The Return.mkv"),
                         fallbackTitle: "fallback")
        XCTAssertEqual(capsule.accessibilityLabel(), "Example Show, 2025, S2, E03, The Return")
        XCTAssertGreaterThan(capsule.preferredWidth, 64)
        func fields(_ view: NSView) -> [NSTextField] {
            view.subviews.flatMap { child in
                (child as? NSTextField).map { [$0] } ?? fields(child)
            }
        }
        let separator = fields(capsule).first { $0.stringValue == "·" }
        XCTAssertEqual(separator?.isHidden, false)
        XCTAssertNil(capsule.hitTest(.zero))
        capsule.setMedia(MediaNameParser.parse(filename: "Example.Movie.2024.mkv"), fallbackTitle: "fallback")
        XCTAssertEqual(capsule.accessibilityLabel(), "Example Movie, 2024")
        capsule.setMedia(MediaNameParser.parse(filename: "1080p.mkv"), fallbackTitle: "1080p")
        XCTAssertEqual(capsule.accessibilityLabel(), "1080p")
        XCTAssertEqual(separator?.isHidden, true)
    }

    func testTopInsetAccountsForDeeperTitlebarWithoutShiftingCapsuleRight() {
        let fullscreen = HUDTopBarLayout(width: 424, trafficLightsDepth: nil)
        let tallerTitlebar = HUDTopBarLayout(width: 424, trafficLightsDepth: 38)
        XCTAssertEqual(fullscreen.topInset, 28)
        XCTAssertEqual(tallerTitlebar.topInset, 42)
        XCTAssertEqual(fullscreen.capsuleBudget, tallerTitlebar.capsuleBudget)
    }

    @MainActor
    func testWindowedHeaderKeepsTrafficLightsAndActionsSeparate() throws {
        _ = NSApplication.shared
        for width: CGFloat in [320, 424, 560, 1000] {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: width, height: 500),
                styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                backing: .buffered, defer: false)
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            let root = try XCTUnwrap(window.contentView)
            let hud = HUDOverlayView(frame: root.bounds)
            root.addSubview(hud)
            NSLayoutConstraint.activate([
                hud.leadingAnchor.constraint(equalTo: root.leadingAnchor),
                hud.trailingAnchor.constraint(equalTo: root.trailingAnchor),
                hud.topAnchor.constraint(equalTo: root.topAnchor),
                hud.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            ])
            hud.setMediaMetadata(MediaNameParser.parse(filename: "Example.Show.2025.S02E03 - The Return.mkv"),
                                 fallbackTitle: "fallback")
            hud.setFileLoaded(true)
            defer { hud.setFileLoaded(false) }
            hud.setPaused(true)
            root.layoutSubtreeIfNeeded()
            root.layoutSubtreeIfNeeded()

            let capsule = try XCTUnwrap(hud.subviews.first { $0 is HUDMetadataCapsule })
            let header = try XCTUnwrap(hud.subviews.first { $0.identifier?.rawValue == "HUDTopBarActions" } as? NSStackView)
            let auxiliary = try XCTUnwrap(hud.subviews.first { $0.identifier?.rawValue == "HUDAuxiliaryActions" })
            let trafficRight = try XCTUnwrap(window.standardWindowButton(.zoomButton))
            XCTAssertEqual(capsule.frame.minX, 28, accuracy: 0.1)
            let trafficFrame = trafficRight.convert(trafficRight.bounds, to: hud)
            XCTAssertGreaterThanOrEqual(trafficFrame.minY - capsule.frame.maxY, HUDTopBarLayout.trafficLightsGap - 0.1)
            XCTAssertFalse(capsule.isHidden)
            XCTAssertGreaterThanOrEqual(header.frame.minX - capsule.frame.maxX, 15.9)
            XCTAssertEqual(header.frame.maxX, hud.bounds.width - 28, accuracy: 0.1)
            XCTAssertEqual(header.frame.height, 36, accuracy: 0.1)
            XCTAssertEqual(capsule.frame.height, 36, accuracy: 0.1)
            XCTAssertEqual(capsule.frame.midY, header.frame.midY, accuracy: 0.1)
            XCTAssertLessThanOrEqual(auxiliary.frame.maxY, header.frame.minY - 11.9)
            if width == 320 { XCTAssertEqual(header.views.first?.isHidden, true) }
            if width >= 560 { XCTAssertEqual(header.views.first?.isHidden, false) }
            func descendants(of view: NSView) -> [NSView] {
                view.subviews + view.subviews.flatMap { descendants(of: $0) }
            }
            if width == 1000 {
                let badges = descendants(of: capsule).compactMap { $0 as? HUDMetadataBadge }
                XCTAssertEqual(badges.count, 2)
                for badge in badges {
                    badge.layoutSubtreeIfNeeded()
                    XCTAssertGreaterThan(badge.bounds.height, 0)
                    XCTAssertEqual(try XCTUnwrap(badge.layer).cornerRadius, badge.bounds.height / 2, accuracy: 0.1)
                }
                let coffee = try XCTUnwrap(descendants(of: header).first { $0.identifier?.rawValue == "HUDCoffeeContent" })
                let surface = try XCTUnwrap(header.views.first)
                let coffeeFrame = coffee.convert(coffee.bounds, to: surface)
                XCTAssertEqual(coffeeFrame.midX, surface.bounds.midX, accuracy: 0.5)
                XCTAssertEqual(coffeeFrame.midY, surface.bounds.midY, accuracy: 0.5)
                XCTAssertGreaterThanOrEqual(coffeeFrame.minX, HUDTopBarLayout.supportPadding - 2)
                if #available(macOS 26, *) {
                    let glass = try XCTUnwrap(surface as? NSGlassEffectView)
                    XCTAssertEqual(glass.style, .clear)
                    XCTAssertEqual(glass.tintColor, HUDTopBarLayout.supportFill)
                }
            }
            let buttons = header.views.compactMap { descendants(of: $0).compactMap { $0 as? PlayerControlButton }.first }
            XCTAssertEqual(buttons.compactMap { $0.accessibilityLabel() }, [
                "Support on Buy Me a Coffee", "Lock player controls", "Close player and return to home screen",
            ])
            XCTAssertFalse(try XCTUnwrap(buttons.dropFirst().first).isEnabled)
            var closeCount = 0
            hud.onBack = { closeCount += 1 }
            try XCTUnwrap(buttons.last).performClick(nil)
            XCTAssertEqual(closeCount, 1)
        }
    }
}
