// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import GRDB
@testable import VidpLibrary
import XCTest

final class LibraryPlaybackSessionTests: XCTestCase {
    func testMigratesDefaultsAndRestoresNewCheckpointAcrossSessions() throws {
        let (url, path, defaults) = try fixture()
        defaults.set(90.0, forKey: "pos:" + path)
        defaults.set(2, forKey: "aid:" + path)
        defaults.set(0, forKey: "sid:" + path)
        defaults.set(3, forKey: "aid:last")
        defaults.set(4, forKey: "sid:last")
        let session = LibraryPlaybackSession(defaults: defaults, databaseURL: url)
        session.prepare()
        let migrated = expectation(description: "migration completes before lookup")
        session.load(paths: [path]) { states in
            XCTAssertEqual(states?[path]?.resumePosition, 90)
            XCTAssertEqual(states?[path]?.audioTrackID, 2)
            XCTAssertEqual(states?[path]?.subtitleTrackID, 0)
            for prefix in ["pos:", "aid:", "sid:"] { XCTAssertNil(defaults.object(forKey: prefix + path)) }
            XCTAssertEqual(defaults.integer(forKey: "aid:last"), 3)
            XCTAssertEqual(defaults.integer(forKey: "sid:last"), 4)
            migrated.fulfill()
        }
        wait(for: [migrated], timeout: 5)

        session.saveTrack(path: path, track: .audio, id: 5)
        session.savePosition(path: path, position: 190, duration: 2_000)
        let flushed = expectation(description: "quit flush follows pending writes")
        session.flush { flushed.fulfill() }
        wait(for: [flushed], timeout: 5)

        let reopened = LibraryPlaybackSession(defaults: defaults, databaseURL: url)
        let loaded = expectation(description: "checkpoint resumes after reopen")
        reopened.load(paths: [path]) { states in
            XCTAssertEqual(states?[path]?.resumePosition, 190)
            XCTAssertEqual(states?[path]?.audioTrackID, 5)
            XCTAssertEqual(states?[path]?.subtitleTrackID, 0)
            loaded.fulfill()
        }
        wait(for: [loaded], timeout: 5)
    }

    func testBatchLoadUsesLatestObservedVolumeForIdenticalStandaloneMovies() async throws {
        try await assertBatchLoadUsesObservedVolume(registeredOriginal: false)
    }

    func testBatchLoadDoesNotPreferIndexedMovieOnAnotherVolume() async throws {
        try await assertBatchLoadUsesObservedVolume(registeredOriginal: true)
    }

    private func assertBatchLoadUsesObservedVolume(registeredOriginal: Bool) async throws {
        let (db, path, defaults) = try fixture()
        let pool = try LibraryDatabase(url: db, migrator: LibrarySchema.migrator).pool
        let a = LibraryPlaybackStore(pool: pool, volumeUUID: { _ in "fixture-volume-A" })
        let b = LibraryPlaybackStore(pool: pool, volumeUUID: { _ in "fixture-volume-B" })
        let (original, _) = try a.bindPlayback(for: path)
        try a.savePosition(for: path, position: 950, duration: 1000, binding: original)
        try a.saveTrack(for: path, track: .audio, id: 3, binding: original)
        try a.saveTrack(for: path, track: .subtitle, id: 2, binding: original)
        if registeredOriginal {
            let root = URL(fileURLWithPath: path).deletingLastPathComponent().path
            let relative = URL(fileURLWithPath: path).lastPathComponent
            try await pool.write { db in
                try db.execute(sql: """
                    INSERT INTO library_folder (id, bookmark, last_known_path, display_name, added_at, volume_uuid)
                    VALUES (1, X'01', ?, 'Volume A', 1, 'fixture-volume-A')
                    """, arguments: [root])
                try db.execute(sql: "UPDATE media_file SET folder_id=1,rel_path=?,detached_volume_uuid=NULL WHERE id=?", arguments: [relative, original.id])
            }
        }
        let (copy, initial) = try b.bindPlayback(for: path)
        XCTAssertNotEqual(copy.id, original.id)
        XCTAssertNil(initial)
        let filler = (0..<220).map { "/missing/\($0).mp4" }
        let empty = try await load(defaults, db, filler + [path])
        XCTAssertNil(empty[path], "A movie on the newly observed volume has no progress yet")
        try b.savePosition(for: path, position: 82, duration: 1000, binding: copy)
        try b.saveTrack(for: path, track: .audio, id: 4, binding: copy)
        try b.saveTrack(for: path, track: .subtitle, id: 0, binding: copy)
        let loadedB = try await load(defaults, db, filler + [path])
        XCTAssertEqual(loadedB[path], .init(position: 82, duration: 1000, watched: false, audioTrackID: 4, subtitleTrackID: 0))
        // A pre-migration row with unknown provenance must not outrank a
        // record that actually matches the latest observed volume.
        try await pool.write { db in
            if registeredOriginal {
                try db.execute(sql: "UPDATE library_folder SET volume_uuid=NULL WHERE id=1")
            } else {
                try db.execute(sql: "UPDATE media_file SET detached_volume_uuid=NULL WHERE id=?", arguments: [original.id])
            }
        }
        let legacyCollision = try await load(defaults, db, [path])
        XCTAssertEqual(legacyCollision[path], loadedB[path])
        let (knownBinding, knownState) = try b.bindPlayback(for: path)
        XCTAssertEqual(knownBinding.id, copy.id)
        XCTAssertEqual(knownState, loadedB[path])
        try await pool.write { db in
            if registeredOriginal {
                try db.execute(sql: "UPDATE library_folder SET volume_uuid='fixture-volume-A' WHERE id=1")
            } else {
                try db.execute(sql: "UPDATE media_file SET detached_volume_uuid='fixture-volume-A' WHERE id=?", arguments: [original.id])
            }
        }
        let (reopened, _) = try a.bindPlayback(for: path)
        XCTAssertEqual(reopened.id, original.id)
        let loadedA = try await load(defaults, db, [path])
        XCTAssertEqual(loadedA[path], .init(position: 950, duration: 1000, watched: true, audioTrackID: 3, subtitleTrackID: 2))
        // Check that an old open stream's checkpoint cannot switch the
        // current mount observation back to its volume.
        try b.savePosition(for: path, position: 100, duration: 1000, binding: copy)
        let afterLateCheckpoint = try await load(defaults, db, [path])
        XCTAssertEqual(afterLateCheckpoint[path], loadedA[path])
    }

    func testCorruptDatabaseDoesNotClearLegacyDefaultsOrReplaceFile() throws {
        let (url, path, defaults) = try fixture()
        let corrupt = Data("not SQLite".utf8)
        try corrupt.write(to: url)
        defaults.set(90.0, forKey: "pos:" + path)
        let session = LibraryPlaybackSession(defaults: defaults, databaseURL: url)
        let loaded = expectation(description: "read fails open")
        session.load(paths: [path]) { states in
            XCTAssertNil(states)
            XCTAssertEqual(defaults.double(forKey: "pos:" + path), 90)
            XCTAssertEqual(try? Data(contentsOf: url), corrupt)
            loaded.fulfill()
        }
        wait(for: [loaded], timeout: 5)
    }

    func testInterruptedRecoveryDoesNotCreateEmptyDatabase() throws {
        let (url, path, defaults) = try fixture()
        let marker = url.appendingPathExtension("recovery")
        let archive = "Library-corrupt-fixture.sqlite"
        try Data(archive.utf8).write(to: marker)
        let session = LibraryPlaybackSession(defaults: defaults, databaseURL: url)
        let loaded = expectation(description: "recovery belongs to Library service")
        session.load(paths: [path]) { states in
            XCTAssertNil(states)
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
            XCTAssertEqual(try? String(contentsOf: marker, encoding: .utf8), archive)
            loaded.fulfill()
        }
        wait(for: [loaded], timeout: 5)
    }

    private func load(_ defaults: UserDefaults, _ db: URL, _ paths: [String]) async throws -> [String: LibraryPlaybackState] {
        let session = LibraryPlaybackSession(defaults: defaults, databaseURL: db)
        let states: [String: LibraryPlaybackState]? = await withCheckedContinuation { continuation in
            session.load(paths: paths) { continuation.resume(returning: $0) }
        }
        return try XCTUnwrap(states)
    }

    func testMissingPathRetriesAfterAnOldEmptyReceiptAndReopen() async throws {
        let (db, path, defaults) = try fixture()
        try FileManager.default.removeItem(atPath: path)
        defaults.set(88.0, forKey: "pos:" + path); defaults.set(3, forKey: "aid:" + path); defaults.set(0, forKey: "sid:" + path)
        let first = try await load(defaults, db, [path])
        XCTAssertNil(first[path]); XCTAssertEqual(defaults.double(forKey: "pos:" + path), 88)
        XCTAssertNotNil(defaults.object(forKey: "sid:" + path))
        let database = try LibraryDatabase(url: db, migrator: LibrarySchema.migrator)
        try await database.pool.write { try $0.execute(sql: "INSERT INTO settings_kv VALUES ('legacy-playback-import-v1', '[]')") }
        try Data(repeating: 7, count: 1000).write(to: URL(fileURLWithPath: path))
        let reopened = try await load(defaults, db, [path])
        XCTAssertEqual(reopened[path], .init(position: 88, duration: nil, watched: false, audioTrackID: 3, subtitleTrackID: 0))
        for prefix in ["pos:", "aid:", "sid:"] { XCTAssertNil(defaults.object(forKey: prefix + path)) }
        try await database.pool.read { XCTAssertNil(try String.fetchOne($0, sql: "SELECT value FROM settings_kv WHERE key='legacy-playback-import-v1'")) }
        let third = try await load(defaults, db, [path]); XCTAssertEqual(third, reopened)
    }

    func testUnreadableLegacyClipDefersUntilReadableOnReopen() async throws {
        let (db, path, defaults) = try fixture()
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path) }
        guard !FileManager.default.isReadableFile(atPath: path) else { throw XCTSkip("Test process bypasses owner permissions") }
        defaults.set(61.0, forKey: "pos:" + path)
        let inaccessible = try await load(defaults, db, [path])
        XCTAssertNil(inaccessible[path]); XCTAssertEqual(defaults.double(forKey: "pos:" + path), 61)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        let reopened = try await load(defaults, db, [path]); XCTAssertEqual(reopened[path]?.position, 61)
        XCTAssertNil(defaults.object(forKey: "pos:" + path))
    }

    func testDebugFirstSharedDBReconcilesProductionOnlyAndPreservesExistingFields() async throws {
        let (db, shared, debug) = try fixture()
        let suite = "vidp-production-fixture-" + UUID().uuidString
        let production = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { production.removePersistentDomain(forName: suite) }
        let productionOnly = db.deletingLastPathComponent().appendingPathComponent("production-only.mp4").path
        let trackOnly = db.deletingLastPathComponent().appendingPathComponent("track-only.mp4").path
        try Data(repeating: 2, count: 1000).write(to: URL(fileURLWithPath: productionOnly))
        try Data(repeating: 3, count: 1000).write(to: URL(fileURLWithPath: trackOnly))
        debug.set(12.0, forKey: "pos:" + shared); debug.set(1, forKey: "aid:" + shared); debug.set(1, forKey: "sid:" + shared)
        debug.set(3, forKey: "aid:" + trackOnly)
        _ = try await load(debug, db, [shared, trackOnly])
        let database = try LibraryDatabase(url: db, migrator: LibrarySchema.migrator)
        let store = LibraryPlaybackStore(pool: database.pool)
        try store.savePosition(for: shared, position: 950, duration: 1000)
        // Recreate the buggy v1 receipt from the other defaults domain.
        let receipt = try String(decoding: JSONEncoder().encode(["pos:" + shared, "aid:" + shared, "sid:" + shared]), as: UTF8.self)
        try await database.pool.write { try $0.execute(sql: "INSERT INTO settings_kv VALUES ('legacy-playback-import-v1', ?)", arguments: [receipt]) }
        for path in [shared, productionOnly, trackOnly] {
            production.set(112.0, forKey: "pos:" + path); production.set(4, forKey: "aid:" + path); production.set(0, forKey: "sid:" + path)
        }
        production.set(6, forKey: "aid:last")
        let state = try await load(production, db, [shared, productionOnly, trackOnly])
        XCTAssertEqual(state[shared], .init(position: 950, duration: 1000, watched: true, audioTrackID: 1, subtitleTrackID: 1))
        XCTAssertEqual(state[productionOnly], .init(position: 112, duration: nil, watched: false, audioTrackID: 4, subtitleTrackID: 0))
        XCTAssertEqual(state[trackOnly], .init(position: 112, duration: nil, watched: false, audioTrackID: 3, subtitleTrackID: 0))
        for path in [shared, productionOnly, trackOnly] { for prefix in ["pos:", "aid:", "sid:"] { XCTAssertNil(production.object(forKey: prefix+path)) } }
        XCTAssertEqual(production.integer(forKey: "aid:last"), 6)
        let reopened = try await load(production, db, [shared, productionOnly, trackOnly]); XCTAssertEqual(reopened, state)
    }

    func testExplicitSQLiteZeroResumeAndSubtitleOffAreAuthoritative() async throws {
        let (db, path, defaults) = try fixture()
        let database = try LibraryDatabase(url: db, migrator: LibrarySchema.migrator)
        let store = LibraryPlaybackStore(pool: database.pool)
        try store.savePosition(for: path, position: 0, duration: 1000)
        try store.saveTrack(for: path, track: .subtitle, id: 0)
        defaults.set(150.0, forKey: "pos:" + path); defaults.set(2, forKey: "aid:" + path); defaults.set(4, forKey: "sid:" + path)
        let result = try await load(defaults, db, [path])
        XCTAssertEqual(result[path], .init(position: 0, duration: 1000, watched: false, audioTrackID: 2, subtitleTrackID: 0))
        for prefix in ["pos:", "aid:", "sid:"] { XCTAssertNil(defaults.object(forKey: prefix + path)) }
    }

    func testCommittedSnapshotCrashAndChangedKeyCleanupIsValueSpecific() async throws {
        let (db, path, defaults) = try fixture()
        defaults.set(40.5, forKey: "pos:" + path); defaults.set(2, forKey: "aid:" + path); defaults.set(0, forKey: "sid:" + path)
        let original = defaults.dictionaryRepresentation()
        let database = try LibraryDatabase(url: db, migrator: LibrarySchema.migrator)
        let store = LibraryPlaybackStore(pool: database.pool)
        let outcome = try store.importLegacy(LegacyPlaybackSnapshot(defaults: original, fileExists: { $0 == path }))
        XCTAssertEqual(outcome.imported.count, 3)
        // Simulate termination after the SQLite commit and before cleanup.
        try store.savePosition(for: path, position: 90, duration: 1000)
        let next = try await load(defaults, db, [path]); XCTAssertEqual(next[path]?.position, 90)
        for prefix in ["pos:", "aid:", "sid:"] { XCTAssertNil(defaults.object(forKey: prefix+path)) }
        // A numeric replacement and a Boolean replacement are not the exact
        // source snapshot and must survive even if NSNumber compares equal.
        defaults.set(71.0, forKey: "pos:" + path); defaults.set(true, forKey: "aid:" + path); defaults.set(0, forKey: "sid:" + path)
        LibraryPlaybackSession.cleanupLegacy(outcome.cleanupKeys, snapshot: original, defaults: defaults)
        XCTAssertEqual(defaults.double(forKey: "pos:" + path), 71)
        XCTAssertEqual(defaults.object(forKey: "aid:" + path) as? Bool, true)
        XCTAssertNil(defaults.object(forKey: "sid:" + path))
        let third = try await load(defaults, db, [path]); XCTAssertEqual(third[path]?.position, 90)
        XCTAssertNil(defaults.object(forKey: "pos:" + path)); XCTAssertEqual(defaults.object(forKey: "aid:" + path) as? Bool, true)
    }

    func testLegacyRenameBeforeRescanCannotOverwriteRecordedPlayback() async throws {
        let (db, _, debug) = try fixture()
        let folder = db.deletingLastPathComponent().appendingPathComponent("QA Media")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let a = folder.appendingPathComponent("QA Movie (2024).mkv")
        let b = folder.appendingPathComponent("QA Movie Renamed (2024).mkv")
        let suite = "vidp-rename-production-" + UUID().uuidString
        let production = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { production.removePersistentDomain(forName: suite) }
        try Data(repeating: 45, count: 1_100_000).write(to: a)
        let scanner = LibraryFolderStore(databaseURL: db)
        try await scanner.add(folder); _ = try await scanner.scan()
        let initial = try await scanner.indexedVideos(); let old = try XCTUnwrap(initial.first)
        let debugSession = LibraryPlaybackSession(defaults: debug, databaseURL: db)
        debugSession.savePosition(path: a.path, position: 950, duration: 1000)
        debugSession.saveTrack(path: a.path, track: .audio, id: 1)
        debugSession.saveTrack(path: a.path, track: .subtitle, id: 2)
        await withCheckedContinuation { continuation in debugSession.flush { continuation.resume() } }
        let database = try LibraryDatabase(url: db, migrator: LibrarySchema.migrator)
        try await database.pool.write { db in
            try db.execute(sql: "UPDATE playback_state SET play_count = 4 WHERE media_file_id = ?", arguments: [old.id])
        }
        let recordedDate = try await database.pool.read { try Double.fetchOne($0, sql: "SELECT last_played_at FROM playback_state WHERE media_file_id = ?", arguments: [old.id]) }
        try FileManager.default.moveItem(at: a, to: b)
        production.set(112.0, forKey: "pos:" + b.path); production.set(4, forKey: "aid:" + b.path); production.set(0, forKey: "sid:" + b.path)
        let before = try await load(production, db, [b.path])
        XCTAssertEqual(before[b.path], .init(position: 112, duration: nil, watched: false, audioTrackID: 4, subtitleTrackID: 0))
        try await database.pool.read { db in
            let imported = try XCTUnwrap(Row.fetchOne(db, sql: "SELECT p.position_updated_at, p.aid_updated_at, p.sid_updated_at FROM playback_state p JOIN media_file m ON m.id = p.media_file_id WHERE m.rel_path = ?", arguments: [b.path]))
            for clock in ["position_updated_at", "aid_updated_at", "sid_updated_at"] { XCTAssertEqual(imported[clock] as Double, LibraryPlaybackStore.legacyFieldClock) }
        }
        _ = try await scanner.scan()
        let indexed = try await scanner.indexedVideos(); let moved = try XCTUnwrap(indexed.first)
        XCTAssertEqual(moved.id, old.id); XCTAssertTrue(moved.isWatched); XCTAssertEqual(moved.playbackDuration, 1000)
        let after = try await load(production, db, [b.path])
        XCTAssertEqual(after[b.path], .init(position: 950, duration: 1000, watched: true, audioTrackID: 1, subtitleTrackID: 2))
        try await database.pool.read { db in
            let recorded = try XCTUnwrap(Row.fetchOne(db, sql: "SELECT play_count, last_played_at FROM playback_state WHERE media_file_id = ?", arguments: [old.id]))
            XCTAssertEqual(recorded["play_count"] as Int, 4); XCTAssertEqual(recorded["last_played_at"] as Double?, recordedDate)
        }
    }

    func testLegacyIndependentIdenticalCopiesKeepSeparatePlayback() async throws {
        let (db, _, debug) = try fixture()
        let folder = db.deletingLastPathComponent().appendingPathComponent("QA Media")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let a = folder.appendingPathComponent("QA Movie A (2024).mkv"), b = folder.appendingPathComponent("QA Movie B (2024).mkv")
        let productionSuite = "vidp-copies-production-" + UUID().uuidString
        let production = try XCTUnwrap(UserDefaults(suiteName: productionSuite)); defer { production.removePersistentDomain(forName: productionSuite) }
        try Data(repeating: 45, count: 1_100_000).write(to: a)
        let scanner = LibraryFolderStore(databaseURL: db); try await scanner.add(folder); _ = try await scanner.scan()
        let first = try await scanner.indexedVideos(); let aid = try XCTUnwrap(first.first?.id)
        let session = LibraryPlaybackSession(defaults: debug, databaseURL: db)
        session.savePosition(path: a.path, position: 450, duration: 1000)
        await withCheckedContinuation { continuation in session.flush { continuation.resume() } }
        try FileManager.default.copyItem(at: a, to: b)
        production.set(71.0, forKey: "pos:" + b.path)
        _ = try await load(production, db, [b.path])
        _ = try await scanner.scan()
        let after = try await scanner.indexedVideos()
        let old = try XCTUnwrap(after.first { $0.relativePath == a.lastPathComponent })
        let copy = try XCTUnwrap(after.first { $0.relativePath == b.lastPathComponent })
        XCTAssertEqual(old.id, aid); XCTAssertNotEqual(copy.id, aid); XCTAssertEqual(old.fileFingerprint, copy.fileFingerprint)
        XCTAssertEqual(old.resumePosition, 450); XCTAssertEqual(copy.resumePosition, 71)
    }

    func testLegacyReplacementBeforeRescanUsesActualFingerprintAndKeepsOldHistory() async throws {
        let (db, _, debug) = try fixture()
        let folder = db.deletingLastPathComponent().appendingPathComponent("QA Media")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let file = folder.appendingPathComponent("QA Movie (2024).mkv")
        let suite = "vidp-replacement-production-" + UUID().uuidString
        let production = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { production.removePersistentDomain(forName: suite) }
        try Data(repeating: 41, count: 1_100_000).write(to: file)
        let scanner = LibraryFolderStore(databaseURL: db)
        try await scanner.add(folder); _ = try await scanner.scan()
        let original = try await scanner.indexedVideos()
        let old = try XCTUnwrap(original.first)
        let debugSession = LibraryPlaybackSession(defaults: debug, databaseURL: db)
        debugSession.savePosition(path: file.path, position: 375, duration: 1000)
        debugSession.saveTrack(path: file.path, track: .audio, id: 2)
        await withCheckedContinuation { continuation in debugSession.flush { continuation.resume() } }
        try FileManager.default.removeItem(at: file); _ = try await scanner.scan()
        let database = try LibraryDatabase(url: db, migrator: LibrarySchema.migrator)
        try await database.pool.read { db in
            XCTAssertNil(try Int64.fetchOne(db, sql: "SELECT id FROM media_file WHERE id = ?", arguments: [old.id]))
            XCTAssertNil(try Double.fetchOne(db, sql: "SELECT position FROM playback_state WHERE media_file_id = ?", arguments: [old.id]))
        }
        try Data(repeating: 62, count: 1_100_001).write(to: file)
        _ = try await scanner.scan()
        let history = LibraryPlaybackStore(pool: database.pool)
        let (fresh, _) = try history.bindPlayback(for: file.path)
        XCTAssertNil(try history.position(for: file.path)?.resumePosition)
        try history.savePosition(for: file.path, position: 112, duration: 1000, binding: fresh)
        try history.saveTrack(for: file.path, track: .audio, id: 4, binding: fresh)
        XCTAssertEqual(try history.position(for: file.path)?.resumePosition, 112)
        XCTAssertEqual(try history.position(for: file.path)?.audioTrackID, 4)
    }


    func testUnfingerprintedV1StandaloneHistoryDefersUntilScanEstablishesIdentity() async throws {
        let (db, _, defaults) = try fixture()
        let folder = db.deletingLastPathComponent().appendingPathComponent("QA Media")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let file = folder.appendingPathComponent("QA Movie (2024).mkv")
        try Data(repeating: 41, count: 1_100_000).write(to: file)
        let database = try LibraryDatabase(url: db, migrator: LibrarySchema.migrator)
        try await database.pool.write { db in
            // Old migration recorded path-only playback without observing
            // a fingerprint. Do not assume it is the current physical file.
            try db.execute(sql: "INSERT INTO media_file (id, rel_path, added_at) VALUES (11, ?, 1)", arguments: [file.path])
            try db.execute(sql: "INSERT INTO playback_state(media_file_id,position,aid,updated_at,position_updated_at,aid_updated_at) VALUES (11,35,2,1,1,1)")
        }
        defaults.set(90.0, forKey: "pos:" + file.path); defaults.set(4, forKey: "aid:" + file.path); defaults.set(0, forKey: "sid:" + file.path)
        _ = try await load(defaults, db, [file.path])
        for prefix in ["pos:", "aid:", "sid:"] { XCTAssertNotNil(defaults.object(forKey: prefix + file.path)) }
        try await database.pool.read { db in
            XCTAssertNil(try Data.fetchOne(db, sql: "SELECT fingerprint FROM media_file WHERE id = 11"))
            XCTAssertEqual(try Double.fetchOne(db, sql: "SELECT position FROM playback_state WHERE media_file_id = 11"), 35)
            XCTAssertNil(try Int.fetchOne(db, sql: "SELECT sid FROM playback_state WHERE media_file_id = 11"))
        }
        let scanner = LibraryFolderStore(databaseURL: db)
        try await scanner.add(folder); _ = try await scanner.scan()
        let indexed = try await scanner.indexedVideos()
        XCTAssertEqual(indexed.first?.id, 11); XCTAssertNotNil(indexed.first?.fileFingerprint)
        let reconciled = try await load(defaults, db, [file.path])
        XCTAssertEqual(reconciled[file.path], .init(position: 35, duration: nil, watched: false, audioTrackID: 2, subtitleTrackID: 0))
        for prefix in ["pos:", "aid:", "sid:"] { XCTAssertNil(defaults.object(forKey: prefix + file.path)) }
    }

    func testLegacyObservationChangedBeforeTransactionDefersKeysWithoutCreatingHistory() async throws {
        let (db, path, defaults) = try fixture()
        defaults.set(73.0, forKey: "pos:" + path); defaults.set(2, forKey: "aid:" + path)
        let values = defaults.dictionaryRepresentation()
        let snapshot = LegacyPlaybackSnapshot(defaults: values, fileExists: { $0 == path })
        let database = try LibraryDatabase(url: db, migrator: LibrarySchema.migrator)
        let store = LibraryPlaybackStore(pool: database.pool)
        let outcome = try store.importLegacy(snapshot, observe: { path in
            let observation = LibraryScanWalk.stablePlaybackObservation(at: path)
            // Replace between bounded observation and transaction, without a
            // scan or prior DB identity that could otherwise expose the race.
            try? Data(repeating: 74, count: 1001).write(to: URL(fileURLWithPath: path), options: .atomic)
            return observation
        })
        XCTAssertEqual(outcome.deferred.count, 2); XCTAssertTrue(outcome.cleanupKeys.isEmpty)
        LibraryPlaybackSession.cleanupLegacy(outcome.cleanupKeys, snapshot: values, defaults: defaults)
        XCTAssertEqual(defaults.double(forKey: "pos:" + path), 73); XCTAssertEqual(defaults.integer(forKey: "aid:" + path), 2)
        XCTAssertNil(try store.position(for: path))
        let newerOutcome = try store.importLegacy(snapshot, observe: { path in
            let observation = LibraryScanWalk.stablePlaybackObservation(at: path)
            // Simulate a newer conflicting observation recorded by another
            // scanner/open before the first migration reaches its writer.
            try? database.pool.write { db in
                let revision = try LibraryPlaybackStore.nextObservationRevision(in: db)
                try db.execute(sql: "INSERT INTO playback_path_identity(path,fingerprint,revision) VALUES (?, ?, ?)", arguments: [path, Data(repeating: 0xAB, count: 32), revision])
            }
            return observation
        })
        XCTAssertEqual(newerOutcome.deferred.count, 2); XCTAssertTrue(newerOutcome.cleanupKeys.isEmpty)
        XCTAssertNil(try store.position(for: path))
        XCTAssertEqual(defaults.double(forKey: "pos:" + path), 73)
        let resumed = try await load(defaults, db, [path]); XCTAssertEqual(resumed[path]?.position, 73)
    }

    func testLegacySameFingerprintNewIndexedVersionDefersUntilRescan() async throws {
        let (db, _, defaults) = try fixture()
        let folder = db.deletingLastPathComponent().appendingPathComponent("QA Media")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let file = folder.appendingPathComponent("QA Movie (2024).mkv")
        try Data(repeating: 41, count: 1_100_000).write(to: file)
        let scanner = LibraryFolderStore(databaseURL: db)
        try await scanner.add(folder); _ = try await scanner.scan()
        let initial = try await scanner.indexedVideos(); let old = try XCTUnwrap(initial.first)
        defaults.set(45.0, forKey: "pos:" + file.path)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: file.path)
        let deferred = try await load(defaults, db, [file.path])
        XCTAssertNil(deferred[file.path]); XCTAssertEqual(defaults.double(forKey: "pos:" + file.path), 45)
        _ = try await scanner.scan()
        let afterScan = try await scanner.indexedVideos(); XCTAssertEqual(afterScan.first?.id, old.id)
        let imported = try await load(defaults, db, [file.path]); XCTAssertEqual(imported[file.path]?.position, 45)
        XCTAssertNil(defaults.object(forKey: "pos:" + file.path))
    }

    func testPermanentDeletionBarrierSuppressesLegacyHistoryButNotFreshPlayback() async throws {
        let (db, path, defaults) = try fixture()
        let database = try LibraryDatabase(url: db, migrator: LibrarySchema.migrator)
        let canonical = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
        try await database.pool.write { db in
            let revision = try LibraryPlaybackStore.nextObservationRevision(in: db)
            try db.execute(sql: "INSERT INTO permanent_removal_path_epoch VALUES (?, ?)", arguments: [LibraryPlaybackStore.permanentRemovalPathKey(canonical), revision])
        }
        try FileManager.default.removeItem(atPath: path)
        defaults.set(42.0, forKey: "pos:" + path); defaults.set(2, forKey: "aid:" + path)
        let absent = try await load(defaults, db, [path]); XCTAssertNil(absent[path])
        XCTAssertNil(defaults.object(forKey: "pos:" + path)); XCTAssertNil(defaults.object(forKey: "aid:" + path))
        try Data(repeating: 55, count: 1000).write(to: URL(fileURLWithPath: path))
        defaults.set(99.0, forKey: "pos:" + path)
        let reacquired = try await load(defaults, db, [path]); XCTAssertNil(reacquired[path]); XCTAssertNil(defaults.object(forKey: "pos:" + path))
        let fresh = LibraryPlaybackSession(defaults: defaults, databaseURL: db)
        fresh.savePosition(path: path, position: 25, duration: 900)
        await withCheckedContinuation { continuation in fresh.flush { continuation.resume() } }
        defaults.set(100.0, forKey: "pos:" + path)
        let withNewHistory = try await load(defaults, db, [path]); XCTAssertEqual(withNewHistory[path]?.position, 25)
        XCTAssertNil(defaults.object(forKey: "pos:" + path))
    }

    private func fixture() throws -> (URL, String, UserDefaults) {
        let name = "vidp-tests-" + UUID().uuidString
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock {
            defaults.removePersistentDomain(forName: name)
            try FileManager.default.removeItem(at: root)
        }
        let clip = root.appendingPathComponent("fixture.mp4")
        try Data(repeating: 41, count: 1000).write(to: clip)
        return (root.appendingPathComponent("Library.sqlite"), clip.path, defaults)
    }
}
