// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import SwiftUI
import XCTest
import VidpLibrary
@testable import Vidp

final class LibraryEmbeddedSettingsShellTests: XCTestCase {
    @MainActor
    func testNativeSettingsRouteAndPinnedFooterAtBothWidths() async throws {
        try await exercise(chrome: .system)
    }

    @MainActor
    func testClassicSettingsToolbarRespectsNativeChrome() async throws {
        try await exercise(chrome: .classic)
    }

    @MainActor
    private func exercise(chrome: LibraryBrowseChromePolicy) async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryFolderStore(databaseURL: root.appendingPathComponent("Library.sqlite"))
        for index in 1...18 {
            let folder = root.appendingPathComponent("QA Folder \(index)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try await store.add(folder)
        }
        let scanner = LibraryScanActions(store: store), player = NSView()
        let shell = LibraryWindowShellView(playerContainer: player, scanner: scanner, startLocation: .player,
                                           browseChromePolicy: chrome, settingsSuggestedPlaces: { [] }) { _ in XCTFail("Settings navigation must not open playback") }
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: LibraryHomeLayout.windowSize),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        let controller = NSViewController(); controller.view = shell; window.contentViewController = controller
        defer { window.close() }
        // Match AppDelegate.revealHomepage(), which explicitly requests the
        // main window's 1220×720 content size after attaching its controller.
        window.setContentSize(LibraryHomeLayout.windowSize)
        func settle() async throws {
            for _ in 0..<10 { shell.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
        }
        func nativeSplit(_ view: NSView) -> NSSplitView? {
            (view as? NSSplitView) ?? view.subviews.lazy.compactMap { nativeSplit($0) }.first
        }
        func settingsScroll(in view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView, scroll.bounds.width > 350,
               let document = scroll.documentView,
               document.bounds.height > scroll.contentView.bounds.height + 100 { return scroll }
            return view.subviews.lazy.compactMap { settingsScroll(in: $0) }.first
        }
        func assertHeader(_ chrome: LibraryBrowseChromePolicy, detail: NSView) throws {
            let scroll = try XCTUnwrap(settingsScroll(in: detail), "Settings must have a tall right-pane scroll view")
            let scrollOnScreen = window.convertToScreen(scroll.convert(scroll.bounds, to: nil))
            let shellOnScreen = window.convertToScreen(shell.convert(shell.bounds, to: nil))
            let reservedTop = shellOnScreen.maxY - scrollOnScreen.maxY
            let expectedTop = 52 + (chrome.respectsNativeTopSafeArea ? detail.safeAreaInsets.top : 0)
            let effectiveTop = reservedTop + scroll.contentInsets.top
            print("Settings scroll reserve: frame \(reservedTop), native content inset \(scroll.contentInsets.top), expected \(expectedTop), clip \(scroll.contentView.bounds)")
            XCTAssertGreaterThanOrEqual(effectiveTop, expectedTop - 1,
                "Scroll content must never cover the pinned Settings title and Rescan All header")
            XCTAssertLessThanOrEqual(effectiveTop, expectedTop + 2)
        }
        func accessibilityNode(_ identifier: String) -> NSAccessibilityProtocol? {
            var visited = Set<ObjectIdentifier>()
            func walk(_ node: Any, depth: Int) -> NSAccessibilityProtocol? {
                guard depth < 32, let object = node as? NSObject,
                      visited.insert(ObjectIdentifier(object)).inserted else { return nil }
                if let element = object as? NSAccessibilityProtocol {
                    if element.accessibilityIdentifier() == identifier { return element }
                    for child in element.accessibilityChildren() ?? [] {
                        if let result = walk(child, depth: depth + 1) { return result }
                    }
                }
                if let view = object as? NSView {
                    for child in view.subviews {
                        if let result = walk(child, depth: depth + 1) { return result }
                    }
                }
                return nil
            }
            return walk(shell, depth: 0)
        }
        let host = try XCTUnwrap(shell.subviews.last)
        XCTAssertTrue(host.isHidden); XCTAssertFalse(player.isHidden)
        shell.showLibrarySettings()
        try await settle()
        XCTAssertFalse(host.isHidden); XCTAssertTrue(player.isHidden)
        XCTAssertNotNil(window.toolbar)
        let initialSplit = try XCTUnwrap(nativeSplit(host))
        try assertHeader(chrome, detail: try XCTUnwrap(initialSplit.arrangedSubviews.last))
        let screen = try XCTUnwrap(window.screen ?? NSScreen.main)
        for size in [NSSize(width: 1220, height: 720), NSSize(width: 760, height: 510)] {
            let expected = window.constrainFrameRect(NSRect(origin: window.frame.origin, size: size), to: screen).size
            window.setContentSize(size)
            try await settle()
            for destination: LibraryDestination in [.movies, .settings, .home, .settings] {
                shell.selectLibraryDestination(destination); try await settle()
                XCTAssertEqual(window.frame.width, expected.width, accuracy: 1)
                XCTAssertEqual(window.frame.height, expected.height, accuracy: 1)
                XCTAssertEqual(host.frame.size.width, shell.bounds.width, accuracy: 1)
                XCTAssertEqual(host.frame.size.height, shell.bounds.height, accuracy: 1)
                let split = try XCTUnwrap(nativeSplit(host))
                XCTAssertEqual(split.bounds.size.height, shell.bounds.height, accuracy: 1)
                guard destination == .settings else { continue }
                let detail = try XCTUnwrap(split.arrangedSubviews.last)
                try assertHeader(chrome, detail: detail)
                let viewport = detail.bounds.width - detail.safeAreaInsets.left - detail.safeAreaInsets.right
                XCTAssertEqual(split.bounds.width - viewport, LibrarySidebarWidthCalibration.target, accuracy: 1)
                // AX may be unavailable in CI's non-visible window. Native
                // geometry above is unconditional; only compositor-level AX
                // hit testing is conditional on exposed actual elements.
                let shellOnScreen = window.convertToScreen(shell.convert(shell.bounds, to: nil))
                // The exact 52pt toolbar and 28pt footer gear are visible in
                // the native bitmap even if the offscreen AX tree is absent.
                // Hit the interior of those controls through the titlebar's
                // actual native view hierarchy, independent of AX visibility.
                let inset: CGFloat = size.width < 900 ? 24 : 40
                let topSafe = chrome.respectsNativeTopSafeArea ? detail.safeAreaInsets.top : 0
                let chromeFrame = try XCTUnwrap(window.contentView?.superview)
                for (name, location) in [("Rescan All", NSPoint(x: shellOnScreen.maxX - inset - 42, y: shellOnScreen.maxY - topSafe - 26)),
                                         ("Settings gear", NSPoint(x: shellOnScreen.minX + 192, y: shellOnScreen.minY + 22))] {
                    let windowPoint = window.convertPoint(fromScreen: location)
                    let point = chromeFrame.superview?.convert(windowPoint, from: nil) ?? windowPoint
                    let hit = chromeFrame.hitTest(point)
                    XCTAssertTrue(hit === shell || hit?.isDescendant(of: shell) == true,
                                  "\(name) must reach Library rather than native window chrome: \(String(describing: hit))")
                }
                if let gear = accessibilityNode("LibrarySettingsGear"), !gear.accessibilityFrame().isEmpty {
                    let frame = gear.accessibilityFrame()
                    XCTAssertEqual(frame.width, 28, accuracy: 1)
                    XCTAssertEqual(frame.height, 28, accuracy: 1)
                    XCTAssertLessThanOrEqual(frame.maxX, shellOnScreen.minX + 220)
                    XCTAssertLessThan(frame.minY - shellOnScreen.minY, 42, "Gear must stay in the pinned footer, not after scrolling folder rows")
                } else { print("Settings gear AX unavailable on offscreen window; pinned compositor frame unverified.") }
                if let rescan = accessibilityNode("LibrarySettingsRescanAll"), !rescan.accessibilityFrame().isEmpty {
                    let frame = rescan.accessibilityFrame()
                    let chromeFrame = try XCTUnwrap(window.contentView?.superview)
                    let windowPoint = window.convertPoint(fromScreen: NSPoint(x: frame.midX, y: frame.midY))
                    let point = chromeFrame.superview?.convert(windowPoint, from: nil) ?? windowPoint
                    let hit = chromeFrame.hitTest(point)
                    XCTAssertTrue(hit === shell || hit?.isDescendant(of: shell) == true,
                                  "Rescan All must not hit the native title bar: \(String(describing: hit))")
                    if chrome.respectsNativeTopSafeArea {
                        XCTAssertGreaterThanOrEqual(shellOnScreen.maxY - frame.maxY, detail.safeAreaInsets.top - 1)
                    }
                } else { print("Settings Rescan All AX unavailable on offscreen window; toolbar compositor hit unverified.") }
            }
            let detail = try XCTUnwrap(nativeSplit(host)?.arrangedSubviews.last)
            let scroll = try XCTUnwrap(settingsScroll(in: detail))
            let document = try XCTUnwrap(scroll.documentView)
            let y = document.isFlipped ? max(0, document.bounds.height - scroll.contentView.bounds.height) : 0
            scroll.contentView.scroll(to: CGPoint(x: 0, y: y))
            scroll.reflectScrolledClipView(scroll.contentView)
            try await settle()
            try assertHeader(chrome, detail: detail)
            if let directory = ProcessInfo.processInfo.environment["VIDP_DESIGN_QA_DIR"], chrome == .system {
                let bottom = try XCTUnwrap(shell.bitmapImageRepForCachingDisplay(in: shell.bounds))
                shell.cacheDisplay(in: shell.bounds, to: bottom)
                let bottomPNG = try XCTUnwrap(bottom.representation(using: .png, properties: [:]))
                try bottomPNG.write(to: URL(fileURLWithPath: directory).appendingPathComponent("settings-shell-\(Int(size.width))-scrolled.png"))
            }
            let topY = document.isFlipped ? -scroll.contentInsets.top : max(0, document.bounds.height - scroll.contentView.bounds.height + scroll.contentInsets.top)
            scroll.contentView.scroll(to: CGPoint(x: 0, y: topY))
            scroll.reflectScrolledClipView(scroll.contentView)
            try await settle()
            if let directory = ProcessInfo.processInfo.environment["VIDP_DESIGN_QA_DIR"], chrome == .system {
                for (appearance, name) in [(NSAppearance.Name.darkAqua, "dark"), (.aqua, "light")] {
                    window.appearance = NSAppearance(named: appearance)
                    try await settle()
                    let image = try XCTUnwrap(shell.bitmapImageRepForCachingDisplay(in: shell.bounds))
                    shell.cacheDisplay(in: shell.bounds, to: image)
                    let png = try XCTUnwrap(image.representation(using: .png, properties: [:]))
                    XCTAssertGreaterThan(png.count, 1000)
                    try png.write(to: URL(fileURLWithPath: directory).appendingPathComponent("settings-shell-\(Int(size.width))-\(name).png"))
                }
            }
        }
        shell.showLibrary(); try await settle()
        if let gear = accessibilityNode("LibrarySettingsGear"), gear.accessibilityFrame().isEmpty == false {
            // Actual native accessibility action exercises the footer, not
            // just the shell's programmatic destination API.
            XCTAssertTrue(gear.accessibilityPerformPress()); try await settle()
            XCTAssertNotNil(accessibilityNode("LibrarySettingsRescanAll"))
        }
        shell.setPlaybackActive(true)
        shell.showLibrarySettings()
        XCTAssertTrue(host.isHidden); XCTAssertFalse(player.isHidden, "Settings must not interrupt active video")
        shell.setPlaybackActive(false)
    }
}
