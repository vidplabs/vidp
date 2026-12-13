// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import XCTest
@testable import Vidp

final class HUDWidthPolicyTests: XCTestCase {
    func testFittingDropsByPriorityRatherThanDisplayOrder() {
        typealias Item = HUDWidthPolicy.Item<String>
        let audio = Item(id: "Audio", minimumWidth: 40, hideOrder: nil)
        let lock = Item(id: "Lock", minimumWidth: 40, hideOrder: nil)
        let support = Item(id: "Support", minimumWidth: 40, hideOrder: 10)
        let pip = Item(id: "PiP", minimumWidth: 40, hideOrder: 20)
        let future = Item(id: "Future", minimumWidth: 56, hideOrder: 15)
        let items = [pip, audio, future, support, lock]
        XCTAssertEqual(HUDWidthPolicy.fit(items, within: 256, spacing: 10), Set(items.map(\.id)))
        XCTAssertEqual(HUDWidthPolicy.fit(items, within: 206, spacing: 10), ["PiP", "Audio", "Future", "Lock"])
        XCTAssertEqual(HUDWidthPolicy.fit(items, within: 140, spacing: 10), ["PiP", "Audio", "Lock"])
        XCTAssertEqual(HUDWidthPolicy.fit(items, within: 89, spacing: 10), ["Audio", "Lock"])
    }

    @MainActor
    func testPortraitLayoutWithBothTrackMenusAndResizeRestoration() throws {
        _ = NSApplication.shared
        let parent = NSView(frame: NSRect(x: 0, y: 0, width: 650, height: 650))
        let hud = HUDOverlayView(frame: parent.bounds)
        parent.addSubview(hud)
        let width = parent.widthAnchor.constraint(equalToConstant: 650)
        NSLayoutConstraint.activate([
            width, parent.heightAnchor.constraint(equalToConstant: 650),
            hud.leadingAnchor.constraint(equalTo: parent.leadingAnchor),
            hud.trailingAnchor.constraint(equalTo: parent.trailingAnchor),
            hud.topAnchor.constraint(equalTo: parent.topAnchor),
            hud.bottomAnchor.constraint(equalTo: parent.bottomAnchor),
        ])
        hud.setTitle("A long portrait playback title that wraps beside the right-hand controls",
                     meta: "Episode 123")
        hud.setFileLoaded(true)
        hud.updateAvailablePlaybackControls(audio: true, subtitles: true, next: true)
        hud.revealControls()
        hud.alphaValue = 1
        parent.layoutSubtreeIfNeeded()

        func allSubviews(_ view: NSView) -> [NSView] {
            view.subviews.flatMap { [$0] + allSubviews($0) }
        }
        let views = allSubviews(hud)
        func button(_ label: String) throws -> NSButton {
            try XCTUnwrap(views.compactMap { $0 as? NSButton }.first {
                $0.accessibilityLabel() == label
            })
        }
        func frame(_ view: NSView) -> NSRect { hud.convert(view.bounds, from: view) }
        func resize(_ value: CGFloat) {
            width.constant = value
            parent.layoutSubtreeIfNeeded()
            XCTAssertEqual(hud.bounds.width, value)
        }

        let back = try button("Back to library")
        let support = try button("Support Vidp — Buy Me a Coffee")
        let mute = try button("Mute")
        let audio = try button("Audio tracks")
        let subtitles = try button("Subtitles")
        let pip = try button("Toggle Picture in Picture")
        let lock = try button("Lock Controls")
        let fullscreen = try button("Toggle full screen")
        let settings = try button("Settings")
        let next = try button("Next video")
        let title = try XCTUnwrap(views.compactMap { $0 as? NSTextField }.first {
            $0.stringValue.hasPrefix("A long portrait") && !$0.isHiddenOrHasHiddenAncestor
        })
        func visible(_ b: NSButton) -> Bool {
            b.isDescendant(of: hud) && !b.isHiddenOrHasHiddenAncestor
        }

        XCTAssertTrue(visible(support))
        resize(424)
        XCTAssertFalse(visible(support))
        for item in [back, mute, audio, subtitles, pip, lock] { XCTAssertTrue(visible(item)) }
        XCTAssertLessThanOrEqual(frame(back).maxX, frame(mute).minX - 8)
        XCTAssertLessThanOrEqual(frame(title).maxX, frame(next).minX - 8)
        XCTAssertEqual(frame(pip).midY, frame(lock).midY, accuracy: 1)
        let unlockedFrame = frame(lock)
        hud.setControlsLocked(true)
        parent.layoutSubtreeIfNeeded()
        XCTAssertEqual(frame(lock), unlockedFrame)
        hud.setControlsLocked(false)
        parent.layoutSubtreeIfNeeded()
        XCTAssertFalse(visible(support))

        resize(320)
        XCTAssertFalse(visible(pip))
        XCTAssertFalse(visible(mute))
        XCTAssertTrue(visible(audio))
        XCTAssertTrue(visible(subtitles))
        XCTAssertFalse(visible(next))
        XCTAssertTrue(visible(settings))
        XCTAssertTrue(visible(fullscreen))

        resize(180)
        let speed = try button("Playback speed")
        XCTAssertTrue(visible(speed))
        XCTAssertTrue(visible(audio))
        XCTAssertTrue(visible(subtitles))
        XCTAssertLessThanOrEqual(frame(subtitles).maxX, frame(speed).minX + 1)
        XCTAssertTrue(title.isHiddenOrHasHiddenAncestor)

        resize(150)
        XCTAssertFalse(visible(speed))
        XCTAssertTrue(visible(audio))
        XCTAssertTrue(visible(subtitles))
        XCTAssertTrue(visible(lock))
        XCTAssertLessThanOrEqual(frame(subtitles).maxX, frame(lock).minX + 1)

        resize(650)
        XCTAssertTrue(visible(support))
        XCTAssertTrue(visible(pip))
        XCTAssertTrue(visible(next))
        hud.updateAvailablePlaybackControls(audio: false, subtitles: false, next: false)
        parent.layoutSubtreeIfNeeded()
        XCTAssertFalse(visible(audio))
        XCTAssertFalse(visible(subtitles))
        XCTAssertFalse(visible(next))
        hud.setFileLoaded(false)
    }
}
