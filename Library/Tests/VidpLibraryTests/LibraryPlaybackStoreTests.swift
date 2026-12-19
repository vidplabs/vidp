// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import GRDB
@testable import VidpLibrary
import XCTest

final class LibraryPlaybackStoreTests: XCTestCase {
    func testImportReceiptSurvivesReopenAndDoesNotOverwriteNewerProgress() throws {
        let url = try fixtureURL()
        let path = "/media/A: Part 1.mkv"
        let plan = LegacyPlaybackSnapshot(defaults: ["pos:" + path: 27.5, "aid:" + path: 2, "sid:" + path: 0,
                                                      "sid:last": 4], fileExists: { _ in true })
        let expected = ["aid:" + path, "pos:" + path, "sid:" + path]
        do {
            let database = try LibraryDatabase(url: url, migrator: LibrarySchema.migrator)
            let store = LibraryPlaybackStore(pool: database.pool)
            XCTAssertEqual(try store.importLegacy(plan), expected)
            XCTAssertEqual(try store.position(for: path),
                           .init(position: 27.5, duration: nil, watched: false, audioTrackID: 2, subtitleTrackID: 0))
            try store.savePosition(for: path, position: 100, duration: 1_800)
        }
        let database = try LibraryDatabase(url: url, migrator: LibrarySchema.migrator)
        let store = LibraryPlaybackStore(pool: database.pool)
        XCTAssertEqual(try store.importLegacy(plan), expected)
        XCTAssertEqual(try store.position(for: path),
                       .init(position: 100, duration: 1_800, watched: false, audioTrackID: 2, subtitleTrackID: 0))
        try database.pool.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM media_file"), 1)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM playback_state"), 1)
        }
    }

    func testExistingScannedFileIsReusedAndWatchedThresholdResetsResume() throws {
        let database = try LibraryDatabase(url: fixtureURL(), migrator: LibrarySchema.migrator)
        try database.pool.write { db in
            try db.execute(sql: """
                INSERT INTO library_folder (id, bookmark, last_known_path, display_name, added_at)
                VALUES (1, X'01', '/media/', 'Fixture', 1);
                INSERT INTO media_file (id, folder_id, rel_path, added_at) VALUES (2, 1, 'clip.mkv', 1);
                """)
        }
        let path = "/media/clip.mkv"
        let store = LibraryPlaybackStore(pool: database.pool)
        try store.savePosition(for: path, position: 820, duration: 1_000)
        XCTAssertEqual(try store.position(for: path)?.resumePosition, 820)
        try store.savePosition(for: path, position: 821, duration: 1_000)
        XCTAssertEqual(try store.position(for: path)?.watched, true)
        XCTAssertEqual(try store.position(for: path)?.resumePosition, 0)
        try store.savePosition(for: path, position: 1_800, duration: 2_000)
        XCTAssertEqual(try store.position(for: path)?.watched, true)
        try database.pool.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM media_file"), 1)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT media_file_id FROM playback_state"), 2)
        }
    }

    func testFailedImportRollsBackRowsAndCleanupReceipt() throws {
        let database = try LibraryDatabase(url: fixtureURL(), migrator: LibrarySchema.migrator)
        try database.pool.write { db in
            try db.execute(sql: """
                CREATE TRIGGER test_reject_receipt BEFORE INSERT ON settings_kv
                BEGIN SELECT RAISE(ABORT, 'test receipt failure'); END
                """)
        }
        let store = LibraryPlaybackStore(pool: database.pool)
        let plan = LegacyPlaybackSnapshot(defaults: ["pos:/media/test.mkv": 42], fileExists: { _ in true })
        XCTAssertThrowsError(try store.importLegacy(plan))
        XCTAssertNil(try store.position(for: "/media/test.mkv"))
        try database.pool.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM media_file"), 0)
        }
    }

    private func fixtureURL() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root.appendingPathComponent("Library.sqlite")
    }
}
