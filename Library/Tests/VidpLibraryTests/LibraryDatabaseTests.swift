// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import GRDB
@testable import VidpLibrary
import XCTest

final class LibraryDatabaseTests: XCTestCase {
    func testOpensDiskDatabaseInWALAndPreservesDataAcrossReopen() throws {
        let root = try fixtureDirectory()
        let url = root.appendingPathComponent("Nested/Library.sqlite")
        var migrator = DatabaseMigrator()
        migrator.registerMigration("fixture") { db in
            try db.execute(sql: "CREATE TABLE fixture (value TEXT NOT NULL)")
        }
        do {
            let database = try LibraryDatabase(url: url, migrator: migrator)
            let mode = try database.pool.read { try String.fetchOne($0, sql: "PRAGMA journal_mode") }
            XCTAssertEqual(mode, "wal")
            try database.pool.write { try $0.execute(sql: "INSERT INTO fixture VALUES ('saved')") }
        }
        let reopened = try LibraryDatabase(url: url, migrator: migrator)
        let values = try reopened.pool.read { try String.fetchAll($0, sql: "SELECT value FROM fixture") }
        XCTAssertEqual(values, ["saved"])
    }

    func testDefaultDatabaseLocationUsesVidpApplicationSupport() throws {
        let url = try LibraryDatabase.defaultURL()
        XCTAssertEqual(url.pathComponents.suffix(3), ["Application Support", "Vidp", "Library.sqlite"])
    }

    func testServiceUsesInjectedDatabaseLocation() async throws {
        let url = try fixtureDirectory().appendingPathComponent("Library.sqlite")
        let service = try LibraryService(databaseURL: url, migrator: DatabaseMigrator())
        let location = await service.databaseURL
        XCTAssertEqual(location, url)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    }

    func testInvalidDatabaseIsNotReplacedOrDeletedOnOpen() throws {
        let url = try fixtureDirectory().appendingPathComponent("Library.sqlite")
        let fixture = Data("not a SQLite file".utf8)
        try fixture.write(to: url)
        XCTAssertThrowsError(try LibraryDatabase(url: url, migrator: DatabaseMigrator()))
        XCTAssertEqual(try Data(contentsOf: url), fixture)
    }

    private func fixtureDirectory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root
    }
}

extension LibraryDatabaseTests {
    func testMigrationFromExistingFixtureCreatesAllTablesAndIsIdempotent() throws {
        let url = try fixtureDirectory().appendingPathComponent("Library.sqlite")
        do {
            let fixture = try DatabaseQueue(path: url.path)
            try fixture.write {
                try $0.execute(sql: "CREATE TABLE fixture (value TEXT); INSERT INTO fixture VALUES ('keep')")
            }
        }
        let names = ["library_folder", "media_file", "show", "season", "item", "credit",
                     "playback_state", "artwork", "search_fts", "settings_kv",
                     "permanent_removal_path_epoch", "permanent_removal_revoked_binding"]
        for _ in 0..<2 {
            let opened = try LibraryDatabase(url: url, migrator: LibrarySchema.migrator)
            try opened.pool.read { db in
                for name in names { XCTAssertTrue(try db.tableExists(name), name) }
                XCTAssertEqual(try String.fetchOne(db, sql: "SELECT value FROM fixture"), "keep")
                XCTAssertEqual(try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations"), ["library-v1", "library-v2-scan-identity", "library-v3-playback-field-clocks", "library-v4-detached-playback", "library-v5-observed-playback-paths", "library-v6-observation-revision", "library-v7-playback-bindings", "library-v8-local-grouping", "library-v9-finder-date-added", "library-v10-continue-watching-dismissal", "library-v11-user-ignored", "library-v12-permanent-removal-barriers", "library-v13-repair-auto-delete-series-bindings", "library-v14-local-auto-delete-and-scan-cleanup", "library-v15-detached-file-volume-identity", "library-v16-playback-observation-volume", "library-v17-trash-undo-recovery", "library-v18-expire-empty-series-rules"])
            }
        }
    }

    func testV2PreservesV1MediaAndPlaybackDuringMigration() throws {
        let url = try fixtureDirectory().appendingPathComponent("Library.sqlite")
        let v1 = try DatabaseQueue(path: url.path)
        try LibrarySchema.migrator.migrate(v1, upTo: "library-v1")
        try v1.write { db in
            try db.execute(sql: """
                INSERT INTO media_file(id, rel_path, added_at) VALUES (7, '/film.mp4', 1);
                INSERT INTO playback_state(media_file_id, position, updated_at) VALUES (7, 42, 1);
                """)
        }
        let migrated = try LibraryDatabase(url: url, migrator: LibrarySchema.migrator)
        try migrated.pool.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT scan_provisional FROM media_file WHERE id = 7"), 0)
            XCTAssertEqual(try Double.fetchOne(db, sql: "SELECT position FROM playback_state WHERE media_file_id = 7"), 42)
        }
    }

    func testV12PreservesV11FilePlaybackVisibilityAndLegacyReceipt() throws {
        let url = try fixtureDirectory().appendingPathComponent("Library.sqlite")
        let v11 = try DatabaseQueue(path: url.path)
        try LibrarySchema.migrator.migrate(v11, upTo: "library-v11-user-ignored")
        try v11.write { db in
            try db.execute(sql: """
                INSERT INTO library_folder (id, bookmark, last_known_path, display_name, added_at) VALUES (1,X'01','/fixture','Fixture',1);
                INSERT INTO item (id,kind,title,user_hidden) VALUES (1,'movie','Fixture',1);
                INSERT INTO media_file (id,folder_id,rel_path,item_id,added_at,duration,user_ignored) VALUES (7,1,'film.mp4',1,1,1000,1);
                INSERT INTO playback_state (media_file_id,position,duration,watched,aid,sid,updated_at) VALUES (7,950,1000,1,2,0,1);
                INSERT INTO settings_kv (key,value) VALUES ('legacy-playback-import-v1','["pos:/fixture/film.mp4"]');
                """)
        }
        for _ in 0..<2 {
            let opened = try LibraryDatabase(url: url, migrator: LibrarySchema.migrator)
            try opened.pool.read { db in
                let row = try XCTUnwrap(Row.fetchOne(db, sql: "SELECT m.id, m.user_ignored, m.duration, p.position,p.watched,p.aid,p.sid,i.user_hidden FROM media_file m JOIN playback_state p ON p.media_file_id=m.id JOIN item i ON i.id=m.item_id WHERE m.id=7"))
                XCTAssertEqual(row["id"] as Int, 7); XCTAssertTrue(row["user_ignored"] as Bool)
                XCTAssertEqual(row["duration"] as Double, 1000); XCTAssertEqual(row["position"] as Double, 950)
                XCTAssertTrue(row["watched"] as Bool); XCTAssertEqual(row["aid"] as Int, 2); XCTAssertEqual(row["sid"] as Int, 0)
                XCTAssertTrue(row["user_hidden"] as Bool)
                XCTAssertTrue(try db.tableExists("permanent_removal_path_epoch"))
                XCTAssertTrue(try db.tableExists("permanent_removal_revoked_binding"))
                XCTAssertEqual(try String.fetchOne(db, sql: "SELECT value FROM settings_kv WHERE key='legacy-playback-import-v1'"), "[\"pos:/fixture/film.mp4\"]")
            }
        }
    }

    func testSearchRebuildIndexesJoinedFieldsAndFindsOneItemForTwoVersions() throws {
        let url = try fixtureDirectory().appendingPathComponent("Library.sqlite")
        let opened = try LibraryDatabase(url: url, migrator: LibrarySchema.migrator)
        try opened.pool.write { db in
            try db.execute(sql: """
                INSERT INTO library_folder (id, bookmark, last_known_path, display_name, added_at)
                    VALUES (1, X'01', '/fixture', 'Fixture', 1);
                INSERT INTO show (id, title) VALUES (1, 'Aster');
                INSERT INTO item (id, kind, show_id, title) VALUES (1, 'episode', 1, 'Prelude');
                INSERT INTO credit (owner_type, owner_id, name, role) VALUES ('show', 1, 'Juno', 'cast');
                INSERT INTO media_file (folder_id, rel_path, added_at, item_id)
                    VALUES (1, 'Origami-4K.mkv', 1, 1), (1, 'Origami-1080p.mp4', 1, 1);
                """)
            try LibrarySchema.rebuildSearchIndex(in: db)
        }
        try opened.pool.read { db in
            for word in ["Aster", "Juno", "Origami", "Prelude"] {
                XCTAssertEqual(try Int.fetchAll(db, sql: "SELECT rowid FROM search_fts WHERE search_fts MATCH ?",
                                               arguments: [word]), [1])
            }
        }
    }

    func testRecoveryPreservesDamagedBytesAndRestoresFolderSnapshot() async throws {
        let url = try fixtureDirectory().appendingPathComponent("Library.sqlite")
        let corrupt = Data("not SQLite".utf8)
        try corrupt.write(to: url)
        let service = try LibraryService(rebuildingCorruptDatabaseAt: url) { db in
            try db.execute(sql: """
                INSERT INTO library_folder (bookmark, last_known_path, display_name, added_at)
                VALUES (X'01', '/fixture', 'Restored folder', 1)
                """)
        }
        let archived = await service.quarantinedDatabaseURL
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(archived)), corrupt)
        let reader = try DatabaseQueue(path: url.path)
        try await reader.read { db in
            XCTAssertEqual(try String.fetchAll(db, sql: "SELECT display_name FROM library_folder"), ["Restored folder"])
        }
    }

    func testFailedFolderRestoreDoesNotMoveOriginal() throws {
        enum Failure: Error { case fixture }
        let url = try fixtureDirectory().appendingPathComponent("Library.sqlite")
        let corrupt = Data("not SQLite".utf8)
        try corrupt.write(to: url)
        XCTAssertThrowsError(try LibraryService(rebuildingCorruptDatabaseAt: url) { _ in throw Failure.fixture }) {
            XCTAssertTrue($0 is Failure)
        }
        XCTAssertEqual(try Data(contentsOf: url), corrupt)
    }
}

extension LibraryDatabaseTests {
    func testFailedReplacementInstallCanRecoverOnNextStartup() async throws {
        enum Failure: Error { case install }
        let directory = try fixtureDirectory()
        let url = directory.appendingPathComponent("Library.sqlite")
        let corrupt = Data("not SQLite".utf8)
        try corrupt.write(to: url)
        var attemptedInstall = false
        XCTAssertThrowsError(try LibraryService(rebuildingCorruptDatabaseAt: url, installReplacement: { _, target in
            XCTAssertEqual(target, url)
            attemptedInstall = true
            throw Failure.install
        }) { _ in }) { XCTAssertTrue($0 is Failure) }
        XCTAssertTrue(attemptedInstall)
        XCTAssertEqual(try? Data(contentsOf: url), corrupt)

        var restoreCalled = false
        let retry = try LibraryService(rebuildingCorruptDatabaseAt: url) { db in
            restoreCalled = true
            try db.execute(sql: """
                INSERT INTO library_folder (bookmark, last_known_path, display_name, added_at)
                VALUES (X'01', '/fixture', 'Recovered folder', 1)
                """)
        }
        XCTAssertTrue(restoreCalled)
        let archive = await retry.quarantinedDatabaseURL
        XCTAssertNotNil(archive)
        let reopened = try DatabaseQueue(path: url.path)
        let folders = try await reopened.read { try String.fetchAll($0, sql: "SELECT display_name FROM library_folder") }
        XCTAssertEqual(folders, ["Recovered folder"])
    }
}

extension LibraryDatabaseTests {
    func testInterruptedQuarantineRestoresOriginalAndSidecarBeforeOpening() throws {
        let directory = try fixtureDirectory()
        let url = directory.appendingPathComponent("Library.sqlite")
        let wal = URL(fileURLWithPath: url.path + "-wal")
        let corrupt = Data("not SQLite".utf8)
        let savedWAL = Data("fixture journal".utf8)
        try corrupt.write(to: url)
        try savedWAL.write(to: wal)

        let archive = try LibraryDatabase.quarantine(at: url)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: wal.path))

        XCTAssertNil(try LibraryDatabase.resolvePendingRecovery(at: url))
        XCTAssertEqual(try Data(contentsOf: url), corrupt)
        XCTAssertEqual(try Data(contentsOf: wal), savedWAL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: archive.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.appendingPathExtension("recovery").path))
    }
}
