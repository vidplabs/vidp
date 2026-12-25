// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import GRDB
@testable import VidpLibrary
import XCTest

final class LibraryPlaybackStoreTests: XCTestCase {
    func testLegacyReconciliationSurvivesReopenAndDoesNotOverwriteNewerProgress() throws {
        let url = try fixtureURL()
        let path = url.deletingLastPathComponent().appendingPathComponent("A: Part 1.mkv").path
        try Data(repeating: 61, count: 1000).write(to: URL(fileURLWithPath: path))
        let plan = LegacyPlaybackSnapshot(defaults: ["pos:" + path: 27.5, "aid:" + path: 2, "sid:" + path: 0,
                                                      "sid:last": 4], fileExists: { _ in true })
        let expected = ["aid:" + path, "pos:" + path, "sid:" + path]
        do {
            let database = try LibraryDatabase(url: url, migrator: LibrarySchema.migrator)
            let store = LibraryPlaybackStore(pool: database.pool)
            XCTAssertEqual(try store.importLegacy(plan).cleanupKeys, expected)
            XCTAssertEqual(try store.position(for: path),
                           .init(position: 27.5, duration: nil, watched: false, audioTrackID: 2, subtitleTrackID: 0))
            try store.savePosition(for: path, position: 100, duration: 1_800)
        }
        let database = try LibraryDatabase(url: url, migrator: LibrarySchema.migrator)
        let store = LibraryPlaybackStore(pool: database.pool)
        XCTAssertEqual(try store.importLegacy(plan).cleanupKeys, expected)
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

    func testBatchedLookupPreservesScannedAndStandalonePathIdentity() throws {
        let database = try LibraryDatabase(url: fixtureURL(), migrator: LibrarySchema.migrator)
        let scanned = "/media/影片/Series/clip.mkv"
        let adjacent = "/media/影片Extra/Series/clip.mkv"
        let unplayed = "/media/影片/unplayed.mkv"
        try database.pool.write { db in
            try db.execute(sql: """
                INSERT INTO library_folder (id, bookmark, last_known_path, display_name, added_at)
                VALUES (1, X'01', '/media/影片///', 'Outer', 1),
                       (2, X'02', '/media/影片/Series', 'Inner', 1),
                       (3, X'03', '/media/影片Extra', 'Adjacent', 1);
                INSERT INTO media_file (id, folder_id, rel_path, added_at)
                VALUES (1, NULL, ?, 1), (9, 1, 'Series/clip.mkv', 1), (4, 2, 'clip.mkv', 1),
                       (5, 3, 'Series/clip.mkv', 1), (2, NULL, ?, 1),
                       (6, 1, 'unplayed.mkv', 1), (7, NULL, '/standalone.mkv', 1);
                INSERT INTO playback_state (media_file_id, position, updated_at)
                VALUES (1, 10, 1), (9, 90, 1), (4, 40, 1), (5, 50, 1), (2, 20, 1), (7, 70, 1);
                """, arguments: [scanned, unplayed])
        }
        let store = LibraryPlaybackStore(pool: database.pool)
        let missing = (0..<400).map { "/absent/\($0).mkv" }
        let states = try store.positions(for: [scanned, adjacent] + missing + [unplayed, "/standalone.mkv", scanned])
        XCTAssertEqual(states.mapValues(\.position), [scanned: 40, adjacent: 50, "/standalone.mkv": 70])
        XCTAssertNil(try store.position(for: unplayed))
        try store.savePosition(for: scanned, position: 120, duration: 900)
        try store.savePosition(for: "/new.mkv", position: 60, duration: 900)
        try database.pool.read { db in
            XCTAssertEqual(try Double.fetchOne(db, sql: "SELECT position FROM playback_state WHERE media_file_id = 4"), 120)
            XCTAssertEqual(try Double.fetchOne(db, sql: "SELECT position FROM playback_state WHERE media_file_id = 1"), 10)
        }
        XCTAssertEqual(try store.position(for: "/new.mkv")?.position, 60)
    }

    func testQueueAfterRestartUsesTheReplacementRatherThanTheOldestPathRecord() throws {
        let database = try fixtureURL()
        let file = database.deletingLastPathComponent().appendingPathComponent("A.mp4")
        try Data(repeating: 0x41, count: 1_100_000).write(to: file)
        do {
            let store = try LibraryPlaybackStore(pool: LibraryDatabase(url: database, migrator: LibrarySchema.migrator).pool)
            let (original, _) = try store.bindPlayback(for: file.path)
            try store.savePosition(for: file.path, position: 42, duration: 600, binding: original)
            try Data(repeating: 0x42, count: 1_100_000).write(to: file, options: .atomic)
            let (replacement, previous) = try store.bindPlayback(for: file.path)
            XCTAssertNil(previous)
            XCTAssertNotEqual(original.id, replacement.id)
            try store.savePosition(for: file.path, position: 82, duration: 600, binding: replacement)
            // A late checkpoint from the older stream cannot change which
            // movie the queue considers to live at this path.
            try store.savePosition(for: file.path, position: 54, duration: 600, binding: original)
        }
        let reopened = try LibraryPlaybackStore(pool: LibraryDatabase(url: database, migrator: LibrarySchema.migrator).pool)
        let filler = (0..<220).map { "/missing/\($0).mp4" }
        let queue = try reopened.positions(for: filler + [file.path])
        XCTAssertEqual(queue[file.path]?.resumePosition, 82)
        try reopened.pool.read { db in
            XCTAssertEqual(try Double.fetchAll(db, sql: "SELECT position FROM playback_state ORDER BY position"), [54, 82])
        }
    }

    func testVerifiedReplacementWithoutAResumeDoesNotFallBackToOldProgress() throws {
        let database = try fixtureURL()
        let file = database.deletingLastPathComponent().appendingPathComponent("Short.mp4")
        try Data(repeating: 0x41, count: 512).write(to: file)
        let store = try LibraryPlaybackStore(pool: LibraryDatabase(url: database, migrator: LibrarySchema.migrator).pool)
        let (original, _) = try store.bindPlayback(for: file.path)
        try store.savePosition(for: file.path, position: 42, duration: 600, binding: original)
        try Data(repeating: 0x42, count: 512).write(to: file, options: .atomic)
        _ = try store.bindPlayback(for: file.path)
        XCTAssertNil(try store.positions(for: [file.path])[file.path])
        try store.pool.read { db in
            XCTAssertEqual(try Double.fetchAll(db, sql: "SELECT position FROM playback_state"), [42])
        }
    }

    func testFailedImportRollsBackRowsAndLeavesObsoleteReceipt() throws {
        let database = try LibraryDatabase(url: fixtureURL(), migrator: LibrarySchema.migrator)
        try database.pool.write { db in
            try db.execute(sql: """
                INSERT INTO settings_kv VALUES ('legacy-playback-import-v1', '[]');
                CREATE TRIGGER test_reject_import BEFORE INSERT ON playback_state
                BEGIN SELECT RAISE(ABORT, 'test import failure'); END
                """)
        }
        let store = LibraryPlaybackStore(pool: database.pool)
        let path = database.pool.path.replacingOccurrences(of: "Library.sqlite", with: "test.mkv")
        try Data(repeating: 61, count: 1000).write(to: URL(fileURLWithPath: path))
        let plan = LegacyPlaybackSnapshot(defaults: ["pos:" + path: 42], fileExists: { _ in true })
        XCTAssertThrowsError(try store.importLegacy(plan))
        XCTAssertNil(try store.position(for: path))
        try database.pool.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM media_file"), 0)
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT value FROM settings_kv WHERE key = 'legacy-playback-import-v1'"), "[]")
        }
    }

    private func fixtureURL() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root.appendingPathComponent("Library.sqlite")
    }
}
