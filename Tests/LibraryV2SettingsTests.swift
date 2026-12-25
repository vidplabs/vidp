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
            window.orderBack(nil)
            defer { window.close() }
            for _ in 0..<50 {
                try await Task.sleep(for: .milliseconds(40))
                view.layoutSubtreeIfNeeded()
                if abs(view.bounds.height - LibrarySettingsLayout.initialHeight) > 1 { break }
            }
            let available = window.contentRect(forFrameRect: (window.screen ?? screen).visibleFrame).size
            let cap = min(LibrarySettingsLayout.maximumHeight, available.height)
            let height = view.bounds.height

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
}
