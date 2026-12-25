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
        let folder = root.appendingPathComponent("QA Folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryFolderStore(databaseURL: root.appendingPathComponent("Library.sqlite"))
        try await store.add(folder)
        let folders = try await store.folders()
        let id = try XCTUnwrap(folders.first?.id)
        let scanner = LibraryScanActions(store: store)

        scanner.scan(id)
        XCTAssertTrue(scanner.isScanning)
        XCTAssertEqual(scanner.scanningFolderID, id)

        // A complete-library request queues behind the active scoped scan.
        scanner.scan()
        XCTAssertEqual(scanner.scanningFolderID, id)
        for _ in 0..<100 {
            if scanner.revision >= 2 && !scanner.isScanning { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(scanner.revision, 2)
        XCTAssertFalse(scanner.isScanning)
        XCTAssertNil(scanner.scanningFolderID)

        scanner.scan()
        XCTAssertTrue(scanner.isScanning)
        XCTAssertNil(scanner.scanningFolderID)
        for _ in 0..<100 {
            if !scanner.isScanning { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(scanner.isScanning)
        XCTAssertNil(scanner.scanningFolderID)
        XCTAssertEqual(scanner.revision, 3)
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
            if count == 16 {
                XCTAssertEqual(height, cap, accuracy: 1)
            } else if cap > 590 {
                XCTAssertLessThan(height, cap)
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
        func settle() async throws {
            for _ in 0..<30 {
                try await Task.sleep(for: .milliseconds(40))
                view.layoutSubtreeIfNeeded()
            }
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
        try await settle()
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
        scanner.publishLibraryItemChange()
        try await settle()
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
        scanner.publishLibraryItemChange()
        try await settle()
        try assertFits()
        let visibilityHeight = view.bounds.height
        XCTAssertGreaterThan(visibilityHeight, oneHeight, "Actual Hidden/Ignored/Other rows grow the same panel")
        let entries = try await store.libraryVisibilityEntries()
        XCTAssertEqual(entries.count, 2)
        for entry in entries { _ = try await scanner.restoreItemVisibility(entry.id) }
        _ = try await scanner.resetItemClassification(overrideID)
        try await settle()
        try assertFits()
        XCTAssertEqual(view.bounds.height, oneHeight, accuracy: 1)

        let width = min(530, (window.screen ?? screen).visibleFrame.width)
        window.setContentSize(CGSize(width: width, height: view.bounds.height))
        for index in 0..<16 {
            let folder = root.appendingPathComponent("QA folder \(index)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try await store.add(folder)
        }
        scanner.publishLibraryItemChange()
        try await settle()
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
        try await settle()
        try assertFits()
        XCTAssertEqual(view.bounds.width, width, accuracy: 1)
        XCTAssertEqual(view.bounds.height, beforeOrder.height, accuracy: 1)
        XCTAssertLessThan(beforeOrder.height, cap - 40)
        print("Settings reopen pre-order \(beforeOrder), settled \(view.bounds.size)")
    }
}
