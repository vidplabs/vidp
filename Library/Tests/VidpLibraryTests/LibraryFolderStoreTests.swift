// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import GRDB
import XCTest
@testable import VidpLibrary

final class LibraryFolderStoreTests: XCTestCase {
    private func fixture() throws -> (URL, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let folder = root.appendingPathComponent("Movies", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return (root, folder)
    }

    func testIndexedFolderInventoryAndScanBytesMatchVisibleFiles() async throws {
        let (root, folder) = try fixture()
        let nested = folder.appendingPathComponent("Subfolder")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let first = folder.appendingPathComponent("QA Alpha (2024).mkv")
        let second = nested.appendingPathComponent("QA Beta (2024).mkv")
        try Data(repeating: 0x31, count: 1_100_001).write(to: first)
        try Data(repeating: 0x32, count: 2_200_002).write(to: second)
        try Data(repeating: 0x33, count: 500).write(to: folder.appendingPathComponent("notes.txt"))
        let store = LibraryFolderStore(databaseURL: root.appendingPathComponent("db.sqlite"))
        try await store.add(folder); try await store.add(nested)
        let report = try await store.scan()
        XCTAssertEqual(report.indexedFiles, 2)
        XCTAssertEqual(report.indexedBytes, 3_300_003, "Overlapping roots are counted once in scan summary")
        let videos = try await store.indexedVideos()
        let inventory = try await store.folderVideoInventories()
        for (folderID, rows) in Dictionary(grouping: videos, by: \.folderID) {
            XCTAssertEqual(inventory[folderID], .init(sizes: rows.map(\.fileSize)))
        }
        try FileManager.default.removeItem(at: first)
        let rescanned = try await store.scan()
        XCTAssertEqual(rescanned.indexedFiles, 1)
        XCTAssertEqual(rescanned.indexedBytes, 2_200_002)
        let after = try await store.indexedVideos()
        let sizes = try await store.folderVideoInventories()
        for (folderID, rows) in Dictionary(grouping: after, by: \.folderID) {
            XCTAssertEqual(sizes[folderID], .init(sizes: rows.map(\.fileSize)))
        }
        XCTAssertEqual(LibraryFolderStore.VideoInventory(sizes: []).totalBytes, 0)
        XCTAssertNil(LibraryFolderStore.VideoInventory(sizes: [nil, 100]).totalBytes)
        XCTAssertNil(LibraryFolderStore.VideoInventory(sizes: [Int64.max, 1]).totalBytes)
    }

    func testFolderPersistsAcrossRenameAndKeepsHintWithoutDuplicate() async throws {
        let (root, folder) = try fixture()
        let database = root.appendingPathComponent("db.sqlite")
        let store = LibraryFolderStore(databaseURL: database)
        try await store.add(folder)
        let initial = try await store.folders()
        let original = try XCTUnwrap(initial.first)
        try await store.setHint(.movies, for: original.id)
        let renamed = root.appendingPathComponent("Renamed", isDirectory: true)
        try FileManager.default.moveItem(at: folder, to: renamed)
        let reopened = LibraryFolderStore(databaseURL: database)
        let restored = try await reopened.folders()
        XCTAssertEqual(restored.first?.path, renamed.path)
        XCTAssertEqual(restored.first?.hint, .movies)
        XCTAssertEqual(restored.first?.isAvailable, true)
        try await reopened.add(renamed)
        let final = try await reopened.folders()
        XCTAssertEqual(final.map(\.id), [original.id])
        XCTAssertEqual(final.first?.hint, .movies)
    }

    func testCountOnlyVideosInsideTheAddedFolder() async throws {
        let (root, folder) = try fixture()
        for name in ["one.MP4", "two.mkv", "notes.txt", ".hidden.mp4"] {
            try Data().write(to: folder.appendingPathComponent(name))
        }
        try Data().write(to: root.appendingPathComponent("outside.mov"))
        let store = LibraryFolderStore(databaseURL: root.appendingPathComponent("db.sqlite"))
        try await store.add(folder)
        let folders = try await store.folders()
        let id = try XCTUnwrap(folders.first?.id)
        let count = try await store.videoCount(for: id)
        XCTAssertEqual(count, 2)
    }

    func testConflictingVolumeCannotReplaceGrantOrSupplyCount() async throws {
        let (root, folder) = try fixture()
        let database = root.appendingPathComponent("db.sqlite")
        let original = LibraryFolderStore(databaseURL: database, volumeUUID: { _ in "drive-A" })
        try await original.add(folder)
        let initial = try await original.folders()
        let first = try XCTUnwrap(initial.first)
        try await original.setHint(.movies, for: first.id)
        let replacement = LibraryFolderStore(databaseURL: database, volumeUUID: { _ in "drive-B" })
        let offline = try await replacement.folders()
        XCTAssertEqual(offline.first?.isAvailable, false)
        do {
            try await replacement.add(folder)
            XCTFail("A different volume must not take over the existing path.")
        } catch LibraryFolderStore.FolderError.volumePathConflict {}
        do {
            _ = try await replacement.videoCount(for: first.id)
            XCTFail("A different volume must not be counted under the original folder.")
        } catch LibraryFolderStore.FolderError.volumePathConflict {}

        let distinct = root.appendingPathComponent("Other mount", isDirectory: true)
        try FileManager.default.createDirectory(at: distinct, withIntermediateDirectories: false)
        try await replacement.add(distinct)
        let after = try await original.folders()
        XCTAssertEqual(after.first?.id, first.id)
        XCTAssertEqual(after.first?.hint, .movies)
        XCTAssertEqual(after.first?.isAvailable, true)
        XCTAssertEqual(after.count, 2)
    }

    func testRescanReturnsNewCountAfterFilesChange() async throws {
        let (root, folder) = try fixture()
        let store = LibraryFolderStore(databaseURL: root.appendingPathComponent("db.sqlite"))
        try await store.add(folder)
        let folders = try await store.folders()
        let id = try XCTUnwrap(folders.first?.id)
        let before = try await store.videoCount(for: id)
        XCTAssertEqual(before, 0)
        try Data().write(to: folder.appendingPathComponent("New.mp4"))
        let after = try await store.videoCount(for: id)
        XCTAssertEqual(after, 1)
    }

    func testRemoveHidesLibraryItemsButPreservesStandaloneHistoryAndIdentity() async throws {
        let (root, folder) = try fixture()
        let url = root.appendingPathComponent("db.sqlite")
        let store = LibraryFolderStore(databaseURL: url)
        try await store.add(folder)
        let folders = try await store.folders()
        let id = try XCTUnwrap(folders.first?.id)
        let pool = try LibraryDatabase(url: url, migrator: LibrarySchema.migrator).pool
        let clip = folder.appendingPathComponent("clip.mp4")
        let duplicate = folder.appendingPathComponent("duplicate.mp4")
        try await pool.write { db in
            try db.execute(sql: "INSERT INTO item (id, kind, title, sort_title) VALUES (1,'movie','Clip','Clip'),(2,'movie','Empty','Empty')")
            try db.execute(sql: """
                INSERT INTO media_file (id, folder_id, rel_path, added_at, item_id) VALUES
                  (1, ?, 'clip.mp4', 0, 1), (2, ?, 'empty.mp4', 0, 2),
                  (3, ?, 'duplicate.mp4', 0, 1), (4, NULL, ?, 0, NULL)
                """, arguments: [id, id, id, duplicate.path])
            try db.execute(sql: "UPDATE media_file SET fingerprint = X'22' WHERE id IN (3,4)")
            try db.execute(sql: """
                INSERT INTO playback_state (media_file_id, position, aid, updated_at)
                VALUES (1, 42, 3, 10), (3, 60, 4, 20), (4, 30, 2, 5)
                """)
        }
        try await store.remove(id)
        let remaining = try await store.folders()
        XCTAssertTrue(remaining.isEmpty)
        let visible = try await store.indexedVideos()
        XCTAssertTrue(visible.isEmpty)
        try await pool.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM item"), 1)
            XCTAssertEqual(try Int.fetchAll(db, sql: "SELECT id FROM media_file ORDER BY id"), [1, 3])
            XCTAssertEqual(try Int.fetchAll(db, sql: "SELECT item_id FROM media_file ORDER BY id"), [1, 1])
            XCTAssertEqual(try String.fetchAll(db, sql: "SELECT rel_path FROM media_file ORDER BY id"), [clip.path, duplicate.path])
            XCTAssertEqual(try Int.fetchAll(db, sql: "SELECT position FROM playback_state ORDER BY media_file_id"), [42, 60])
            XCTAssertEqual(try Int.fetchAll(db, sql: "SELECT aid FROM playback_state ORDER BY media_file_id"), [3, 4])
        }
    }
}
