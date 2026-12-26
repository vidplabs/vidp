// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import SwiftUI
import XCTest
import VidpLibrary
@testable import Vidp

final class LibraryV2SettingsTests: XCTestCase {
    func testExactV2SettingsMeasurementsAndScreenClamps() {
        XCTAssertEqual(LibrarySettingsLayout.width, 570)
        XCTAssertEqual(LibrarySettingsLayout.minimumWidth, 485)
        XCTAssertEqual(LibrarySettingsLayout.contentInset, 22)
        XCTAssertEqual(LibrarySettingsLayout.sectionGap, 18)
        XCTAssertEqual(LibrarySettingsLayout.folderRowGap, 10)
        XCTAssertEqual(LibrarySettingsLayout.folderRowHorizontalInset, 14)
        XCTAssertEqual(LibrarySettingsLayout.folderRowVerticalInset, 10)
        XCTAssertEqual(LibrarySettingsLayout.folderRowMinimumHeight, 48)
        XCTAssertEqual(LibrarySettingsLayout.folderActionSize, 28)
        XCTAssertEqual(LibrarySettingsLayout.suggestionRowGap, 8)
        XCTAssertEqual(LibrarySettingsLayout.fittingHeight(content: 300, available: 900), 340)
        XCTAssertEqual(LibrarySettingsLayout.fittingHeight(content: 420.4, available: 900), 421)
        XCTAssertEqual(LibrarySettingsLayout.fittingHeight(content: 800, available: 900), 640)
        XCTAssertEqual(LibrarySettingsLayout.fittingHeight(content: 800, available: 500), 500)
        XCTAssertEqual(LibrarySettingsLayout.fittingHeight(content: 800, available: 300), 300)
        XCTAssertEqual(LibrarySettingsLayout.initialContentSize(height: 420, available: CGSize(width: 510, height: 700)), CGSize(width: 510, height: 420))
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
        XCTAssertEqual(feedback(a)?.phase, .completed("1 videos checked"))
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
        XCTAssertEqual(feedback(b)?.phase, .completed("2 videos checked"))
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
    func testNativeSettingsLoadsAndFitsEmptyOneAndLongFolderLists() async throws {
        guard let screen = NSScreen.main else { throw XCTSkip("Native sizing requires a display") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryFolderStore(databaseURL: root.appendingPathComponent("Library.sqlite"))
        for count in [0, 1, 16] {
            let folders = try await store.folders()
            for index in folders.count..<count {
                let folder = root.appendingPathComponent("QA Folder \(index + 1)")
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try await store.add(folder)
            }
            let controller = LibrarySettingsWindow(scanner: LibraryScanActions(store: store), suggestedPlaces: {
                ["QA Downloads", "QA Desktop", "QA Movies"].map { root.appendingPathComponent($0) }
            })
            let window = try XCTUnwrap(controller.window)
            let view = try XCTUnwrap(window.contentView)
            window.alphaValue = 0
            await controller.prepareForPresentation()
            let initialFrame = window.contentRect(forFrameRect: window.frame).size
            window.orderBack(nil)
            defer { window.close() }
            for _ in 0..<30 {
                try await Task.sleep(for: .milliseconds(40))
                view.layoutSubtreeIfNeeded()
            }
            let available = window.contentRect(forFrameRect: (window.screen ?? screen).visibleFrame).size
            let cap = min(LibrarySettingsLayout.maximumHeight, available.height)
            let height = view.bounds.height
            let measured = try XCTUnwrap(controller.measuredNaturalHeight)
            XCTAssertEqual(height, LibrarySettingsLayout.fittingHeight(content: measured, available: available.height), accuracy: 1)
            XCTAssertEqual(height, initialFrame.height, accuracy: 1, "First order uses actual loaded content height")

            XCTAssertEqual(view.bounds.width, min(LibrarySettingsLayout.width, available.width), accuracy: 1)
            XCTAssertGreaterThanOrEqual(height, min(LibrarySettingsLayout.minimumHeight, cap) - 1)
            XCTAssertLessThanOrEqual(height, cap + 1)
            // The master Auto-delete row adds real content. A short folder
            // list plus suggested places may now genuinely reach the screen
            // cap; verify the native document still fits or scrolls based on
            // its measured geometry, rather than assuming a folder count.
            func scrollView(in view: NSView) -> NSScrollView? {
                if let native = view as? NSScrollView { return native }
                return view.subviews.lazy.compactMap { scrollView(in: $0) }.first
            }
            let scroll = try XCTUnwrap(scrollView(in: view))
            let document = try XCTUnwrap(scroll.documentView)
            XCTAssertEqual(document.bounds.height, max(measured, scroll.contentView.bounds.height), accuracy: 1)
            if count == 16 { XCTAssertGreaterThan(measured, cap) }
            if measured > cap + 1 {
                XCTAssertEqual(height, cap, accuracy: 1)
                XCTAssertGreaterThan(document.bounds.height, scroll.contentView.bounds.height,
                                     "Every real row must remain reachable when the panel is capped")
            } else {
                XCTAssertLessThanOrEqual(document.bounds.height, scroll.contentView.bounds.height + 1,
                                         "Uncapped content should not introduce a needless scroll region")
            }

            if count == 1 { inspectNativeFolderActions(in: view, window: window) }
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            XCTAssertGreaterThan(data.count, 1000)
            if let path = ProcessInfo.processInfo.environment["VIDP_DESIGN_QA_DIR"] {
                try data.write(to: URL(fileURLWithPath: path).appendingPathComponent("settings-v2-\(count)-folders.png"))
            }
            print("V2 Settings QA: \(count) folders, \(view.bounds.width) × \(height), cap \(cap)")
        }
    }

    @MainActor
    func testNativeSettingsRefitsAfterFolderChangesInSameWindow() async throws {
        guard let screen = NSScreen.main else { throw XCTSkip("Native sizing requires a display") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryFolderStore(databaseURL: root.appendingPathComponent("Library.sqlite"))
        let scanner = LibraryScanActions(store: store)
        let controller = LibrarySettingsWindow(scanner: scanner, suggestedPlaces: { [] })
        let window = try XCTUnwrap(controller.window)
        let view = try XCTUnwrap(window.contentView)
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.close() }
        func awaitFit(after generation: UUID? = nil, folders: Set<Int64>,
                      entries: Set<LibraryFolderStore.VisibilityEntry.ID> = [], overrides: Set<String> = [],
                      width: CGFloat? = nil, heightMatches: (CGFloat) -> Bool = { _ in true }) async throws {
            // Wait for the actual expected rows, a fresh native measurement
            // of that generation and the live scroll document. A stale old
            // height is never sufficient merely because the viewport fits it.
            let deadline = ContinuousClock.now + .seconds(20)
            while ContinuousClock.now < deadline {
                view.layoutSubtreeIfNeeded()
                let state = controller.visibilityFitState
                let available = window.contentRect(forFrameRect: (window.screen ?? screen).visibleFrame).size.height
                if generation.map({ state.generation != $0 }) ?? true,
                   state.loaded, !state.refreshing, !state.failed, !state.counting,
                   state.folders == folders, state.entries == entries, state.overrides == overrides,
                   state.measuredGeneration == state.generation,
                   let measuredWidth = state.measuredWidth,
                   abs(measuredWidth - view.bounds.width) <= 1,
                   width.map({ abs($0 - view.bounds.width) <= 1 }) ?? true,
                   let natural = controller.measuredNaturalHeight,
                   let document = scrollView(in: view)?.documentView,
                   abs(document.bounds.height - natural) <= 1,
                   heightMatches(natural),
                   abs(view.bounds.height - LibrarySettingsLayout.fittingHeight(content: natural, available: available)) <= 1 {
                    print("Settings settled generation \(state.generation), folders \(state.folders.count), entries \(state.entries.count), overrides \(state.overrides.count), natural \(natural), actual \(view.bounds.height)")
                    return
                }
                try await Task.sleep(for: .milliseconds(40))
            }
            let state = controller.visibilityFitState
            XCTFail("Settings did not settle: generation \(state.generation), measured \(String(describing: state.measuredGeneration)), previous \(String(describing: generation)), loaded \(state.loaded), refreshing \(state.refreshing), counting \(state.counting), failed \(state.failed), folders \(state.folders) expected \(folders), entries \(state.entries) expected \(entries), overrides \(state.overrides) expected \(overrides), natural \(String(describing: controller.measuredNaturalHeight)), viewport \(view.bounds.size), document \(String(describing: scrollView(in: view)?.documentView?.bounds.size))")
            throw CocoaError(.featureUnsupported)
        }
        func assertFits() throws {
            let available = window.contentRect(forFrameRect: (window.screen ?? screen).visibleFrame).size
            let measured = try XCTUnwrap(controller.measuredNaturalHeight)
            XCTAssertEqual(view.bounds.height, LibrarySettingsLayout.fittingHeight(content: measured, available: available.height), accuracy: 1)
            print("Settings fit natural \(measured), actual \(view.bounds.size), frame \(window.frame)")
        }
        func scrollView(in view: NSView) -> NSScrollView? {
            if let native = view as? NSScrollView { return native }
            return view.subviews.lazy.compactMap { scrollView(in: $0) }.first
        }
        try await awaitFit(folders: [])
        try assertFits()
        let emptyHeight = view.bounds.height
        let initialTop = window.frame.maxY

        let folder = root.appendingPathComponent(Array(repeating: "SyntheticLongFolder", count: 6).joined(separator: " "))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (index, name) in ["Hidden Example (2024).mkv", "Ignored Example (2024).mkv", "Other Example (2024).mkv"].enumerated() {
            try Data(repeating: UInt8(index + 1), count: 1_100_000 + index).write(to: folder.appendingPathComponent(name))
        }
        try await store.add(folder)
        _ = try await store.scan()
        let folderIDs = Set(try await store.folders().map(\.id))
        let folderGeneration = controller.visibilityFitState.generation
        scanner.publishLibraryItemChange()
        try await awaitFit(after: folderGeneration, folders: folderIDs) { $0 > emptyHeight }
        try assertFits()
        let oneHeight = view.bounds.height
        XCTAssertGreaterThan(oneHeight, emptyHeight)
        XCTAssertEqual(window.frame.maxY, initialTop, accuracy: 1)
        let indexed = try await store.indexedVideos()
        let hidden = try XCTUnwrap(indexed.first { $0.title.contains("Hidden") })
        let ignored = try XCTUnwrap(indexed.first { $0.title.contains("Ignored") })
        let other = try XCTUnwrap(indexed.first { $0.title.contains("Other") })
        _ = try await store.setLibraryHidden(.video(hidden.id), hidden: true)
        _ = try await store.setUserIgnored(mediaID: ignored.id, ignored: true)
        let override = try await store.markNotMovieOrShow(.video(other.id))
        let overrideID = try XCTUnwrap(override).id
        let entries = try await store.libraryVisibilityEntries()
        XCTAssertEqual(entries.count, 2)
        let visibilityGeneration = controller.visibilityFitState.generation
        scanner.publishLibraryItemChange()
        try await awaitFit(after: visibilityGeneration, folders: folderIDs, entries: Set(entries.map(\.id)), overrides: [overrideID]) { $0 > oneHeight }
        try assertFits()
        let visibilityHeight = view.bounds.height
        XCTAssertGreaterThan(visibilityHeight, oneHeight, "Actual Hidden/Ignored/Other rows grow the same panel")
        let restoreGeneration = controller.visibilityFitState.generation
        for entry in entries { _ = try await scanner.restoreItemVisibility(entry.id) }
        _ = try await scanner.resetItemClassification(overrideID)
        try await awaitFit(after: restoreGeneration, folders: folderIDs) { abs($0 - oneHeight) <= 1 }
        try assertFits()
        XCTAssertEqual(view.bounds.height, oneHeight, accuracy: 1)

        let width = min(530, (window.screen ?? screen).visibleFrame.width)
        window.setContentSize(CGSize(width: width, height: view.bounds.height))
        // Resize alone has to remeasure current rows at the actual width,
        // without needing another scanner or visibility generation.
        try await awaitFit(folders: folderIDs, width: width)
        for index in 0..<16 {
            let folder = root.appendingPathComponent("QA folder \(index)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try await store.add(folder)
        }
        let manyFolderIDs = Set(try await store.folders().map(\.id))
        let manyGeneration = controller.visibilityFitState.generation
        scanner.publishLibraryItemChange()
        try await awaitFit(after: manyGeneration, folders: manyFolderIDs, width: width) { $0 > LibrarySettingsLayout.maximumHeight }
        try assertFits()
        let cap = min(LibrarySettingsLayout.maximumHeight, window.contentRect(forFrameRect: (window.screen ?? screen).visibleFrame).height)
        XCTAssertEqual(view.bounds.height, cap, accuracy: 1)
        XCTAssertEqual(view.bounds.width, width, accuracy: 1)
        XCTAssertGreaterThan(try XCTUnwrap(controller.measuredNaturalHeight), cap)
        let scroll = try XCTUnwrap(scrollView(in: view))
        let document = try XCTUnwrap(scroll.documentView)
        print("Settings capped scroll document \(document.bounds.size), viewport \(scroll.contentView.bounds.size)")
        XCTAssertGreaterThan(document.bounds.height, scroll.contentView.bounds.height)
        let minFrame = controller.windowWillResize(window, to: CGSize(width: 10, height: 10))
        XCTAssertEqual(window.contentRect(forFrameRect: CGRect(origin: .zero, size: minFrame)).size,
                       CGSize(width: LibrarySettingsLayout.minimumWidth, height: LibrarySettingsLayout.minimumHeight))

        // Reopen after actual hidden data changes; no stale tall frame should
        // reach native ordering. Preserve manually resized width.
        window.close()
        let folders = try await store.folders()
        for folder in folders { try await store.remove(folder.id) }
        scanner.publishLibraryItemChange()
        await controller.prepareForPresentation()
        let beforeOrder = window.contentRect(forFrameRect: window.frame).size
        window.orderBack(nil)
        XCTAssertEqual(window.contentRect(forFrameRect: window.frame).size, beforeOrder)
        try await awaitFit(folders: [], width: width)
        try assertFits()
        XCTAssertEqual(view.bounds.width, width, accuracy: 1)
        XCTAssertEqual(view.bounds.height, beforeOrder.height, accuracy: 1)
        XCTAssertLessThan(beforeOrder.height, cap - 40)
        print("Settings reopen pre-order \(beforeOrder), settled \(view.bounds.size)")
    }
}
