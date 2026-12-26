// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import GRDB
import XCTest
import VidpLibrary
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

    @MainActor
    func testLibraryPlaybackMetadataUsesExistingHUDAndUnmatchedFallback() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        let folder = root.appendingPathComponent("Movies")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = folder.appendingPathComponent("Parsed Filename (2024).mkv")
        try Data(repeating: 0x40, count: 1_100_000).write(to: file)
        let database = root.appendingPathComponent("Library.sqlite")
        let index = LibraryFolderStore(databaseURL: database)
        try await index.add(folder)
        _ = try await index.scan()
        let pool = try DatabasePool(path: database.path)
        try await pool.write { db in
            try db.execute(sql: "UPDATE item SET title = 'Indexed Library Title', year = 2021 WHERE kind = 'movie'")
        }
        let suite = "vidp-hud-library-metadata-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let playback = LibraryPlaybackSession(defaults: defaults, databaseURL: database)
        let capsule = HUDMetadataCapsule()
        capsule.setMedia(MediaNameParser.parse(filename: file.lastPathComponent), fallbackTitle: "fallback")
        XCTAssertEqual(capsule.accessibilityLabel(), "Parsed Filename, 2024")
        let result: ParsedMedia? = await withCheckedContinuation { continuation in
            playback.beginPlayback(path: file.path, metadata: { continuation.resume(returning: $0) }) { _ in }
        }
        let saved = try XCTUnwrap(result)
        capsule.setMedia(saved, fallbackTitle: "fallback")
        XCTAssertEqual(capsule.accessibilityLabel(), "Indexed Library Title, 2021")
        XCTAssertNil(capsule.hitTest(.zero))
        let outside = root.appendingPathComponent("Unmatched Film (2022).mkv")
        try Data(repeating: 0x42, count: 1_100_001).write(to: outside)
        capsule.setMedia(MediaNameParser.parse(filename: outside.lastPathComponent), fallbackTitle: "fallback")
        let unmatched: ParsedMedia? = await withCheckedContinuation { continuation in
            playback.beginPlayback(path: outside.path, metadata: { continuation.resume(returning: $0) }) { _ in }
        }
        XCTAssertNil(unmatched)
        XCTAssertEqual(capsule.accessibilityLabel(), "Unmatched Film, 2022")
    }

    @MainActor
    func testRetiredOutlineSettingIsIgnoredForCurrentAndNewMedia() throws {
        _ = NSApplication.shared
        let defaults = UserDefaults.standard
        let domain = UserDefaults.argumentDomain
        let previous = defaults.volatileDomain(forName: domain)
        defer {
            defaults.removeVolatileDomain(forName: domain)
            if !previous.isEmpty { defaults.setVolatileDomain(previous, forName: domain) }
        }
        func setOutline(_ value: Double) {
            defaults.removeVolatileDomain(forName: domain)
            defaults.setVolatileDomain(["hudBorderSize": value], forName: domain)
            NotificationCenter.default.post(name: .appSettingsDidChange, object: nil)
        }
        func fields(in view: NSView) -> [NSTextField] {
            view.subviews.flatMap { child in
                (child as? NSTextField).map { [$0] } ?? fields(in: child)
            }
        }
        setOutline(0)
        let hud = HUDOverlayView(frame: NSRect(x: 0, y: 0, width: 1000, height: 500))
        let media = MediaNameParser.parse(filename: "Example.Movie.2024.mkv")
        hud.setMediaMetadata(media, fallbackTitle: "Example Movie")
        let title = try XCTUnwrap(fields(in: hud).first { $0.stringValue == "Example Movie" })
        func blur() -> CGFloat {
            (title.attributedStringValue.attribute(.shadow, at: 0, effectiveRange: nil) as? NSShadow)?.shadowBlurRadius ?? 0
        }
        XCTAssertEqual(blur(), 0)
        setOutline(10)
        XCTAssertEqual(AppSettings.hudBorderSize, 0)
        XCTAssertEqual(blur(), 0, "Retired Outline must not affect the current title")

        let newMedia = MediaNameParser.parse(filename: "Another.Movie.2025.mkv")
        hud.setMediaMetadata(newMedia, fallbackTitle: "Another Movie")
        XCTAssertEqual(title.stringValue, "Another Movie")
        XCTAssertEqual(blur(), 0, "Retired Outline must not affect newly opened titles")

        setOutline(0)
        XCTAssertEqual(blur(), 0, "Turning Outline off must remove the halo")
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
            if width == 320 {
                let expected = HUDTopBarLayout(width: width, trafficLightsDepth: nil,
                    includesOverflow: header.views.first?.isHidden == false)
                XCTAssertEqual(header.views.dropFirst().first?.isHidden, !expected.showsSupport)
            }
            if width >= 560 { XCTAssertEqual(header.views.dropFirst().first?.isHidden, false) }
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
                let surface = try XCTUnwrap(header.views.dropFirst().first)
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
                "More playback controls", "Support on Buy Me a Coffee", "Close player and return to home screen",
            ])
            XCTAssertTrue(try XCTUnwrap(buttons.last).isEnabled)
            var closeCount = 0
            hud.onBack = { closeCount += 1 }
            try XCTUnwrap(buttons.last).performClick(nil)
            XCTAssertEqual(closeCount, 1)
        }
    }

    @MainActor
    func testLibraryToolbarTransitionRelayoutsHUDTitle() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let player = NSView()
        let hud = HUDOverlayView(frame: .zero)
        hud.translatesAutoresizingMaskIntoConstraints = false
        player.addSubview(hud)
        NSLayoutConstraint.activate([
            hud.leadingAnchor.constraint(equalTo: player.leadingAnchor), hud.trailingAnchor.constraint(equalTo: player.trailingAnchor),
            hud.topAnchor.constraint(equalTo: player.topAnchor), hud.bottomAnchor.constraint(equalTo: player.bottomAnchor)
        ])
        let shell = LibraryWindowShellView(playerContainer: player, scanner: LibraryScanActions(store: LibraryFolderStore(databaseURL: root.appendingPathComponent("library.sqlite"))), startLocation: .library) { _ in }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1220, height: 720),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        let controller = NSViewController()
        controller.view = shell
        window.contentViewController = controller
        defer { hud.setFileLoaded(false); window.close() }
        let title = try XCTUnwrap(hud.subviews.compactMap { $0 as? HUDMetadataCapsule }.first)
        for size in [NSSize(width: 1200, height: 560), NSSize(width: 980, height: 680), NSSize(width: 1200, height: 560)] {
            hud.setFileLoaded(false)
            shell.setPlaybackActive(false)
            window.setContentSize(NSSize(width: 1220, height: 720))
            shell.layoutSubtreeIfNeeded()
            hud.layoutSubtreeIfNeeded()
            hud.setMediaMetadata(MediaNameParser.parse(filename: "Example.mkv"), fallbackTitle: "Example")
            shell.setPlaybackActive(true)
            window.setContentSize(size)
            hud.setFileLoaded(true)
            hud.setPaused(true)
            shell.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(250))
            let depth = [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton]
                .compactMap { window.standardWindowButton($0) }
                .filter { !$0.isHiddenOrHasHiddenAncestor }
                .map { hud.bounds.maxY - $0.convert($0.bounds, to: hud).minY }.max()
            let expected = HUDTopBarLayout(width: hud.bounds.width, trafficLightsDepth: depth).topInset
            XCTAssertEqual(hud.bounds.maxY - title.frame.maxY, expected, accuracy: 0.5, "Settled playback size: \(size)")
        }
    }

    @MainActor
    private func mountHUD(width: CGFloat, height: CGFloat, filename: String) -> (NSWindow, HUDOverlayView) {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        let root = window.contentView!
        let hud = HUDOverlayView(frame: root.bounds)
        root.addSubview(hud)
        NSLayoutConstraint.activate([
            hud.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            hud.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            hud.topAnchor.constraint(equalTo: root.topAnchor),
            hud.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        hud.setMediaMetadata(MediaNameParser.parse(filename: filename),
            fallbackTitle: (filename as NSString).deletingPathExtension)
        hud.setFileLoaded(true)
        hud.setPaused(true)
        root.layoutSubtreeIfNeeded()
        root.layoutSubtreeIfNeeded()
        return (window, hud)
    }

    @MainActor
    func testShortTitleUsesNaturalWidthWhenRoomIsAvailable() throws {
        let (window, hud) = mountHUD(width: 1280, height: 720, filename: "Up.mkv")
        defer { withExtendedLifetime(window) { hud.setFileLoaded(false) } }
        let capsule = try XCTUnwrap(hud.subviews.compactMap { $0 as? HUDMetadataCapsule }.first)
        XCTAssertLessThan(capsule.preferredWidth, 64)
        XCTAssertFalse(capsule.isHidden)
        XCTAssertEqual(capsule.frame.width, capsule.preferredWidth, accuracy: 0.1)
        XCTAssertEqual(capsule.accessibilityLabel(), "Up")
    }

    @MainActor
    func testCompactWindowMovesTrackControlsIntoMenuAndRestoresDockOnResize() throws {
        let (window, hud) = mountHUD(width: 400, height: 190, filename: "Up.mkv")
        hud.updateTrackAvailability(audio: true, subtitles: true, subtitlesEnabled: true)
        window.contentView?.layoutSubtreeIfNeeded()
        window.contentView?.layoutSubtreeIfNeeded()
        defer { withExtendedLifetime(window) { hud.setFileLoaded(false) } }
        let header = try XCTUnwrap(hud.subviews.first {
            $0.identifier?.rawValue == "HUDTopBarActions"
        } as? NSStackView)
        let overflow = try XCTUnwrap(header.views.first)
        XCTAssertFalse(overflow.isHidden)
        let forward = try XCTUnwrap(hud.transportStack.arrangedSubviews.last)
        XCTAssertFalse(overflow.convert(overflow.bounds, to: hud)
            .intersects(forward.convert(forward.bounds, to: hud)))

        let menu = hud.makeAuxiliaryMenu(tracks: [
            ["type": "audio", "id": Int64(1), "selected": Int64(1)],
            ["type": "audio", "id": Int64(2)],
            ["type": "sub", "id": Int64(3)],
        ])
        XCTAssertEqual(menu.items.map(\.title),
                       ["Audio tracks", "Subtitles"])
        XCTAssertEqual(menu.items[0].submenu?.items.map(\.tag), [1, 2])
        XCTAssertEqual(menu.items[1].submenu?.items.map(\.tag), [0, 3])

        window.setContentSize(NSSize(width: 800, height: 500))
        window.contentView?.layoutSubtreeIfNeeded()
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertTrue(overflow.isHidden)
    }


    @MainActor
    func testLongTitleStopsBeforeTopBarActions() throws {
        let title = String(repeating: "A Long Movie Title ", count: 9)
        let (window, hud) = mountHUD(width: 480, height: 500, filename: title + ".mkv")
        defer { withExtendedLifetime(window) { hud.setFileLoaded(false) } }
        let capsule = try XCTUnwrap(hud.subviews.compactMap { $0 as? HUDMetadataCapsule }.first)
        let actions = try XCTUnwrap(hud.subviews.first { $0.identifier?.rawValue == "HUDTopBarActions" })
        XCTAssertFalse(capsule.isHidden)
        XCTAssertLessThan(capsule.frame.width, capsule.preferredWidth)
        XCTAssertGreaterThanOrEqual(actions.frame.minX - capsule.frame.maxX, HUDMetrics.largeGap - 0.1)
    }

}
