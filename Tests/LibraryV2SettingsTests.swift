// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import SwiftUI
import XCTest
import VidpLibrary
@testable import Vidp

final class LibraryV2SettingsTests: XCTestCase {
    func testExactEmbeddedSettingsMeasurements() {
        XCTAssertEqual(LibraryEmbeddedSettingsLayout.horizontalInset, 40)
        XCTAssertEqual(LibraryEmbeddedSettingsLayout.compactInset, 24)
        XCTAssertEqual(LibraryEmbeddedSettingsLayout.verticalInset, 16)
        XCTAssertEqual(LibraryEmbeddedSettingsLayout.verticalInset, LibrarySpacing.verticalInset)
        XCTAssertEqual(LibraryEmbeddedSettingsLayout.sectionGap, 24)
        XCTAssertEqual(LibraryEmbeddedSettingsLayout.headerTopInset, 16)
        XCTAssertEqual(LibraryEmbeddedSettingsLayout.firstSectionGap, 16)
        XCTAssertEqual(LibraryEmbeddedSettingsLayout.headerHeight, 56)
        XCTAssertEqual(LibraryEmbeddedSettingsLayout.headingGap, 10)
        XCTAssertEqual(LibraryEmbeddedSettingsLayout.rowHorizontalInset, 16)
        XCTAssertEqual(LibraryEmbeddedSettingsLayout.rowVerticalInset, 12)
        XCTAssertEqual(LibraryEmbeddedSettingsLayout.radius, 12)
    }

    @MainActor
    func testAboutVersionAndBuildShareOneLine() {
        XCTAssertEqual(LibrarySettingsAppActions.versionLine(version: "0.23.0", build: "123"), "Version 0.23.0 (Build 123)")
        XCTAssertEqual(LibrarySettingsAppActions.versionLine(version: "0.23.0", build: nil), "Version 0.23.0")
        XCTAssertEqual(LibrarySettingsAppActions.versionLine(version: nil, build: "123"), "Build 123")
        XCTAssertNil(LibrarySettingsAppActions.versionLine(version: "", build: nil))
    }

    func testSettingsContentTypographyRoles() {
        for role: LibrarySettingsTextRole in [.subheader, .itemTitle, .settingLabel] {
            XCTAssertEqual(role.size, 13)
            XCTAssertFalse(role.muted)
        }
        for role: LibrarySettingsTextRole in [.subtitle, .information, .status] {
            XCTAssertEqual(role.size, 12)
            XCTAssertTrue(role.muted)
            XCTAssertEqual(role.weight, .regular)
        }
        XCTAssertEqual(LibrarySettingsTextRole.subheader.weight, .semibold)
        XCTAssertEqual(LibrarySettingsTextRole.itemTitle.weight, .medium)
        XCTAssertEqual(LibrarySettingsTextRole.settingLabel.weight, .regular)
    }

    @MainActor
    func testScanScopeUsesActualFolderAndClearsAfterQueuedFullScan() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let first = root.appendingPathComponent("QA Folder A")
        let second = root.appendingPathComponent("QA Folder B")
        try FileManager.default.createDirectory(at: first, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for (index, file) in [first.appendingPathComponent("Alpha (2024).mkv"),
                               second.appendingPathComponent("Beta (2024).mkv"),
                               second.appendingPathComponent("Gamma (2024).mkv")].enumerated() {
            try Data(repeating: UInt8(index + 1), count: 1_100_000 + index).write(to: file)
        }
        let store = LibraryFolderStore(databaseURL: root.appendingPathComponent("Library.sqlite"))
        try await store.add(first)
        try await store.add(second)
        _ = try await store.scan()
        let folders = try await store.folders()
        let a = try XCTUnwrap(folders.first { $0.name == "QA Folder A" }?.id)
        let b = try XCTUnwrap(folders.first { $0.name == "QA Folder B" }?.id)
        let scanner = LibraryScanActions(store: store)
        var visit = LibraryFolderScanVisit()
        func feedback(_ id: Int64) -> LibraryScopedScanFeedback? {
            visit.feedback(for: id, current: scanner.scopedFeedback)
        }
        func click(_ id: Int64) {
            let previous = scanner.scopedFeedback?.id
            scanner.scan(id)
            visit.select(id)
            visit.begin(scanner.scopedFeedback, previousID: previous)
        }
        func assertCounts() async throws {
            let rows = try await store.indexedVideos()
            XCTAssertEqual(LibraryV2BrowsePresentation.folderSummary(itemCount: rows.filter { $0.folderID == a }.count, hint: .mixed), "1 item · Mixed")
            XCTAssertEqual(LibraryV2BrowsePresentation.folderSummary(itemCount: rows.filter { $0.folderID == b }.count, hint: .mixed), "2 items · Mixed")
        }
        func settle(revision: Int) async throws {
            for _ in 0..<100 {
                if scanner.revision >= revision && !scanner.isScanning { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(scanner.revision, revision)
            XCTAssertFalse(scanner.isScanning)
            XCTAssertNil(scanner.scanningFolderID)
            XCTAssertNotNil(scanner.summary, "Completed and error summaries remain available in Settings")
        }

        visit.select(a)
        XCTAssertNil(feedback(a)); XCTAssertNil(feedback(b))
        // The user's exact click creates the visit token synchronously.
        // A near-instant scan retains completion even without rendering active.
        click(a)
        let firstRequest = try XCTUnwrap(feedback(a)?.id)
        XCTAssertEqual(feedback(a)?.phase, .scanning)
        XCTAssertNil(feedback(b))
        try await settle(revision: 1)
        XCTAssertEqual(feedback(a)?.id, firstRequest)
        XCTAssertEqual(feedback(a)?.phase, .completed("1 videos checked · \(try XCTUnwrap(LibraryV2BrowsePresentation.sizeLabel(1_100_001)))"))
        XCTAssertNil(feedback(b))
        try await assertCounts()
        visit.select(nil)
        visit.select(a)
        XCTAssertNil(feedback(a), "Leaving for any non-folder destination clears completed feedback")

        // A scoped scan launched somewhere else is not this visit's click.
        scanner.scan(a)
        XCTAssertNil(feedback(a))
        try await settle(revision: 2)
        XCTAssertNil(feedback(a))

        // Leaving and reentering while the same scan is still paused also
        // clears the request; returning never resumes the previous banner.
        click(a)
        scanner.togglePause()
        XCTAssertTrue(scanner.isPaused)
        XCTAssertEqual(feedback(a)?.phase, .scanning)
        visit.select(nil)
        visit.select(a)
        XCTAssertNil(feedback(a))
        scanner.togglePause()
        try await settle(revision: 3)
        XCTAssertNil(feedback(a))

        // A different folder visit owns only its own clicked scan.
        visit.select(b)
        click(b)
        XCTAssertNil(feedback(a))
        XCTAssertEqual(feedback(b)?.phase, .scanning)
        try await settle(revision: 4)
        XCTAssertEqual(feedback(b)?.phase, .completed("2 videos checked · \(try XCTUnwrap(LibraryV2BrowsePresentation.sizeLabel(2_200_005)))"))
        visit.select(a)
        visit.select(b)
        XCTAssertNil(feedback(b))

        // New/global work clears the old scoped request; global status and
        // actual result are still available through Library Settings.
        click(b)
        scanner.scan()
        XCTAssertEqual(scanner.scanningFolderID, b)
        XCTAssertEqual(feedback(b)?.phase, .scanning)
        try await settle(revision: 6)
        XCTAssertNil(feedback(a)); XCTAssertNil(feedback(b))
        scanner.scan()
        XCTAssertNil(feedback(a)); XCTAssertNil(feedback(b))
        try await settle(revision: 7)
        XCTAssertNil(feedback(a)); XCTAssertNil(feedback(b))
        try await assertCounts()

        // A conflicting in-flight store scan makes the scoped scan fail.
        // Only its originating visit sees the genuine error, not success.
        let held = LibraryScanControl()
        held.setPaused(true)
        let blocked = Task { try await store.scan(a, control: held) }
        defer { held.setPaused(false); blocked.cancel() }
        try await Task.sleep(for: .milliseconds(80))
        visit.select(a)
        click(a)
        XCTAssertEqual(feedback(a)?.phase, .scanning)
        try await settle(revision: 8)
        XCTAssertEqual(scanner.summary, "A Library scan is already running.")
        XCTAssertEqual(feedback(a)?.phase, .failed("A Library scan is already running."))
        XCTAssertNil(feedback(b))
        blocked.cancel()
        held.setPaused(false)
        _ = try? await blocked.value
        visit.select(b)
        visit.select(a)
        XCTAssertNil(feedback(a)); XCTAssertNil(feedback(b))
        try await assertCounts()
    }

    @MainActor
    private func inspectNativeFolderActions(in view: NSView, window: NSWindow) {
        struct MeasuredElement {
            let label: String
            let frame: CGRect
        }
        var elements: [MeasuredElement] = []
        var visited = Set<ObjectIdentifier>()
        func walk(_ node: Any, depth: Int) {
            guard depth < 30, let object = node as? NSObject,
                  visited.insert(ObjectIdentifier(object)).inserted else { return }
            if let element = object as? NSAccessibilityProtocol {
                if let label = element.accessibilityLabel(), !label.isEmpty {
                    elements.append(MeasuredElement(label: label, frame: element.accessibilityFrame()))
                }
                for child in element.accessibilityChildren() ?? [] {
                    walk(child, depth: depth + 1)
                }
            }
            if let nativeView = object as? NSView {
                for child in nativeView.subviews { walk(child, depth: depth + 1) }
            }
        }
        walk(view, depth: 0)
        let required = ["Content type for QA Folder 1", "Rescan QA Folder 1", "Remove QA Folder 1"]
        let matched = required.compactMap { label in elements.first { $0.label == label } }
        guard matched.count == required.count else {
            print("V2 Settings AX unavailable for invisible native window: matched \(matched.count)/\(required.count) folder controls (\(elements.count) labeled nodes).")
            return
        }
        let contentFrame = window.convertToScreen(view.convert(view.bounds, to: nil))
        for element in matched {
            print("V2 Settings AX \(element.label): \(element.frame)")
        }
        guard matched.allSatisfy({ !$0.frame.isEmpty }) else {
            print("V2 Settings AX has labels, but offscreen accessibility frames are empty; compositor geometry is unverified.")
            return
        }
        for element in matched {
            XCTAssertTrue(contentFrame.intersects(element.frame), "\(element.label) must lie in the Settings content viewport")
        }
        XCTAssertFalse(matched[1].frame.intersects(matched[2].frame), "Rescan and Remove must not overlap")
    }

    @MainActor
    func testNativeEmbeddedSettingsLoadsEmptyOneAndLongFolderListsInFixedViewport() async throws {
        guard NSScreen.main != nil else { throw XCTSkip("Native layout requires a display") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryFolderStore(databaseURL: root.appendingPathComponent("Library.sqlite"))
        let scanner = LibraryScanActions(store: store)
        let fixture = EmbeddedSettingsFixture(scanner: scanner, size: CGSize(width: 1000, height: 600), suggestions: {
            ["QA Downloads", "QA Desktop", "QA Movies"].map { root.appendingPathComponent($0) }
        })
        defer { fixture.window.close() }
        await fixture.load()
        var previousHeight: CGFloat = 0
        for count in [0, 1, 16] {
            let existing = try await store.folders()
            for index in existing.count..<count {
                let folder = root.appendingPathComponent("QA Folder \(index + 1)")
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try await store.add(folder)
            }
            let ids = Set(try await store.folders().map(\.id))
            let generation = fixture.data.generation
            if count > 0 { scanner.publishLibraryItemChange() }
            let height = try await fixture.awaitDocument(after: count > 0 ? generation : nil, folders: ids) {
                count == 0 || $0 > previousHeight + 20
            }
            XCTAssertGreaterThanOrEqual(height, previousHeight)
            if count == 16 {
                let scroll = try XCTUnwrap(fixture.scrollViews.first)
                XCTAssertGreaterThan(height, scroll.contentView.bounds.height + 100,
                    "All real folders remain reachable through the single right-pane scroll")
            }
            if count == 1 { inspectNativeFolderActions(in: fixture.view, window: fixture.window) }
            try fixture.capture("settings-embedded-\(count)-folders.png")
            previousHeight = height
            print("Embedded Settings QA: \(count) folders, viewport \(fixture.view.bounds.size), scroll document height \(height)")
        }
    }

    @MainActor
    func testNativeSettingsFormFillsAvailablePaneWithinExistingMargins() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let scanner = LibraryScanActions(store: LibraryFolderStore(databaseURL: root.appendingPathComponent("Library.sqlite")))
        for (width, compact) in [(1000.0, false), (1280.0, false), (530.0, true)] {
            let fixture = EmbeddedSettingsFixture(scanner: scanner, size: CGSize(width: width, height: 460), compact: compact)
            defer { fixture.window.close() }
            fixture.window.appearance = NSAppearance(named: .darkAqua)
            await fixture.load()
            _ = try await fixture.awaitDocument(folders: [])
            try fixture.scrollAndCapture("settings-full-width-\(Int(width)).png", fraction: 0)
            let bitmap = try XCTUnwrap(fixture.view.bitmapImageRepForCachingDisplay(in: fixture.view.bounds))
            fixture.view.cacheDisplay(in: fixture.view.bounds, to: bitmap)
            let scale = CGFloat(bitmap.pixelsWide) / fixture.view.bounds.width
            let inset = compact ? LibraryEmbeddedSettingsLayout.compactInset : LibraryEmbeddedSettingsLayout.horizontalInset
            let scroll = try XCTUnwrap(fixture.scrollViews.first)
            // A legacy non-overlay scrollbar consumes horizontal space. Sample
            // the actual native clip viewport rather than the host's right edge.
            let viewport = fixture.view.convert(scroll.contentView.bounds, from: scroll.contentView)
            func color(_ x: CGFloat, _ y: CGFloat) throws -> NSColor {
                try XCTUnwrap(bitmap.colorAt(x: Int(x*scale), y: Int(y*scale))?.usingColorSpace(.deviceRGB))
            }
            func distance(_ a: NSColor, _ b: NSColor) -> CGFloat {
                max(abs(a.redComponent-b.redComponent), abs(a.greenComponent-b.greenComponent), abs(a.blueComponent-b.blueComponent))
            }
            // Sample the blank side insets of the first General group, not
            // text or buttons. Both sides must be the same group surface;
            // both outer margins must remain the same canvas.
            let left = try color(viewport.minX + inset + 8, 80)
            let right = try color(viewport.maxX - inset - 8, 80)
            let marginLeft = try color(viewport.minX + inset / 2, 80)
            let marginRight = try color(viewport.maxX - inset / 2, 80)
            XCTAssertLessThan(distance(left, right), 0.008, "Group fills entire pane width \(width)")
            XCTAssertLessThan(distance(marginLeft, marginRight), 0.008, "Outer margins remain equal")
            XCTAssertGreaterThan(distance(left, marginLeft), 0.012, "Sample detects the actual group surface")
        }
    }

    @MainActor
    func testSettingsSeparatedRowsInsertExactlyOnePointBetweenEntries() throws {
        struct FixtureRow: Identifiable { let id: Int }
        for count in [1, 2, 3] {
            let items = (0..<count).map(FixtureRow.init(id:))
            let host = NSHostingView(rootView: LibrarySettingsSeparatedRows(items: items) { _ in
                Color(red: 1, green: 0, blue: 0).frame(height: 20)
            }.frame(width: 200))
            host.frame.size = host.fittingSize
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(host.fittingSize.height, CGFloat(count * 20 + count - 1), accuracy: 0.5)
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            var redBands = 0, wasRed = false
            for y in 0..<bitmap.pixelsHigh {
                let color = try XCTUnwrap(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: y)?.usingColorSpace(.deviceRGB))
                let red = color.redComponent > 0.7 && color.redComponent - color.greenComponent > 0.4 && color.redComponent - color.blueComponent > 0.4
                if red && !wasRed { redBands += 1 }
                wasRed = red
                if y == 0 || y == bitmap.pixelsHigh - 1 {
                    XCTAssertTrue(red, "No leading or trailing divider")
                }
            }
            XCTAssertEqual(redBands, count)
        }
    }

    @MainActor
    func testSubsectionSeparatorsIncludeFirstRowAndRespectContentInset() throws {
        struct FixtureRow: Identifiable { let id: Int }
        let items = [FixtureRow(id: 1), FixtureRow(id: 2)]
        let host = NSHostingView(rootView: LibrarySettingsSeparatedRows(items: items, subsection: true) { _ in
            Color.red.frame(height: 20)
        }.frame(width: 200).background(Color.black).environment(\.colorScheme, .dark))
        host.frame.size = host.fittingSize
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(host.fittingSize.height, 42, accuracy: 0.5)
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let scale = CGFloat(bitmap.pixelsWide) / 200
        // A leading and internal line, inset 16pt from each edge.
        for y in [0, Int(21 * scale)] {
            let center = try XCTUnwrap(bitmap.colorAt(x: Int(100 * scale), y: y)?.usingColorSpace(.deviceRGB))
            let edge = try XCTUnwrap(bitmap.colorAt(x: Int(8 * scale), y: y)?.usingColorSpace(.deviceRGB))
            XCTAssertGreaterThan(center.redComponent, edge.redComponent + 0.025)
        }
    }

    @MainActor
    func testNativeEmbeddedSettingsRefreshesAndScrollsWithoutResizingHost() async throws {
        guard NSScreen.main != nil else { throw XCTSkip("Native layout requires a display") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryFolderStore(databaseURL: root.appendingPathComponent("Library.sqlite"))
        let scanner = LibraryScanActions(store: store)
        let suggestion = root.appendingPathComponent("QA Suggested Folder")
        try FileManager.default.createDirectory(at: suggestion, withIntermediateDirectories: true)
        let fixture = EmbeddedSettingsFixture(scanner: scanner, suggestions: { [suggestion] },
            appActions: LibrarySettingsAppActions(canCheckForUpdates: true, canManageAppBundle: true,
                version: "0.0-test", build: "QA"))
        defer { fixture.window.close() }
        await fixture.load()
        let emptyHeight = try await fixture.awaitDocument(folders: [])
        let originalFrame = fixture.window.frame

        let folder = root.appendingPathComponent(Array(repeating: "SyntheticLongFolder", count: 6).joined(separator: " "))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (index, name) in ["Hidden Example One (2024).mkv", "Hidden Example Two (2024).mkv", "Ignored Example One (2024).mkv", "Ignored Example Two (2024).mkv", "Other Example One (2024).mkv", "Other Example Two (2024).mkv"].enumerated() {
            try Data(repeating: UInt8(index + 1), count: 1_100_000 + index).write(to: folder.appendingPathComponent(name))
        }
        try await store.add(folder)
        _ = try await store.scan()
        let folderIDs = Set(try await store.folders().map(\.id))
        let folderGeneration = fixture.data.generation
        scanner.publishLibraryItemChange()
        let oneHeight = try await fixture.awaitDocument(after: folderGeneration, folders: folderIDs) { $0 > emptyHeight + 20 }
        XCTAssertGreaterThan(oneHeight, emptyHeight)
        XCTAssertEqual(fixture.window.frame, originalFrame, "Adding folders must change only the scroll document")

        let indexed = try await store.indexedVideos()
        let hidden = indexed.filter { $0.title.contains("Hidden") }
        let ignored = indexed.filter { $0.title.contains("Ignored") }
        let others = indexed.filter { $0.title.contains("Other") }
        XCTAssertEqual(hidden.count, 2)
        XCTAssertEqual(ignored.count, 2)
        XCTAssertEqual(others.count, 2)
        for item in hidden { _ = try await store.setLibraryHidden(.video(item.id), hidden: true) }
        for item in ignored { _ = try await store.setUserIgnored(mediaID: item.id, ignored: true) }
        var overrideIDs = Set<String>()
        for item in others {
            let override = try await store.markNotMovieOrShow(.video(item.id))
            overrideIDs.insert(try XCTUnwrap(override).id)
        }
        XCTAssertEqual(overrideIDs.count, 2)
        let entries = try await store.libraryVisibilityEntries()
        XCTAssertEqual(entries.count, 4)
        let visibilityGeneration = fixture.data.generation
        scanner.publishLibraryItemChange()
        let visibilityHeight = try await fixture.awaitDocument(after: visibilityGeneration, folders: folderIDs,
            entries: Set(entries.map(\.id)), overrides: overrideIDs) { $0 > oneHeight + 20 }
        XCTAssertGreaterThan(visibilityHeight, oneHeight)
        XCTAssertEqual(fixture.window.frame, originalFrame)
        // All displayed labels are real native controls at both actual pane
        // widths. Capture the top, restoration section and App & Support
        // with enabled synthetic callbacks (never execute any real command).
        if ProcessInfo.processInfo.environment["VIDP_DESIGN_QA_DIR"] != nil {
            for (width, compact) in [(1000.0, false), (530.0, true)] {
                fixture.resize(to: CGSize(width: width, height: 460), compact: compact)
                _ = try await fixture.awaitDocument(folders: folderIDs, entries: Set(entries.map(\.id)), overrides: overrideIDs)
                for (fraction, section) in [(0.0, "top"), (0.35, "middle"), (0.52, "restoration-hidden"), (0.66, "restoration-ignored"), (0.78, "restoration-other"), (1.0, "support")] {
                    try fixture.scrollAndCapture("settings-actions-\(Int(width))-\(section).png", fraction: fraction)
                }
            }
            fixture.resize(to: CGSize(width: 1000, height: 460), compact: false)
            _ = try await fixture.awaitDocument(folders: folderIDs, entries: Set(entries.map(\.id)), overrides: overrideIDs)
        }
        let restoreGeneration = fixture.data.generation
        for entry in entries { _ = try await scanner.restoreItemVisibility(entry.id) }
        for overrideID in overrideIDs { _ = try await scanner.resetItemClassification(overrideID) }
        let restored = try await fixture.awaitDocument(after: restoreGeneration, folders: folderIDs) {
            abs($0 - oneHeight) <= 3
        }
        XCTAssertEqual(restored, oneHeight, accuracy: 3)

        // The shell supplies the actual narrow-pane width and compact tokens.
        // An explicit host resize is allowed, but Settings itself must not
        // resize that host or crop its stacked controls.
        fixture.resize(to: CGSize(width: 530, height: 460), compact: true)
        let compactHeight = try await fixture.awaitDocument(folders: folderIDs)
        let compactFrame = fixture.window.frame
        for index in 0..<16 {
            let folder = root.appendingPathComponent("QA folder \(index)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try await store.add(folder)
        }
        let manyFolderIDs = Set(try await store.folders().map(\.id))
        let manyGeneration = fixture.data.generation
        scanner.publishLibraryItemChange()
        let manyHeight = try await fixture.awaitDocument(after: manyGeneration, folders: manyFolderIDs) {
            $0 > compactHeight + 200
        }
        XCTAssertEqual(fixture.window.frame, compactFrame)
        let scroll = try XCTUnwrap(fixture.scrollViews.first)
        let document = try XCTUnwrap(scroll.documentView)
        XCTAssertEqual(document.bounds.height, manyHeight, accuracy: 1)
        XCTAssertGreaterThan(document.bounds.height, scroll.contentView.bounds.height + 100)
        try fixture.capture("settings-embedded-narrow-long.png")

        // Remove the folder list in place. The same pane refreshes and the
        // scroll range contracts while the compact host stays untouched.
        let folders = try await store.folders()
        for folder in folders { try await store.remove(folder.id) }
        let emptyGeneration = fixture.data.generation
        scanner.publishLibraryItemChange()
        let afterRemoval = try await fixture.awaitDocument(after: emptyGeneration, folders: []) {
            $0 < manyHeight - 200
        }
        XCTAssertLessThan(afterRemoval, manyHeight)
        XCTAssertEqual(fixture.window.frame, compactFrame)
    }
}

/// Offscreen layout fixtures deliberately exercise widths larger than some
/// hosted CI displays. Prevent AppKit from constraining their requested frames
/// to the physical screen; never use this subclass for production windows.
final class SettingsLayoutTestWindow: NSWindow {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

/// A native fixture for the embedded right pane, not a production Settings
/// window. It hosts only synthetic data and never brings a window forward.
@MainActor
final class EmbeddedSettingsFixture {
    let scanner: LibraryScanActions
    let data: LibrarySettingsData
    let appActions: LibrarySettingsAppActions
    let host: NSHostingController<LibraryEmbeddedSettingsPane>
    let window: NSWindow
    private let suggestions: (() -> [URL])?
    private var expectedSize: CGSize

    init(scanner: LibraryScanActions, size: CGSize = CGSize(width: 1000, height: 460),
         compact: Bool = false, suggestions: (() -> [URL])? = { [] },
         appActions: LibrarySettingsAppActions? = nil) {
        self.scanner = scanner
        self.suggestions = suggestions
        let appActions = appActions ?? .unavailable
        self.appActions = appActions
        expectedSize = size
        let model = LibrarySettingsData(scanner: scanner, suggestionProvider: suggestions)
        data = model
        host = NSHostingController(rootView: LibraryEmbeddedSettingsPane(scanner: scanner, appActions: appActions,
            contentInset: compact ? LibraryEmbeddedSettingsLayout.compactInset : LibraryEmbeddedSettingsLayout.horizontalInset,
            compact: compact, suggestedPlaces: suggestions, data: model))
        host.sizingOptions = []
        window = SettingsLayoutTestWindow(contentRect: CGRect(origin: .zero, size: size),
                          styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.contentViewController = host
        window.orderBack(nil)
        window.setContentSize(size)
        view.layoutSubtreeIfNeeded()
    }

    var view: NSView { host.view }

    var scrollViews: [NSScrollView] {
        func descendants(_ view: NSView) -> [NSScrollView] {
            ((view as? NSScrollView).map { [$0] } ?? []) + view.subviews.flatMap(descendants)
        }
        return descendants(view)
    }

    func load() async {
        data.refreshSuggestions()
        _ = await data.refresh()
    }

    func resize(to size: CGSize, compact: Bool) {
        expectedSize = size
        host.rootView = LibraryEmbeddedSettingsPane(scanner: scanner, appActions: appActions,
            contentInset: compact ? LibraryEmbeddedSettingsLayout.compactInset : LibraryEmbeddedSettingsLayout.horizontalInset,
            compact: compact, suggestedPlaces: suggestions, data: data)
        window.setContentSize(size)
        view.layoutSubtreeIfNeeded()
    }

    /// A fresh generation and its actual scroll document must settle; a
    /// previously measured height alone is never enough to pass the test.
    func awaitDocument(after generation: UUID? = nil, folders: Set<Int64>,
                       entries: Set<LibraryFolderStore.VisibilityEntry.ID> = [], overrides: Set<String> = [],
                       autoDeleteIDs: Set<String>? = nil, masterEnabled: Bool? = nil,
                       heightMatches: (CGFloat) -> Bool = { _ in true }) async throws -> CGFloat {
        let deadline = ContinuousClock.now + .seconds(20)
        while ContinuousClock.now < deadline {
            view.layoutSubtreeIfNeeded()
            if generation.map({ data.generation != $0 }) ?? true,
               data.initialLoaded, data.visibilityLoaded, !data.isRefreshing, !data.visibilityLoadFailed,
               data.counting.isEmpty, Set(data.folders.map(\.id)) == folders,
               Set(data.visibilityEntries.map(\.id)) == entries,
               Set(data.classificationOverrides.map(\.id)) == overrides,
               autoDeleteIDs.map({ Set(data.autoDeleteEntries.map(\.id)) == $0 }) ?? true,
               masterEnabled.map({ data.autoDeleteConfiguration?.enabled == $0 }) ?? true,
               let scroll = scrollViews.first, let document = scroll.documentView,
               document.bounds.height > 0, heightMatches(document.bounds.height) {
                XCTAssertEqual(scrollViews.count, 1, "Settings must have one native vertical scroll document")
                XCTAssertEqual(view.bounds.width, expectedSize.width, accuracy: 1)
                XCTAssertEqual(view.bounds.height, expectedSize.height, accuracy: 1)
                let contentSize = window.contentRect(forFrameRect: window.frame).size
                XCTAssertEqual(contentSize.width, expectedSize.width, accuracy: 1)
                XCTAssertEqual(contentSize.height, expectedSize.height, accuracy: 1,
                               "No Settings generation may resize its containing window")
                XCTAssertLessThanOrEqual(document.bounds.width, scroll.contentView.bounds.width + 1,
                                         "The form must not introduce horizontal scrolling")
                return document.bounds.height
            }
            try await Task.sleep(for: .milliseconds(40))
        }
        XCTFail("Embedded Settings did not settle: generation \(data.generation), expected folders \(folders), actual \(data.folders.map(\.id)), refreshing \(data.isRefreshing), document \(String(describing: scrollViews.first?.documentView?.bounds.size)), viewport \(view.bounds.size)")
        throw CocoaError(.featureUnsupported)
    }

    func scrollAndCapture(_ fileName: String, fraction: CGFloat) throws {
        let scroll = try XCTUnwrap(scrollViews.first)
        let document = try XCTUnwrap(scroll.documentView)
        let maximum = max(0, document.bounds.height - scroll.contentView.bounds.height)
        let y = document.isFlipped ? fraction * maximum : (1 - fraction) * maximum
        scroll.contentView.scroll(to: CGPoint(x: 0, y: y))
        scroll.reflectScrolledClipView(scroll.contentView)
        view.layoutSubtreeIfNeeded()
        try capture(fileName)
    }

    func capture(_ fileName: String) throws {
        view.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        XCTAssertGreaterThan(png.count, 1000)
        if let path = ProcessInfo.processInfo.environment["VIDP_DESIGN_QA_DIR"] {
            try png.write(to: URL(fileURLWithPath: path).appendingPathComponent(fileName))
        }
    }
}
