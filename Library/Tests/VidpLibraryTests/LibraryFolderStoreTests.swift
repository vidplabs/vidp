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

    func testRemoveDropsLibraryItemsButPreservesStandaloneHistory() async throws {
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
            try db.execute(sql: """
                INSERT INTO playback_state (media_file_id, position, aid, updated_at)
                VALUES (1, 42, 3, 10), (3, 60, 4, 20), (4, 30, 2, 5)
                """)
        }
        try await store.remove(id)
        let remaining = try await store.folders()
        XCTAssertTrue(remaining.isEmpty)
        try await pool.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM item"), 0)
            XCTAssertEqual(try String.fetchAll(db, sql: "SELECT rel_path FROM media_file ORDER BY id"), [clip.path, duplicate.path])
            XCTAssertEqual(try Int.fetchAll(db, sql: "SELECT position FROM playback_state ORDER BY media_file_id"), [42, 60])
            XCTAssertEqual(try Int.fetchAll(db, sql: "SELECT aid FROM playback_state ORDER BY media_file_id"), [3, 4])
        }
    }
}
