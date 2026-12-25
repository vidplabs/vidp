// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import XCTest
import VidpLibrary
@testable import Vidp

final class LibraryHiddenSettingsTests: XCTestCase {
    @MainActor
    func testRestoreAndResetPublishSharedRevisionWithoutRescanOrDeletingFiles() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("QA Videos")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = ["Hidden Example (2024).mkv", "Ignored Example (2024).mkv", "Other Example (2024).mkv"]
        for (index, name) in files.enumerated() {
            try Data(repeating: UInt8(index + 1), count: 1_100_000 + index).write(to: folder.appendingPathComponent(name))
        }
        let store = LibraryFolderStore(databaseURL: root.appendingPathComponent("Library.sqlite"))
        try await store.add(folder)
        _ = try await store.scan()
        let initial = try await store.indexedVideos()
        XCTAssertEqual(initial.count, 3)
        let hidden = try XCTUnwrap(initial.first { $0.relativePath == files[0] })
        let ignored = try XCTUnwrap(initial.first { $0.relativePath == files[1] })
        let other = try XCTUnwrap(initial.first { $0.relativePath == files[2] })

        let didHide = try await store.setLibraryHidden(.video(hidden.id), hidden: true)
        let didIgnore = try await store.setUserIgnored(mediaID: ignored.id, ignored: true)
        let override = try await store.markNotMovieOrShow(.video(other.id))
        XCTAssertTrue(didHide)
        XCTAssertTrue(didIgnore)
        let classification = try XCTUnwrap(override)
        let entries = try await store.libraryVisibilityEntries()
        XCTAssertEqual(entries.count, 2)
        let hiddenEntry = try XCTUnwrap(entries.first { entry in
            if case .item = entry.id { return true }
            return false
        })
        let ignoredEntry = try XCTUnwrap(entries.first { $0.id == .file(ignored.id) })
        XCTAssertEqual(ignoredEntry.filename, files[1])
        XCTAssertEqual(ignoredEntry.folderName, "QA Videos")

        let scanner = LibraryScanActions(store: store)
        XCTAssertEqual(scanner.revision, 0)
        let restoredHidden = try await scanner.restoreItemVisibility(hiddenEntry.id)
        XCTAssertTrue(restoredHidden)
        XCTAssertEqual(scanner.revision, 1)
        XCTAssertFalse(scanner.isScanning)
        let repeatedRestore = try await scanner.restoreItemVisibility(hiddenEntry.id)
        XCTAssertFalse(repeatedRestore)
        XCTAssertEqual(scanner.revision, 1, "No committed change must not publish a refresh")

        let restoredIgnored = try await scanner.restoreItemVisibility(ignoredEntry.id)
        XCTAssertTrue(restoredIgnored)
        XCTAssertEqual(scanner.revision, 2)
        let resetCount = try await scanner.resetItemClassification(classification.id)
        XCTAssertEqual(resetCount, 1)
        XCTAssertEqual(scanner.revision, 3)
        let repeatedReset = try await scanner.resetItemClassification(classification.id)
        XCTAssertEqual(repeatedReset, 0)
        XCTAssertEqual(scanner.revision, 3)
        XCTAssertFalse(scanner.isScanning)

        let remainingVisibility = try await store.libraryVisibilityEntries()
        let remainingOverrides = try await store.classificationOverrides()
        XCTAssertTrue(remainingVisibility.isEmpty)
        XCTAssertTrue(remainingOverrides.isEmpty)
        let restored = try await store.indexedVideos()
        XCTAssertEqual(Set(restored.map(\.relativePath)), Set(files))
        XCTAssertTrue(files.allSatisfy { FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path) })
    }
}
