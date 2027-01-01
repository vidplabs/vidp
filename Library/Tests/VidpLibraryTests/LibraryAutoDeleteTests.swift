// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import GRDB
import XCTest
@testable import VidpLibrary

final class LibraryAutoDeleteTests: XCTestCase {
    private func fixture(_ names: [String], master: Bool = true, delayHours: Int = 1) async throws -> (URL, URL, LibraryFolderStore, [URL]) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vidp-auto-delete-" + UUID().uuidString)
        let folder = root.appendingPathComponent("QA Media")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let files = names.map { folder.appendingPathComponent($0) }
        for (index, file) in files.enumerated() {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: UInt8(index + 31), count: 1_100_000 + index).write(to: file)
        }
        let database = root.appendingPathComponent("Library.sqlite")
        let store = LibraryFolderStore(databaseURL: database)
        try await store.add(folder); _ = try await store.scan()
        if master {
            try await store.setAutoDeleteMasterEnabled(true)
            try await store.setAutoDeleteDefaults(delayHours: delayHours, retainedEpisodes: 1)
        }
        return (root, database, store, files)
    }
    private func candidate(_ store: LibraryFolderStore, _ file: URL) async throws -> LibraryAutoDeleteCandidate {
        let item = try await store.autoDeleteCandidate(path: file.path)
        return try XCTUnwrap(item)
    }
    private let completion = Date(timeIntervalSince1970: 2_000_000_000)

    private func state(_ db: URL) throws -> LibraryAutoDeleteState {
        let database = try LibraryDatabase(url: db, migrator: LibrarySchema.migrator)
        return try database.pool.read { try LibraryAutoDeleteState.load($0) }
    }
    private func mark(_ store: LibraryFolderStore, _ files: [URL], watched: Bool = true, at time: Date) async throws {
        let rows = try await store.indexedVideos()
        let names = Set(files.map(\.lastPathComponent))
        let ids = rows.filter { names.contains(URL(fileURLWithPath: $0.relativePath).lastPathComponent) }.map(\.id)
        XCTAssertFalse(ids.isEmpty)
        try await store.setWatched(ids, watched: watched, now: time)
    }

    func testFolderReRegistrationReusesPhysicalAndLogicalEpisodeRowsAcrossRescans() async throws {
        let (_, db, store, files) = try await fixture((1...3).map { "QA Show/Season 01/QA Show S01E0\($0).mkv" })
        try await store.enableAutoDelete(candidate(store, files[0]), now: completion)
        try await mark(store, files, at: completion)
        let original = try XCTUnwrap(state(db).rules.first)
        let originalPending = try state(db).pending
        XCTAssertEqual(originalPending.count, 3)
        let database = try LibraryDatabase(url: db, migrator: LibrarySchema.migrator)
        func identityRows() async throws -> [[Int64]] {
            try await database.pool.read { db in
                try Row.fetchAll(db, sql: "SELECT m.id AS media_id, m.item_id, i.show_id FROM media_file m LEFT JOIN item i ON i.id = m.item_id ORDER BY m.id").map { row in
                    [row["media_id"] as Int64, (row["item_id"] as Int64?) ?? -1, (row["show_id"] as Int64?) ?? -1]
                }
            }
        }
        let before = try await identityRows()
        XCTAssertEqual(before.count, 3)
        let folders = try await store.folders()
        let folder = try XCTUnwrap(folders.first)
        try await store.remove(folder.id)
        let paused = try state(db).pending
        XCTAssertEqual(Set(paused.map(\.id)), Set(originalPending.map(\.id)))
        XCTAssertTrue(paused.allSatisfy { $0.pausedForUnregisteredFolder == true })
        let detached = try await identityRows()
        XCTAssertEqual(detached, before, "Removing a folder must retain the logical links for the same retained physical files")
        let visible = try await store.indexedVideos()
        XCTAssertTrue(visible.isEmpty, "Unregistered files must remain absent from the Library UI")
        let root = files[0].deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        try await store.add(root)
        for _ in 0..<50 { _ = try await store.scan() }
        let after = try await identityRows()
        XCTAssertEqual(after, before, "Media, item, and show IDs must survive re-registration and repeated rescans")
        let count = try await database.pool.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM show")
        }
        XCTAssertEqual(count, 1)
        let restored = try await candidate(store, files[0])
        XCTAssertEqual(restored.ruleID, original.id)
        _ = try await store.recomputeAutoDelete(now: completion.addingTimeInterval(60))
        let restoredPending = try state(db).pending.filter { $0.eligibility.ruleID == original.id }
        XCTAssertEqual(restoredPending.count, 3)
        for pending in restoredPending {
            let earlier = try XCTUnwrap(originalPending.first { $0.id == pending.id })
            XCTAssertEqual(pending.due, earlier.due)
            XCTAssertEqual(pending.eligibility.eligibleAt, earlier.eligibility.eligibleAt)
            XCTAssertNotEqual(pending.pausedForUnregisteredFolder, true)
        }
    }

    func testV14MigrationClearsUnverifiedHistoryButKeepsExactPendingDeadlines() async throws {
        let (_, db, store, files) = try await fixture([
            "QA Show S03E08.mkv", "QA Show S03E09.mkv", "QA Show S03E10.mkv",
            "Other Show S02E01.mkv"
        ])
        try await store.enableAutoDelete(candidate(store, files[0]), now: completion)
        try await mark(store, Array(files.prefix(3)), at: completion)
        let original = try state(db)
        let rule = try XCTUnwrap(original.rules.first)
        let unrelated = try await candidate(store, files[3])
        let database = try LibraryDatabase(url: db, migrator: LibrarySchema.migrator)
        try await database.pool.write { db in
            var legacy = try LibraryAutoDeleteState.load(db)
            legacy.pending.removeAll { $0.eligibility.episode == 10 }
            legacy.seasonStarts = [rule.id: [2: 1, 3: 1]]
            legacy.seasonEnds = [rule.id: [2: 4, 3: 12]]
            legacy.classificationBlocks = [rule.id: [.init(mediaID: unrelated.proof.mediaID, season: 2, episode: 1)]]
            try legacy.save(db)
            try db.execute(sql: "ALTER TABLE media_file DROP COLUMN app_trashed")
            try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier = 'library-v14-local-auto-delete-and-scan-cleanup'")
        }
        let reopened = LibraryFolderStore(databaseURL: db)
        _ = try await reopened.recomputeAutoDelete(now: completion.addingTimeInterval(60))
        let migrated = try state(db)
        XCTAssertNil(migrated.seasonStarts)
        XCTAssertNil(migrated.seasonEnds)
        XCTAssertNil(migrated.classificationBlocks)
        XCTAssertEqual(migrated.pending.count, 3)
        for episode in [8, 9] {
            let old = try XCTUnwrap(original.pending.first { $0.eligibility.episode == episode })
            let current = try XCTUnwrap(migrated.pending.first { $0.eligibility.episode == episode })
            XCTAssertEqual(current.id, old.id)
            XCTAssertEqual(current.due, old.due)
        }
        XCTAssertEqual(migrated.pending.first { $0.eligibility.episode == 10 }?.due, completion.addingTimeInterval(3660))
        XCTAssertFalse(migrated.pending.contains { $0.eligibility.proof.mediaID == unrelated.proof.mediaID })
    }

    func testMovieDeadlineSurvivesOverdueFolderPauseWithNewFolderID() async throws {
        let (root, db, store, files) = try await fixture(["QA Film (2025).mkv"])
        let second = root.appendingPathComponent("Second Folder")
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        try await store.add(second)
        try await store.enableAutoDelete(candidate(store, files[0]), now: completion)
        try await mark(store, files, at: completion)
        let before = try XCTUnwrap(state(db).pending.first)
        let folder = files[0].deletingLastPathComponent()
        try await store.remove(before.eligibility.proof.folderID)
        let paused = try await store.processAutoDeleteDue(now: before.due.addingTimeInterval(1))
        XCTAssertTrue(paused.deletedPaths.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: files[0].path))
        XCTAssertEqual(try state(db).pending.first?.id, before.id)
        try await store.add(folder)
        _ = try await store.scan()
        _ = try await store.recomputeAutoDelete(now: before.due.addingTimeInterval(2))
        let after = try XCTUnwrap(state(db).pending.first)
        XCTAssertEqual(after.id, before.id)
        XCTAssertEqual(after.due, before.due)
        XCTAssertEqual(after.eligibility.eligibleAt, before.eligibility.eligibleAt)
        XCTAssertNotEqual(after.eligibility.proof.folderID, before.eligibility.proof.folderID)
        XCTAssertNotEqual(after.pausedForUnregisteredFolder, true)
    }

    func testCompleteRescanPurgesOnlyManuallyDeletedFileAndItsWatchAndSchedule() async throws {
        let (_, db, store, files) = try await fixture((1...5).map { "QA Film \($0) (2025).mkv" })
        for file in files { try await store.enableAutoDelete(candidate(store, file), now: completion) }
        try await mark(store, files, at: completion)
        let missing = try await candidate(store, files[4])
        let moved = files[0].deletingLastPathComponent().appendingPathComponent("Renamed QA Film (2025).mkv")
        let keep = try await candidate(store, files[0])
        try FileManager.default.moveItem(at: files[0], to: moved)
        try FileManager.default.removeItem(at: files[4])
        _ = try await store.scan()
        let pool = try LibraryDatabase(url: db, migrator: LibrarySchema.migrator).pool
        try await pool.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM media_file"), 4)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM playback_state WHERE watched=1"), 4)
            XCTAssertNil(try Int64.fetchOne(db, sql: "SELECT id FROM media_file WHERE id=?", arguments: [missing.proof.mediaID]))
            XCTAssertEqual(try Int64.fetchOne(db, sql: "SELECT id FROM media_file WHERE rel_path=?", arguments: [moved.lastPathComponent]), keep.proof.mediaID)
        }
        let after = try state(db)
        XCTAssertFalse(after.pending.contains { $0.eligibility.proof.mediaID == missing.proof.mediaID })
        XCTAssertFalse(after.rules.contains { $0.scope.movieID == missing.proof.mediaID })
        XCTAssertTrue([moved, files[1], files[2], files[3]].allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
    }

    func testDetachedOldEncodeDoesNotBlockAutoDeleteForRegisteredReplacement() async throws {
        let (root, db, store, files) = try await fixture((1...3).map { "QA Show/Season 01/QA Show S01E0\($0).mkv" })
        try await store.enableAutoDelete(candidate(store, files[0]), now: completion)
        try await mark(store, [files[0]], at: completion)
        let original = try await candidate(store, files[0])
        let folder = try await store.folders()
        try await store.remove(try XCTUnwrap(folder.first?.id))
        let movedOriginal = root.appendingPathComponent("Original outside Library.mkv")
        try FileManager.default.moveItem(at: files[0], to: movedOriginal)
        try Data(repeating: 99, count: 1_100_999).write(to: files[0])
        try await store.add(files[0].deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent())
        _ = try await store.scan()
        let replacement = try await candidate(store, files[0])
        XCTAssertNotEqual(replacement.proof.mediaID, original.proof.mediaID)
        XCTAssertEqual(replacement.ruleID, original.ruleID)
        let database = try LibraryDatabase(url: db, migrator: LibrarySchema.migrator)
        let retained = try await database.pool.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM media_file WHERE id = ? AND folder_id IS NULL AND playback_detached = 1", arguments: [original.proof.mediaID])
        }
        XCTAssertEqual(retained, 1, "The old encode's history must not be discarded")
        XCTAssertTrue(try state(db).pending.isEmpty, "A replacement must not inherit old deletion consent")
        let now = completion.addingTimeInterval(60)
        try await mark(store, files, at: now)
        let pending = try state(db).pending
        XCTAssertEqual(pending.compactMap { $0.eligibility.episode }, [1, 2, 3])
        XCTAssertTrue(pending.allSatisfy { $0.due == now.addingTimeInterval(3600) })
        XCTAssertEqual(pending.first?.eligibility.proof.mediaID, replacement.proof.mediaID)
        XCTAssertFalse(pending.contains { $0.eligibility.proof.mediaID == original.proof.mediaID })

        // Direct playback resolves the old physical history and transitions
        // it out of the detached state without registering it in the Library.
        let playback = LibraryPlaybackStore(pool: database.pool)
        // Playback of the replacement supplies the observed old-path
        // fingerprint evidence used to recognize the moved original.
        _ = try playback.bindPlayback(for: files[0].path)
        let (binding, _) = try playback.bindPlayback(for: movedOriginal.path)
        _ = try playback.savePosition(for: movedOriginal.path, position: 120, duration: 1000,
                                      now: now.addingTimeInterval(10), binding: binding, trackAutoDeleteChange: true)
        let directlyOpened = try await database.pool.read { db in
            try Int.fetchOne(db, sql: """
                SELECT count(*) FROM media_file
                WHERE id = ? AND folder_id IS NULL AND playback_detached = 0 AND item_id IS NOT NULL
                """, arguments: [original.proof.mediaID])
        }
        XCTAssertEqual(directlyOpened, 1)
        _ = try await store.recomputeAutoDelete(now: now.addingTimeInterval(20))
        XCTAssertEqual(try state(db).pending, pending, "Standalone playback cannot remove the registered episodes' deadlines")
        for _ in 1...3 {
            let result = try await store.processAutoDeleteDue(now: now.addingTimeInterval(3600))
            XCTAssertEqual(result.deletedPaths.count, 1)
        }
        XCTAssertTrue(files.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        XCTAssertTrue(FileManager.default.fileExists(atPath: movedOriginal.path))
    }

    func testFolderRemovalCollapsesProvenStandaloneDuplicateIntoOriginalIndexedRow() async throws {
        let (_, db, store, files) = try await fixture(["QA Show S01E01.mkv"], master: false)
        try await mark(store, files, at: completion)
        let database = try LibraryDatabase(url: db, migrator: LibrarySchema.migrator)
        let path = files[0].standardizedFileURL.resolvingSymlinksInPath().path
        let original = try await database.pool.write { db -> [Int64] in
            let row = try XCTUnwrap(Row.fetchOne(db, sql: "SELECT m.id, m.item_id, i.show_id FROM media_file m JOIN item i ON i.id = m.item_id"))
            let id: Int64 = row["id"]
            try db.execute(sql: """
                INSERT INTO media_file(rel_path,fingerprint,size,mtime,state,added_at,playback_detached)
                SELECT ?,fingerprint,size,mtime,'present',added_at+1,1 FROM media_file WHERE id=?
                """, arguments: [path,id])
            return [id, row["item_id"] as Int64, row["show_id"] as Int64]
        }
        let folders = try await store.folders()
        try await store.remove(try XCTUnwrap(folders.first?.id))
        try await store.add(files[0].deletingLastPathComponent())
        for _ in 0..<10 { _ = try await store.scan() }
        let after = try await database.pool.read { db -> [[Int64]] in
            try Row.fetchAll(db, sql: "SELECT m.id,m.item_id,i.show_id FROM media_file m JOIN item i ON i.id=m.item_id").map { [$0["id"], $0["item_id"], $0["show_id"]] }
        }
        XCTAssertEqual(after, [original])
        let count = try await database.pool.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM media_file") }
        XCTAssertEqual(count, 1)
    }

    func testEnrolledSeriesKeepsIdentityWhenFolderUnregisteredAndRescanned() async throws {
        let (_, db, store, files) = try await fixture((1...3).map { "QA Show/Season 01/QA Show S01E0\($0).mkv" })
        try await store.enableAutoDelete(candidate(store, files[0]), now: completion)
        try await mark(store, files, at: completion)
        let original = try XCTUnwrap(state(db).rules.first)
        let folders = try await store.folders()
        let folder = try XCTUnwrap(folders.first)
        try await store.remove(folder.id)
        let database = try LibraryDatabase(url: db, migrator: LibrarySchema.migrator)
        let retainedID = try await database.pool.read { db in
            try Int64.fetchOne(db, sql: "SELECT id FROM show WHERE local_group_key = ?", arguments: [original.scope.localKey])
        }
        XCTAssertEqual(retainedID, original.scope.showID, "An enrolled local show must survive a temporary lack of indexed episodes")
        // Another show can otherwise reuse the deleted SQLite row ID before the original folder is re-added.
        let other = files[0].deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Other Media")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try Data(repeating: 77, count: 1_100_003).write(to: other.appendingPathComponent("Other Show S01E01.mkv"))
        try await store.add(other); _ = try await store.scan()
        let root = files[0].deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        try await store.add(root); _ = try await store.scan()
        let restored = try await candidate(store, files[0])
        XCTAssertEqual(restored.scope.showID, original.scope.showID)
        XCTAssertEqual(restored.ruleID, original.id)
        XCTAssertTrue(restored.enabled)
        _ = try await store.recomputeAutoDelete(now: completion.addingTimeInterval(60))
        XCTAssertEqual(try state(db).pending.filter { $0.eligibility.ruleID == original.id }.count, 3)
    }

    func testUpgradeRepairsStaleSeriesIDPreservingExactOriginalDeadline() async throws {
        let (_, db, store, files) = try await fixture([
            "QA Show/Season 01/QA Show S01E01.mkv", "QA Show/Season 01/QA Show S01E02.mkv",
            "Other Show/Season 01/Other Show S01E01.mkv"
        ])
        try await store.enableAutoDelete(candidate(store, files[0]), now: completion)
        try await mark(store, files, at: completion)
        let original = try XCTUnwrap(state(db).rules.first)
        let originalID = try XCTUnwrap(original.scope.showID)
        let previous = try state(db)
        XCTAssertEqual(previous.pending.count, 2)
        let decoy = try await candidate(store, files[2])
        let markedAt = completion
        let database = try LibraryDatabase(url: db, migrator: LibrarySchema.migrator)
        let newID = try await database.pool.write { db -> Int64 in
            // An old build could have queued a watched episode from the
            // unrelated show after its numeric ID was recycled.
            var persisted = try LibraryAutoDeleteState.load(db)
            persisted.pending.append(.init(id: UUID().uuidString,
                eligibility: .init(ruleID: original.id, proof: decoy.proof,
                    season: decoy.season, episode: decoy.episode, title: decoy.title,
                    eligibleAt: markedAt),
                due: markedAt.addingTimeInterval(3600)))
            try persisted.save(db)
            // Model a v0.23-style orphan purge followed by SQLite row-ID reuse,
            // while playback and original persisted rule records survive.
            let decoyID = try XCTUnwrap(Int64.fetchOne(db, sql: "SELECT show_id FROM item WHERE show_id != ? LIMIT 1", arguments: [originalID]))
            try db.execute(sql: "UPDATE show SET title = 'Reused ID', local_group_key = 'reused-id' WHERE id = ?", arguments: [originalID])
            try db.execute(sql: "INSERT INTO show(title,local_group_key) VALUES (?,?)", arguments: [original.scope.title, original.scope.localKey])
            let newID = db.lastInsertedRowID
            try db.execute(sql: "UPDATE item SET show_id = ? WHERE show_id = ?", arguments: [newID, originalID])
            try db.execute(sql: "UPDATE season SET show_id = ? WHERE show_id = ?", arguments: [newID, originalID])
            try db.execute(sql: "UPDATE item SET show_id = ? WHERE show_id = ?", arguments: [originalID, decoyID])
            try db.execute(sql: "UPDATE season SET show_id = ? WHERE show_id = ?", arguments: [originalID, decoyID])
            try db.execute(sql: "DELETE FROM show WHERE id = ?", arguments: [decoyID])
            try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier = ?", arguments: ["library-v13-repair-auto-delete-series-bindings"])
            return newID
        }
        let upgraded = LibraryFolderStore(databaseURL: db)
        let first = try await candidate(upgraded, files[0])
        let unrelated = try await candidate(upgraded, files[2])
        XCTAssertEqual(first.ruleID, original.id)
        XCTAssertEqual(first.scope.showID, newID)
        XCTAssertFalse(unrelated.enabled, "The reused numeric ID never inherits the old consent")
        let rebound = try state(db)
        XCTAssertEqual(rebound.pending, previous.pending, "Preserve the exact original requests; discard the unrelated episode")
        XCTAssertEqual(rebound.seasonStarts, previous.seasonStarts)
        XCTAssertEqual(rebound.seasonEnds, previous.seasonEnds)
        let now = completion.addingTimeInterval(60)
        _ = try await upgraded.recomputeAutoDelete(now: now)
        let requests = try state(db).pending
        XCTAssertEqual(requests.count, 2)
        XCTAssertTrue(requests.allSatisfy { $0.eligibility.ruleID == original.id && $0.due == completion.addingTimeInterval(3600) })
        XCTAssertEqual(Set(requests.map { $0.eligibility.proof.path }), Set(files.prefix(2).map(\.path)))
        let beforeDue = try await upgraded.processAutoDeleteDue(now: completion.addingTimeInterval(3599))
        XCTAssertTrue(beforeDue.deletedPaths.isEmpty)
        XCTAssertTrue(files.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
        // Simulate reopening after the original deadline was already overdue.
        for _ in 1...2 {
            let result = try await upgraded.processAutoDeleteDue(now: completion.addingTimeInterval(7200))
            XCTAssertEqual(result.deletedPaths.count, 1)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: files[0].path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: files[1].path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: files[2].path))
    }

    func testUnresolvedStaleSeriesScopeCannotLearnBoundariesFromReusedID() async throws {
        let (_, db, store, files) = try await fixture(["QA Show S01E01.mkv", "QA Show S01E02.mkv"])
        try await store.enableAutoDelete(candidate(store, files[0]), now: completion)
        try await mark(store, files, at: completion)
        let database = try LibraryDatabase(url: db, migrator: LibrarySchema.migrator)
        try await database.pool.write { db in
            var state = try LibraryAutoDeleteState.load(db)
            let rule = try XCTUnwrap(state.rules.first)
            let unknown = LibraryAutoDeleteScope(movieID: nil, showID: rule.scope.showID, title: "Gone Show", localKey: "gone-show", provider: nil, providerID: nil)
            state.rules = [.init(id: rule.id, scope: unknown, movieProof: nil, delayHours: rule.delayHours, gap: rule.gap)]
            state.seasonStarts = nil; state.seasonEnds = nil
            state.pending = []
            try state.save(db)
        }
        _ = try await store.recomputeAutoDelete(now: completion)
        let stale = try state(db)
        XCTAssertTrue(stale.pending.isEmpty)
        XCTAssertNil(stale.seasonStarts)
        XCTAssertNil(stale.seasonEnds)
        XCTAssertEqual(stale.rules.count, 1)
    }

    func testLastLocalEpisodeSchedulesAndNewEpisodesPreserveDeadline() async throws {
        let (_, db, store, files) = try await fixture((1...3).map { "QA Show/Season 01/QA Show S01E0\($0).mkv" })
        try await store.enableAutoDelete(candidate(store, files[0]), now: completion)
        try await mark(store, [files[0]], at: completion)
        XCTAssertTrue(try state(db).pending.isEmpty)
        try await mark(store, [files[1]], at: completion.addingTimeInterval(10))
        XCTAssertEqual(try state(db).pending.compactMap { $0.eligibility.episode }, [1])
        try await mark(store, [files[2]], at: completion.addingTimeInterval(20))
        let initial = try state(db).pending
        XCTAssertEqual(initial.compactMap { $0.eligibility.episode }, [1, 2, 3])
        let third = try XCTUnwrap(initial.first { $0.eligibility.episode == 3 })
        XCTAssertEqual(third.due, completion.addingTimeInterval(3620))
        let additions = (4...5).map { files[0].deletingLastPathComponent().appendingPathComponent("QA Show S01E0\($0).mkv") }
        for (index, file) in additions.enumerated() {
            try Data(repeating: UInt8(101 + index), count: 1_100_100 + index).write(to: file)
        }
        let reopened = LibraryFolderStore(databaseURL: db)
        _ = try await reopened.scan()
        try await mark(reopened, [additions[0]], at: completion.addingTimeInterval(30))
        XCTAssertEqual(try state(db).pending.compactMap { $0.eligibility.episode }, [1, 2, 3])
        XCTAssertEqual(try state(db).pending.first { $0.eligibility.episode == 3 }?.due, third.due)
        try await mark(reopened, [additions[1]], at: completion.addingTimeInterval(40))
        XCTAssertEqual(try state(db).pending.compactMap { $0.eligibility.episode }, [1, 2, 3, 4, 5])
        for remaining in (0...4).reversed() {
            let result = try await reopened.processAutoDeleteDue(now: completion.addingTimeInterval(4000))
            XCTAssertEqual(result.deletedPaths.count, 1)
            XCTAssertEqual(try state(db).rules.count, remaining > 0 ? 1 : 0)
        }
        XCTAssertTrue(try state(db).pending.isEmpty)
        XCTAssertNil(try state(db).deletedEpisodes)
        let seasonFolder = files[0].deletingLastPathComponent()
        XCTAssertFalse(FileManager.default.fileExists(atPath: seasonFolder.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: seasonFolder.deletingLastPathComponent().path), "Do not prune ancestor folders")
        let entries = try await reopened.autoDeleteEntries()
        XCTAssertTrue(entries.isEmpty)
        let database = try LibraryDatabase(url: db, migrator: LibrarySchema.migrator)
        try await database.pool.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM show"), 0)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM item"), 0)
        }
        _ = try await reopened.scan()
        let sixth = files[0].deletingLastPathComponent().appendingPathComponent("QA Show S01E06.mkv")
        try FileManager.default.createDirectory(at: sixth.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x73, count: 1_100_111).write(to: sixth)
        _ = try await reopened.scan()
        try await mark(reopened, [sixth], at: completion.addingTimeInterval(5000))
        let fresh = try await candidate(reopened, sixth)
        XCTAssertFalse(fresh.enabled, "A newly downloaded episode after the last deletion requires fresh consent")
        XCTAssertTrue(try state(db).pending.isEmpty)
        try await reopened.enableAutoDelete(fresh, now: completion.addingTimeInterval(5000))
        XCTAssertEqual(try state(db).pending.compactMap { $0.eligibility.episode }, [6])
    }

    func testFolderCleanupWaitsForDurablePurgeAndRetriesWithoutTouchingOtherContent() async throws {
        let (_, db, store, files) = try await fixture(["QA Show/QA Show S01E01.mkv"])
        let folder = files[0].deletingLastPathComponent()
        try await store.enableAutoDelete(candidate(store, files[0]), now: completion)
        try await mark(store, files, at: completion)
        let pool = try LibraryDatabase(url: db, migrator: LibrarySchema.migrator).pool
        try await pool.write { db in
            try db.execute(sql: "CREATE TRIGGER fixture_block_media_purge BEFORE DELETE ON media_file BEGIN SELECT RAISE(ABORT, 'fixture purge failure'); END")
        }
        let deleted = try await store.processAutoDeleteDue(now: completion.addingTimeInterval(3601))
        XCTAssertEqual(deleted.deletedPaths.count, 1)
        XCTAssertFalse(deleted.warnings.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: files[0].path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path), "Do not remove the folder before database cleanup commits")
        XCTAssertEqual(try state(db).rules.count, 1)
        try await pool.write { db in try db.execute(sql: "DROP TRIGGER fixture_block_media_purge") }
        _ = try await store.scan()
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        XCTAssertTrue(try state(db).rules.isEmpty)
    }

    func testAutomaticCleanupProtectsRootAndFoldersContainingAnyOtherContent() async throws {
        let (_, db, store, files) = try await fixture([
            "Root Show S01E01.mkv", "Hidden Show/Hidden Show S01E01.mkv",
            "Other Show/Other Show S01E01.mkv", "Empty Show/Empty Show S01E01.mkv"
        ])
        let hidden = files[1].deletingLastPathComponent().appendingPathComponent(".keep")
        let nested = files[2].deletingLastPathComponent().appendingPathComponent("Empty Child")
        try Data([9]).write(to: hidden)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        for file in files { try await store.enableAutoDelete(candidate(store, file), now: completion) }
        try await mark(store, files, at: completion)
        for _ in files {
            let result = try await store.processAutoDeleteDue(now: completion.addingTimeInterval(3601))
            XCTAssertEqual(result.deletedPaths.count, 1)
            XCTAssertTrue(result.warnings.isEmpty)
        }
        XCTAssertTrue(try state(db).rules.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: files[0].deletingLastPathComponent().path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: hidden.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: nested.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: files[3].deletingLastPathComponent().path))
    }

    func testConfirmedExternalLastEpisodeAbsenceExpiresRuleButOfflineDoesNot() async throws {
        let (_, db, store, files) = try await fixture(["QA Show S01E01.mkv", "QA Show S01E02.mkv"])
        try await store.enableAutoDelete(candidate(store, files[0]), now: completion)
        let original = try XCTUnwrap(state(db).rules.first)
        try FileManager.default.removeItem(at: files[0]); _ = try await store.scan()
        XCTAssertEqual(try state(db).rules.map(\.id), [original.id])
        let pool = try LibraryDatabase(url: db, migrator: LibrarySchema.migrator).pool
        try await pool.write { db in
            let folder = try XCTUnwrap(Row.fetchOne(db, sql: "SELECT id,last_known_path,bookmark,volume_uuid FROM library_folder"))
            let root = LibraryScanRoot(id: folder["id"], url: files[1].deletingLastPathComponent(), volume: folder["volume_uuid"])
            let offline = LibraryScanWalk.Result(root: root, reachable: false, complete: false, files: [])
            _ = try LibraryScanIndex.apply([.init(result: offline, registeredPath: folder["last_known_path"], bookmark: folder["bookmark"])], in: db)
            XCTAssertEqual(try LibraryAutoDeleteState.load(db).rules.map(\.id), [original.id])
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM media_file"), 1)
        }
        _ = try await store.scan()
        try FileManager.default.removeItem(at: files[1]); _ = try await store.scan()
        XCTAssertTrue(try state(db).rules.isEmpty)
        try await pool.read { db in XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM show"), 0) }
    }

    func testEmptyLegacyEnrollmentMigrationPreservesOfflineSeries() async throws {
        let (_, db, store, files) = try await fixture(["Old Show S01E01.mkv", "Offline Show S01E01.mkv"])
        for file in files { try await store.enableAutoDelete(candidate(store, file), now: completion) }
        let old = try await candidate(store, files[0]), offline = try await candidate(store, files[1])
        let pool = try LibraryDatabase(url: db, migrator: LibrarySchema.migrator).pool
        try await pool.write { db in
            // Emulate the prior version after a confirmed last-episode deletion.
            let oldShow = try XCTUnwrap(old.scope.showID)
            try db.execute(sql: "DELETE FROM media_file WHERE id = ?", arguments: [old.proof.mediaID])
            try db.execute(sql: "DELETE FROM item WHERE show_id = ?", arguments: [oldShow])
            try db.execute(sql: "DELETE FROM season WHERE show_id = ?", arguments: [oldShow])
            try db.execute(sql: "UPDATE media_file SET state = 'offline' WHERE id = ?", arguments: [offline.proof.mediaID])
            try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier = 'library-v18-expire-empty-series-rules'")
        }
        let upgraded = try state(db)
        XCTAssertEqual(upgraded.rules.map(\.id), [try XCTUnwrap(offline.ruleID)])
        let reopened = try LibraryDatabase(url: db, migrator: LibrarySchema.migrator)
        try await reopened.pool.read { db in
            XCTAssertEqual(try String.fetchAll(db, sql: "SELECT title FROM show ORDER BY title"), ["Offline Show"])
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM media_file WHERE state = 'offline'"), 1)
        }
    }

    func testLegacyRuleWithoutShowCannotReattachToNewDownloadAfterUpgrade() async throws {
        let (_, db, store, files) = try await fixture(["Gone Show S01E01.mkv"])
        try await store.enableAutoDelete(candidate(store, files[0]), now: completion)
        let original = try await candidate(store, files[0])
        let pool = try LibraryDatabase(url: db, migrator: LibrarySchema.migrator).pool
        try FileManager.default.removeItem(at: files[0])
        try await pool.write { db in
            // Old orphan cleanup removed the original show but left the rule.
            try db.execute(sql: "DELETE FROM media_file WHERE id = ?", arguments: [original.proof.mediaID])
            try db.execute(sql: "DELETE FROM item WHERE show_id = ?", arguments: [original.scope.showID])
            try db.execute(sql: "DELETE FROM season WHERE show_id = ?", arguments: [original.scope.showID])
            try db.execute(sql: "DELETE FROM show WHERE id = ?", arguments: [original.scope.showID])
            try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier = 'library-v18-expire-empty-series-rules'")
        }
        XCTAssertTrue(try state(db).rules.isEmpty)
        let new = files[0].deletingLastPathComponent().appendingPathComponent("Gone Show S01E02.mkv")
        try Data(repeating: 99, count: 1_100_111).write(to: new)
        let upgraded = LibraryFolderStore(databaseURL: db)
        _ = try await upgraded.scan()
        let candidate = try await candidate(upgraded, new)
        XCTAssertFalse(candidate.enabled)
        try await mark(upgraded, [new], at: completion.addingTimeInterval(100))
        XCTAssertTrue(try state(db).pending.isEmpty)
    }

    func testClassifiedEpisodePreservesRuleWhenOtherEpisodeIsPurged() async throws {
        let (_, db, store, files) = try await fixture(["QA Show S01E01.mkv", "QA Show S01E02.mkv"])
        try await store.enableAutoDelete(candidate(store, files[0]), now: completion)
        let original = try await candidate(store, files[0])
        let override = try await store.markNotMovieOrShow(.video(original.proof.mediaID))
        XCTAssertNotNil(override)
        try FileManager.default.removeItem(at: files[1]); _ = try await store.scan()
        XCTAssertEqual(try state(db).rules.map(\.id), [try XCTUnwrap(original.ruleID)])
        XCTAssertTrue(FileManager.default.fileExists(atPath: files[0].path))
        _ = try await store.resetOtherClassification(XCTUnwrap(override).id)
        let restored = try await candidate(store, files[0])
        XCTAssertEqual(restored.ruleID, original.ruleID)
        XCTAssertTrue(restored.enabled)
        XCTAssertTrue(try state(db).pending.isEmpty)
    }

    func testVerifiedCrossVolumeMovePreservesClassifiedEpisodeEnrollment() async throws {
        try await assertClassifiedCrossVolumeReconciliation(removesSource: true)
    }

    func testCrossVolumeCopyDoesNotInheritClassificationAssociation() async throws {
        try await assertClassifiedCrossVolumeReconciliation(removesSource: false)
    }

    func testVerifiedCrossVolumeMoveWithSourceReplacementPreservesClassificationAssociation() async throws {
        try await assertClassifiedCrossVolumeReconciliation(removesSource: true, replacesSource: true)
    }

    func testVerifiedCrossVolumeMoveWithoutDestinationResourceIDPreservesEnrollment() async throws {
        try await assertClassifiedCrossVolumeReconciliation(removesSource: true, missingDestinationID: true)
    }

    func testVerifiedCrossVolumeMoveWithoutSourceResourceIDPreservesEnrollment() async throws {
        try await assertClassifiedCrossVolumeReconciliation(removesSource: true, missingSourceID: true)
    }

    func testVerifiedCrossVolumeMoveWithoutEitherResourceIDPreservesEnrollment() async throws {
        try await assertClassifiedCrossVolumeReconciliation(removesSource: true, missingSourceID: true, missingDestinationID: true)
    }

    func testCrossVolumeCopyWithoutDestinationResourceIDDoesNotInheritAssociation() async throws {
        try await assertClassifiedCrossVolumeReconciliation(removesSource: false, missingDestinationID: true)
    }

    func testVerifiedSameVolumeMoveWithoutSourceResourceIDPreservesEnrollment() async throws {
        try await assertClassifiedCrossVolumeReconciliation(removesSource: true, missingSourceID: true, sameVolume: true)
    }

    func testVerifiedSameVolumeMoveWithoutDestinationResourceIDPreservesEnrollment() async throws {
        try await assertClassifiedCrossVolumeReconciliation(removesSource: true, missingDestinationID: true, sameVolume: true)
    }

    func testVerifiedMoveWithoutDestinationVolumeOrResourceIDPreservesEnrollment() async throws {
        try await assertClassifiedCrossVolumeReconciliation(removesSource: true, missingDestinationID: true, missingDestinationVolume: true)
    }

    func testVerifiedMoveWithoutSourceVolumeOrResourceIDPreservesEnrollment() async throws {
        try await assertClassifiedCrossVolumeReconciliation(removesSource: true, missingSourceID: true, missingSourceVolume: true)
    }

    func testVerifiedDetachedCrossVolumeMovePreservesEnrollment() async throws {
        try await assertClassifiedCrossVolumeReconciliation(removesSource: true, replacesSource: true, detachesSource: true)
    }

    func testVerifiedDetachedCrossVolumeMoveWithoutDestinationIDPreservesEnrollment() async throws {
        try await assertClassifiedCrossVolumeReconciliation(removesSource: true, replacesSource: true,
            missingDestinationID: true, detachesSource: true)
    }

    func testVerifiedDetachedMoveIntoPreviouslyIndexedDestinationPreservesEnrollment() async throws {
        try await assertClassifiedCrossVolumeReconciliation(removesSource: true, replacesSource: true,
            detachesSource: true, preindexesDestination: true)
    }

    func testVerifiedDetachedMoveWithDifferentModificationTimePreservesEnrollment() async throws {
        try await assertClassifiedCrossVolumeReconciliation(removesSource: true, replacesSource: true,
            detachesSource: true, changesDestinationTime: true)
    }

    func testDetachedCopyWithoutVacatedSourceDoesNotTransferAssociation() async throws {
        try await assertClassifiedCrossVolumeReconciliation(removesSource: false, detachesSource: true)
    }

    private func assertClassifiedCrossVolumeReconciliation(removesSource: Bool, replacesSource: Bool = false,
                                                           missingSourceID: Bool = false, missingDestinationID: Bool = false,
                                                           sameVolume: Bool = false, missingSourceVolume: Bool = false,
                                                           missingDestinationVolume: Bool = false, detachesSource: Bool = false,
                                                           preindexesDestination: Bool = false, changesDestinationTime: Bool = false) async throws {
        let (root, db, store, files) = try await fixture(["QA Show S01E01.mkv"])
        let destination = root.appendingPathComponent("OtherVolume")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        try await store.add(destination)
        // Use a fixed whole-second mtime so the original and the copied
        // file have identical timestamps even on filesystem rounding.
        let modification = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: modification], ofItemAtPath: files[0].path)
        _ = try await store.scan()
        try await store.enableAutoDelete(candidate(store, files[0]), now: completion)
        let original = try await candidate(store, files[0])
        let pool = try LibraryDatabase(url: db, migrator: LibrarySchema.migrator).pool
        if missingSourceID || missingSourceVolume {
            try await pool.write { db in
                if missingSourceID {
                    try db.execute(sql: "UPDATE media_file SET file_resource_id=NULL WHERE id=?", arguments: [original.proof.mediaID])
                }
                if missingSourceVolume {
                    try db.execute(sql: "UPDATE library_folder SET volume_uuid=NULL WHERE id=(SELECT folder_id FROM media_file WHERE id=?)", arguments: [original.proof.mediaID])
                }
            }
        }
        let originalResource = missingSourceID ? nil : original.proof.resourceID
        let classification = try await store.markNotMovieOrShow(.video(original.proof.mediaID))
        let override = try XCTUnwrap(classification)
        if detachesSource {
            try await store.remove(original.proof.folderID)
            XCTAssertEqual(try state(db).rules.map(\.id), [try XCTUnwrap(original.ruleID)])
        }
        let moved = destination.appendingPathComponent(files[0].lastPathComponent)
        try FileManager.default.copyItem(at: files[0], to: moved)
        try FileManager.default.setAttributes([.modificationDate: changesDestinationTime ? modification.addingTimeInterval(100) : modification], ofItemAtPath: moved.path)
        if removesSource { try FileManager.default.removeItem(at: files[0]) }
        if replacesSource { try Data(repeating: 90, count: 1_100_111).write(to: files[0]) }
        let destinationPreindexedID: Int64?
        if preindexesDestination {
            _ = try await store.scan()
            let rows = try await store.indexedVideos()
            destinationPreindexedID = try XCTUnwrap(rows.first { $0.relativePath == moved.lastPathComponent }).id
            XCTAssertNotEqual(destinationPreindexedID, original.proof.mediaID)
        } else { destinationPreindexedID = nil }
        let survivingID = destinationPreindexedID ?? original.proof.mediaID
        if detachesSource {
            let source = files[0].deletingLastPathComponent()
            try await store.add(source)
            // The unrelated replacement must not make the old series appear
            // to survive independently of its actual classified episode.
            let folders = try await store.folders()
            if replacesSource {
                try await store.setHint(.other, for: XCTUnwrap(folders.first { $0.path == source.path }).id)
            }
        }
        try await pool.write { db in
            let folders = try Row.fetchAll(db, sql: "SELECT id,last_known_path,bookmark,volume_uuid FROM library_folder")
            let inputs = try folders.map { row -> LibraryScanIndex.Input in
                let id: Int64 = row["id"], path: String = row["last_known_path"]
                let url = URL(fileURLWithPath: path)
                let walk = try LibraryScanWalk.walk(.init(id: id, url: url, volume: nil), control: LibraryScanControl())
                let isDestination = path == destination.path
                let volume: String? = isDestination && missingDestinationVolume ? nil :
                    (isDestination && !sameVolume ? "simulated-destination-volume" : row["volume_uuid"])
                let files = isDestination && missingDestinationID ? walk.files.map {
                    LibraryScanWalk.File(path: $0.path, size: $0.size, mtime: $0.mtime,
                        resourceID: nil, fingerprint: $0.fingerprint, finderAddedAt: $0.finderAddedAt)
                } : walk.files
                let result = LibraryScanWalk.Result(root: .init(id: id, url: url, volume: volume),
                    reachable: walk.reachable, complete: walk.complete, files: files)
                return .init(result: result, registeredPath: path, bookmark: row["bookmark"])
            }
            _ = try LibraryScanIndex.apply(inputs, in: db)
            let row = try XCTUnwrap(Row.fetchOne(db, sql: """
                SELECT m.id,m.file_resource_id FROM media_file m JOIN library_folder f ON f.id=m.folder_id
                WHERE f.last_known_path=?
                """, arguments: [destination.path]))
            let destinationID: Int64 = row["id"]
            if missingDestinationID { XCTAssertNil(row["file_resource_id"] as Data?) }
            else { XCTAssertNotEqual(row["file_resource_id"] as Data?, originalResource) }
            let block = try XCTUnwrap(LibraryAutoDeleteState.load(db).classificationBlocks?.values.first?.first)
            XCTAssertEqual(block.mediaID, survivingID)
            XCTAssertTrue(try block.hasSurvivingEvidence(in: db))
            if removesSource {
                XCTAssertEqual(destinationID, survivingID)
                XCTAssertEqual(block.resourceID, row["file_resource_id"] as Data?)
            } else {
                XCTAssertNotEqual(destinationID, original.proof.mediaID)
                XCTAssertEqual(block.resourceID, originalResource)
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM media_file"), 2)
            }
            // Use the same pruning step as the ordinary scan while the
            // simulated observations are still present in the database.
            try LibraryFolderStore.pruneRestoredClassificationBlocks(in: db)
        }
        XCTAssertEqual(try state(db).rules.map(\.id), [try XCTUnwrap(original.ruleID)])
        _ = try await store.resetOtherClassification(override.id)
        // Restore genuine filesystem observations after resetting the override.
        _ = try await store.scan()
        let restored = try await candidate(store, removesSource ? moved : files[0])
        XCTAssertEqual(restored.ruleID, original.ruleID)
        XCTAssertEqual(restored.proof.mediaID, survivingID)
        XCTAssertTrue(restored.enabled)
        XCTAssertTrue(try state(db).pending.isEmpty)
    }

    func testRemovingLastClassifiedPhysicalEpisodeExpiresRuleAndAssociation() async throws {
        let (_, db, store, files) = try await fixture(["QA Show S01E01.mkv", "QA Show S01E02.mkv"])
        try await store.enableAutoDelete(candidate(store, files[0]), now: completion)
        let original = try await candidate(store, files[0])
        _ = try await store.markNotMovieOrShow(.video(original.proof.mediaID))
        try FileManager.default.removeItem(at: files[1]); _ = try await store.scan()
        XCTAssertEqual(try state(db).rules.count, 1)
        XCTAssertNotNil(try state(db).classificationBlocks)
        try FileManager.default.removeItem(at: files[0]); _ = try await store.scan()
        XCTAssertTrue(try state(db).rules.isEmpty)
        XCTAssertNil(try state(db).classificationBlocks)
        let new = files[0].deletingLastPathComponent().appendingPathComponent("QA Show S01E03.mkv")
        try Data(repeating: 90, count: 1_100_111).write(to: new); _ = try await store.scan()
        let fresh = try await candidate(store, new)
        XCTAssertFalse(fresh.enabled)
    }

    func testClassifiedSurvivingEpisodeKeepsEnrollmentAcrossUnregistrationAndReset() async throws {
        let (_, db, store, files) = try await fixture(["QA Show S01E01.mkv", "QA Show S01E02.mkv"])
        try await store.enableAutoDelete(candidate(store, files[0]), now: completion)
        let original = try await candidate(store, files[0])
        let override = try await store.markNotMovieOrShow(.video(original.proof.mediaID))
        try FileManager.default.removeItem(at: files[1]); _ = try await store.scan()
        let folders = try await store.folders()
        try await store.remove(try XCTUnwrap(folders.first?.id))
        XCTAssertEqual(try state(db).rules.count, 1)
        try await store.add(files[0].deletingLastPathComponent()); _ = try await store.scan()
        _ = try await store.resetOtherClassification(XCTUnwrap(override).id)
        let restored = try await candidate(store, files[0])
        XCTAssertEqual(restored.ruleID, original.ruleID)
        XCTAssertEqual(restored.proof.mediaID, original.proof.mediaID)
        XCTAssertNil(try state(db).classificationBlocks)
    }

    func testRemovingOverlappingRegistrationPreservesClassifiedAliasEnrollment() async throws {
        let (_, db, store, files) = try await fixture(["Nested/QA Show S01E01.mkv"])
        try await store.enableAutoDelete(candidate(store, files[0]), now: completion)
        let original = try await candidate(store, files[0])
        let classification = try await store.markNotMovieOrShow(.video(original.proof.mediaID))
        let override = try XCTUnwrap(classification)
        let nested = files[0].deletingLastPathComponent()
        try await store.add(nested)
        _ = try await store.scan()
        try await store.remove(original.proof.folderID)
        let pool = try LibraryDatabase(url: db, migrator: LibrarySchema.migrator).pool
        try await pool.read { db in
            let survivor = try XCTUnwrap(Int64.fetchOne(db, sql: "SELECT id FROM media_file WHERE folder_id IS NOT NULL"))
            XCTAssertNotEqual(survivor, original.proof.mediaID)
            let association = try XCTUnwrap(LibraryAutoDeleteState.load(db).classificationBlocks?.values.first?.first)
            XCTAssertEqual(association.mediaID, survivor)
            XCTAssertTrue(try association.hasSurvivingEvidence(in: db))
        }
        _ = try await store.scan()
        XCTAssertEqual(try state(db).rules.map(\.id), [try XCTUnwrap(original.ruleID)])
        _ = try await store.resetOtherClassification(override.id)
        let restored = try await candidate(store, files[0])
        XCTAssertEqual(restored.ruleID, original.ruleID)
        XCTAssertTrue(restored.enabled)
    }

    func testMissingShowMigrationRetainsOnlyVerifiedClassificationEvidence() async throws {
        let (_, db, store, files) = try await fixture(["QA Show S01E01.mkv"])
        try await store.enableAutoDelete(candidate(store, files[0]), now: completion)
        let original = try await candidate(store, files[0])
        let override = try await store.markNotMovieOrShow(.video(original.proof.mediaID))
        let pool = try LibraryDatabase(url: db, migrator: LibrarySchema.migrator).pool
        try await pool.write { db in
            try db.execute(sql: "DELETE FROM show WHERE id = ?", arguments: [original.scope.showID])
            try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier = 'library-v18-expire-empty-series-rules'")
        }
        XCTAssertEqual(try state(db).rules.map(\.id), [try XCTUnwrap(original.ruleID)])
        let reopened = LibraryFolderStore(databaseURL: db)
        _ = try await reopened.resetOtherClassification(XCTUnwrap(override).id)
        let restored = try await candidate(reopened, files[0])
        XCTAssertEqual(restored.ruleID, original.ruleID)
    }

    func testDisplacedDetachedEpisodeDoesNotKeepRuleAfterReplacementPermanentDeletion() async throws {
        let (_, db, store, files) = try await fixture(["QA Show S01E01.mkv"])
        try await store.enableAutoDelete(candidate(store, files[0]), now: completion)
        let original = try await candidate(store, files[0])
        let pool = try LibraryDatabase(url: db, migrator: LibrarySchema.migrator).pool
        try await pool.write { db in
            try db.execute(sql: "INSERT INTO playback_state (media_file_id,position,duration,updated_at) VALUES (?,42,2000,1)", arguments: [original.proof.mediaID])
        }
        try await store.remove(original.proof.folderID)
        try Data(repeating: 99, count: 1_100_111).write(to: files[0], options: .atomic)
        try await store.add(files[0].deletingLastPathComponent())
        _ = try await store.scan()
        let replacement = try await candidate(store, files[0])
        XCTAssertNotEqual(replacement.proof.mediaID, original.proof.mediaID)
        XCTAssertEqual(replacement.ruleID, original.ruleID)
        let rows = try await store.indexedVideos()
        let video = try XCTUnwrap(rows.first { $0.id == replacement.proof.mediaID })
        let folders = try await store.folders()
        let plan = try await store.prepareDiskRemoval(.video(video.id), expected: [video],
            folderPaths: Dictionary(uniqueKeysWithValues: folders.map { ($0.id, $0.path) }))
        let result = try await store.removeDiskFiles(plan, action: .permanent)
        XCTAssertEqual(result.permanentlyDeletedPaths.count, 1)
        XCTAssertTrue(try state(db).rules.isEmpty)
        try await pool.read { db in
            XCTAssertEqual(try Double.fetchOne(db, sql: "SELECT position FROM playback_state WHERE media_file_id=?", arguments: [original.proof.mediaID]), 42)
        }
        // No empty scan between permanent deletion and a fresh download.
        let new = files[0].deletingLastPathComponent().appendingPathComponent("QA Show S01E02.mkv")
        try Data(repeating: 45, count: 1_100_020).write(to: new)
        _ = try await store.scan()
        let fresh = try await candidate(store, new)
        XCTAssertFalse(fresh.enabled)
        try await mark(store, [new], at: completion.addingTimeInterval(100))
        XCTAssertTrue(try state(db).pending.isEmpty)
        try await pool.read { db in
            XCTAssertEqual(try Double.fetchOne(db, sql: "SELECT position FROM playback_state WHERE media_file_id=?", arguments: [original.proof.mediaID]), 42)
            XCTAssertEqual(try Bool.fetchOne(db, sql: "SELECT detached_displaced FROM media_file WHERE id=?", arguments: [original.proof.mediaID]), true)
        }
    }

    func testAmbiguousDetachedCopiesDoNotKeepRuleAfterEveryVersionIsPermanentlyDeleted() async throws {
        try await assertAmbiguousDetachedVersionsExpireAfterDeletion(linked: false, deleteSeparately: false)
    }

    func testPreviouslyIndexedDetachedCopiesExpireAfterLastVersionIsDeleted() async throws {
        try await assertAmbiguousDetachedVersionsExpireAfterDeletion(linked: false, deleteSeparately: true, indexCopiesFirst: true)
    }

    func testAmbiguousDetachedHardLinksExpireOnlyAfterLastPhysicalPathIsDeleted() async throws {
        try await assertAmbiguousDetachedVersionsExpireAfterDeletion(linked: true, deleteSeparately: true)
    }

    func testAmbiguousDetachedHardLinksWithVacatedSourceExpireAfterLastPathIsDeleted() async throws {
        try await assertAmbiguousDetachedVersionsExpireAfterDeletion(linked: true, deleteSeparately: true, replaceSource: false)
    }

    private func assertAmbiguousDetachedVersionsExpireAfterDeletion(linked: Bool, deleteSeparately: Bool,
                                                                      replaceSource: Bool = true, indexCopiesFirst: Bool = false) async throws {
        let (root, db, store, files) = try await fixture(["QA Show S01E01.mkv"])
        try await store.enableAutoDelete(candidate(store, files[0]), now: completion)
        let original = try await candidate(store, files[0])
        let pool = try LibraryDatabase(url: db, migrator: LibrarySchema.migrator).pool
        try await pool.write { db in
            try db.execute(sql: "INSERT INTO playback_state (media_file_id,position,duration,updated_at) VALUES (?,42,2000,1)", arguments: [original.proof.mediaID])
        }
        try await store.remove(original.proof.folderID)
        for name in ["Copy A", "Copy B"] {
            let folder = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let destination = folder.appendingPathComponent(files[0].lastPathComponent)
            if linked {
                try FileManager.default.linkItem(at: files[0], to: destination)
            } else {
                try FileManager.default.copyItem(at: files[0], to: destination)
            }
            try await store.add(folder)
        }
        if indexCopiesFirst {
            _ = try await store.scan()
            XCTAssertEqual(try state(db).rules.map(\.id), [try XCTUnwrap(original.ruleID)])
        }
        if replaceSource {
            try Data(repeating: 99, count: 1_100_111).write(to: files[0], options: .atomic)
        } else {
            try FileManager.default.removeItem(at: files[0])
        }
        try await store.add(files[0].deletingLastPathComponent())
        _ = try await store.scan()
        let rows = try await store.indexedVideos()
        XCTAssertEqual(rows.count, replaceSource ? 3 : 2)
        XCTAssertFalse(rows.contains { $0.id == original.proof.mediaID })
        XCTAssertEqual(try state(db).rules.map(\.id), [try XCTUnwrap(original.ruleID)])
        try await pool.read { db in
            XCTAssertEqual(try Bool.fetchOne(db, sql: "SELECT detached_displaced FROM media_file WHERE id=?", arguments: [original.proof.mediaID]), true)
        }
        let folders = try await store.folders()
        let paths = Dictionary(uniqueKeysWithValues: folders.map { ($0.id, $0.path) })
        if deleteSeparately {
            for (index, row) in rows.enumerated() {
                let plan = try await store.prepareDiskRemoval(.video(row.id), expected: [row], folderPaths: paths)
                let result = try await store.removeDiskFiles(plan, action: .permanent)
                XCTAssertEqual(result.permanentlyDeletedPaths.count, 1)
                if index < rows.count - 1 {
                    XCTAssertEqual(try state(db).rules.map(\.id), [try XCTUnwrap(original.ruleID)])
                }
            }
        } else {
            let show = try XCTUnwrap(original.scope.showID)
            let plan = try await store.prepareDiskRemoval(.show(show), expected: rows, folderPaths: paths)
            let result = try await store.removeDiskFiles(plan, action: .permanent)
            XCTAssertEqual(result.permanentlyDeletedPaths.count, rows.count)
        }
        XCTAssertTrue(try state(db).rules.isEmpty)
        let new = files[0].deletingLastPathComponent().appendingPathComponent("QA Show S01E02.mkv")
        try Data(repeating: 45, count: 1_100_020).write(to: new)
        _ = try await store.scan()
        let fresh = try await candidate(store, new)
        XCTAssertFalse(fresh.enabled)
        try await mark(store, [new], at: completion.addingTimeInterval(100))
        XCTAssertTrue(try state(db).pending.isEmpty)
        try await pool.read { db in
            XCTAssertEqual(try Double.fetchOne(db, sql: "SELECT position FROM playback_state WHERE media_file_id=?", arguments: [original.proof.mediaID]), 42)
        }
    }

    func testDisplacedFormerlyDetachedStandaloneHistoryDoesNotKeepRule() async throws {
        try await assertFormerlyDetachedStandaloneHistoryDoesNotKeepRule(replace: true)
    }

    func testConfirmedAbsentStandaloneHistoryDoesNotKeepRule() async throws {
        try await assertFormerlyDetachedStandaloneHistoryDoesNotKeepRule(replace: false)
    }

    func testConfirmedAbsentClassifiedStandaloneHistoryDoesNotKeepRule() async throws {
        try await assertFormerlyDetachedStandaloneHistoryDoesNotKeepRule(replace: false, classified: true)
    }

    func testRestoredStandalonePlaybackPreservesSeriesEnrollment() async throws {
        try await assertFormerlyDetachedStandaloneHistoryDoesNotKeepRule(replace: false, restore: true)
    }

    func testRestoredClassifiedStandalonePlaybackPreservesSeriesEnrollment() async throws {
        try await assertFormerlyDetachedStandaloneHistoryDoesNotKeepRule(replace: false, classified: true, restore: true)
    }

    func testResetDisplacedStandaloneClassificationBeforeRestorationPreservesEnrollment() async throws {
        try await assertFormerlyDetachedStandaloneHistoryDoesNotKeepRule(replace: false, classified: true, restore: true, resetBeforeRestore: true)
    }

    func testRestorationAfterExpiryDoesNotRecreateSeriesEnrollment() async throws {
        try await assertFormerlyDetachedStandaloneHistoryDoesNotKeepRule(replace: false, restore: true, afterExpiry: true)
    }

    private func assertFormerlyDetachedStandaloneHistoryDoesNotKeepRule(replace: Bool, classified: Bool = false,
                                                                      restore: Bool = false, afterExpiry: Bool = false,
                                                                      resetBeforeRestore: Bool = false) async throws {
        let (root, db, store, files) = try await fixture(["QA Show S01E01.mkv"])
        try await store.enableAutoDelete(candidate(store, files[0]), now: completion)
        let original = try await candidate(store, files[0])
        let override = classified ? try await store.markNotMovieOrShow(.video(original.proof.mediaID)) : nil
        if classified { XCTAssertNotNil(override) }
        let folder = files[0].deletingLastPathComponent()
        let outside = root.appendingPathComponent("Outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
        try await store.remove(original.proof.folderID)
        let moved = outside.appendingPathComponent(files[0].lastPathComponent)
        try FileManager.default.moveItem(at: files[0], to: moved)
        try Data(repeating: 99, count: 1_100_111).write(to: files[0])
        try await store.add(folder)
        _ = try await store.scan()
        let pool = try LibraryDatabase(url: db, migrator: LibrarySchema.migrator).pool
        let playback = LibraryPlaybackStore(pool: pool)
        _ = try playback.bindPlayback(for: files[0].path)
        let (binding, _) = try playback.bindPlayback(for: moved.path)
        XCTAssertEqual(binding.id, original.proof.mediaID)
        try playback.savePosition(for: moved.path, position: 42, duration: 2000, binding: binding)
        try await pool.read { db in
            XCTAssertEqual(try Bool.fetchOne(db, sql: "SELECT playback_detached FROM media_file WHERE id=?", arguments: [original.proof.mediaID]), false)
            XCTAssertEqual(try Bool.fetchOne(db, sql: "SELECT detached_displaced FROM media_file WHERE id=?", arguments: [original.proof.mediaID]), false)
        }
        // The recovered standalone identity is either displaced or deleted
        // externally. Scanning an unrelated root alone is not proof of loss.
        let trash = root.appendingPathComponent("Synthetic Trash")
        if replace {
            try Data(repeating: 77, count: 1_100_222).write(to: moved, options: .atomic)
        } else if restore {
            try FileManager.default.moveItem(at: moved, to: trash)
        } else {
            try FileManager.default.removeItem(at: moved)
        }
        _ = try await store.scan()
        XCTAssertEqual(try state(db).rules.map(\.id), [try XCTUnwrap(original.ruleID)])
        try await pool.read { db in
            XCTAssertEqual(try Bool.fetchOne(db, sql: "SELECT detached_displaced FROM media_file WHERE id=?", arguments: [original.proof.mediaID]), false)
        }
        try await store.add(outside)
        let registered = try await store.folders()
        let outsideID = try XCTUnwrap(registered.first { $0.path == outside.path }?.id)
        _ = try await store.scan(outsideID)
        try await pool.read { db in
            XCTAssertEqual(try Bool.fetchOne(db, sql: "SELECT detached_displaced FROM media_file WHERE id=?", arguments: [original.proof.mediaID]), false)
        }
        _ = try await store.scan()
        try await pool.read { db in
            XCTAssertEqual(try Bool.fetchOne(db, sql: "SELECT detached_displaced FROM media_file WHERE id=?", arguments: [original.proof.mediaID]), true)
        }
        if restore {
            try await store.remove(outsideID)
            // An old playback checkpoint cannot prove that a missing file
            // has returned. Restore from an isolated synthetic Trash and
            // open the exact original bytes at their same-volume pathname.
            try playback.savePosition(for: moved.path, position: 42, duration: 2000, binding: binding)
            try await pool.read { db in
                XCTAssertTrue(try XCTUnwrap(Bool.fetchOne(db, sql: "SELECT detached_displaced FROM media_file WHERE id=?", arguments: [original.proof.mediaID])))
            }
            if resetBeforeRestore, let override {
                let changed = try await store.resetOtherClassification(override.id)
                XCTAssertEqual(changed, 1)
                try await pool.read { db in
                    let block = try XCTUnwrap(LibraryAutoDeleteState.load(db).classificationBlocks?.values.first?.first)
                    XCTAssertFalse(try block.hasSurvivingEvidence(in: db))
                    XCTAssertTrue(try block.hasSurvivingEvidence(in: db, allowDisplacedHistory: true))
                }
            }
            if !afterExpiry {
                // A different encode at the exact path is not restoration.
                try Data(repeating: 200, count: 1_100_500).write(to: moved)
                let (unrelated, _) = try playback.bindPlayback(for: moved.path)
                XCTAssertNotEqual(unrelated.id, original.proof.mediaID)
                try await pool.read { db in
                    XCTAssertEqual(try Bool.fetchOne(db, sql: "SELECT detached_displaced FROM media_file WHERE id=?", arguments: [original.proof.mediaID]), true)
                }
                try FileManager.default.removeItem(at: moved)
                try FileManager.default.moveItem(at: trash, to: moved)
                let (restored, history) = try playback.bindPlayback(for: moved.path)
                XCTAssertEqual(restored.id, original.proof.mediaID)
                XCTAssertEqual(history?.position, 42)
                try await pool.read { db in
                    XCTAssertEqual(try Bool.fetchOne(db, sql: "SELECT detached_displaced FROM media_file WHERE id=?", arguments: [original.proof.mediaID]), false)
                }
            }
        }
        if let override, !restore {
            // Resetting a confirmed-absent unregistered file must keep its
            // history distinct from physical survival, not create consent.
            try await store.remove(outsideID)
            let changed = try await store.resetOtherClassification(override.id)
            XCTAssertEqual(changed, 1)
            try await pool.read { db in
                let block = try XCTUnwrap(LibraryAutoDeleteState.load(db).classificationBlocks?.values.first?.first)
                XCTAssertEqual(block.mediaID, original.proof.mediaID)
                XCTAssertFalse(try block.hasSurvivingEvidence(in: db))
                XCTAssertTrue(try block.hasSurvivingEvidence(in: db, allowDisplacedHistory: true))
            }
        }
        let rows = try await store.indexedVideos()
        let folders = try await store.folders()
        for row in rows {
            let plan = try await store.prepareDiskRemoval(.video(row.id), expected: [row],
                folderPaths: Dictionary(uniqueKeysWithValues: folders.map { ($0.id, $0.path) }))
            let result = try await store.removeDiskFiles(plan, action: .permanent)
            XCTAssertEqual(result.permanentlyDeletedPaths.count, 1)
        }
        if restore && !afterExpiry {
            XCTAssertTrue(FileManager.default.fileExists(atPath: moved.path))
            XCTAssertEqual(try state(db).rules.map(\.id), [try XCTUnwrap(original.ruleID)])
            if let override, !resetBeforeRestore {
                // Reset while the surviving original is still outside the
                // Library. No parser/regrouping has run for it yet.
                let changed = try await store.resetOtherClassification(override.id)
                XCTAssertEqual(changed, 1)
                XCTAssertEqual(try state(db).rules.map(\.id), [try XCTUnwrap(original.ruleID)])
                try await pool.read { db in
                    let block = try XCTUnwrap(LibraryAutoDeleteState.load(db).classificationBlocks?.values.first?.first)
                    XCTAssertEqual(block.mediaID, original.proof.mediaID)
                    XCTAssertTrue(try block.hasSurvivingEvidence(in: db))
                }
            }
            try await store.add(outside)
            _ = try await store.scan()
            let restored = try await candidate(store, moved)
            XCTAssertEqual(restored.ruleID, original.ruleID)
            XCTAssertTrue(restored.enabled)
            return
        }
        XCTAssertTrue(try state(db).rules.isEmpty)
        if afterExpiry {
            try FileManager.default.moveItem(at: trash, to: moved)
            let (restored, history) = try playback.bindPlayback(for: moved.path)
            XCTAssertEqual(restored.id, original.proof.mediaID)
            XCTAssertEqual(history?.position, 42)
            try await store.add(outside)
            _ = try await store.scan()
            let restoredCandidate = try await candidate(store, moved)
            XCTAssertFalse(restoredCandidate.enabled)
            XCTAssertTrue(try state(db).rules.isEmpty)
            return
        }
        let new = folder.appendingPathComponent("QA Show S01E02.mkv")
        try Data(repeating: 45, count: 1_100_020).write(to: new)
        _ = try await store.scan()
        let fresh = try await candidate(store, new)
        XCTAssertFalse(fresh.enabled)
        try await mark(store, [new], at: completion.addingTimeInterval(100))
        XCTAssertTrue(try state(db).pending.isEmpty)
        try await pool.read { db in
            XCTAssertEqual(try Double.fetchOne(db, sql: "SELECT position FROM playback_state WHERE media_file_id=?", arguments: [original.proof.mediaID]), 42)
        }
    }

    func testPartialScanDoesNotRetireUnresolvedDetachedEpisode() async throws {
        let (root, db, store, files) = try await fixture(["QA Show S01E01.mkv"])
        let original = try await candidate(store, files[0])
        try await store.enableAutoDelete(original, now: completion)
        let other = root.appendingPathComponent("Other Registered Folder")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
        try await store.add(other)
        try await store.remove(original.proof.folderID)
        try Data(repeating: 99, count: 1_100_111).write(to: files[0], options: .atomic)
        let source = files[0].deletingLastPathComponent()
        try await store.add(source)
        let folders = try await store.folders()
        let sourceID = try XCTUnwrap(folders.first { $0.path == source.path }).id
        try await store.setHint(.other, for: sourceID)
        let pool = try LibraryDatabase(url: db, migrator: LibrarySchema.migrator).pool
        _ = try await store.scan(sourceID)
        XCTAssertEqual(try state(db).rules.count, 1)
        try await pool.read { db in
            XCTAssertEqual(try Bool.fetchOne(db, sql: "SELECT detached_displaced FROM media_file WHERE id=?", arguments: [original.proof.mediaID]), false)
        }
        _ = try await store.scan()
        XCTAssertTrue(try state(db).rules.isEmpty)
        try await pool.read { db in
            XCTAssertEqual(try Bool.fetchOne(db, sql: "SELECT detached_displaced FROM media_file WHERE id=?", arguments: [original.proof.mediaID]), true)
        }
    }

    func testDisplacedDetachedClassificationCanRecoverOnLaterVerifiedMove() async throws {
        let (root, db, store, files) = try await fixture(["QA Show S01E01.mkv", "QA Show S01E02.mkv"])
        try await store.enableAutoDelete(candidate(store, files[0]), now: completion)
        let original = try await candidate(store, files[0])
        let classification = try await store.markNotMovieOrShow(.video(original.proof.mediaID))
        let override = try XCTUnwrap(classification)
        let source = files[0].deletingLastPathComponent()
        let outside = root.appendingPathComponent("Previously Unregistered")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
        try await store.remove(original.proof.folderID)
        let moved = outside.appendingPathComponent(files[0].lastPathComponent)
        try FileManager.default.moveItem(at: files[0], to: moved)
        try Data(repeating: 99, count: 1_100_111).write(to: files[0], options: .atomic)
        try await store.add(source)
        _ = try await store.scan()
        let pool = try LibraryDatabase(url: db, migrator: LibrarySchema.migrator).pool
        try await pool.read { db in
            XCTAssertEqual(try Bool.fetchOne(db, sql: "SELECT detached_displaced FROM media_file WHERE id=?", arguments: [original.proof.mediaID]), true)
            let association = try XCTUnwrap(LibraryAutoDeleteState.load(db).classificationBlocks?.values.first?.first)
            XCTAssertFalse(try association.hasSurvivingEvidence(in: db))
            XCTAssertTrue(try association.hasSurvivingEvidence(in: db, allowDisplacedHistory: true))
        }
        XCTAssertEqual(try state(db).rules.map(\.id), [try XCTUnwrap(original.ruleID)])
        try await store.add(outside)
        _ = try await store.scan()
        try await pool.read { db in
            XCTAssertEqual(try Bool.fetchOne(db, sql: "SELECT detached_displaced FROM media_file WHERE id=?", arguments: [original.proof.mediaID]), false)
            let association = try XCTUnwrap(LibraryAutoDeleteState.load(db).classificationBlocks?.values.first?.first)
            XCTAssertEqual(association.mediaID, original.proof.mediaID)
            XCTAssertTrue(try association.hasSurvivingEvidence(in: db))
        }
        for file in files { try FileManager.default.removeItem(at: file) }
        _ = try await store.scan()
        XCTAssertEqual(try state(db).rules.map(\.id), [try XCTUnwrap(original.ruleID)])
        _ = try await store.resetOtherClassification(override.id)
        let restored = try await candidate(store, moved)
        XCTAssertEqual(restored.ruleID, original.ruleID)
        XCTAssertTrue(restored.enabled)
    }

    func testRetiredPlaybackHistoryDoesNotKeepSeriesRuleAfterLastRealFilePurged() async throws {
        let (_, db, store, files) = try await fixture(["QA Show S01E01.mkv"])
        try await store.enableAutoDelete(candidate(store, files[0]), now: completion)
        let original = try await candidate(store, files[0])
        let pool = try LibraryDatabase(url: db, migrator: LibrarySchema.migrator).pool
        try await pool.write { db in
            try db.execute(sql: "INSERT INTO playback_state (media_file_id, position, duration, updated_at) VALUES (?, 42, 2000, 1)", arguments: [original.proof.mediaID])
        }
        try Data(repeating: 91, count: 1_100_111).write(to: files[0], options: .atomic)
        _ = try await store.scan()
        try await pool.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM media_file WHERE rel_path LIKE '.vidp-retired/%'"), 1)
        }
        try FileManager.default.removeItem(at: files[0]); _ = try await store.scan()
        XCTAssertTrue(try state(db).rules.isEmpty)
        try await pool.read { db in
            XCTAssertEqual(try Double.fetchOne(db, sql: "SELECT position FROM playback_state WHERE media_file_id = ?", arguments: [original.proof.mediaID]), 42)
        }
        let new = files[0].deletingLastPathComponent().appendingPathComponent("QA Show S01E02.mkv")
        try Data(repeating: 45, count: 1_100_020).write(to: new); _ = try await store.scan()
        let fresh = try await candidate(store, new)
        XCTAssertFalse(fresh.enabled)
        try await mark(store, [new], at: completion.addingTimeInterval(20))
        XCTAssertTrue(try state(db).pending.isEmpty)
    }

    func testLegacyClassificationWriterWithoutAssociationRetainsExactStoredSeriesEvidence() async throws {
        let (_, db, store, files) = try await fixture(["QA Show (2021) S01E01.mkv"])
        try await store.enableAutoDelete(candidate(store, files[0]), now: completion)
        let original = try await candidate(store, files[0])
        let plan = try await store.prepareClassification(.video(original.proof.mediaID))
        let pool = try LibraryDatabase(url: db, migrator: LibrarySchema.migrator).pool
        let legacyOverride = try await pool.write { db in
            // The unchanged low-level classification writer matches the old
            // record layout, without the new auto-delete association writer.
            let legacy = try XCTUnwrap(LibraryManualClassificationStore.markOther(XCTUnwrap(plan), in: db))
            XCTAssertNil(try LibraryAutoDeleteState.load(db).classificationBlocks)
            try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier = 'library-v18-expire-empty-series-rules'")
            return legacy
        }
        let migrated = try state(db)
        XCTAssertEqual(migrated.rules.map(\.id), [try XCTUnwrap(original.ruleID)])
        XCTAssertNotNil(migrated.classificationBlocks)
        let reopened = LibraryFolderStore(databaseURL: db)
        _ = try await reopened.resetOtherClassification(legacyOverride.id)
        let restored = try await candidate(reopened, files[0])
        XCTAssertEqual(restored.ruleID, original.ruleID)
        XCTAssertTrue(restored.enabled)
    }

    func testLegacyClassificationMigrationDoesNotGuessBetweenCompetingGroupingKeys() async throws {
        let (_, db, store, files) = try await fixture(["QA Show (2021) S01E01.mkv"])
        try await store.enableAutoDelete(candidate(store, files[0]), now: completion)
        let original = try await candidate(store, files[0])
        let plan = try await store.prepareClassification(.video(original.proof.mediaID))
        let pool = try LibraryDatabase(url: db, migrator: LibrarySchema.migrator).pool
        try await pool.write { db in
            _ = try LibraryManualClassificationStore.markOther(XCTUnwrap(plan), in: db)
            let key = try XCTUnwrap(original.scope.localKey) + "\\u{0}1"
            try db.execute(sql: "INSERT INTO show (title,year,local_group_key) VALUES (?,2021,?)", arguments: [original.scope.title, key])
            try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier = 'library-v18-expire-empty-series-rules'")
        }
        let migrated = try state(db)
        XCTAssertTrue(migrated.rules.isEmpty)
        XCTAssertNil(migrated.classificationBlocks)
        XCTAssertTrue(FileManager.default.fileExists(atPath: files[0].path))
    }

    func testPermanentLastLiveEpisodeDeletionIgnoresRetiredHistoryEvenForSharedItem() async throws {
        let (_, db, store, files) = try await fixture(["QA Show S01E01.mkv"])
        try await store.enableAutoDelete(candidate(store, files[0]), now: completion)
        let original = try await candidate(store, files[0])
        let pool = try LibraryDatabase(url: db, migrator: LibrarySchema.migrator).pool
        try await pool.write { db in
            try db.execute(sql: "INSERT INTO playback_state (media_file_id, position, duration, updated_at) VALUES (?, 42, 2000, 1)", arguments: [original.proof.mediaID])
        }
        try Data(repeating: 95, count: 1_100_111).write(to: files[0], options: .atomic)
        _ = try await store.scan()
        let replacement = try await candidate(store, files[0])
        try await pool.write { db in
            let currentItem = try XCTUnwrap(Int64.fetchOne(db, sql: "SELECT item_id FROM media_file WHERE id = ?", arguments: [replacement.proof.mediaID]))
            try db.execute(sql: "UPDATE media_file SET item_id = ? WHERE id = ?", arguments: [currentItem, original.proof.mediaID])
        }
        let rows = try await store.indexedVideos()
        let video = try XCTUnwrap(rows.first { $0.id == replacement.proof.mediaID })
        let folders = try await store.folders()
        let plan = try await store.prepareDiskRemoval(.video(video.id), expected: [video], folderPaths: Dictionary(uniqueKeysWithValues: folders.map { ($0.id, $0.path) }))
        let result = try await store.removeDiskFiles(plan, action: .permanent)
        XCTAssertEqual(result.permanentlyDeletedPaths.count, 1)
        XCTAssertTrue(try state(db).rules.isEmpty)
        try await pool.read { db in
            XCTAssertEqual(try Double.fetchOne(db, sql: "SELECT position FROM playback_state WHERE media_file_id = ?", arguments: [original.proof.mediaID]), 42)
        }
    }

    func testCompleteScanExpiresHistoryOnlyShowWhenReplacementIsClassifiedElsewhere() async throws {
        let (_, db, store, files) = try await fixture(["QA Show S01E01.mkv"])
        try await store.enableAutoDelete(candidate(store, files[0]), now: completion)
        let original = try await candidate(store, files[0])
        let pool = try LibraryDatabase(url: db, migrator: LibrarySchema.migrator).pool
        try await pool.write { db in
            try db.execute(sql: "INSERT INTO playback_state (media_file_id, position, duration, updated_at) VALUES (?, 42, 2000, 1)", arguments: [original.proof.mediaID])
        }
        let folders = try await store.folders()
        try await store.setHint(.other, for: XCTUnwrap(folders.first?.id))
        try Data(repeating: 95, count: 1_100_111).write(to: files[0], options: .atomic)
        _ = try await store.scan()
        XCTAssertTrue(try state(db).rules.isEmpty)
        try await pool.read { db in
            XCTAssertEqual(try Double.fetchOne(db, sql: "SELECT position FROM playback_state WHERE media_file_id = ?", arguments: [original.proof.mediaID]), 42)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM media_file m JOIN item i ON i.id = m.item_id WHERE i.kind = 'other' AND m.state = 'present'"), 1)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: files[0].path))
    }

    func testUnregisteredUnwatchedEnrolledEpisodeRetainsPhysicalIdentity() async throws {
        let (_, db, store, files) = try await fixture(["Show S01E01.mkv"])
        try await store.enableAutoDelete(candidate(store, files[0]), now: completion)
        let original = try await candidate(store, files[0])
        let folders = try await store.folders()
        try await store.remove(try XCTUnwrap(folders.first?.id))
        let pool = try LibraryDatabase(url: db, migrator: LibrarySchema.migrator).pool
        try await pool.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM media_file WHERE folder_id IS NULL AND playback_detached = 1"), 1)
        }
        try await store.add(files[0].deletingLastPathComponent()); _ = try await store.scan()
        let restored = try await candidate(store, files[0])
        XCTAssertEqual(restored.ruleID, original.ruleID)
        XCTAssertEqual(restored.proof.mediaID, original.proof.mediaID)
    }

    func testTerminalEpisodeIsIndependentOfEarlierUnwatchedSeasons() async throws {
        let (_, db, store, files) = try await fixture([
            "QA Show/Season 01/QA Show S01E01.mkv", "QA Show/Season 01/QA Show S01E02.mkv",
            "QA Show/Season 02/QA Show S02E01.mkv", "QA Show/Season 02/QA Show S02E02.mkv"
        ])
        try await store.enableAutoDelete(candidate(store, files[0]), now: completion)
        try await mark(store, Array(files.prefix(2)), at: completion)
        XCTAssertEqual(try state(db).pending.compactMap { $0.eligibility.episode }, [1])
        try await mark(store, [files[3]], at: completion.addingTimeInterval(10))
        let terminal = try XCTUnwrap(try state(db).pending.first { $0.eligibility.season == 2 && $0.eligibility.episode == 2 })
        XCTAssertEqual(terminal.due, completion.addingTimeInterval(3610))
        XCTAssertEqual(try state(db).pending.count, 2)
        try await mark(store, [files[2]], at: completion.addingTimeInterval(20))
        XCTAssertEqual(try state(db).pending.count, 4)
        XCTAssertEqual(try state(db).pending.first { $0.id == terminal.id }?.due, terminal.due)
    }

    func testRemovingKnownUnwatchedTailQualifiesNewLocalLastEpisode() async throws {
        let (_, db, store, files) = try await fixture((1...3).map { "QA Show/Season 01/QA Show S01E0\($0).mkv" })
        try await store.enableAutoDelete(candidate(store, files[0]), now: completion)
        try await mark(store, Array(files.prefix(2)), at: completion)
        let original = try XCTUnwrap(try state(db).pending.first)
        let rows = try await store.indexedVideos()
        let tail = try XCTUnwrap(rows.first { $0.relativePath.hasSuffix(files[2].lastPathComponent) })
        let folders = try await store.folders()
        let plan = try await store.prepareDiskRemoval(.video(tail.id), expected: [tail], folderPaths: Dictionary(uniqueKeysWithValues: folders.map { ($0.id, $0.path) }))
        _ = try await store.removeDiskFiles(plan, action: .permanent)
        _ = try await store.recomputeAutoDelete(now: completion.addingTimeInterval(10))
        XCTAssertEqual(try state(db).pending.compactMap { $0.eligibility.episode }.sorted(), [1,2])
        XCTAssertEqual(try state(db).pending.first { $0.id == original.id }?.due, original.due)
        XCTAssertTrue(try state(db).deletedEpisodeNumbers(for: original.eligibility.ruleID).isEmpty, "Manual deletion is not an automatic receipt")
    }

    func testCanceledSeriesEpisodeRemainsSuppressedAfterRegisteredFolderRename() async throws {
        let (root, db, store, files) = try await fixture((1...3).map { "QA Show/Season 01/QA Show S01E0\($0).mkv" })
        try await store.enableAutoDelete(candidate(store, files[0]), now: completion)
        try await mark(store, files, at: completion)
        let original = try XCTUnwrap(try state(db).pending.first { $0.eligibility.episode == 1 })
        try await store.cancelAutoDelete(original.id)
        let renamed = root.appendingPathComponent("Renamed Media")
        try FileManager.default.moveItem(at: root.appendingPathComponent("QA Media"), to: renamed)
        _ = try await store.scan()
        let currentFile = renamed.appendingPathComponent("QA Show/Season 01/QA Show S01E01.mkv")
        let current = try await candidate(store, currentFile)
        XCTAssertEqual(current.proof.mediaID, original.eligibility.proof.mediaID)
        XCTAssertEqual(current.proof.identity, original.eligibility.proof.identity)
        XCTAssertNotEqual(current.proof.path, original.eligibility.proof.path)
        _ = try await store.recomputeAutoDelete(now: completion.addingTimeInterval(120))
        XCTAssertFalse(try state(db).pending.contains { $0.eligibility.proof.mediaID == current.proof.mediaID })
        XCTAssertTrue(FileManager.default.fileExists(atPath: currentFile.path))
        let reopened = LibraryFolderStore(databaseURL: db)
        _ = try await reopened.recomputeAutoDelete(now: completion.addingTimeInterval(240))
        XCTAssertFalse(try state(db).pending.contains { $0.eligibility.proof.mediaID == current.proof.mediaID })
        try await mark(reopened, [currentFile], at: completion.addingTimeInterval(300))
        let renewed = try XCTUnwrap(try state(db).pending.first { $0.eligibility.proof.mediaID == current.proof.mediaID })
        XCTAssertEqual(renewed.due, completion.addingTimeInterval(3900))
        XCTAssertNotEqual(renewed.id, original.id)
    }

    func testReplacedSeriesEpisodeIsNotTheSuppressedPhysicalVersion() async throws {
        let (_, db, store, files) = try await fixture((1...3).map { "QA Show/Season 01/QA Show S01E0\($0).mkv" })
        try await store.enableAutoDelete(candidate(store, files[0]), now: completion)
        try await mark(store, files, at: completion)
        let original = try XCTUnwrap(try state(db).pending.first { $0.eligibility.episode == 1 })
        try await store.cancelAutoDelete(original.id)
        try Data(repeating: 97, count: 1_200_000).write(to: files[0], options: .atomic)
        _ = try await store.scan()
        let replacement = try await candidate(store, files[0])
        XCTAssertNotEqual(replacement.proof.identity, original.eligibility.proof.identity)
        XCTAssertFalse(original.eligibility.proof.matchesSuppressedVersion(replacement.proof))
        _ = try await store.recomputeAutoDelete(now: completion.addingTimeInterval(100))
        XCTAssertFalse(try state(db).pending.contains { $0.eligibility.proof == original.eligibility.proof })
        XCTAssertTrue(FileManager.default.fileExists(atPath: files[0].path))
    }

    func testCanceledEpisodeRemainsSuppressedAcrossDeviceNumberChange() async throws {
        let (_, db, store, files) = try await fixture((1...3).map { "QA Show/Season 01/QA Show S01E0\($0).mkv" })
        try await store.enableAutoDelete(candidate(store, files[0]), now: completion)
        try await mark(store, files, at: completion)
        let request = try XCTUnwrap(try state(db).pending.first { $0.eligibility.episode == 1 })
        try await store.cancelAutoDelete(request.id)
        let database = try LibraryDatabase(url: db, migrator: LibrarySchema.migrator)
        // Simulate a previous mount with a different st_dev. No removable
        // disk is required; every other persisted identity field is real.
        try await database.pool.write { db in
            let old = try LibraryAutoDeleteState.load(db)
            var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(old)) as? [String: Any])
            var suppressions = try XCTUnwrap(json["suppressions"] as? [[String: Any]])
            var proof = try XCTUnwrap(suppressions[0]["proof"] as? [String: Any])
            XCTAssertNotNil(proof["volume"])
            var identity = try XCTUnwrap(proof["identity"] as? [String: Any])
            var node = try XCTUnwrap(identity["node"] as? [String: Any])
            let device = try XCTUnwrap(node["device"] as? Int32)
            node["device"] = device == Int32.max ? device - 1 : device + 1
            identity["node"] = node; proof["identity"] = identity
            suppressions[0]["proof"] = proof; json["suppressions"] = suppressions
            // Opaque resource identifiers may also contain mount-instance
            // information. Cancellation is based on verified physical version.
            proof["resourceID"] = Data("old-mount-resource".utf8).base64EncodedString()
            suppressions[0]["proof"] = proof; json["suppressions"] = suppressions
            let changed = try JSONDecoder().decode(LibraryAutoDeleteState.self, from: JSONSerialization.data(withJSONObject: json))
            let previous = try XCTUnwrap(changed.suppressions.first?.proof)
            let current = request.eligibility.proof
            XCTAssertNotEqual(previous, current, "Full strict proof must still differ")
            XCTAssertTrue(previous.matchesSuppressedVersion(current))
            XCTAssertFalse(previous.identity.matchesCancellationVersion(current.identity, volume: previous.volume, otherVolume: "different-volume"))
            XCTAssertFalse(previous.identity.matchesCancellationVersion(current.identity, volume: nil, otherVolume: nil))
            try changed.save(db)
        }
        _ = try await store.recomputeAutoDelete(now: completion.addingTimeInterval(100))
        XCTAssertFalse(try state(db).pending.contains { $0.eligibility.proof.mediaID == request.eligibility.proof.mediaID })
        XCTAssertTrue(FileManager.default.fileExists(atPath: files[0].path))
    }

    func testOpeningRenamedEpisodeBeforeScanSuppressesPendingWithoutCheckpoint() async throws {
        let (root, db, store, files) = try await fixture((1...3).map { "QA Show/Season 01/QA Show S01E0\($0).mkv" })
        try await store.enableAutoDelete(candidate(store, files[0]), now: completion)
        try await mark(store, files, at: completion)
        let request = try XCTUnwrap(try state(db).pending.first { $0.eligibility.episode == 1 })
        let renamed = root.appendingPathComponent("Renamed Media")
        try FileManager.default.moveItem(at: root.appendingPathComponent("QA Media"), to: renamed)
        let moved = renamed.appendingPathComponent("QA Show/Season 01/QA Show S01E01.mkv")
        let witness = try XCTUnwrap(LibraryAutoDeleteOpenWitness.capture(path: moved.path))
        XCTAssertNotEqual(witness.path, request.eligibility.proof.path)
        XCTAssertEqual(witness.identity, request.eligibility.proof.identity)
        let separateCopy = renamed.appendingPathComponent("Distinct physical copy.mkv")
        try FileManager.default.copyItem(at: moved, to: separateCopy)
        let otherWitness = try XCTUnwrap(LibraryAutoDeleteOpenWitness.capture(path: separateCopy.path))
        let unrelated = try await store.autoDeletePlaybackOpened(otherWitness)
        XCTAssertFalse(unrelated, "An identical-content independent file does not suppress the original")
        XCTAssertTrue(try state(db).pending.contains { $0.id == request.id })
        let canceled = try await store.autoDeletePlaybackOpened(witness)
        XCTAssertTrue(canceled)
        _ = try await store.scan()
        _ = try await store.recomputeAutoDelete(now: completion.addingTimeInterval(120))
        XCTAssertFalse(try state(db).pending.contains { $0.eligibility.proof.mediaID == request.eligibility.proof.mediaID })
        XCTAssertTrue(FileManager.default.fileExists(atPath: moved.path))
    }

    func testRecreatedEpisodeDirectoryCannotCreateSecondPendingForSamePhysicalVersion() async throws {
        let (_, db, store, files) = try await fixture((1...3).map { "QA Show/Season 01/QA Show S01E0\($0).mkv" })
        try await store.enableAutoDelete(candidate(store, files[0]), now: completion)
        try await mark(store, files, at: completion)
        let original = try XCTUnwrap(try state(db).pending.first { $0.eligibility.episode == 1 })
        let season = files[0].deletingLastPathComponent()
        let moved = season.deletingLastPathComponent().appendingPathComponent("Temporary Season")
        try FileManager.default.moveItem(at: season, to: moved)
        try FileManager.default.createDirectory(at: season, withIntermediateDirectories: true)
        for file in files {
            try FileManager.default.moveItem(at: moved.appendingPathComponent(file.lastPathComponent), to: file)
        }
        try FileManager.default.removeItem(at: moved)
        _ = try await store.scan()
        let fresh = try await candidate(store, files[0])
        XCTAssertEqual(fresh.proof.mediaID, original.eligibility.proof.mediaID)
        XCTAssertEqual(fresh.proof.identity, original.eligibility.proof.identity)
        XCTAssertNotEqual(fresh.proof.parentIdentity, original.eligibility.proof.parentIdentity)
        _ = try await store.recomputeAutoDelete(now: completion.addingTimeInterval(100))
        let pending = try state(db).pending.filter { $0.eligibility.proof.mediaID == fresh.proof.mediaID }
        XCTAssertEqual(pending.map(\.id), [original.id], "No second request or fresh authorization for a changed parent directory")
        XCTAssertTrue(pending.allSatisfy(\.blocked))
        // Simulate the exact two requests persisted by the old implementation.
        let duplicate = LibraryAutoDeleteState.Pending(id: UUID().uuidString,
            eligibility: .init(ruleID: original.eligibility.ruleID, proof: fresh.proof,
                               season: fresh.season, episode: fresh.episode, title: fresh.title, eligibleAt: completion.addingTimeInterval(100)),
            due: completion.addingTimeInterval(3700))
        let database = try LibraryDatabase(url: db, migrator: LibrarySchema.migrator)
        try await database.pool.write { db in
            var state = try LibraryAutoDeleteState.load(db)
            state.pending.append(duplicate)
            try state.save(db)
        }
        _ = try await store.recomputeAutoDelete(now: completion.addingTimeInterval(150))
        let both = try state(db).pending.filter { $0.eligibility.proof.mediaID == fresh.proof.mediaID }
        XCTAssertEqual(Set(both.map(\.id)), Set([original.id, duplicate.id]))
        XCTAssertTrue(both.allSatisfy(\.blocked), "Legacy duplicates never authorize an unlink")
        try await store.cancelAutoDelete(original.id)
        XCTAssertFalse(try state(db).pending.contains { $0.eligibility.proof.mediaID == fresh.proof.mediaID }, "Cancel must remove both rows atomically")
        let others = try state(db).pending.filter { $0.eligibility.proof.mediaID != fresh.proof.mediaID }
        XCTAssertEqual(others.count, 2, "Independent E2 and E3 requests remain")
        // A prior cancel may already have written suppression while leaving the
        // second row pending. Reconciliation must remove it before execution.
        try await database.pool.write { db in
            var state = try LibraryAutoDeleteState.load(db)
            state.pending.append(duplicate)
            try state.save(db)
        }
        _ = try await store.recomputeAutoDelete(now: completion.addingTimeInterval(200))
        XCTAssertFalse(try state(db).pending.contains { $0.eligibility.proof.mediaID == fresh.proof.mediaID })
        XCTAssertTrue(FileManager.default.fileExists(atPath: files[0].path))
    }

    func testRenamedMovieCanExplicitlyReenrollWithFreshDeadline() async throws {
        let (root, db, store, files) = try await fixture(["QA Movie (2024).mkv"])
        let old = try await candidate(store, files[0])
        try await store.enableAutoDelete(old, now: completion)
        try await mark(store, files, at: completion)
        let original = try XCTUnwrap(try state(db).pending.first)
        let renamed = root.appendingPathComponent("Renamed Media")
        try FileManager.default.moveItem(at: root.appendingPathComponent("QA Media"), to: renamed)
        _ = try await store.scan()
        let newFile = renamed.appendingPathComponent(files[0].lastPathComponent)
        _ = try await store.recomputeAutoDelete(now: completion.addingTimeInterval(60))
        let fresh = try await candidate(store, newFile)
        XCTAssertFalse(fresh.enabled)
        XCTAssertEqual(fresh.proof.mediaID, old.proof.mediaID)
        XCTAssertTrue(try state(db).pending.isEmpty)
        try await store.enableAutoDelete(fresh, now: completion.addingTimeInterval(120))
        let final = try state(db)
        XCTAssertEqual(final.rules.count, 1)
        XCTAssertEqual(final.pending.count, 1)
        XCTAssertEqual(final.pending.first?.due, completion.addingTimeInterval(3720))
        XCTAssertNotEqual(final.pending.first?.id, original.id)
        XCTAssertEqual(final.rules.first?.movieProof, fresh.proof)
        let before = try await store.processAutoDeleteDue(now: original.due)
        XCTAssertTrue(before.deletedPaths.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: newFile.path))
    }

    func testOtherClassificationAndResetCannotReuseExpiredMovieDeadline() async throws {
        let (_, db, store, files) = try await fixture(["QA Movie (2024).mkv"])
        let movie = try await candidate(store, files[0])
        try await store.enableAutoDelete(movie, now: completion)
        try await mark(store, files, at: completion)
        let original = try XCTUnwrap(try state(db).pending.first)
        let changed = try await store.markNotMovieOrShow(.video(movie.proof.mediaID))
        let override = try XCTUnwrap(changed)
        XCTAssertTrue(try state(db).pending.isEmpty, "Classification must atomically invalidate the movie's request")
        _ = try await store.recomputeAutoDelete(now: original.due.addingTimeInterval(-10))
        XCTAssertTrue(try state(db).pending.isEmpty, "Other videos cannot retain movie eligibility")
        let reset = try await store.resetOtherClassification(override.id)
        XCTAssertEqual(reset, 1)
        let afterDeadline = original.due.addingTimeInterval(400)
        let result = try await store.processAutoDeleteDue(now: afterDeadline)
        XCTAssertTrue(result.deletedPaths.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: files[0].path))
        let fresh = try XCTUnwrap(try state(db).pending.first)
        XCTAssertNotEqual(fresh.id, original.id)
        XCTAssertEqual(fresh.due, afterDeadline.addingTimeInterval(3600))
    }

    func testOtherMovieRejectsLegacyPendingRequestDuringReconciliationAndBeforeReset() async throws {
        let (_, db, store, files) = try await fixture(["QA Movie (2024).mkv"])
        let movie = try await candidate(store, files[0])
        try await store.enableAutoDelete(movie, now: completion)
        try await mark(store, files, at: completion)
        let original = try XCTUnwrap(try state(db).pending.first)
        let changed = try await store.markNotMovieOrShow(.video(movie.proof.mediaID))
        let override = try XCTUnwrap(changed)
        let database = try LibraryDatabase(url: db, migrator: LibrarySchema.migrator)
        func injectStaleRequest() throws {
            try database.pool.write { db in
                var state = try LibraryAutoDeleteState.load(db)
                state.pending.append(original)
                try state.save(db)
            }
        }
        try injectStaleRequest()
        _ = try await store.recomputeAutoDelete(now: original.due)
        XCTAssertTrue(try state(db).pending.isEmpty, "A movie rule cannot hold an Other file")
        try injectStaleRequest()
        let reset = try await store.resetOtherClassification(override.id)
        XCTAssertEqual(reset, 1)
        XCTAssertTrue(try state(db).pending.isEmpty, "Reset also invalidates a stale persisted request before restoring eligibility")
        let now = original.due.addingTimeInterval(5)
        let result = try await store.processAutoDeleteDue(now: now)
        XCTAssertTrue(result.deletedPaths.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: files[0].path))
        let renewed = try XCTUnwrap(try state(db).pending.first)
        XCTAssertEqual(renewed.due, now.addingTimeInterval(3600))
        XCTAssertNotEqual(renewed.id, original.id)
    }

    func testScanAddingDuplicateEpisodeWithdrawsDeadlineBeforeManualRemoval() async throws {
        let (_, db, store, files) = try await fixture([
            "QA Show/Season 01/QA Show S01E01.mkv", "QA Show/Season 01/QA Show S01E02.mkv"
        ])
        try await store.enableAutoDelete(candidate(store, files[0]), now: completion)
        try await mark(store, files, at: completion)
        let old = try XCTUnwrap(try state(db).pending.first)
        let duplicate = files[1].deletingLastPathComponent().appendingPathComponent("QA Show S01E02 1080p.mkv")
        try Data(repeating: 0x71, count: 1_200_000).write(to: duplicate)
        _ = try await store.scan()
        XCTAssertTrue(try state(db).pending.isEmpty, "A scan introducing a duplicate revokes the old deadline immediately")
        let rows = try await store.indexedVideos()
        let restored = try XCTUnwrap(rows.first { $0.relativePath.hasSuffix(duplicate.lastPathComponent) })
        let folders = try await store.folders()
        let plan = try await store.prepareDiskRemoval(.video(restored.id), expected: [restored],
            folderPaths: Dictionary(uniqueKeysWithValues: folders.map { ($0.id, $0.path) }))
        let manual = try await store.removeDiskFiles(plan, action: .permanent)
        XCTAssertEqual(manual.succeededCount, 1)
        let now = old.due.addingTimeInterval(10)
        let result = try await store.processAutoDeleteDue(now: now)
        XCTAssertTrue(result.deletedPaths.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: files[0].path))
        let fresh = try XCTUnwrap(try state(db).pending.first)
        XCTAssertNotEqual(fresh.id, old.id)
        XCTAssertEqual(fresh.due, now.addingTimeInterval(3600))
    }

    func testResettingDuplicateEpisodeWithdrawsDeadlineBeforeManualRemoval() async throws {
        let (_, db, store, files) = try await fixture([
            "QA Show/Season 01/QA Show S01E01.mkv",
            "QA Show/Season 01/QA Show S01E02.mkv",
            "QA Show/Season 01/QA Show S01E02 1080p.mkv",
            "QA Movie (2024).mkv"
        ])
        let duplicate = try await candidate(store, files[2])
        let changed = try await store.markNotMovieOrShow(.video(duplicate.proof.mediaID))
        let override = try XCTUnwrap(changed)
        try await store.enableAutoDelete(candidate(store, files[0]), now: completion)
        try await store.enableAutoDelete(candidate(store, files[3]), now: completion)
        try await mark(store, [files[0], files[1], files[3]], at: completion)
        let old = try XCTUnwrap(try state(db).pending.first { $0.eligibility.episode == 1 })
        let movie = try XCTUnwrap(try state(db).pending.first { $0.eligibility.episode == nil })
        _ = try await store.resetOtherClassification(override.id)
        XCTAssertEqual(try state(db).pending, [movie], "Duplicate must withdraw only the affected pending deadline inside reset")
        let rows = try await store.indexedVideos()
        let restored = try XCTUnwrap(rows.first { $0.id == duplicate.proof.mediaID })
        XCTAssertEqual(restored.episodeNumber, 2)
        let folders = try await store.folders()
        let plan = try await store.prepareDiskRemoval(.video(restored.id), expected: [restored],
            folderPaths: Dictionary(uniqueKeysWithValues: folders.map { ($0.id, $0.path) }))
        let manual = try await store.removeDiskFiles(plan, action: .permanent)
        XCTAssertEqual(manual.succeededCount, 1)
        let now = old.due.addingTimeInterval(10)
        let result = try await store.processAutoDeleteDue(now: now)
        XCTAssertFalse(result.deletedPaths.contains(files[0].resolvingSymlinksInPath().path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: files[0].path))
        let fresh = try XCTUnwrap(try state(db).pending.first { $0.eligibility.episode == 1 })
        XCTAssertNotEqual(fresh.id, old.id)
        XCTAssertEqual(fresh.due, now.addingTimeInterval(3600))
    }

    func testClassifyingEarlierUnwatchedEpisodeDoesNotChangeLaterWatchedRequests() async throws {
        let (_, db, store, files) = try await fixture((1...3).map { "QA Show/Season 01/QA Show S01E0\($0).mkv" })
        let first = try await candidate(store, files[0])
        try await store.enableAutoDelete(first, now: completion)
        try await mark(store, Array(files.dropFirst()), at: completion)
        let expected = try state(db).pending
        XCTAssertEqual(expected.compactMap { $0.eligibility.episode }, [2,3])
        let changed = try await store.markNotMovieOrShow(.video(first.proof.mediaID))
        let override = try XCTUnwrap(changed)
        _ = try await store.recomputeAutoDelete(now: completion.addingTimeInterval(10))
        XCTAssertEqual(try state(db).pending, expected)
        _ = try await store.resetOtherClassification(override.id)
        _ = try await store.recomputeAutoDelete(now: completion.addingTimeInterval(20))
        XCTAssertEqual(try state(db).pending, expected)
        XCTAssertTrue(FileManager.default.fileExists(atPath: files[0].path))
        try await mark(store, [files[0]], at: completion.addingTimeInterval(30))
        XCTAssertEqual(try state(db).pending.compactMap { $0.eligibility.episode }.sorted(), [1,2,3])
    }

    func testRemovingEarlierUnwatchedEpisodePreservesLaterWatchedDeadlines() async throws {
        let (_, db, store, files) = try await fixture((1...3).map { "QA Show/Season 01/QA Show S01E0\($0).mkv" })
        let first = try await candidate(store, files[0]); try await store.enableAutoDelete(first, now: completion)
        try await mark(store, Array(files.dropFirst()), at: completion)
        let before = try state(db).pending
        XCTAssertEqual(before.compactMap { $0.eligibility.episode }, [2,3])
        let rows = try await store.indexedVideos()
        let leading = try XCTUnwrap(rows.first { $0.id == first.proof.mediaID })
        let folders = try await store.folders()
        let plan = try await store.prepareDiskRemoval(.video(leading.id), expected: [leading], folderPaths: Dictionary(uniqueKeysWithValues: folders.map { ($0.id, $0.path) }))
        let manual = try await store.removeDiskFiles(plan, action: .permanent)
        XCTAssertEqual(manual.succeededCount, 1)
        _ = try await store.scan(); _ = try await store.recomputeAutoDelete(now: completion.addingTimeInterval(10))
        XCTAssertEqual(try state(db).pending, before)
        XCTAssertTrue(try state(db).deletedEpisodeNumbers(for: before[0].eligibility.ruleID).isEmpty)
        let result = try await store.processAutoDeleteDue(now: completion.addingTimeInterval(10_000))
        XCTAssertEqual(result.deletedPaths.count, 1)
        XCTAssertEqual(result.deletedPaths, [files[1].resolvingSymlinksInPath().path])
        XCTAssertTrue(FileManager.default.fileExists(atPath: files[2].path))
    }

    func testEarlierUnwatchedEpisodeDoesNotWithdrawExistingLaterDeadlines() async throws {
        let (_, db, store, files) = try await fixture(["QA Show/Season 01/QA Show S01E02.mkv", "QA Show/Season 01/QA Show S01E03.mkv"])
        try await store.enableAutoDelete(candidate(store, files[0]), now: completion)
        try await mark(store, files, at: completion)
        let before = try state(db).pending
        XCTAssertEqual(before.compactMap { $0.eligibility.episode }, [2,3])
        let first = files[0].deletingLastPathComponent().appendingPathComponent("QA Show S01E01.mkv")
        try Data(repeating: 0x77, count: 1_200_000).write(to: first)
        _ = try await store.scan(); _ = try await store.recomputeAutoDelete(now: completion.addingTimeInterval(10))
        XCTAssertEqual(try state(db).pending, before)
        let firstCandidate = try await candidate(store, first)
        let rows = try await store.indexedVideos()
        let new = try XCTUnwrap(rows.first { $0.id == firstCandidate.proof.mediaID })
        XCTAssertFalse(new.isWatched)
        let folders = try await store.folders()
        let plan = try await store.prepareDiskRemoval(.video(new.id), expected: [new], folderPaths: Dictionary(uniqueKeysWithValues: folders.map { ($0.id, $0.path) }))
        _ = try await store.removeDiskFiles(plan, action: .permanent)
        XCTAssertEqual(try state(db).pending, before)
    }

    func testOriginallyPartialSeasonStillStartsAtFirstRegisteredEpisode() async throws {
        let (_, db, store, files) = try await fixture(["QA Show/Season 01/QA Show S01E02.mkv", "QA Show/Season 01/QA Show S01E03.mkv"])
        try await store.enableAutoDelete(candidate(store, files[0]), now: completion)
        try await mark(store, files, at: completion)
        XCTAssertEqual(try state(db).pending.compactMap { $0.eligibility.episode }, [2, 3])
    }

    func testEpisodeAndWholeShowClassificationWithdrawOnlyAffectedRequests() async throws {
        let names = (1...4).map { "QA Show/Season 01/QA Show S01E0\($0).mkv" } + ["QA Movie (2024).mkv", "QA Show/Season 01/QA Show S01E05.mkv"]
        let (_, db, store, files) = try await fixture(names)
        let series = try await candidate(store, files[0])
        try await store.enableAutoDelete(series, now: completion)
        try await store.enableAutoDelete(candidate(store, files[4]), now: completion)
        try await mark(store, Array(files.prefix(5)), at: completion)
        let original = try state(db).pending
        let third = try XCTUnwrap(original.first { $0.eligibility.episode == 3 })
        let unaffected = original.filter { $0.id != third.id }
        let fourth = try await candidate(store, files[3])
        let rows = try await store.indexedVideos()
        let row = try XCTUnwrap(rows.first { $0.id == fourth.proof.mediaID })
        let selection = try await store.prepareClassification(.video(row.id), expected: [row])
        let changed = try await store.markNotMovieOrShow(XCTUnwrap(selection))
        XCTAssertEqual(try state(db).pending, unaffected, "E4 never had a pending action, but E3 lost its retention prerequisite")
        let reset = try await store.resetOtherClassification(XCTUnwrap(changed?.id))
        XCTAssertEqual(reset, 1)
        _ = try await store.pollAutoDelete(now: completion.addingTimeInterval(20))
        let current = try state(db).pending
        XCTAssertTrue(unaffected.allSatisfy { current.contains($0) })
        let renewed = try XCTUnwrap(current.first { $0.eligibility.episode == 3 })
        XCTAssertNotEqual(renewed.id, third.id)
        XCTAssertEqual(renewed.due, completion.addingTimeInterval(3620))
        let showID = try XCTUnwrap(series.scope.showID)
        let group = try await store.prepareClassification(.show(showID))
        let whole = try await store.markNotMovieOrShow(XCTUnwrap(group))
        XCTAssertEqual(whole?.fileCount, 5)
        XCTAssertEqual(try state(db).pending, original.filter { $0.eligibility.season == nil })
    }

    func testHideRestoreBeforeIdlePassCannotReuseExpiredMovieDeadline() async throws {
        let (_, db, store, files) = try await fixture(["QA Movie (2024).mkv"])
        let movie = try await candidate(store, files[0])
        try await store.enableAutoDelete(movie, now: completion)
        try await mark(store, files, at: completion)
        let original = try XCTUnwrap(try state(db).pending.first)
        let hidden = try await store.setLibraryHidden(.video(movie.proof.mediaID), hidden: true)
        XCTAssertTrue(hidden)
        XCTAssertTrue(try state(db).pending.isEmpty, "Hide must atomically revoke the old deadline")
        let restored = try await store.setLibraryHidden(.video(movie.proof.mediaID), hidden: false)
        XCTAssertTrue(restored)
        let afterDeadline = original.due.addingTimeInterval(10)
        let result = try await store.processAutoDeleteDue(now: afterDeadline)
        XCTAssertTrue(result.deletedPaths.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: files[0].path))
        let fresh = try XCTUnwrap(try state(db).pending.first)
        XCTAssertNotEqual(fresh.id, original.id)
        XCTAssertEqual(fresh.due, afterDeadline.addingTimeInterval(3600))
    }

    func testSeriesVisibilityLossWithdrawsOnlyAffectedDeadlinesAndKeepsCancelSuppression() async throws {
        let names = (1...4).map { "QA Show/Season 01/QA Show S01E0\($0).mkv" } + ["QA Movie (2024).mkv", "QA Show/Season 01/QA Show S01E05.mkv"]
        let (_, db, store, files) = try await fixture(names)
        let series = try await candidate(store, files[0])
        try await store.enableAutoDelete(series, now: completion)
        try await store.enableAutoDelete(candidate(store, files[4]), now: completion)
        try await mark(store, Array(files.prefix(5)), at: completion)
        let first = try XCTUnwrap(try state(db).pending.first { $0.eligibility.episode == 1 })
        try await store.cancelAutoDelete(first.id)
        let original = try state(db).pending
        let third = try XCTUnwrap(original.first { $0.eligibility.episode == 3 })
        let other = original.filter { $0.id != third.id }
        let fourth = try await candidate(store, files[3])
        let ignored = try await store.setUserIgnored(mediaID: fourth.proof.mediaID, ignored: true)
        XCTAssertTrue(ignored)
        XCTAssertEqual(try state(db).pending, other)
        let restored = try await store.restoreLibraryVisibility(.file(fourth.proof.mediaID))
        XCTAssertTrue(restored)
        _ = try await store.pollAutoDelete(now: completion.addingTimeInterval(20))
        let renewed = try XCTUnwrap(try state(db).pending.first { $0.eligibility.episode == 3 })
        XCTAssertNotEqual(renewed.id, third.id)
        XCTAssertEqual(renewed.due, completion.addingTimeInterval(3620))
        let afterRestore = try state(db).pending
        XCTAssertTrue(other.allSatisfy { afterRestore.contains($0) })
        let showID = try XCTUnwrap(series.scope.showID)
        let hidden = try await store.setLibraryHidden(.show(showID), hidden: true)
        XCTAssertTrue(hidden)
        XCTAssertEqual(try state(db).pending.filter { $0.eligibility.season != nil }.count, 0)
        let restoredShow = try await store.restoreLibraryVisibility(.show(showID))
        XCTAssertTrue(restoredShow)
        _ = try await store.pollAutoDelete(now: completion.addingTimeInterval(30))
        let final = try state(db)
        XCTAssertEqual(final.pending.compactMap { $0.eligibility.episode }, [2, 3])
        XCTAssertTrue(final.pending.filter { $0.eligibility.season != nil }.allSatisfy { $0.due == completion.addingTimeInterval(3630) })
        XCTAssertTrue(final.pending.contains { $0.eligibility.season == nil && original.contains($0) })
        XCTAssertTrue(final.suppressions.contains { $0.proof.mediaID == first.eligibility.proof.mediaID })
    }

    func testIdlePollsBeforeDeadlineDoNotPhysicallyValidateUnchangedSeries() async throws {
        let count = 48
        let (_, db, store, files) = try await fixture((1...count).map { "QA Show/Season 01/QA Show S01E\(String(format: "%02d", $0)).mkv" })
        try await store.enableAutoDelete(candidate(store, files[0]), now: completion)
        try await mark(store, files, at: completion)
        let observations = AutoDeleteVolumeCounter()
        let measured = LibraryFolderStore(databaseURL: db, volumeUUID: { url in
            observations.increment()
            return try url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
        })
        let first = try await measured.hasDueAutoDelete(now: completion.addingTimeInterval(1))
        XCTAssertFalse(first)
        let before = observations.count
        let start = ContinuousClock.now
        for i in 1...5 {
            let due = try await measured.hasDueAutoDelete(now: completion.addingTimeInterval(30 * Double(i)))
            XCTAssertFalse(due)
        }
        print("AUTO DELETE idle: \(observations.count - before) physical validations for 5 idle polls / \(count) watched episodes; elapsed \(start.duration(to: .now))")
        XCTAssertEqual(observations.count - before, 0)
        // An independent canonical checkpoint with unchanged watched state
        // does not invalidate the indexed snapshot.
        let database = try LibraryDatabase(url: db, migrator: LibrarySchema.migrator)
        let playback = LibraryPlaybackStore(pool: database.pool)
        _ = try playback.savePosition(for: files[0].resolvingSymlinksInPath().path, position: 950, duration: 1000,
                                      now: completion.addingTimeInterval(151), trackAutoDeleteChange: true)
        _ = try await measured.pollAutoDelete(now: completion.addingTimeInterval(160))
        XCTAssertEqual(observations.count, before)
        // An independent watched transition is detected even without a UI
        // callback. It withdraws an old deadline and a fresh rewatch schedules.
        _ = try playback.savePosition(for: files[count - 1].resolvingSymlinksInPath().path, position: 100, duration: 1000,
                                      now: completion.addingTimeInterval(170))
        _ = try await measured.pollAutoDelete(now: completion.addingTimeInterval(171))
        XCTAssertEqual(try state(db).pending.count, count - 2)
        let afterLoss = observations.count
        _ = try playback.savePosition(for: files[count - 1].resolvingSymlinksInPath().path, position: 950, duration: 1000,
                                      now: completion.addingTimeInterval(180))
        _ = try await measured.pollAutoDelete(now: completion.addingTimeInterval(181))
        XCTAssertGreaterThan(observations.count, afterLoss)
        XCTAssertEqual(try state(db).pending.count, count)
        // Due work is cheap to detect, but processing still performs physical
        // verification. A replacement not yet scanned must never be unlinked.
        try Data(repeating: 0x55, count: 1_200_007).write(to: files[0], options: .atomic)
        let beforeDue = observations.count
        let due = try await measured.pollAutoDelete(now: completion.addingTimeInterval(3600))
        XCTAssertTrue(due.hasDue)
        XCTAssertEqual(observations.count, beforeDue)
        let result = try await measured.processAutoDeleteDue(now: completion.addingTimeInterval(3600))
        XCTAssertFalse(result.deletedPaths.contains(files[0].resolvingSymlinksInPath().path), "Only unrelated valid watched files may be deleted")
        XCTAssertTrue(FileManager.default.fileExists(atPath: files[0].path))
        XCTAssertGreaterThan(observations.count, beforeDue)
    }

    func testPausedExactLinkedFileIgnoreRestoreCannotReactivateOverdueDeadline() async throws {
        let (root, db, store, files) = try await fixture(["QA Film (2025).mkv", "Versions/QA Film (2025).mp4"])
        let a = try await candidate(store, files[0])
        let b = try await candidate(store, files[1])
        let pool = try LibraryDatabase(url: db, migrator: LibrarySchema.migrator).pool
        try await pool.write { db in
            let item = try XCTUnwrap(Int64.fetchOne(db, sql: "SELECT item_id FROM media_file WHERE id=?", arguments: [a.proof.mediaID]))
            try db.execute(sql: "UPDATE item SET locked=1 WHERE id=?", arguments: [item])
            try db.execute(sql: "UPDATE media_file SET item_id=? WHERE id=?", arguments: [item, b.proof.mediaID])
        }
        try await store.enableAutoDelete(candidate(store, files[0]), now: completion)
        try await mark(store, files, at: completion)
        let previously = try XCTUnwrap(state(db).pending.first)
        XCTAssertEqual(previously.eligibility.proof.mediaID, a.proof.mediaID)
        XCTAssertEqual(try state(db).pending.count, 1)
        try await store.remove(previously.eligibility.proof.folderID)
        try await store.add(files[0].deletingLastPathComponent())
        _ = try await store.scan()
        let registered = try await store.indexedVideos()
        let exact = try XCTUnwrap(registered.first { $0.id == a.proof.mediaID })
        XCTAssertEqual(exact.linkedVersionCount, 2, "The Ignore This File menu is actually available")
        let parked = root.appendingPathComponent("Temporarily unavailable.mkv")
        try FileManager.default.moveItem(at: files[0], to: parked)
        let overdue = previously.due.addingTimeInterval(60)
        _ = try await store.pollAutoDelete(now: overdue)
        XCTAssertEqual(try state(db).pending.first?.pausedForUnregisteredFolder, true)
        let ignored = try await store.setUserIgnored(mediaID: a.proof.mediaID, ignored: true)
        XCTAssertTrue(ignored)
        XCTAssertFalse(try state(db).pending.contains { $0.id == previously.id }, "Explicit Ignore must withdraw old exact-file consent")
        let restored = try await store.setUserIgnored(mediaID: a.proof.mediaID, ignored: false)
        XCTAssertTrue(restored)
        try FileManager.default.moveItem(at: parked, to: files[0])
        _ = try await store.pollAutoDelete(now: overdue.addingTimeInterval(300))
        let due = try await store.processAutoDeleteDue(now: overdue.addingTimeInterval(300))
        XCTAssertTrue(due.deletedPaths.isEmpty, "Restoring a file must not immediately delete it with an old expired deadline")
        XCTAssertTrue(FileManager.default.fileExists(atPath: files[0].path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: files[1].path), "The unrelated linked version must remain untouched")
        let fresh = try XCTUnwrap(state(db).pending.first)
        XCTAssertNotEqual(fresh.id, previously.id)
        XCTAssertEqual(fresh.due, overdue.addingTimeInterval(3900))
        XCTAssertEqual(fresh.eligibility.proof.mediaID, a.proof.mediaID)
    }

    func testPausedIgnoreRestoreAfterFolderIDChangeSchedulesFreshDeadline() async throws {
        let (root, db, store, files) = try await fixture(["QA Film (2025).mkv", "Versions/QA Film (2025).mp4"])
        let secondFolder = root.appendingPathComponent("Downloads")
        try FileManager.default.createDirectory(at: secondFolder, withIntermediateDirectories: true)
        try await store.add(secondFolder)
        let a = try await candidate(store, files[0])
        let b = try await candidate(store, files[1])
        let pool = try LibraryDatabase(url: db, migrator: LibrarySchema.migrator).pool
        try await pool.write { db in
            let item = try XCTUnwrap(Int64.fetchOne(db, sql: "SELECT item_id FROM media_file WHERE id=?", arguments: [a.proof.mediaID]))
            try db.execute(sql: "UPDATE item SET locked=1 WHERE id=?", arguments: [item])
            try db.execute(sql: "UPDATE media_file SET item_id=? WHERE id=?", arguments: [item, b.proof.mediaID])
        }
        try await store.enableAutoDelete(candidate(store, files[0]), now: completion)
        try await mark(store, files, at: completion)
        let previously = try XCTUnwrap(state(db).pending.first)
        XCTAssertEqual(previously.eligibility.proof.mediaID, a.proof.mediaID)
        XCTAssertEqual(try state(db).pending.count, 1)
        try await store.remove(previously.eligibility.proof.folderID)
        try await store.add(files[0].deletingLastPathComponent())
        _ = try await store.scan()
        let registered = try await store.indexedVideos()
        let exact = try XCTUnwrap(registered.first { $0.id == a.proof.mediaID })
        XCTAssertEqual(exact.linkedVersionCount, 2, "The Ignore This File menu is actually available")
        XCTAssertNotEqual(exact.folderID, previously.eligibility.proof.folderID, "The retained second folder forces a new registration ID")
        let parked = root.appendingPathComponent("Temporarily unavailable.mkv")
        try FileManager.default.moveItem(at: files[0], to: parked)
        let overdue = previously.due.addingTimeInterval(60)
        _ = try await store.pollAutoDelete(now: overdue)
        XCTAssertEqual(try state(db).pending.first?.pausedForUnregisteredFolder, true)
        let ignored = try await store.setUserIgnored(mediaID: a.proof.mediaID, ignored: true)
        XCTAssertTrue(ignored)
        XCTAssertFalse(try state(db).pending.contains { $0.id == previously.id }, "Explicit Ignore must withdraw old exact-file consent")
        let restored = try await store.setUserIgnored(mediaID: a.proof.mediaID, ignored: false)
        XCTAssertTrue(restored)
        try FileManager.default.moveItem(at: parked, to: files[0])
        _ = try await store.pollAutoDelete(now: overdue.addingTimeInterval(300))
        let due = try await store.processAutoDeleteDue(now: overdue.addingTimeInterval(300))
        XCTAssertTrue(due.deletedPaths.isEmpty, "Restoring a file must not immediately delete it with an old expired deadline")
        XCTAssertTrue(FileManager.default.fileExists(atPath: files[0].path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: files[1].path), "The unrelated linked version must remain untouched")
        let fresh = try XCTUnwrap(state(db).pending.first)
        XCTAssertNotEqual(fresh.id, previously.id)
        XCTAssertEqual(fresh.due, overdue.addingTimeInterval(3900))
        XCTAssertEqual(fresh.eligibility.proof.mediaID, a.proof.mediaID)
    }

    func testDifferentVolumeReusingDetachedMountPathCannotPurgeHistoryOrDeadline() async throws {
        let (root, db, store, files) = try await fixture(["QA Film (2025).mkv"])
        let initial = try await candidate(store, files[0])
        try await store.enableAutoDelete(initial, now: completion)
        try await mark(store, files, at: completion)
        let pending = try XCTUnwrap(state(db).pending.first)
        let folder = files[0].deletingLastPathComponent()
        try await store.remove(initial.proof.folderID)
        // Emulate the unavailable old volume without touching a real drive.
        // The current directory is physically readable on a different volume
        // identity, exactly as after another disk mounts at the same path.
        let pool = try LibraryDatabase(url: db, migrator: LibrarySchema.migrator).pool
        let oldVolume = "fixture-disconnected-volume-A"
        try await pool.write { db in
            try db.execute(sql: "UPDATE media_file SET detached_volume_uuid=? WHERE id=?", arguments: [oldVolume, initial.proof.mediaID])
        }
        try FileManager.default.moveItem(at: files[0], to: root.appendingPathComponent("Original on unavailable drive.mkv"))
        try await store.add(folder)
        _ = try await store.scan()
        try await pool.read { db in
            let actualVolume = try String.fetchOne(db, sql: "SELECT volume_uuid FROM library_folder")
            XCTAssertNotEqual(actualVolume, oldVolume)
            XCTAssertEqual(try Bool.fetchOne(db, sql: "SELECT watched FROM playback_state WHERE media_file_id=?", arguments: [initial.proof.mediaID]), true)
            let after = try LibraryAutoDeleteState.load(db)
            XCTAssertEqual(after.pending.first?.id, pending.id)
            XCTAssertEqual(after.pending.first?.due, pending.due)
            XCTAssertEqual(after.rules.first?.id, pending.eligibility.ruleID)
        }
    }

    func testReusedMountWithIdenticalFileDoesNotAdoptOtherVolumesDeadline() async throws {
        let (root, db, store, files) = try await fixture(["QA Film (2025).mkv"])
        let initial = try await candidate(store, files[0])
        try await store.enableAutoDelete(initial, now: completion)
        try await mark(store, files, at: completion)
        let before = try XCTUnwrap(state(db).pending.first)
        let folder = files[0].deletingLastPathComponent()
        try await store.remove(initial.proof.folderID)
        let pool = try LibraryDatabase(url: db, migrator: LibrarySchema.migrator).pool
        let oldVolume = "fixture-unavailable-volume-A"
        try await pool.write { db in
            try db.execute(sql: "UPDATE media_file SET detached_volume_uuid=? WHERE id=?", arguments: [oldVolume, initial.proof.mediaID])
            try db.execute(sql: """
                UPDATE settings_kv SET value=json_set(value,'$.rules[0].movieProof.volume',?,'$.pending[0].eligibility.proof.volume',?)
                WHERE key='auto-delete-after-watching-v3'
                """, arguments: [oldVolume, oldVolume])
        }
        let parked = root.appendingPathComponent("Original on unavailable drive.mkv")
        try FileManager.default.moveItem(at: files[0], to: parked)
        try FileManager.default.copyItem(at: parked, to: files[0])
        try await store.add(folder)
        _ = try await store.scan()
        let newFile = try await candidate(store, files[0])
        XCTAssertNotEqual(newFile.proof.mediaID, initial.proof.mediaID)
        XCTAssertFalse(newFile.enabled)
        let result = try await store.processAutoDeleteDue(now: before.due.addingTimeInterval(1))
        XCTAssertTrue(result.deletedPaths.isEmpty)
        XCTAssertEqual(try state(db).pending.first?.id, before.id)
        XCTAssertEqual(try state(db).pending.first?.due, before.due)
        XCTAssertTrue(FileManager.default.fileExists(atPath: files[0].path))
    }

    func testPlaybackAndReRegistrationKeepIdenticalFilesOnDifferentVolumesIndependent() async throws {
        let (root, db, store, files) = try await fixture(["QA Film (2025).mkv"])
        let initial = try await candidate(store, files[0])
        try await store.enableAutoDelete(initial, now: completion)
        try await mark(store, files, at: completion)
        let before = try XCTUnwrap(state(db).pending.first)
        let folder = files[0].deletingLastPathComponent()
        try await store.remove(initial.proof.folderID)
        let pool = try LibraryDatabase(url: db, migrator: LibrarySchema.migrator).pool
        let oldVolume = "fixture-unavailable-volume-A"
        try await pool.write { db in
            try db.execute(sql: "UPDATE media_file SET detached_volume_uuid=? WHERE id=?", arguments: [oldVolume, initial.proof.mediaID])
            try db.execute(sql: """
                UPDATE settings_kv SET value=json_set(value,'$.rules[0].movieProof.volume',?,'$.pending[0].eligibility.proof.volume',?)
                WHERE key='auto-delete-after-watching-v3'
                """, arguments: [oldVolume, oldVolume])
        }
        let parked = root.appendingPathComponent("Original on unavailable drive.mkv")
        try FileManager.default.moveItem(at: files[0], to: parked)
        try FileManager.default.copyItem(at: parked, to: files[0])
        try await store.add(folder)
        _ = try await store.scan()
        let newFile = try await candidate(store, files[0])
        XCTAssertNotEqual(newFile.proof.mediaID, initial.proof.mediaID)
        XCTAssertFalse(newFile.enabled)
        let history = LibraryPlaybackStore(pool: pool)
        let (bindingB, playbackB) = try history.bindPlayback(for: files[0].path)
        XCTAssertEqual(bindingB.id, newFile.proof.mediaID)
        XCTAssertFalse(playbackB?.watched ?? false)
        let originalWatched = try await pool.read { db in try Bool.fetchOne(db, sql: "SELECT watched FROM playback_state WHERE media_file_id=?", arguments: [initial.proof.mediaID]) }
        XCTAssertEqual(originalWatched, true)
        try history.savePosition(for: files[0].path, position: 90, duration: 600, binding: bindingB)
        let result = try await store.processAutoDeleteDue(now: before.due.addingTimeInterval(1))
        XCTAssertTrue(result.deletedPaths.isEmpty)
        XCTAssertEqual(try state(db).pending.first?.id, before.id)
        XCTAssertEqual(try state(db).pending.first?.due, before.due)
        XCTAssertTrue(FileManager.default.fileExists(atPath: files[0].path))
        try await store.remove(newFile.proof.folderID)
        try FileManager.default.removeItem(at: files[0])
        try FileManager.default.moveItem(at: parked, to: files[0])
        let reconnectedA = LibraryFolderStore(databaseURL: db, volumeUUID: { _ in oldVolume })
        try await reconnectedA.add(folder)
        // The real filesystem is a single volume. Walk its actual files, then
        // inject A's simulated UUID exactly as a real remount would report it.
        let (registeredID, registeredPath, bookmark) = try await pool.read { db -> (Int64, String, Data) in
            let row = try XCTUnwrap(Row.fetchOne(db, sql: "SELECT id,last_known_path,bookmark FROM library_folder"))
            return (row["id"], row["last_known_path"], row["bookmark"])
        }
        let url = URL(fileURLWithPath: registeredPath)
        let walk = try LibraryScanWalk.walk(.init(id: registeredID, url: url, volume: nil), control: LibraryScanControl())
        let simulated = LibraryScanWalk.Result(root: .init(id: registeredID, url: url, volume: oldVolume),
            reachable: walk.reachable, complete: walk.complete, files: walk.files)
        try await pool.write { db in
            _ = try LibraryScanIndex.apply([.init(result: simulated, registeredPath: registeredPath, bookmark: bookmark)], in: db)
        }
        _ = try await reconnectedA.recomputeAutoDelete(now: before.due.addingTimeInterval(2))
        let restored = try await candidate(reconnectedA, files[0])
        XCTAssertEqual(restored.proof.mediaID, initial.proof.mediaID)
        XCTAssertEqual(try state(db).pending.first?.id, before.id)
        XCTAssertEqual(try state(db).pending.first?.due, before.due)
        let bPosition = try await pool.read { db in try Double.fetchOne(db, sql: "SELECT position FROM playback_state WHERE media_file_id=?", arguments: [bindingB.id]) }
        XCTAssertEqual(bPosition, 90)
    }

    func testSiblingScanCannotAdoptHistoryFromDisconnectedVolumeAfterOtherContentPlayback() async throws {
        let (root, db, store, files) = try await fixture(["QA Film (2025).mkv"])
        let initial = try await candidate(store, files[0])
        try await store.enableAutoDelete(initial, now: completion)
        try await mark(store, files, at: completion)
        let before = try XCTUnwrap(state(db).pending.first)
        try await store.remove(initial.proof.folderID)
        let pool = try LibraryDatabase(url: db, migrator: LibrarySchema.migrator).pool
        let oldVolume = "fixture-disconnected-volume-A"
        try await pool.write { db in
            try db.execute(sql: "UPDATE media_file SET detached_volume_uuid=? WHERE id=?", arguments: [oldVolume, initial.proof.mediaID])
            try db.execute(sql: """
                UPDATE settings_kv SET value=json_set(value,'$.rules[0].movieProof.volume',?,'$.pending[0].eligibility.proof.volume',?)
                WHERE key='auto-delete-after-watching-v3'
                """, arguments: [oldVolume, oldVolume])
        }
        let sibling = root.appendingPathComponent("Sibling")
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: false)
        let copy = sibling.appendingPathComponent(files[0].lastPathComponent)
        try FileManager.default.copyItem(at: files[0], to: copy)
        try Data(repeating: 99, count: 1_100_000).write(to: files[0], options: .atomic)
        let history = LibraryPlaybackStore(pool: pool)
        let (replacement, _) = try history.bindPlayback(for: files[0].path)
        XCTAssertNotEqual(replacement.id, initial.proof.mediaID)
        try await store.add(sibling)
        _ = try await store.scan()
        let current = try await candidate(store, copy)
        XCTAssertNotEqual(current.proof.mediaID, initial.proof.mediaID)
        let rows = try await store.indexedVideos()
        XCTAssertFalse(try XCTUnwrap(rows.first { $0.id == current.proof.mediaID }).isWatched)
        let saved = try await pool.read { db -> (Int64?, Bool)? in
            try Row.fetchOne(db, sql: "SELECT m.folder_id,p.watched FROM media_file m JOIN playback_state p ON p.media_file_id=m.id WHERE m.id=?", arguments: [initial.proof.mediaID]).map { ($0["folder_id"], $0["watched"]) }
        }
        XCTAssertNotNil(saved)
        XCTAssertNil(saved?.0)
        XCTAssertEqual(saved?.1, true)
        let after = try state(db)
        XCTAssertEqual(after.pending.first?.id, before.id)
        XCTAssertEqual(after.pending.first?.due, before.due)
        XCTAssertEqual(after.rules.first?.id, before.eligibility.ruleID)
    }

    func testSiblingScanRecoversHistoryWhenOriginalPathReplacementIsOnSameVolume() async throws {
        let (root, db, store, files) = try await fixture(["QA Film (2025).mkv"])
        let initial = try await candidate(store, files[0])
        try await mark(store, files, at: completion)
        try await store.remove(initial.proof.folderID)
        let sibling = root.appendingPathComponent("Sibling")
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: false)
        let moved = sibling.appendingPathComponent(files[0].lastPathComponent)
        try FileManager.default.moveItem(at: files[0], to: moved)
        try Data(repeating: 99, count: 1_100_000).write(to: files[0], options: .atomic)
        let pool = try LibraryDatabase(url: db, migrator: LibrarySchema.migrator).pool
        let history = LibraryPlaybackStore(pool: pool)
        let (replacement, _) = try history.bindPlayback(for: files[0].path)
        XCTAssertNotEqual(replacement.id, initial.proof.mediaID)
        try await store.add(sibling)
        _ = try await store.scan()
        let current = try await candidate(store, moved)
        XCTAssertEqual(current.proof.mediaID, initial.proof.mediaID)
        let rows = try await store.indexedVideos()
        XCTAssertTrue(try XCTUnwrap(rows.first { $0.id == current.proof.mediaID }).isWatched)
    }

    func testConfirmedAbsenceOnOriginalVolumePurgesDetachedHistory() async throws {
        let (_, db, store, files) = try await fixture(["QA Film (2025).mkv"])
        let initial = try await candidate(store, files[0])
        try await store.enableAutoDelete(initial, now: completion)
        try await mark(store, files, at: completion)
        let folder = files[0].deletingLastPathComponent()
        try await store.remove(initial.proof.folderID)
        try FileManager.default.removeItem(at: files[0])
        try await store.add(folder)
        _ = try await store.scan()
        let pool = try LibraryDatabase(url: db, migrator: LibrarySchema.migrator).pool
        try await pool.read { db in
            XCTAssertNil(try Int64.fetchOne(db, sql: "SELECT id FROM media_file WHERE id=?", arguments: [initial.proof.mediaID]))
            XCTAssertNil(try Bool.fetchOne(db, sql: "SELECT watched FROM playback_state WHERE media_file_id=?", arguments: [initial.proof.mediaID]))
        }
        XCTAssertTrue(try state(db).pending.isEmpty)
        XCTAssertTrue(try state(db).rules.isEmpty)
    }

    func testRecreatedParentDuringFolderUnregistrationPreservesExactFileConsent() async throws {
        let (root, db, store, files) = try await fixture(["Subfolder/QA Film (2025).mkv"])
        try await store.enableAutoDelete(candidate(store, files[0]), now: completion)
        try await mark(store, files, at: completion)
        let original = try XCTUnwrap(state(db).pending.first)
        let parent = files[0].deletingLastPathComponent()
        let registered = parent.deletingLastPathComponent()
        try await store.remove(original.eligibility.proof.folderID)
        let parked = root.appendingPathComponent("Parked.mkv")
        try FileManager.default.moveItem(at: files[0], to: parked)
        try FileManager.default.removeItem(at: parent)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
        try FileManager.default.moveItem(at: parked, to: files[0])
        try await store.add(registered)
        _ = try await store.scan()
        let fresh = try await candidate(store, files[0])
        XCTAssertEqual(fresh.proof.identity, original.eligibility.proof.identity)
        XCTAssertNotEqual(fresh.proof.parentIdentity, original.eligibility.proof.parentIdentity)
        let result = try await store.processAutoDeleteDue(now: original.due.addingTimeInterval(1))
        XCTAssertEqual(result.deletedPaths, [files[0].resolvingSymlinksInPath().path], "Deletion consent belongs to the verified original file; the freshly validated parent is not a new file")
        XCTAssertFalse(FileManager.default.fileExists(atPath: files[0].path))
    }

    func testRenameWhileUnregisteredPreservesExactHistoryAndRule() async throws {
        let (_, db, store, files) = try await fixture(["QA Film (2025).mkv"])
        let before = try await candidate(store, files[0])
        try await store.enableAutoDelete(before, now: completion)
        try await mark(store, files, at: completion)
        let original = try XCTUnwrap(state(db).pending.first)
        let folder = files[0].deletingLastPathComponent()
        try await store.remove(before.proof.folderID)
        let renamed = folder.appendingPathComponent("QA Film Renamed (2025).mkv")
        try FileManager.default.moveItem(at: files[0], to: renamed)
        try await store.add(folder)
        // Reproduce the reviewer's temporarily unreadable destination first.
        let pool = try LibraryDatabase(url: db, migrator: LibrarySchema.migrator).pool
        let registration = try await pool.read { db -> (Int64, String, Data, String?) in
            let row = try XCTUnwrap(Row.fetchOne(db, sql: "SELECT id,last_known_path,bookmark,volume_uuid FROM library_folder"))
            return (row[0], row[1], row[2], row[3])
        }
        let scan = try LibraryScanWalk.walk(.init(id: registration.0, url: folder, volume: registration.3), control: LibraryScanControl())
        let unavailable = LibraryScanWalk.Result(root: scan.root, reachable: true, complete: true, files: scan.files.map {
            LibraryScanWalk.File(path: $0.path, size: $0.size, mtime: $0.mtime, resourceID: $0.resourceID, fingerprint: nil)
        })
        try await pool.write { db in
            _ = try LibraryScanIndex.apply([.init(result: unavailable, registeredPath: registration.1, bookmark: registration.2)], in: db)
            XCTAssertEqual(try Bool.fetchOne(db, sql: "SELECT watched FROM playback_state WHERE media_file_id=?", arguments: [before.proof.mediaID]), true)
            XCTAssertEqual(try LibraryAutoDeleteState.load(db).pending.first?.id, original.id)
        }
        _ = try await store.scan()
        let after = try await candidate(store, renamed)
        XCTAssertEqual(after.proof.mediaID, before.proof.mediaID)
        let visible = try await store.indexedVideos()
        XCTAssertTrue(try XCTUnwrap(visible.first { $0.id == after.proof.mediaID }).isWatched)
        let persisted = try state(db)
        XCTAssertEqual(persisted.rules.first?.id, original.eligibility.ruleID)
        XCTAssertEqual(persisted.pending.first?.id, original.id)
        XCTAssertEqual(persisted.pending.first?.due, original.due)
        let deleted = try await store.processAutoDeleteDue(now: original.due.addingTimeInterval(1))
        XCTAssertEqual(deleted.deletedPaths, [renamed.resolvingSymlinksInPath().path])
    }

    func testDetachedRenameDoesNotMergeByteIdenticalDifferentFile() async throws {
        let (root, db, store, files) = try await fixture(["QA Film (2025).mkv"])
        let old = try await candidate(store, files[0])
        try await store.enableAutoDelete(old, now: completion)
        try await mark(store, files, at: completion)
        let folder = files[0].deletingLastPathComponent()
        try await store.remove(old.proof.folderID)
        let outside = root.appendingPathComponent("Original outside.mkv")
        try FileManager.default.moveItem(at: files[0], to: outside)
        let copy = folder.appendingPathComponent("Renamed copy (2025).mkv")
        try FileManager.default.copyItem(at: outside, to: copy)
        try await store.add(folder)
        _ = try await store.scan()
        let fresh = try await candidate(store, copy)
        XCTAssertNotEqual(fresh.proof.identity, old.proof.identity)
        XCTAssertFalse(fresh.enabled)
        let indexed = try await store.indexedVideos()
        XCTAssertFalse(try XCTUnwrap(indexed.first { $0.id == fresh.proof.mediaID }).isWatched)
        XCTAssertTrue(try state(db).pending.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: outside.path))
    }

    func testVerifiedDetachedRenameKeepsOriginalIDAfterDirectPlaybackAtDestination() async throws {
        let (_, db, store, files) = try await fixture(["QA Film (2025).mkv"])
        let old = try await candidate(store, files[0])
        try await store.enableAutoDelete(old, now: completion)
        try await mark(store, files, at: completion)
        let rule = try XCTUnwrap(state(db).rules.first)
        let folder = files[0].deletingLastPathComponent()
        try await store.remove(old.proof.folderID)
        let renamed = folder.appendingPathComponent("Renamed QA Film (2025).mkv")
        try FileManager.default.moveItem(at: files[0], to: renamed)
        let history = LibraryPlaybackStore(pool: try LibraryDatabase(url: db, migrator: LibrarySchema.migrator).pool)
        let (direct, _) = try history.bindPlayback(for: renamed.path)
        XCTAssertNotEqual(direct.id, old.proof.mediaID)
        try history.saveTrack(for: renamed.path, track: .audio, id: 3, binding: direct)
        try await store.add(folder)
        _ = try await store.scan()
        let candidate = try await candidate(store, renamed)
        XCTAssertEqual(candidate.proof.mediaID, old.proof.mediaID)
        XCTAssertEqual(try history.position(for: renamed.path)?.audioTrackID, 3)
        XCTAssertEqual(try state(db).rules.first?.id, rule.id)
    }

    func testVerifiedDetachedRenameKeepsOriginalIDAfterScopedDestinationScan() async throws {
        let (root, db, store, files) = try await fixture(["QA Film (2025).mkv"])
        let old = try await candidate(store, files[0])
        try await store.enableAutoDelete(old, now: completion)
        try await mark(store, files, at: completion)
        let request = try XCTUnwrap(state(db).pending.first)
        let second = root.appendingPathComponent("Downloads")
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        try await store.add(second)
        let folder = files[0].deletingLastPathComponent()
        try await store.remove(old.proof.folderID)
        let renamed = folder.appendingPathComponent("Renamed QA Film (2025).mkv")
        try FileManager.default.moveItem(at: files[0], to: renamed)
        try await store.add(folder)
        let registeredFolders = try await store.folders()
        let added = try XCTUnwrap(registeredFolders.first { $0.path == folder.resolvingSymlinksInPath().path })
        _ = try await store.scan(added.id)
        _ = try await store.scan()
        let candidate = try await candidate(store, renamed)
        XCTAssertEqual(candidate.proof.mediaID, old.proof.mediaID)
        XCTAssertEqual(try state(db).pending.first?.id, request.id)
        XCTAssertEqual(try state(db).pending.first?.due, request.due)
    }

    func testPreviouslyUnwatchedMovieRuleFollowsVerifiedRenameWhileUnregistered() async throws {
        let (_, db, store, files) = try await fixture(["QA Film (2025).mkv"])
        let old = try await candidate(store, files[0])
        try await store.enableAutoDelete(old, now: completion)
        let ruleID = try XCTUnwrap(state(db).rules.first?.id)
        XCTAssertTrue(try state(db).pending.isEmpty)
        let folder = files[0].deletingLastPathComponent()
        try await store.remove(old.proof.folderID)
        let renamed = folder.appendingPathComponent("Renamed QA Film (2025).mkv")
        try FileManager.default.moveItem(at: files[0], to: renamed)
        try await store.add(folder)
        _ = try await store.scan()
        try await mark(store, [renamed], at: completion.addingTimeInterval(60))
        let pending = try XCTUnwrap(state(db).pending.first)
        XCTAssertEqual(pending.eligibility.ruleID, ruleID)
        XCTAssertEqual(pending.eligibility.proof.mediaID, old.proof.mediaID)
        XCTAssertEqual(pending.due, completion.addingTimeInterval(3660))
        XCTAssertEqual(pending.eligibility.proof.path, renamed.resolvingSymlinksInPath().path)
    }

    func testByteIdenticalReplacementInRecreatedParentDoesNotInheritDeletion() async throws {
        let (root, db, store, files) = try await fixture(["Subfolder/QA Film (2025).mkv"])
        try await store.enableAutoDelete(candidate(store, files[0]), now: completion)
        try await mark(store, files, at: completion)
        let original = try XCTUnwrap(state(db).pending.first)
        let parent = files[0].deletingLastPathComponent()
        let registered = parent.deletingLastPathComponent()
        try await store.remove(original.eligibility.proof.folderID)
        let parked = root.appendingPathComponent("Original.mkv")
        try FileManager.default.moveItem(at: files[0], to: parked)
        try FileManager.default.removeItem(at: parent)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
        try FileManager.default.copyItem(at: parked, to: files[0])
        try await store.add(registered)
        _ = try await store.scan()
        let replacement = try await candidate(store, files[0])
        XCTAssertNotEqual(replacement.proof.identity, original.eligibility.proof.identity)
        let result = try await store.processAutoDeleteDue(now: original.due.addingTimeInterval(1))
        XCTAssertTrue(result.deletedPaths.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: parked.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: files[0].path))
    }

    func testUnwatchedMovieOptInSurvivesFolderIDChangeBeforeFirstSchedule() async throws {
        let (root, db, store, files) = try await fixture(["QA Film (2025).mkv"])
        let second = root.appendingPathComponent("Downloads")
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        try await store.add(second)
        let initial = try await candidate(store, files[0])
        try await store.enableAutoDelete(initial, now: completion)
        let rule = try XCTUnwrap(state(db).rules.first)
        XCTAssertTrue(try state(db).pending.isEmpty)
        try await store.remove(initial.proof.folderID)
        try await store.add(files[0].deletingLastPathComponent())
        _ = try await store.scan()
        let current = try await candidate(store, files[0])
        XCTAssertEqual(current.proof.mediaID, initial.proof.mediaID)
        XCTAssertNotEqual(current.proof.folderID, initial.proof.folderID)
        try await mark(store, files, at: completion.addingTimeInterval(60))
        let started = try XCTUnwrap(state(db).pending.first)
        XCTAssertEqual(started.eligibility.ruleID, rule.id)
        XCTAssertEqual(started.eligibility.proof.folderID, current.proof.folderID)
        XCTAssertEqual(started.due, completion.addingTimeInterval(3660))
    }

    func testMovieWithoutPendingRequestNeverTransfersRuleToReplacementAfterReRegistration() async throws {
        let (root, db, store, files) = try await fixture(["QA Film (2025).mkv"])
        let second = root.appendingPathComponent("Downloads")
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        try await store.add(second)
        let initial = try await candidate(store, files[0])
        try await store.enableAutoDelete(initial, now: completion)
        try await store.remove(initial.proof.folderID)
        try FileManager.default.moveItem(at: files[0], to: root.appendingPathComponent("Original.mkv"))
        try Data(repeating: 92, count: 1_200_012).write(to: files[0])
        try await store.add(files[0].deletingLastPathComponent())
        _ = try await store.scan()
        try await mark(store, files, at: completion.addingTimeInterval(60))
        let replacement = try await candidate(store, files[0])
        XCTAssertFalse(replacement.enabled)
        XCTAssertTrue(try state(db).pending.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: files[0].path))
    }

    func testPausedFolderRequestRecoversOnSecondRetryWithoutNewIndexChange() async throws {
        let (root, db, store, files) = try await fixture(["QA Film (2025).mkv"])
        try await store.enableAutoDelete(candidate(store, files[0]), now: completion)
        try await mark(store, files, at: completion)
        let original = try XCTUnwrap(state(db).pending.first)
        let folder = files[0].deletingLastPathComponent()
        try await store.remove(original.eligibility.proof.folderID)
        try await store.add(folder)
        _ = try await store.scan()
        let parked = root.appendingPathComponent("Parked.mkv")
        try FileManager.default.moveItem(at: files[0], to: parked)
        let measured = LibraryFolderStore(databaseURL: db)
        let start = completion.addingTimeInterval(60)
        _ = try await measured.pollAutoDelete(now: start)
        _ = try await measured.pollAutoDelete(now: start.addingTimeInterval(300))
        try FileManager.default.moveItem(at: parked, to: files[0])
        _ = try await measured.pollAutoDelete(now: start.addingTimeInterval(599))
        XCTAssertEqual(try state(db).pending.first?.pausedForUnregisteredFolder, true)
        _ = try await measured.pollAutoDelete(now: start.addingTimeInterval(600))
        let recovered = try XCTUnwrap(state(db).pending.first)
        XCTAssertNotEqual(recovered.pausedForUnregisteredFolder, true)
        XCTAssertEqual(recovered.id, original.id)
        XCTAssertEqual(recovered.due, original.due)
        XCTAssertEqual(recovered.eligibility.eligibleAt, original.eligibility.eligibleAt)
    }

    func testPausedFolderRequestKeepsDeadlineAcrossRelaunchDuringRetry() async throws {
        let (_, db, store, files) = try await fixture(["QA Film (2025).mkv"])
        try await store.enableAutoDelete(candidate(store, files[0]), now: completion)
        try await mark(store, files, at: completion)
        let original = try XCTUnwrap(state(db).pending.first)
        try await store.remove(original.eligibility.proof.folderID)
        try await store.add(files[0].deletingLastPathComponent())
        _ = try await store.scan()
        let temporarilyUnavailable = LibraryFolderStore(databaseURL: db, volumeUUID: { _ in "temporarily-unavailable" })
        let start = completion.addingTimeInterval(60)
        _ = try await temporarilyUnavailable.pollAutoDelete(now: start)
        _ = try await temporarilyUnavailable.pollAutoDelete(now: start.addingTimeInterval(300))
        XCTAssertEqual(try state(db).pending.first?.pausedForUnregisteredFolder, true)
        // Reopening the app establishes a fresh store and scan, not a new timer.
        let reopened = LibraryFolderStore(databaseURL: db)
        _ = try await reopened.scan()
        _ = try await reopened.pollAutoDelete(now: start.addingTimeInterval(301))
        let recovered = try XCTUnwrap(state(db).pending.first)
        XCTAssertNotEqual(recovered.pausedForUnregisteredFolder, true)
        XCTAssertEqual(recovered.id, original.id)
        XCTAssertEqual(recovered.due, original.due)
    }

    func testPausedFolderRequestRetriesThreeTimesAndRescanRestartsBudget() async throws {
        let (root, db, store, files) = try await fixture(["QA Film (2025).mkv"])
        try await store.enableAutoDelete(candidate(store, files[0]), now: completion)
        try await mark(store, files, at: completion)
        let original = try XCTUnwrap(state(db).pending.first)
        let folder = files[0].deletingLastPathComponent()
        try await store.remove(original.eligibility.proof.folderID)
        try await store.add(folder)
        _ = try await store.scan()
        let parked = root.appendingPathComponent("Parked.mkv")
        try FileManager.default.moveItem(at: files[0], to: parked)
        let counter = AutoDeleteVolumeCounter()
        let measured = LibraryFolderStore(databaseURL: db, volumeUUID: { url in
            counter.increment()
            return try url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
        })
        let start = completion.addingTimeInterval(60)
        _ = try await measured.pollAutoDelete(now: start)
        let initial = counter.count
        _ = try await measured.pollAutoDelete(now: start.addingTimeInterval(299))
        XCTAssertEqual(counter.count, initial)
        for i in 1...3 {
            let before = counter.count
            _ = try await measured.pollAutoDelete(now: start.addingTimeInterval(Double(i * 300)))
            XCTAssertGreaterThan(counter.count, before)
            XCTAssertEqual(try state(db).pending.first?.id, original.id)
            XCTAssertEqual(try state(db).pending.first?.due, original.due)
        }
        let exhausted = counter.count
        try FileManager.default.moveItem(at: parked, to: files[0])
        _ = try await measured.pollAutoDelete(now: start.addingTimeInterval(1200))
        XCTAssertEqual(counter.count, exhausted)
        XCTAssertEqual(try state(db).pending.first?.pausedForUnregisteredFolder, true)
        _ = try await measured.scan()
        _ = try await measured.pollAutoDelete(now: start.addingTimeInterval(1201))
        let restored = try XCTUnwrap(state(db).pending.first)
        XCTAssertNotEqual(restored.pausedForUnregisteredFolder, true)
        XCTAssertEqual(restored.id, original.id)
        XCTAssertEqual(restored.due, original.due)
    }

    func testIdlePollRetriesTemporaryPendingHoldsWithoutRepeatedPhysicalChecks() async throws {
        let (_, db, store, files) = try await fixture((1...2).map { "QA Show/Season 01/QA Show S01E0\($0).mkv" })
        try await store.enableAutoDelete(candidate(store, files[0]), now: completion)
        try await mark(store, files, at: completion)
        let original = try state(db).pending
        let due = try XCTUnwrap(original.first?.due)
        let observations = AutoDeleteVolumeCounter()
        let measured = LibraryFolderStore(databaseURL: db, volumeUUID: { url in
            observations.increment()
            return try url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
        })
        let moved = files[1].deletingLastPathComponent().appendingPathComponent(".temporary-away.mkv")
        try FileManager.default.moveItem(at: files[1], to: moved)
        let blocked = try await measured.processAutoDeleteDue(now: due)
        XCTAssertTrue(blocked.deletedPaths.isEmpty)
        XCTAssertTrue(try state(db).pending.allSatisfy(\.blocked))
        let initial = observations.count
        _ = try await measured.pollAutoDelete(now: due.addingTimeInterval(30))
        XCTAssertEqual(observations.count, initial)
        // The first outstanding retry still finds the prerequisite missing.
        _ = try await measured.pollAutoDelete(now: due.addingTimeInterval(300))
        XCTAssertGreaterThan(observations.count, initial)
        let retry = observations.count
        XCTAssertTrue(try state(db).pending.allSatisfy { $0.retryAfter == due.addingTimeInterval(600) })
        try FileManager.default.moveItem(at: moved, to: files[1])
        _ = try await measured.pollAutoDelete(now: due.addingTimeInterval(330))
        XCTAssertEqual(observations.count, retry)
        let recovered = try await measured.pollAutoDelete(now: due.addingTimeInterval(600))
        XCTAssertTrue(recovered.hasDue)
        XCTAssertGreaterThan(observations.count, retry)
        XCTAssertEqual(Set(try state(db).pending.map(\.id)), Set(original.map(\.id)))
        let deleted = try await measured.processAutoDeleteDue(now: due.addingTimeInterval(600))
        XCTAssertEqual(deleted.deletedPaths.count, 1)
    }

    func testIdlePollRetriesUnscheduledUnavailableEligibilityAtBoundedCadence() async throws {
        let (_, db, store, files) = try await fixture((1...2).map { "QA Show/Season 01/QA Show S01E0\($0).mkv" })
        try await store.enableAutoDelete(candidate(store, files[0]), now: completion)
        let moved = files[1].deletingLastPathComponent().appendingPathComponent(".temporary-away.mkv")
        try FileManager.default.moveItem(at: files[1], to: moved)
        try await mark(store, files, at: completion)
        XCTAssertTrue(try state(db).pending.isEmpty)
        let observations = AutoDeleteVolumeCounter()
        let measured = LibraryFolderStore(databaseURL: db, volumeUUID: { url in
            observations.increment()
            return try url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
        })
        _ = try await measured.pollAutoDelete(now: completion)
        let first = observations.count
        try FileManager.default.moveItem(at: moved, to: files[1])
        _ = try await measured.pollAutoDelete(now: completion.addingTimeInterval(299))
        XCTAssertEqual(observations.count, first)
        XCTAssertTrue(try state(db).pending.isEmpty)
        _ = try await measured.pollAutoDelete(now: completion.addingTimeInterval(300))
        XCTAssertGreaterThan(observations.count, first)
        let scheduled = try XCTUnwrap(try state(db).pending.first)
        XCTAssertEqual(scheduled.due, completion.addingTimeInterval(3900))
    }

    func testUnchangedCheckpointsSkipPhysicalEligibilityButTransitionsAndSuppressionReleaseRefresh() async throws {
        let count = 48
        let (_, db, store, files) = try await fixture((1...count).map { "QA Show/Season 01/QA Show S01E\(String(format: "%02d", $0)).mkv" })
        try await store.enableAutoDelete(candidate(store, files[0]), now: completion)
        try await mark(store, files, at: completion)
        let observations = AutoDeleteVolumeCounter()
        let measuredStore = LibraryFolderStore(databaseURL: db, volumeUUID: { url in
            observations.increment()
            return try url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
        })
        let database = try LibraryDatabase(url: db, migrator: LibrarySchema.migrator)
        let playback = LibraryPlaybackStore(pool: database.pool)
        let path = files[0].resolvingSymlinksInPath().path
        let start = ContinuousClock.now
        for i in 1...5 {
            let changed = try playback.savePosition(for: path, position: 950 + Double(i), duration: 1000,
                                                   now: completion.addingTimeInterval(Double(i)), trackAutoDeleteChange: true)
            XCTAssertFalse(changed)
            if changed { _ = try await measuredStore.recomputeAutoDelete(now: completion.addingTimeInterval(Double(i))) }
        }
        print("AUTO DELETE optimized: \(observations.count) physical validations for 5 unchanged watched checkpoints / \(count) episodes; elapsed \(start.duration(to: .now))")
        XCTAssertEqual(observations.count, 0)
        let pending = try XCTUnwrap(try state(db).pending.first { $0.eligibility.episode == 1 })
        try await measuredStore.cancelAutoDelete(pending.id)
        XCTAssertTrue(try playback.savePosition(for: path, position: 960, duration: 1000,
                                               now: completion.addingTimeInterval(10), trackAutoDeleteChange: true),
                      "Fresh checkpoint releases persisted suppression even when watched remains true")
        _ = try await measuredStore.recomputeAutoDelete(now: completion.addingTimeInterval(10))
        XCTAssertEqual(observations.count, count)
        XCTAssertTrue(try state(db).pending.contains { $0.eligibility.episode == 1 && $0.id != pending.id })
        XCTAssertFalse(try playback.savePosition(for: path, position: 970, duration: 1000,
                                                now: completion.addingTimeInterval(11), trackAutoDeleteChange: true))
        XCTAssertTrue(try playback.savePosition(for: path, position: 100, duration: 1000,
                                               now: completion.addingTimeInterval(12), trackAutoDeleteChange: true))
        _ = try await measuredStore.recomputeAutoDelete(now: completion.addingTimeInterval(12))
        XCTAssertEqual(try state(db).pending.count, count - 1)
        XCTAssertTrue(try playback.savePosition(for: path, position: 950, duration: 1000,
                                               now: completion.addingTimeInterval(13), trackAutoDeleteChange: true))
        _ = try await measuredStore.recomputeAutoDelete(now: completion.addingTimeInterval(13))
        XCTAssertEqual(try state(db).pending.count, count)
    }

    func testMasterDefaultOffAndAlreadyWatchedEnrollmentStartsFreshDelay() async throws {
        let (_, db, store, files) = try await fixture(["QA Movie (2024).mkv"], master: false)
        let config = try await store.autoDeleteConfiguration(); XCTAssertEqual(config, .init())
        let absent = try await store.autoDeleteCandidate(path: files[0].path); XCTAssertNil(absent)
        try await mark(store, files, at: completion.addingTimeInterval(-999_999))
        try await store.setAutoDeleteMasterEnabled(true)
        let empty = try await store.autoDeleteEntries(); XCTAssertTrue(empty.isEmpty)
        let c = try await candidate(store, files[0]); XCTAssertFalse(c.enabled)
        try await store.enableAutoDelete(c, now: completion)
        let before = try state(db); XCTAssertEqual(before.pending.count, 1)
        XCTAssertEqual(before.pending.first?.due, completion.addingTimeInterval(86_400))
        let early = try await store.processAutoDeleteDue(now: completion.addingTimeInterval(86_399)); XCTAssertTrue(early.deletedPaths.isEmpty)
        let reopened = LibraryFolderStore(databaseURL: db)
        let success = try await reopened.processAutoDeleteDue(now: completion.addingTimeInterval(86_400))
        XCTAssertEqual(success.deletedPaths.count, 1); XCTAssertFalse(FileManager.default.fileExists(atPath: files[0].path))
        let final = try state(db); XCTAssertTrue(final.pending.isEmpty); XCTAssertTrue(final.rules.isEmpty)
        let database = try LibraryDatabase(url: db, migrator: LibrarySchema.migrator)
        try await database.pool.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM playback_state"), 0)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM media_file"), 0)
        }
    }

    func testManualWatchedAndUnwatchedCancelThenRestartFullDelay() async throws {
        let (_, db, store, files) = try await fixture(["QA Movie (2024).mkv"])
        let c = try await candidate(store, files[0]); try await store.enableAutoDelete(c, now: completion)
        XCTAssertTrue(try state(db).pending.isEmpty)
        try await mark(store, files, at: completion)
        let first = try XCTUnwrap(try state(db).pending.first)
        XCTAssertEqual(first.due, completion.addingTimeInterval(3600))
        _ = try await store.recomputeAutoDelete(now: completion.addingTimeInterval(120))
        XCTAssertEqual(try state(db).pending, [first])
        try await mark(store, files, watched: false, at: completion.addingTimeInterval(200))
        XCTAssertTrue(try state(db).pending.isEmpty)
        let oldDue = try await store.processAutoDeleteDue(now: completion.addingTimeInterval(3600)); XCTAssertTrue(oldDue.deletedPaths.isEmpty)
        try await mark(store, files, at: completion.addingTimeInterval(3700))
        XCTAssertEqual(try state(db).pending.first?.due, completion.addingTimeInterval(7300))
        XCTAssertTrue(FileManager.default.fileExists(atPath: files[0].path))
    }

    func testCanonicalPlaybackCheckpointAndCreditsThresholdAreAuthoritative() async throws {
        let (_, db, store, files) = try await fixture(["QA Movie (2024).mkv"])
        let c = try await candidate(store, files[0]); try await store.enableAutoDelete(c, now: completion)
        let database = try LibraryDatabase(url: db, migrator: LibrarySchema.migrator)
        let playback = LibraryPlaybackStore(pool: database.pool)
        let path = files[0].resolvingSymlinksInPath().path
        try playback.savePosition(for: path, position: 100, duration: 1000, now: completion)
        _ = try await store.recomputeAutoDelete(now: completion); XCTAssertTrue(try state(db).pending.isEmpty)
        try playback.savePosition(for: path, position: 825, duration: 1000, now: completion.addingTimeInterval(10))
        _ = try await store.recomputeAutoDelete(now: completion.addingTimeInterval(15))
        XCTAssertEqual(try state(db).pending.first?.due, completion.addingTimeInterval(3615))
        // The independent playback writer can clear the flag without using
        // the folder store; scheduler must reread canonical state before unlink.
        try playback.savePosition(for: path, position: 100, duration: 1000, now: completion.addingTimeInterval(20))
        let due = try await store.processAutoDeleteDue(now: completion.addingTimeInterval(3615)); XCTAssertTrue(due.deletedPaths.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
        XCTAssertTrue(try state(db).pending.isEmpty)
    }

    func testCanceledFirstEpisodeDoesNotBlockLaterAutomaticDeletionCycles() async throws {
        let (_, db, store, files) = try await fixture((1...6).map { "QA Show/Season 01/QA Show S01E0\($0).mkv" })
        try await store.enableAutoDelete(candidate(store, files[0]), now: completion)
        try await mark(store, Array(files.prefix(4)), at: completion)
        let first = try XCTUnwrap(try state(db).pending.first { $0.eligibility.episode == 1 })
        let third = try XCTUnwrap(try state(db).pending.first { $0.eligibility.episode == 3 })
        try await store.cancelAutoDelete(first.id)
        let deletedSecond = try await store.processAutoDeleteDue(now: first.due)
        XCTAssertEqual(deletedSecond.deletedPaths, [files[1].resolvingSymlinksInPath().path])
        let reopened = LibraryFolderStore(databaseURL: db)
        _ = try await reopened.scan()
        let next = first.due.addingTimeInterval(10)
        try await mark(reopened, [files[4]], at: next)
        let pending = try state(db).pending
        XCTAssertEqual(pending.compactMap { $0.eligibility.episode }, [3, 4])
        XCTAssertTrue(pending.contains(third), "E3 remained continuously eligible")
        let fourth = try XCTUnwrap(pending.first { $0.eligibility.episode == 4 })
        XCTAssertEqual(fourth.due, next.addingTimeInterval(3600))
        let deletedThird = try await reopened.processAutoDeleteDue(now: next)
        XCTAssertEqual(deletedThird.deletedPaths, [files[2].resolvingSymlinksInPath().path])
        try await mark(reopened, [files[5]], at: next.addingTimeInterval(20))
        XCTAssertEqual(try state(db).pending.compactMap { $0.eligibility.episode }, [4, 5, 6])
        let deletedFourth = try await reopened.processAutoDeleteDue(now: fourth.due)
        XCTAssertEqual(deletedFourth.deletedPaths, [files[3].resolvingSymlinksInPath().path])
        XCTAssertTrue(FileManager.default.fileExists(atPath: files[0].path), "Canceled E1 remains on disk")
        XCTAssertTrue(FileManager.default.fileExists(atPath: files[5].path), "The newest completed episode still observes its grace period")
        let receipts = try state(db).deletedEpisodeNumbers(for: first.eligibility.ruleID)
        XCTAssertEqual(receipts[1], Set([2, 3, 4]))
        try await reopened.setAutoDeleteMasterEnabled(false)
        XCTAssertNil(try state(db).deletedEpisodes, "Revocation discards the old rule's gap permissions")
    }

    func testReintroducedEpisodeRetiresReceiptAndUnwatchedReplacementIsNotScheduled() async throws {
        let (_, db, store, files) = try await fixture((1...5).map { "QA Show/Season 01/QA Show S01E0\($0).mkv" })
        try await store.enableAutoDelete(candidate(store, files[0]), now: completion)
        try await mark(store, Array(files.prefix(4)), at: completion)
        let first = try XCTUnwrap(try state(db).pending.first { $0.eligibility.episode == 1 })
        try await store.cancelAutoDelete(first.id)
        let deleted = try await store.processAutoDeleteDue(now: first.due)
        XCTAssertEqual(deleted.deletedPaths, [files[1].resolvingSymlinksInPath().path])
        XCTAssertEqual(try state(db).deletedEpisodeNumbers(for: first.eligibility.ruleID)[1], Set([2]))
        // A new E2 is not the deleted version. It must block later episodes
        // and invalidate the old receipt even before physical reconciliation.
        try Data(repeating: 0x7a, count: 1_200_001).write(to: files[1])
        _ = try await store.scan()
        XCTAssertNil(try state(db).deletedEpisodeNumbers(for: first.eligibility.ruleID)[1])
        _ = try await store.recomputeAutoDelete(now: first.due.addingTimeInterval(5))
        XCTAssertEqual(try state(db).pending.compactMap { $0.eligibility.episode }.sorted(), [3])
        let rows = try await store.indexedVideos()
        let replacement = try XCTUnwrap(rows.first { $0.relativePath.hasSuffix(files[1].lastPathComponent) })
        XCTAssertFalse(replacement.isWatched)
        let folders = try await store.folders()
        let plan = try await store.prepareDiskRemoval(.video(replacement.id), expected: [replacement],
            folderPaths: Dictionary(uniqueKeysWithValues: folders.map { ($0.id, $0.path) }))
        let manual = try await store.removeDiskFiles(plan, action: .permanent)
        XCTAssertEqual(manual.succeededCount, 1)
        try await mark(store, [files[4]], at: first.due.addingTimeInterval(10))
        XCTAssertEqual(try state(db).pending.compactMap { $0.eligibility.episode }.sorted(), [3,4,5])
        XCTAssertNil(try state(db).deletedEpisodeNumbers(for: first.eligibility.ruleID)[1], "Manual deletion does not create a rule receipt")
        let result = try await store.processAutoDeleteDue(now: first.due.addingTimeInterval(999_999))
        XCTAssertEqual(result.deletedPaths, [files[2].resolvingSymlinksInPath().path])
        XCTAssertTrue(FileManager.default.fileExists(atPath: files[0].path))
    }

    func testDeletedEpisodeReceiptDoesNotCountTowardRetentionOrKeepInvalidDeadline() async throws {
        let (_, db, store, files) = try await fixture((1...5).map { "QA Show/Season 01/QA Show S01E0\($0).mkv" })
        try await store.enableAutoDelete(candidate(store, files[0]), now: completion)
        try await mark(store, Array(files.prefix(4)), at: completion)
        let first = try XCTUnwrap(try state(db).pending.first { $0.eligibility.episode == 1 })
        try await store.cancelAutoDelete(first.id)
        let deleted = try await store.processAutoDeleteDue(now: first.due)
        XCTAssertEqual(deleted.deletedPaths.count, 1)
        let third = try XCTUnwrap(try state(db).pending.first { $0.eligibility.episode == 3 })
        try await store.setAutoDeleteDefaults(delayHours: 1, retainedEpisodes: 2, now: third.due.addingTimeInterval(1))
        XCTAssertTrue(try state(db).pending.isEmpty, "Two remaining watched files must be retained; E2's receipt is not a retained file")
        try await store.setAutoDeleteDefaults(delayHours: 1, retainedEpisodes: 1, now: third.due.addingTimeInterval(2))
        let fresh = try XCTUnwrap(try state(db).pending.first { $0.eligibility.episode == 3 })
        XCTAssertNotEqual(fresh.id, third.id)
        XCTAssertEqual(fresh.due, third.due.addingTimeInterval(3602))
        try await mark(store, [files[2]], watched: false, at: third.due.addingTimeInterval(3))
        try await mark(store, [files[0]], at: third.due.addingTimeInterval(4))
        XCTAssertTrue(try state(db).pending.isEmpty, "E1 is the only watched file before an unwatched E3; a deleted slot cannot satisfy retention")
        XCTAssertTrue(FileManager.default.fileExists(atPath: files[0].path))
    }

    func testSeriesRetentionChecksOnlyWatchedLocalSuccessors() async throws {
        let (_, db, store, files) = try await fixture((7...11).map { "QA Show/Season 03/QA Show S03E\($0).mkv" })
        try await store.enableAutoDelete(candidate(store, files[0]), now: completion)
        try await mark(store, [files[1]], at: completion)
        XCTAssertTrue(try state(db).pending.isEmpty, "Unwatched E7 must never be scheduled")
        try await mark(store, [files[2]], at: completion.addingTimeInterval(10))
        let e8 = try XCTUnwrap(try state(db).pending.first)
        XCTAssertEqual(e8.eligibility.episode, 8)
        try await mark(store, [files[3]], at: completion.addingTimeInterval(20))
        XCTAssertEqual(try state(db).pending.compactMap { $0.eligibility.episode }.sorted(), [8,9])
        try await mark(store, [files[4]], at: completion.addingTimeInterval(30))
        XCTAssertEqual(try state(db).pending.compactMap { $0.eligibility.episode }.sorted(), [8,9,10,11])
        XCTAssertEqual(try state(db).pending.first { $0.id == e8.id }?.due, e8.due)
        try await mark(store, [files[2]], watched: false, at: completion.addingTimeInterval(40))
        XCTAssertEqual(try state(db).pending.compactMap { $0.eligibility.episode }.sorted(), [10,11])
        let result = try await store.processAutoDeleteDue(now: completion.addingTimeInterval(3700))
        XCTAssertEqual(result.deletedPaths.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: files[0].path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: files[2].path))
    }

    func testUnavailableEpisodeBreaksChainAndPreservesHeldDeadline() async throws {
        let names = (1...2).map { "QA Show/Season 01/QA Show S01E0\($0).mkv" }
        let (_, db, store, files) = try await fixture(names)
        let c = try await candidate(store, files[0]); try await store.enableAutoDelete(c, now: completion)
        try await mark(store, files, at: completion)
        XCTAssertEqual(try state(db).pending.count, 2)
        let moved = files[1].deletingLastPathComponent().appendingPathComponent(".temporary-away.mkv")
        try FileManager.default.moveItem(at: files[1], to: moved)
        let blocked = try await store.processAutoDeleteDue(now: completion.addingTimeInterval(3600)); XCTAssertTrue(blocked.deletedPaths.isEmpty)
        let held = try state(db).pending
        XCTAssertEqual(held.count, 2); XCTAssertTrue(held.allSatisfy { $0.blocked })
        XCTAssertTrue(held.allSatisfy { $0.due == completion.addingTimeInterval(3600) })
        try FileManager.default.moveItem(at: moved, to: files[1]); _ = try await store.scan()
        _ = try await store.recomputeAutoDelete(now: completion.addingTimeInterval(3700))
        let restored = try state(db).pending
        XCTAssertEqual(Set(restored.map(\.id)), Set(held.map(\.id)))
        XCTAssertTrue(restored.allSatisfy { !$0.blocked && $0.due == completion.addingTimeInterval(3600) })
        let tooEarly = try await store.processAutoDeleteDue(now: completion.addingTimeInterval(3899)); XCTAssertTrue(tooEarly.deletedPaths.isEmpty)
        let ready = try await store.processAutoDeleteDue(now: completion.addingTimeInterval(3900)); XCTAssertEqual(ready.deletedPaths.count, 1)
    }

    func testReplayAndCancelRequireFreshCanonicalEligibility() async throws {
        let (_, db, store, files) = try await fixture(["QA Movie (2024).mkv"])
        let c = try await candidate(store, files[0]); try await store.enableAutoDelete(c, now: completion)
        try await mark(store, files, at: completion)
        let pending = try XCTUnwrap(try state(db).pending.first)
        let witness = try XCTUnwrap(LibraryAutoDeleteOpenWitness.capture(path: files[0].path))
        let replay = try await store.autoDeletePlaybackOpened(witness); XCTAssertTrue(replay)
        _ = try await store.recomputeAutoDelete(now: completion.addingTimeInterval(100))
        XCTAssertTrue(try state(db).pending.isEmpty)
        try await mark(store, files, at: completion.addingTimeInterval(200))
        let renewed = try XCTUnwrap(try state(db).pending.first)
        XCTAssertNotEqual(renewed.id, pending.id); XCTAssertEqual(renewed.due, completion.addingTimeInterval(3800))
        try await store.cancelAutoDelete(renewed.id)
        let optedOut = try state(db)
        XCTAssertTrue(optedOut.rules.isEmpty)
        XCTAssertTrue(optedOut.pending.isEmpty)
        try await mark(store, files, at: completion.addingTimeInterval(300))
        _ = try await store.recomputeAutoDelete(now: completion.addingTimeInterval(4000))
        let reopened = LibraryFolderStore(databaseURL: db)
        let noDue = try await reopened.hasDueAutoDelete(now: completion.addingTimeInterval(999_999))
        XCTAssertFalse(noDue)
        XCTAssertTrue(try state(db).pending.isEmpty)
        XCTAssertTrue(try state(db).rules.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: files[0].path))
    }

    func testMasterOffClearsRulesPendingAndPreventsStaleConsent() async throws {
        let (_, db, store, files) = try await fixture(["QA Movie (2024).mkv"])
        let c = try await candidate(store, files[0]); try await store.enableAutoDelete(c, now: completion)
        try await mark(store, files, at: completion)
        XCTAssertEqual(try state(db).pending.count, 1)
        try await store.setAutoDeleteMasterEnabled(false)
        let reopened = LibraryFolderStore(databaseURL: db)
        let disabled = try await reopened.autoDeleteConfiguration(); XCTAssertFalse(disabled.enabled)
        let noDue = try await reopened.hasDueAutoDelete(now: completion.addingTimeInterval(999_999)); XCTAssertFalse(noDue)
        XCTAssertTrue(try state(db).rules.isEmpty); XCTAssertTrue(try state(db).pending.isEmpty)
        try await reopened.setAutoDeleteMasterEnabled(true)
        do { try await reopened.enableAutoDelete(c, now: completion); XCTFail("Stale consent must fail") }
        catch LibraryDiskActionError.changed {}
        let fresh = try await candidate(reopened, files[0]); XCTAssertFalse(fresh.enabled)
        XCTAssertTrue(try state(db).pending.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: files[0].path))
    }

    func testConfigChangesPreserveEligiblePendingAndNewRequestsGetFreshDelay() async throws {
        let (_, db, store, files) = try await fixture(["QA Movie (2024).mkv", "Other Movie (2025).mkv"], delayHours: 24)
        let first = try await candidate(store, files[0]), second = try await candidate(store, files[1])
        try await store.enableAutoDelete(first, now: completion)
        try await mark(store, [files[0]], at: completion)
        let old = try XCTUnwrap(try state(db).pending.first)
        try await store.setAutoDeleteDefaults(delayHours: 1, retainedEpisodes: 2, now: completion.addingTimeInterval(100))
        XCTAssertEqual(try state(db).pending, [old])
        do { try await store.enableAutoDelete(second, now: completion); XCTFail("Stale configuration must fail") }
        catch LibraryDiskActionError.changed {}
        try await mark(store, [files[1]], at: completion.addingTimeInterval(100))
        try await store.enableAutoDelete(candidate(store, files[1]), now: completion.addingTimeInterval(200))
        let requests = try state(db).pending
        XCTAssertTrue(requests.contains(old))
        XCTAssertTrue(requests.contains { $0.id != old.id && $0.due == completion.addingTimeInterval(3800) })
    }

    func testChangedPhysicalMovieAndInterruptedRequestsCannotDelete() async throws {
        let (_, db, store, files) = try await fixture(["QA Movie (2024).mkv", "Other Movie (2025).mkv"])
        for file in files { try await store.enableAutoDelete(candidate(store, file), now: completion) }
        try await mark(store, files, at: completion)
        try Data(repeating: 99, count: 1_100_100).write(to: files[0], options: .atomic)
        _ = try await store.recomputeAutoDelete(now: completion.addingTimeInterval(100))
        let database = try LibraryDatabase(url: db, migrator: LibrarySchema.migrator)
        try await database.pool.write { db in
            var state = try LibraryAutoDeleteState.load(db)
            XCTAssertEqual(state.pending.count, 2)
            let intact = try XCTUnwrap(state.pending.firstIndex { !$0.blocked })
            state.pending[intact].executing = true
            try state.save(db)
        }
        let reopened = LibraryFolderStore(databaseURL: db)
        let result = try await reopened.processAutoDeleteDue(now: completion.addingTimeInterval(999_999))
        XCTAssertTrue(result.deletedPaths.isEmpty)
        XCTAssertTrue(files.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
    }
    func testIncreasingRetentionDuringPausedScanRequiresFreshGracePeriod() async throws {
        let (_, db, store, files) = try await fixture((1...3).map { "QA Show/Season 01/QA Show S01E0\($0).mkv" })
        try await store.enableAutoDelete(candidate(store, files[0]), now: completion)
        try await mark(store, Array(files.prefix(2)), at: completion)
        let original = try XCTUnwrap(try state(db).pending.first)
        let control = LibraryScanControl(); control.setPaused(true)
        let scan = Task { try await store.scan(control: control) }
        defer { control.setPaused(false); scan.cancel() }
        var active = false
        for _ in 0..<100 {
            if try await store.hasDueAutoDelete(now: original.due, reconcile: false) == false { active = true; break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(active)
        try await store.setAutoDeleteDefaults(delayHours: 1, retainedEpisodes: 2, now: original.due.addingTimeInterval(-10))
        XCTAssertTrue(try state(db).pending.isEmpty, "The new retention setting must withdraw E1's authorization even during scanning")
        let database = try LibraryDatabase(url: db, migrator: LibrarySchema.migrator)
        let playback = LibraryPlaybackStore(pool: database.pool)
        let watchedAt = original.due.addingTimeInterval(10)
        XCTAssertTrue(try playback.savePosition(for: files[2].resolvingSymlinksInPath().path, position: 950, duration: 1000,
                                               now: watchedAt, trackAutoDeleteChange: true))
        _ = try await store.recomputeAutoDelete(now: watchedAt)
        control.setPaused(false); _ = try await scan.value
        let reconciledAt = watchedAt.addingTimeInterval(10)
        let result = try await store.processAutoDeleteDue(now: reconciledAt)
        XCTAssertTrue(result.deletedPaths.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: files[0].path))
        let fresh = try XCTUnwrap(try state(db).pending.first)
        XCTAssertNotEqual(fresh.id, original.id)
        XCTAssertEqual(fresh.due, reconciledAt.addingTimeInterval(3600))
    }

    func testRetentionAndDelayChangesDuringScanPreserveContinuouslyEligibleDeadlines() async throws {
        let names = (1...3).map { "QA Show/Season 01/QA Show S01E0\($0).mkv" } + ["QA Movie (2024).mkv", "QA Show/Season 01/QA Show S01E04.mkv"]
        let (_, db, store, files) = try await fixture(names)
        try await store.enableAutoDelete(candidate(store, files[0]), now: completion)
        try await store.enableAutoDelete(candidate(store, files[3]), now: completion)
        try await mark(store, Array(files.prefix(4)), at: completion)
        let original = try state(db).pending
        let withdrawn = try XCTUnwrap(original.first { $0.eligibility.episode == 2 })
        let unaffected = original.filter { $0.id != withdrawn.id }
        XCTAssertEqual(unaffected.count, 2)
        let control = LibraryScanControl(); control.setPaused(true)
        let scan = Task { try await store.scan(control: control) }
        defer { control.setPaused(false); scan.cancel() }
        var active = false
        for _ in 0..<100 {
            if try await store.hasDueAutoDelete(now: withdrawn.due, reconcile: false) == false { active = true; break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(active)
        try await store.setAutoDeleteDefaults(delayHours: 3, retainedEpisodes: 1, now: completion.addingTimeInterval(5))
        XCTAssertEqual(try state(db).pending, original, "A delay-only change does not reschedule existing requests")
        try await store.setAutoDeleteDefaults(delayHours: 3, retainedEpisodes: 2, now: completion.addingTimeInterval(10))
        XCTAssertEqual(try state(db).pending, unaffected)
        try await store.setAutoDeleteDefaults(delayHours: 2, retainedEpisodes: 1, now: completion.addingTimeInterval(20))
        XCTAssertEqual(try state(db).pending, unaffected, "No new physical proof during the scan")
        control.setPaused(false); _ = try await scan.value
        let reconciledAt = completion.addingTimeInterval(30)
        _ = try await store.recomputeAutoDelete(now: reconciledAt)
        let current = try state(db).pending
        XCTAssertTrue(unaffected.allSatisfy { current.contains($0) })
        let renewed = try XCTUnwrap(current.first { $0.eligibility.episode == 2 })
        XCTAssertNotEqual(renewed.id, withdrawn.id)
        XCTAssertEqual(renewed.due, reconciledAt.addingTimeInterval(7200), "Renewed request uses the latest delay")
    }

    func testWatchedTransitionsDuringPausedScanRequireFreshGracePeriod() async throws {
        let (_, db, store, files) = try await fixture((1...2).map { "QA Show/Season 01/QA Show S01E0\($0).mkv" })
        try await store.enableAutoDelete(candidate(store, files[0]), now: completion)
        try await mark(store, files, at: completion)
        let original = try XCTUnwrap(try state(db).pending.first)
        let control = LibraryScanControl(); control.setPaused(true)
        let scan = Task { try await store.scan(control: control) }
        defer { control.setPaused(false); scan.cancel() }
        var active = false
        for _ in 0..<100 {
            if try await store.hasDueAutoDelete(now: original.due, reconcile: false) == false { active = true; break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(active)
        let database = try LibraryDatabase(url: db, migrator: LibrarySchema.migrator)
        let playback = LibraryPlaybackStore(pool: database.pool)
        let path = files[1].resolvingSymlinksInPath().path
        let unwatchedAt = original.due.addingTimeInterval(-10)
        XCTAssertTrue(try playback.savePosition(for: path, position: 100, duration: 1000, now: unwatchedAt, trackAutoDeleteChange: true))
        _ = try await store.recomputeAutoDelete(now: unwatchedAt)
        XCTAssertTrue(try state(db).pending.isEmpty, "Loss of eligibility must invalidate the old deadline durably even during a scan")
        let rewatchedAt = original.due.addingTimeInterval(10)
        XCTAssertTrue(try playback.savePosition(for: path, position: 950, duration: 1000, now: rewatchedAt, trackAutoDeleteChange: true))
        _ = try await store.recomputeAutoDelete(now: rewatchedAt)
        control.setPaused(false); _ = try await scan.value
        let reconciledAt = rewatchedAt.addingTimeInterval(10)
        let result = try await store.processAutoDeleteDue(now: reconciledAt)
        XCTAssertTrue(result.deletedPaths.isEmpty, "The old elapsed deadline must not delete E1")
        XCTAssertTrue(FileManager.default.fileExists(atPath: files[0].path))
        let fresh = try XCTUnwrap(try state(db).pending.first)
        XCTAssertNotEqual(fresh.id, original.id)
        XCTAssertEqual(fresh.due, reconciledAt.addingTimeInterval(3600))
    }

    func testManualUnwatchDuringScanOnlyWithdrawsNewlyIneligibleRequests() async throws {
        let names = (1...3).map { "QA Show/Season 01/QA Show S01E0\($0).mkv" } + ["QA Movie (2024).mkv", "QA Show/Season 01/QA Show S01E04.mkv"]
        let (_, db, store, files) = try await fixture(names)
        try await store.enableAutoDelete(candidate(store, files[0]), now: completion)
        try await store.enableAutoDelete(candidate(store, files[3]), now: completion)
        try await mark(store, Array(files.prefix(4)), at: completion)
        let original = try state(db).pending
        let withdrawn = try XCTUnwrap(original.first { $0.eligibility.episode == 2 })
        let unaffected = original.filter { $0.id != withdrawn.id }
        XCTAssertEqual(unaffected.count, 2)
        let control = LibraryScanControl(); control.setPaused(true)
        let scan = Task { try await store.scan(control: control) }
        defer { control.setPaused(false); scan.cancel() }
        var active = false
        for _ in 0..<100 {
            if try await store.hasDueAutoDelete(now: withdrawn.due, reconcile: false) == false { active = true; break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(active)
        try await mark(store, [files[2]], watched: false, at: completion.addingTimeInterval(10))
        XCTAssertEqual(try state(db).pending, unaffected)
        try await mark(store, [files[2]], at: completion.addingTimeInterval(20))
        XCTAssertEqual(try state(db).pending, unaffected, "Physical validation remains deferred")
        control.setPaused(false); _ = try await scan.value
        let reconciledAt = completion.addingTimeInterval(30)
        _ = try await store.recomputeAutoDelete(now: reconciledAt)
        let current = try state(db).pending
        XCTAssertTrue(unaffected.allSatisfy { current.contains($0) }, "Continuously eligible requests retain their deadlines")
        let renewed = try XCTUnwrap(current.first { $0.eligibility.episode == 2 })
        XCTAssertNotEqual(renewed.id, withdrawn.id)
        XCTAssertEqual(renewed.due, reconciledAt.addingTimeInterval(3600))
    }

    func testActiveScanDefersDeletionAndPlaybackWitnessCancelsDuringScan() async throws {
        let (_, db, store, files) = try await fixture(["QA Movie (2024).mkv"])
        let c = try await candidate(store, files[0]); try await store.enableAutoDelete(c, now: completion)
        try await mark(store, files, at: completion)
        let control = LibraryScanControl(); control.setPaused(true)
        let scan = Task { try await store.scan(control: control) }
        defer { control.setPaused(false); scan.cancel() }
        let due = completion.addingTimeInterval(3600)
        var active = false
        for _ in 0..<100 {
            if try await store.hasDueAutoDelete(now: due, reconcile: false) == false { active = true; break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(active)
        let result = try await store.processAutoDeleteDue(now: due); XCTAssertTrue(result.deletedPaths.isEmpty)
        let witness = try XCTUnwrap(LibraryAutoDeleteOpenWitness.capture(path: files[0].path))
        let canceled = try await store.autoDeletePlaybackOpened(witness); XCTAssertTrue(canceled)
        control.setPaused(false); _ = try await scan.value
        let after = try await store.processAutoDeleteDue(now: due); XCTAssertTrue(after.deletedPaths.isEmpty)
        XCTAssertTrue(try state(db).pending.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: files[0].path))
    }


    func testConfirmedWholeShowWatchedTransactionSchedulesAndUnwatchedCancels() async throws {
        let names = (1...4).map { "QA Show/Season 01/QA Show S01E0\($0).mkv" }
        let (_, db, store, files) = try await fixture(names)
        try await store.enableAutoDelete(candidate(store, files[0]), now: completion)
        let rows = try await store.indexedVideos()
        let showID = try XCTUnwrap(rows.first?.showID)
        let plan = try await store.prepareShowWatched(showID, expected: rows, nextWatched: true)
        try await store.setShowWatched(plan, now: completion)
        let scheduled = try state(db)
        XCTAssertEqual(scheduled.pending.compactMap { $0.eligibility.episode }, [1, 2, 3, 4])
        XCTAssertTrue(scheduled.pending.allSatisfy { $0.due == completion.addingTimeInterval(3600) })
        let watchedRows = try await store.indexedVideos()
        XCTAssertTrue(watchedRows.allSatisfy(\.isWatched))
        let unwatch = try await store.prepareShowWatched(showID, expected: watchedRows, nextWatched: false)
        try await store.setShowWatched(unwatch, now: completion.addingTimeInterval(100))
        let canceled = try state(db)
        XCTAssertEqual(canceled.rules.count, 1)
        XCTAssertTrue(canceled.pending.isEmpty, "The actual reviewed whole-show transaction must immediately withdraw all requests")
        XCTAssertTrue(files.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
    }

}


private final class AutoDeleteVolumeCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.lock(); defer { lock.unlock() }; return value }
    func increment() { lock.lock(); defer { lock.unlock() }; value += 1 }
}
