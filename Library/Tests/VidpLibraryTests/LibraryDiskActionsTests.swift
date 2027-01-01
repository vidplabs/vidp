// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import GRDB
import XCTest
@testable import VidpLibrary

final class LibraryDiskActionsTests: XCTestCase {
    private struct Fixture {
        let root: URL
        let media: URL
        let fakeTrash: URL
        let database: URL
        let store: LibraryFolderStore
        let paths: [URL]
        let folders: [Int64: String]
        let rows: [LibraryFolderStore.IndexedVideo]
    }

    private func fixture(_ names: [String], failTrash: Set<String> = [], failPermanent: Bool = false,
                         failPermanentBytes: Set<UInt8> = []) async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vidp-disk-fixture-" + UUID().uuidString).resolvingSymlinksInPath()
        let media = root.appendingPathComponent("Media", isDirectory: true)
        let fakeTrash = root.appendingPathComponent("IsolatedFakeTrash", isDirectory: true)
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: fakeTrash, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        var paths: [URL] = []
        for (i, name) in names.enumerated() {
            let file = media.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: UInt8(i+1), count: 1_100_000+i).write(to: file)
            paths.append(file)
        }
        let ops = LibraryDiskOperations(trash: { url in
            if failTrash.contains(url.lastPathComponent) { throw CocoaError(.fileWriteNoPermission) }
            // Never touch the user's Trash. Native exclusive rename moves only
            // synthetic files inside this dedicated temporary fixture.
            let destination = fakeTrash.appendingPathComponent(UUID().uuidString + "-" + url.lastPathComponent)
            try LibraryDiskOperations.native.restore(url, destination)
            return destination
        }, delete: { url in
            // Only generated fixture files. A distinguishing byte lets us
            // inject one failed staged unlink in a multi-file batch.
            if failPermanent || (!failPermanentBytes.isEmpty && (try? Data(contentsOf: url).first).map({ failPermanentBytes.contains($0) }) == true) {
                throw CocoaError(.fileWriteNoPermission)
            }
            try LibraryDiskOperations.native.delete(url)
        }, restore: LibraryDiskOperations.native.restore)
        let database = root.appendingPathComponent("Library.sqlite")
        let store = LibraryFolderStore(databaseURL: database, volumeUUID: { try $0.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString }, diskOperations: ops)
        try await store.add(media)
        _ = try await store.scan()
        let folders = try await store.folders()
        let rows = try await store.indexedVideos()
        return .init(root: root, media: media, fakeTrash: fakeTrash, database: database, store: store,
                     paths: paths, folders: Dictionary(uniqueKeysWithValues: folders.map { ($0.id, $0.path) }), rows: rows)
    }

    private func row(_ fixture: Fixture, file: URL) throws -> LibraryFolderStore.IndexedVideo {
        try XCTUnwrap(fixture.rows.first { $0.relativePath.hasSuffix(file.lastPathComponent) })
    }

    func testLastEpisodeTrashExpiresRuleOnlyAfterUndoAndNeverDeletesFolder() async throws {
        let f = try await fixture(["QA Show/QA Show S01E01.mkv"])
        let video = f.rows[0]
        try await f.store.setAutoDeleteMasterEnabled(true)
        let candidate = try await f.store.autoDeleteCandidate(path: f.paths[0].path)
        try await f.store.enableAutoDelete(XCTUnwrap(candidate))
        let plan = try await f.store.prepareDiskRemoval(.video(video.id), expected: [video], folderPaths: f.folders)
        let trashed = try await f.store.removeDiskFiles(plan, action: .trash)
        let receipt = try XCTUnwrap(trashed.trashReceipts.first)
        let before = try await f.store.autoDeleteEntries()
        XCTAssertFalse(before.isEmpty)
        _ = try await f.store.expireTrashUndo([receipt])
        let after = try await f.store.autoDeleteEntries()
        XCTAssertTrue(after.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.paths[0].deletingLastPathComponent().path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: receipt.trashedURL.path))
    }

    func testEmptyFolderCleanupRefusesRegisteredChildOrAncestorAndChangedIdentity() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let child = root.appendingPathComponent("Episode Folder")
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        let identity = try LibraryDiskPath.directoryIdentity(child)
        let relative = "Episode Folder/Example S01E01.mp4"
        for registered in [child.path, child.appendingPathComponent("Later Root").path] {
            try LibraryDiskPath.removeEmptyAutoDeleteParent(base: root, relative: relative, expectedParent: identity, registeredRoots: [root.path, registered])
            XCTAssertTrue(FileManager.default.fileExists(atPath: child.path))
        }
        let old = root.appendingPathComponent("Old Folder")
        try FileManager.default.moveItem(at: child, to: old)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        try LibraryDiskPath.removeEmptyAutoDeleteParent(base: root, relative: relative, expectedParent: identity, registeredRoots: [root.path])
        XCTAssertTrue(FileManager.default.fileExists(atPath: child.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: old.path))
    }

    func testExactMovieTrashPreservesLinkedCopyAndHistoryThenUndoRestoresExactFile() async throws {
        let f = try await fixture(["QA Movie (2024).mkv", "Versions/QA Movie (2024).mp4"])
        let original = try row(f, file: f.paths[0]), linked = try row(f, file: f.paths[1])
        let db = try DatabaseQueue(path: f.database.path)
        try await db.write { connection in
            let item = try XCTUnwrap(Int64.fetchOne(connection, sql: "SELECT item_id FROM media_file WHERE id = ?", arguments: [original.id]))
            try connection.execute(sql: "UPDATE media_file SET item_id = ? WHERE id = ?", arguments: [item, linked.id])
            try connection.execute(sql: "INSERT INTO playback_state (media_file_id, position, duration, aid, updated_at) VALUES (?, 90, 2000, 2, 1)", arguments: [original.id])
        }
        let plan = try await f.store.prepareDiskRemoval(.video(original.id), expected: [original], folderPaths: f.folders)
        XCTAssertEqual(plan.fileCount, 1)
        XCTAssertFalse(plan.requiresTrashConfirmation)
        XCTAssertEqual(plan.filename, f.paths[0].lastPathComponent)
        let result = try await f.store.removeDiskFiles(plan, action: .trash)
        XCTAssertEqual(result.succeededCount, 1)
        XCTAssertTrue(result.failures.isEmpty)
        XCTAssertFalse(result.needsRescan)
        let receipt = try XCTUnwrap(result.trashReceipts.first)
        XCTAssertTrue(receipt.trashedURL.path.hasPrefix(f.fakeTrash.path + "/"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.paths[0].path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.paths[1].path))
        let after = try await f.store.indexedVideos(includingMissingFor: .video(original.id))
        let missing = try XCTUnwrap(after.first { $0.id == original.id })
        XCTAssertTrue(missing.isMissing)
        XCTAssertEqual(missing.resumePosition, 90)
        let undo = try await f.store.restoreTrashedFiles([receipt])
        XCTAssertEqual(undo.restoredCount, 1)
        XCTAssertTrue(undo.remaining.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.paths[0].path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: receipt.trashedURL.path))
        let final = try await f.store.indexedVideos()
        XCTAssertEqual(final.first { $0.id == original.id }?.resumePosition, 90)
        XCTAssertEqual(final.count, 2)
        try await db.read { connection in
            XCTAssertEqual(try Int.fetchOne(connection, sql: "SELECT aid FROM playback_state WHERE media_file_id = ?", arguments: [original.id]), 2)
        }
    }

    func testSuccessfulTrashUndoRetainsHistoryAfterDatabaseUpdateFailure() async throws {
        try await verifySuccessfulTrashUndoAfterIndexFailure(restart: false)
    }

    func testRestartRecoversSuccessfulTrashUndoAfterDatabaseUpdateFailure() async throws {
        try await verifySuccessfulTrashUndoAfterIndexFailure(restart: true)
    }

    private func verifySuccessfulTrashUndoAfterIndexFailure(restart: Bool) async throws {
        let f = try await fixture(["QA Movie (2024).mkv"])
        let original = f.rows[0]
        try await f.store.setAutoDeleteMasterEnabled(true)
        let candidate = try await f.store.autoDeleteCandidate(path: f.paths[0].path)
        try await f.store.enableAutoDelete(try XCTUnwrap(candidate))
        try await f.store.setWatched([original.id], watched: true)
        let saved = try await f.store.saveTrackMetadata(.init(audio: ["English"], subtitles: [], duration: 2000), for: original)
        XCTAssertTrue(saved)
        let db = try DatabaseQueue(path: f.database.path)
        let due = try await db.read { connection in
            try XCTUnwrap(LibraryAutoDeleteState.load(connection).pending.first {
                $0.eligibility.proof.mediaID == original.id
            }).due
        }
        try await db.write { connection in
            try connection.execute(sql: "UPDATE playback_state SET aid = 2 WHERE media_file_id = ?", arguments: [original.id])
        }
        let plan = try await f.store.prepareDiskRemoval(.video(original.id), expected: [original], folderPaths: f.folders)
        let result = try await f.store.removeDiskFiles(plan, action: .trash)
        let receipt = try XCTUnwrap(result.trashReceipts.first)
        try await db.write { connection in
            try connection.execute(sql: """
                CREATE TRIGGER fixture_abort_undo_index
                BEFORE UPDATE OF app_trashed ON media_file
                WHEN OLD.app_trashed = 1 AND NEW.app_trashed = 0
                BEGIN SELECT RAISE(ABORT, 'fixture restore index failure'); END
                """)
        }
        let undo = try await f.store.restoreTrashedFiles([receipt])
        XCTAssertEqual(undo.restoredCount, 1)
        XCTAssertTrue(undo.remaining.isEmpty)
        XCTAssertTrue(undo.needsRescan)
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.paths[0].path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: receipt.trashedURL.path))
        try await db.read { connection in
            XCTAssertEqual(try Int.fetchOne(connection, sql: "SELECT app_trashed FROM media_file WHERE id = ?", arguments: [original.id]), 1)
            XCTAssertEqual(try Int.fetchOne(connection, sql: "SELECT app_undo_pending FROM media_file WHERE id = ?", arguments: [original.id]), 1)
        }
        // Expiring the old receipt cannot affect a successfully restored file.
        let expired = try await f.store.expireTrashUndo([receipt])
        XCTAssertTrue(expired.isEmpty)
        try await db.write { try $0.execute(sql: "DROP TRIGGER fixture_abort_undo_index") }

        let recovery = restart ? LibraryFolderStore(databaseURL: f.database) : f.store
        _ = try await recovery.scan()
        let restored = try await recovery.indexedVideos()
        let restoredFile = try XCTUnwrap(restored.first { $0.relativePath == f.paths[0].lastPathComponent })
        XCTAssertEqual(restoredFile.id, original.id)
        XCTAssertTrue(restoredFile.isWatched)
        XCTAssertEqual(restoredFile.trackMetadata?.audio, ["English"])
        try await db.read { connection in
            XCTAssertEqual(try Int.fetchOne(connection, sql: "SELECT app_trashed FROM media_file WHERE id = ?", arguments: [original.id]), 0)
            XCTAssertEqual(try Int.fetchOne(connection, sql: "SELECT app_undo_pending FROM media_file WHERE id = ?", arguments: [original.id]), 0)
            XCTAssertEqual(try Int.fetchOne(connection, sql: "SELECT aid FROM playback_state WHERE media_file_id = ?", arguments: [original.id]), 2)
            let state = try LibraryAutoDeleteState.load(connection)
            XCTAssertTrue(state.rules.contains { $0.scope.movieID == original.id })
            XCTAssertEqual(state.pending.first { $0.eligibility.proof.mediaID == original.id }?.due, due)
        }
    }

    func testInitialTrashIndexFailurePreservesUndoAndHistoryAcrossRecoveryScan() async throws {
        let f = try await fixture(["QA Movie (2024).mkv"])
        let original = f.rows[0]
        try await f.store.setAutoDeleteMasterEnabled(true)
        let candidate = try await f.store.autoDeleteCandidate(path: f.paths[0].path)
        try await f.store.enableAutoDelete(try XCTUnwrap(candidate))
        try await f.store.setWatched([original.id], watched: true)
        let saved = try await f.store.saveTrackMetadata(.init(audio: ["English"], subtitles: [], duration: 2000), for: original)
        XCTAssertTrue(saved)
        let db = try DatabaseQueue(path: f.database.path)
        let due = try await db.read { connection in
            try XCTUnwrap(LibraryAutoDeleteState.load(connection).pending.first {
                $0.eligibility.proof.mediaID == original.id
            }).due
        }
        try await db.write { connection in
            try connection.execute(sql: "UPDATE playback_state SET aid = 2 WHERE media_file_id = ?", arguments: [original.id])
            try connection.execute(sql: """
                CREATE TRIGGER fixture_abort_trash_index
                BEFORE UPDATE OF app_trashed ON media_file
                WHEN OLD.app_trashed = 0 AND NEW.app_trashed = 1
                BEGIN SELECT RAISE(ABORT, 'fixture initial Trash index failure'); END
                """)
        }
        let plan = try await f.store.prepareDiskRemoval(.video(original.id), expected: [original], folderPaths: f.folders)
        let result = try await f.store.removeDiskFiles(plan, action: .trash)
        XCTAssertEqual(result.succeededCount, 1)
        XCTAssertTrue(result.needsRescan)
        let receipt = try XCTUnwrap(result.trashReceipts.first)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.paths[0].path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: receipt.trashedURL.path))
        try await db.read { connection in
            XCTAssertEqual(try Int.fetchOne(connection, sql: "SELECT app_trashed FROM media_file WHERE id = ?", arguments: [original.id]), 0)
        }
        // Keep the injected write failure active throughout the recovery scan.
        _ = try await f.store.scan()
        try await db.read { connection in
            XCTAssertEqual(try Int.fetchOne(connection, sql: "SELECT count(*) FROM playback_state WHERE media_file_id = ?", arguments: [original.id]), 1)
        }
        try await db.write { try $0.execute(sql: "DROP TRIGGER fixture_abort_trash_index") }
        let undo = try await f.store.restoreTrashedFiles([receipt])
        XCTAssertEqual(undo.restoredCount, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.paths[0].path))
        _ = try await f.store.scan()
        let rows = try await f.store.indexedVideos()
        let restored = try XCTUnwrap(rows.first { $0.relativePath == f.paths[0].lastPathComponent })
        XCTAssertEqual(restored.id, original.id)
        XCTAssertTrue(restored.isWatched)
        XCTAssertEqual(restored.trackMetadata?.audio, ["English"])
        try await db.read { connection in
            XCTAssertEqual(try Int.fetchOne(connection, sql: "SELECT aid FROM playback_state WHERE media_file_id = ?", arguments: [original.id]), 2)
            let state = try LibraryAutoDeleteState.load(connection)
            XCTAssertTrue(state.rules.contains { $0.scope.movieID == original.id })
            XCTAssertEqual(state.pending.first { $0.eligibility.proof.mediaID == original.id }?.due, due)
        }
    }

    func testInitialTrashIndexFailureProtectsOverlappingFolderHistory() async throws {
        let f = try await fixture(["Sub/QA Movie (2024).mkv"])
        try await f.store.add(f.paths[0].deletingLastPathComponent())
        _ = try await f.store.scan()
        let rows = try await f.store.indexedVideos()
        XCTAssertEqual(rows.count, 2)
        let selected = try XCTUnwrap(rows.first { $0.id == f.rows[0].id })
        let ids = Set(rows.map(\.id))
        let db = try DatabaseQueue(path: f.database.path)
        try await db.write { connection in
            try connection.execute(sql: "INSERT INTO playback_state (media_file_id, position, duration, updated_at) SELECT id, 90, 2000, 1 FROM media_file")
            try connection.execute(sql: """
                CREATE TRIGGER fixture_abort_alias_trash BEFORE UPDATE OF app_trashed ON media_file
                WHEN OLD.app_trashed = 0 AND NEW.app_trashed = 1
                BEGIN SELECT RAISE(ABORT, 'fixture initial Trash index failure'); END
                """)
        }
        let folders = try await f.store.folders()
        let plan = try await f.store.prepareDiskRemoval(.video(selected.id), expected: [selected],
            folderPaths: Dictionary(uniqueKeysWithValues: folders.map { ($0.id, $0.path) }))
        let result = try await f.store.removeDiskFiles(plan, action: .trash)
        let receipt = try XCTUnwrap(result.trashReceipts.first)
        XCTAssertTrue(result.needsRescan)
        _ = try await f.store.scan()
        try await db.read { connection in
            XCTAssertEqual(Set(try Int64.fetchAll(connection, sql: "SELECT media_file_id FROM playback_state")), ids)
        }
        try await db.write { try $0.execute(sql: "DROP TRIGGER fixture_abort_alias_trash") }
        let undo = try await f.store.restoreTrashedFiles([receipt])
        XCTAssertEqual(undo.restoredCount, 1)
        _ = try await f.store.scan()
        let restored = try await f.store.indexedVideos()
        XCTAssertEqual(Set(restored.map(\.id)), ids)
        XCTAssertTrue(restored.allSatisfy { $0.resumePosition == 90 })
    }

    func testInitialTrashIndexFailureStillPurgesOnUndoExpiry() async throws {
        let f = try await fixture(["QA Movie (2024).mkv"])
        let original = f.rows[0]
        try await f.store.setWatched([original.id], watched: true)
        let db = try DatabaseQueue(path: f.database.path)
        try await db.write { connection in
            try connection.execute(sql: """
                CREATE TRIGGER fixture_abort_initial_trash BEFORE UPDATE OF app_trashed ON media_file
                WHEN OLD.app_trashed = 0 AND NEW.app_trashed = 1
                BEGIN SELECT RAISE(ABORT, 'fixture initial Trash index failure'); END
                """)
        }
        let plan = try await f.store.prepareDiskRemoval(.video(original.id), expected: [original], folderPaths: f.folders)
        let result = try await f.store.removeDiskFiles(plan, action: .trash)
        let receipt = try XCTUnwrap(result.trashReceipts.first)
        XCTAssertTrue(result.needsRescan)
        _ = try await f.store.scan()
        try await db.write { try $0.execute(sql: "DROP TRIGGER fixture_abort_initial_trash") }
        let expired = try await f.store.expireTrashUndo([receipt])
        XCTAssertEqual(expired, [f.paths[0].path])
        XCTAssertTrue(FileManager.default.fileExists(atPath: receipt.trashedURL.path))
        try await db.read { connection in
            XCTAssertEqual(try Int.fetchOne(connection, sql: "SELECT count(*) FROM media_file"), 0)
            XCTAssertEqual(try Int.fetchOne(connection, sql: "SELECT count(*) FROM playback_state"), 0)
        }
    }

    func testTrashExpiryRemovesOnlyPurgedFilenameFromSearchIndex() async throws {
        let f = try await fixture(["DeadUnique (2024).mkv", "SurvivorUnique (2024).mp4"])
        let original = try row(f, file: f.paths[0])
        let linked = try row(f, file: f.paths[1])
        let db = try DatabaseQueue(path: f.database.path)
        let itemID = try await db.write { connection in
            let item = try XCTUnwrap(Int64.fetchOne(connection, sql: "SELECT item_id FROM media_file WHERE id = ?", arguments: [original.id]))
            try connection.execute(sql: "UPDATE item SET title = 'Shared Title' WHERE id = ?", arguments: [item])
            try connection.execute(sql: "UPDATE media_file SET item_id = ? WHERE id = ?", arguments: [item, linked.id])
            try connection.execute(sql: "DELETE FROM item WHERE id != ? AND NOT EXISTS (SELECT 1 FROM media_file WHERE item_id = item.id)", arguments: [item])
            try LibrarySchema.rebuildSearchIndex(in: connection)
            return item
        }
        try await db.read { connection in
            XCTAssertEqual(try Int64.fetchAll(connection, sql: "SELECT rowid FROM search_fts WHERE search_fts MATCH 'DeadUnique'"), [itemID])
            XCTAssertEqual(try Int64.fetchAll(connection, sql: "SELECT rowid FROM search_fts WHERE search_fts MATCH 'SurvivorUnique'"), [itemID])
        }
        let plan = try await f.store.prepareDiskRemoval(.video(original.id), expected: [original], folderPaths: f.folders)
        let result = try await f.store.removeDiskFiles(plan, action: .trash)
        let receipt = try XCTUnwrap(result.trashReceipts.first)
        let expired = try await f.store.expireTrashUndo([receipt])
        XCTAssertEqual(expired, [f.paths[0].path])
        try await db.read { connection in
            XCTAssertEqual(try Int.fetchOne(connection, sql: "SELECT count(*) FROM media_file WHERE id = ?", arguments: [original.id]), 0)
            XCTAssertEqual(try Int64.fetchAll(connection, sql: "SELECT rowid FROM search_fts WHERE search_fts MATCH 'DeadUnique'"), [])
            XCTAssertEqual(try Int64.fetchAll(connection, sql: "SELECT rowid FROM search_fts WHERE search_fts MATCH 'SurvivorUnique'"), [itemID])
        }

        let deletedSearch = try await f.store.searchMediaIDs(matching: "DeadUnique")
        let survivingSearch = try await f.store.searchMediaIDs(matching: "SurvivorUnique")
        XCTAssertTrue(deletedSearch.isEmpty)
        XCTAssertEqual(survivingSearch, [linked.id])

        // Purging the last linked file removes the shared title and all
        // remaining filename terms as well, without touching the Trash file.
        let remaining = try await f.store.indexedVideos()
        let survivor = try XCTUnwrap(remaining.first { $0.id == linked.id })
        let secondPlan = try await f.store.prepareDiskRemoval(.video(survivor.id), expected: [survivor], folderPaths: f.folders)
        let secondTrash = try await f.store.removeDiskFiles(secondPlan, action: .trash)
        let secondReceipt = try XCTUnwrap(secondTrash.trashReceipts.first)
        _ = try await f.store.expireTrashUndo([secondReceipt])
        try await db.read { connection in
            for term in ["DeadUnique", "SurvivorUnique", "Shared"] {
                XCTAssertEqual(try Int64.fetchAll(connection, sql: "SELECT rowid FROM search_fts WHERE search_fts MATCH ?", arguments: [term]), [])
            }
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: receipt.trashedURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: secondReceipt.trashedURL.path))
    }

    func testConfirmedExternalAbsenceRemovesStaleSearchTerms() async throws {
        let f = try await fixture(["ExternalUnique (2024).mkv"])
        let db = try DatabaseQueue(path: f.database.path)
        try await db.write { connection in
            try LibrarySchema.rebuildSearchIndex(in: connection)
            XCTAssertEqual(try Int.fetchOne(connection, sql: "SELECT count(*) FROM search_fts WHERE search_fts MATCH 'ExternalUnique'"), 1)
        }
        let beforeSearch = try await f.store.searchMediaIDs(matching: "ExternalUnique")
        XCTAssertEqual(beforeSearch.count, 1)
        try FileManager.default.removeItem(at: f.paths[0])
        _ = try await f.store.scan()
        try await db.read { connection in
            XCTAssertEqual(try Int.fetchOne(connection, sql: "SELECT count(*) FROM media_file"), 0)
            XCTAssertEqual(try Int.fetchOne(connection, sql: "SELECT count(*) FROM search_fts WHERE search_fts MATCH 'ExternalUnique'"), 0)
        }
        let afterSearch = try await f.store.searchMediaIDs(matching: "ExternalUnique")
        XCTAssertTrue(afterSearch.isEmpty)
    }

    func testTrashUndoExpiryPurgesHistoryAndPendingButLeavesTrashFileAndLinkedCopy() async throws {
        let f = try await fixture(["QA Movie (2024).mkv", "Versions/QA Movie (2024).mp4"])
        let original = try row(f, file: f.paths[0]), linked = try row(f, file: f.paths[1])
        try await f.store.setAutoDeleteMasterEnabled(true)
        let candidate = try await f.store.autoDeleteCandidate(path: f.paths[0].path)
        try await f.store.enableAutoDelete(try XCTUnwrap(candidate))
        try await f.store.setWatched([original.id, linked.id], watched: true)
        let plan = try await f.store.prepareDiskRemoval(.video(original.id), expected: [original], folderPaths: f.folders)
        let result = try await f.store.removeDiskFiles(plan, action: .trash)
        let receipt = try XCTUnwrap(result.trashReceipts.first)
        let db = try LibraryDatabase(url: f.database, migrator: LibrarySchema.migrator).pool
        _ = try await f.store.scan()
        try await db.read { connection in
            XCTAssertEqual(try Int.fetchOne(connection, sql: "SELECT count(*) FROM playback_state WHERE media_file_id = ?", arguments: [original.id]), 1)
        }
        let expired = try await f.store.expireTrashUndo([receipt])
        XCTAssertEqual(expired, [f.paths[0].path])
        XCTAssertTrue(FileManager.default.fileExists(atPath: receipt.trashedURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.paths[1].path))
        try await db.read { connection in
            XCTAssertNil(try Int64.fetchOne(connection, sql: "SELECT id FROM media_file WHERE id = ?", arguments: [original.id]))
            XCTAssertEqual(try Int.fetchOne(connection, sql: "SELECT count(*) FROM playback_state WHERE media_file_id = ?", arguments: [linked.id]), 1)
            let state = try LibraryAutoDeleteState.load(connection)
            XCTAssertFalse(state.pending.contains { $0.eligibility.proof.mediaID == original.id })
            XCTAssertFalse(state.rules.contains { $0.scope.movieID == original.id })
        }
        let late = try await f.store.restoreTrashedFiles([receipt])
        XCTAssertEqual(late.restoredCount, 0)
        try LibraryDiskOperations.native.restore(receipt.trashedURL, f.paths[0])
        _ = try await f.store.scan()
        let returned = try await f.store.indexedVideos()
        XCTAssertFalse(try XCTUnwrap(returned.first { $0.relativePath == f.paths[0].lastPathComponent }).isWatched)
        XCTAssertTrue(try XCTUnwrap(returned.first { $0.id == linked.id }).isWatched)
    }

    func testRestartExpiresLostUndoReceiptBeforeReindexingFinderRestoredFile() async throws {
        let f = try await fixture(["QA Movie (2024).mkv"])
        let original = f.rows[0]
        try await f.store.setWatched([original.id], watched: true)
        let plan = try await f.store.prepareDiskRemoval(.video(original.id), expected: [original], folderPaths: f.folders)
        let result = try await f.store.removeDiskFiles(plan, action: .trash)
        let receipt = try XCTUnwrap(result.trashReceipts.first)
        try LibraryDiskOperations.native.restore(receipt.trashedURL, f.paths[0])
        let restarted = LibraryFolderStore(databaseURL: f.database)
        _ = try await restarted.scan()
        let rows = try await restarted.indexedVideos()
        XCTAssertEqual(rows.count, 1)
        XCTAssertFalse(try XCTUnwrap(rows.first).isWatched)
        let late = try await restarted.restoreTrashedFiles([receipt])
        XCTAssertEqual(late.restoredCount, 0)
    }

    func testUndoCollisionAndReplacedTrashIdentityNeverOverwrite() async throws {
        let f = try await fixture(["QA Movie (2024).mkv"])
        let plan = try await f.store.prepareDiskRemoval(.video(f.rows[0].id), expected: f.rows, folderPaths: f.folders)
        let result = try await f.store.removeDiskFiles(plan, action: .trash)
        let receipt = try XCTUnwrap(result.trashReceipts.first)
        let collision = Data("new unrelated file".utf8)
        try collision.write(to: f.paths[0])
        let failed = try await f.store.restoreTrashedFiles([receipt])
        XCTAssertEqual(failed.restoredCount, 0)
        XCTAssertEqual(failed.remaining.count, 1)
        XCTAssertEqual(try Data(contentsOf: f.paths[0]), collision)
        XCTAssertTrue(FileManager.default.fileExists(atPath: receipt.trashedURL.path))
        try FileManager.default.removeItem(at: f.paths[0])
        // Replacing the Trash entry must never restore the replacement.
        let replacement = Data("not the trashed video".utf8)
        try replacement.write(to: receipt.trashedURL, options: .atomic)
        let changed = try await f.store.restoreTrashedFiles([receipt])
        XCTAssertEqual(changed.restoredCount, 0)
        XCTAssertEqual(changed.remaining.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.paths[0].path))
        XCTAssertEqual(try Data(contentsOf: receipt.trashedURL), replacement)
    }

    func testPermanentPurgesExactFileCacheHistoryAndBindingButPreservesLinkedVersion() async throws {
        let f = try await fixture(["QA Movie (2024).mkv", "Versions/QA Movie (2024).mp4", "QA Other (2023).mp4"])
        let original = try row(f, file: f.paths[0]), linked = try row(f, file: f.paths[1]), other = try row(f, file: f.paths[2])
        let database = try LibraryDatabase(url: f.database, migrator: LibrarySchema.migrator)
        let db = database.pool
        let playback = LibraryPlaybackStore(pool: db)
        let (binding, _) = try playback.bindPlayback(for: f.paths[0].path)
        XCTAssertEqual(binding.id, original.id)
        try playback.savePosition(for: f.paths[0].path, position: 66, duration: 1600, binding: binding)
        try playback.saveTrack(for: f.paths[0].path, track: .audio, id: 2, binding: binding)
        let linkedBinding = try playback.bindPlayback(for: f.paths[1].path).0
        try playback.savePosition(for: f.paths[1].path, position: 99, duration: 1900, binding: linkedBinding)
        let item = try await db.write { connection -> Int64 in
            let item = try XCTUnwrap(Int64.fetchOne(connection, sql: "SELECT item_id FROM media_file WHERE id = ?", arguments: [original.id]))
            try connection.execute(sql: "UPDATE media_file SET item_id = ? WHERE id = ?", arguments: [item, linked.id])
            return item
        }
        let cached = try await f.store.saveTrackMetadata(.init(audio: ["English"], subtitles: ["Hindi"], duration: 1600), for: original)
        XCTAssertTrue(cached)
        let plan = try await f.store.prepareDiskRemoval(.video(original.id), expected: [original], folderPaths: f.folders)
        let actualFolder = try XCTUnwrap(f.folders[original.folderID])
        // Capture a genuine older scan observation before permanent deletion.
        let oldRevision = try await db.write { try LibraryPlaybackStore.nextObservationRevision(in: $0) }
        let rootURL = URL(fileURLWithPath: actualFolder)
        let volume = try rootURL.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
        let scanRoot = LibraryScanRoot(id: original.folderID, url: rootURL, volume: volume)
        let walk = try LibraryScanWalk.walk(scanRoot, control: LibraryScanControl())
        let bookmark = try await db.read { try XCTUnwrap(Data.fetchOne($0, sql: "SELECT bookmark FROM library_folder WHERE id = ?", arguments: [original.folderID])) }
        let result = try await f.store.removeDiskFiles(plan, action: .permanent)
        XCTAssertEqual(result.succeededCount, 1)
        XCTAssertTrue(result.trashReceipts.isEmpty)
        XCTAssertTrue(result.failures.isEmpty)
        XCTAssertTrue(result.cleanupFailures.isEmpty)
        XCTAssertEqual(result.permanentlyDeletedPaths, [f.paths[0].path])
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.paths[0].path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.paths[1].path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.paths[2].path))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: f.fakeTrash.path).isEmpty)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: f.media.path).contains { $0.hasPrefix(".vidp-delete-") })
        let rows = try await f.store.indexedVideos(includingMissingFor: .video(original.id))
        XCTAssertNil(rows.first { $0.id == original.id })
        XCTAssertEqual(rows.first { $0.id == linked.id }?.resumePosition, 99)
        XCTAssertTrue(rows.contains { $0.id == other.id })
        try await db.read { connection in
            XCTAssertNil(try Int64.fetchOne(connection, sql: "SELECT id FROM media_file WHERE id = ?", arguments: [original.id]))
            XCTAssertNil(try Int64.fetchOne(connection, sql: "SELECT media_file_id FROM playback_state WHERE media_file_id = ?", arguments: [original.id]))
            XCTAssertNil(try String.fetchOne(connection, sql: "SELECT token FROM media_playback_binding WHERE token = ?", arguments: [binding.token]))
            XCTAssertEqual(try Int64.fetchOne(connection, sql: "SELECT item_id FROM media_file WHERE id = ?", arguments: [linked.id]), item)
            XCTAssertEqual(try Int64.fetchOne(connection, sql: "SELECT id FROM item WHERE id = ?", arguments: [item]), item)
        }
        // Neither a genuinely old scan nor a stale player checkpoint should
        // resurrect the removed identity. A subsequent new file is welcome.
        _ = try await db.write { try LibraryScanIndex.apply([.init(result: walk, registeredPath: actualFolder, bookmark: bookmark)], observationRevision: oldRevision, in: $0) }
        let afterStale = try await f.store.indexedVideos(includingMissingFor: .video(original.id))
        XCTAssertNil(afterStale.first { $0.relativePath == original.relativePath })
        XCTAssertThrowsError(try playback.savePosition(for: f.paths[0].path, position: 100, duration: 1600, binding: binding))
        XCTAssertNil(try playback.position(for: f.paths[0].path))
        try Data(repeating: 1, count: 1_100_000).write(to: f.paths[0])
        _ = try await f.store.scan()
        let reacquired = try await f.store.indexedVideos()
        let fresh = try XCTUnwrap(reacquired.first { $0.relativePath == original.relativePath })
        XCTAssertNil(fresh.resumePosition); XCTAssertNil(fresh.playbackDuration); XCTAssertFalse(fresh.isWatched)
        XCTAssertNil(fresh.mediaDuration); XCTAssertNil(fresh.trackMetadata)
        XCTAssertEqual(reacquired.first { $0.id == linked.id }?.resumePosition, 99)
    }

    func testPermanentFailureRestoresStagedFileWithoutUndoOrIndexDeletion() async throws {
        let f = try await fixture(["QA Movie (2024).mkv"], failPermanent: true)
        let before = try Data(contentsOf: f.paths[0])
        let plan = try await f.store.prepareDiskRemoval(.video(f.rows[0].id), expected: f.rows, folderPaths: f.folders)
        let failed = try await f.store.removeDiskFiles(plan, action: .permanent)
        XCTAssertEqual(failed.succeededCount, 0)
        XCTAssertEqual(failed.failures.count, 1)
        XCTAssertTrue(failed.trashReceipts.isEmpty)
        XCTAssertEqual(try Data(contentsOf: f.paths[0]), before)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: f.media.path).contains { $0.hasPrefix(".vidp-delete-") })
        let rows = try await f.store.indexedVideos()
        XCTAssertEqual(rows.map(\.id), f.rows.map(\.id))
    }

    func testTrashFailureNeverFallsBackToDeleteAndStaleFileRefusesBeforeMutation() async throws {
        let f = try await fixture(["QA Movie (2024).mkv"], failTrash: ["QA Movie (2024).mkv"])
        let original = f.rows[0]
        let plan = try await f.store.prepareDiskRemoval(.video(original.id), expected: [original], folderPaths: f.folders)
        let result = try await f.store.removeDiskFiles(plan, action: .trash)
        XCTAssertEqual(result.succeededCount, 0)
        XCTAssertEqual(result.failures.count, 1)
        XCTAssertTrue(result.trashReceipts.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.paths[0].path))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: f.fakeTrash.path).isEmpty)
        let sameBytes = try Data(contentsOf: f.paths[0]); let date = try f.paths[0].resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate!
        // Same filename, same bytes, size and modification date, new inode.
        try sameBytes.write(to: f.paths[0], options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: f.paths[0].path)
        do { _ = try await f.store.removeDiskFiles(plan, action: .permanent); XCTFail("stale target must fail before deletion") }
        catch { XCTAssertTrue(FileManager.default.fileExists(atPath: f.paths[0].path)) }
        XCTAssertEqual(try Data(contentsOf: f.paths[0]), sameBytes)
    }

    func testWholeSeriesPreflightRefusesMissingAndPartialTrashReportsExactReceipts() async throws {
        let names = ["QA Show/Season 01/QA Show S01E01.mkv", "QA Show/Season 01/QA Show S01E02.mkv", "QA Show/Season 01/QA Show S01E03.mkv", "QA Movie (2024).mkv"]
        let f = try await fixture(names, failTrash: ["QA Show S01E02.mkv"])
        let episodes = f.rows.filter { $0.kind == "episode" }
        XCTAssertEqual(episodes.count, 3)
        let showID = try XCTUnwrap(episodes.first?.showID)
        let plan = try await f.store.prepareDiskRemoval(.show(showID), expected: episodes, folderPaths: f.folders)
        XCTAssertTrue(plan.requiresTrashConfirmation)
        XCTAssertEqual(plan.fileCount, 3)
        // An actual missing member must abort the complete confirmed plan.
        let displaced = f.root.appendingPathComponent("displaced.mkv")
        try FileManager.default.moveItem(at: f.paths[2], to: displaced)
        do { _ = try await f.store.removeDiskFiles(plan, action: .trash); XCTFail("bulk preflight must abort") }
        catch { XCTAssertTrue(FileManager.default.fileExists(atPath: f.paths[0].path)) }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: f.fakeTrash.path).isEmpty)
        try FileManager.default.moveItem(at: displaced, to: f.paths[2])
        let result = try await f.store.removeDiskFiles(plan, action: .trash)
        XCTAssertEqual(result.requestedCount, 3)
        XCTAssertEqual(result.succeededCount, 2)
        XCTAssertEqual(result.failures.count, 1)
        XCTAssertEqual(result.trashReceipts.count, 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.paths[1].path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.paths[3].path))
        let undo = try await f.store.restoreTrashedFiles(result.trashReceipts)
        XCTAssertEqual(undo.restoredCount, 2)
        XCTAssertTrue(undo.remaining.isEmpty)
        XCTAssertTrue(f.paths.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
    }

    func testPartialSeriesPermanentDeletionPurgesOnlySuccessfullyDeletedEpisodes() async throws {
        let names = ["QA Show/Season 01/QA Show S01E01.mkv", "QA Show/Season 01/QA Show S01E02.mkv", "QA Show/Season 01/QA Show S01E03.mkv"]
        let f = try await fixture(names, failPermanentBytes: [2])
        let episodes = f.rows.filter { $0.kind == "episode" }
        let failed = try row(f, file: f.paths[1]); let showID = try XCTUnwrap(failed.showID)
        XCTAssertEqual(episodes.count, 3)
        let db = try DatabaseQueue(path: f.database.path)
        let affectedItems = try await db.write { connection -> [Int64] in
            for episode in episodes {
                try connection.execute(sql: "INSERT INTO playback_state (media_file_id, position, watched, updated_at) VALUES (?, 0, 1, 1)", arguments: [episode.id])
            }
            return try Int64.fetchAll(connection, sql: "SELECT item_id FROM media_file ORDER BY id")
        }
        let plan = try await f.store.prepareDiskRemoval(.show(showID), expected: episodes, folderPaths: f.folders)
        let result = try await f.store.removeDiskFiles(plan, action: .permanent)
        XCTAssertEqual(result.succeededCount, 2)
        XCTAssertEqual(result.failures.count, 1)
        XCTAssertTrue(result.cleanupFailures.isEmpty)
        XCTAssertTrue(result.trashReceipts.isEmpty)
        XCTAssertEqual(Set(result.permanentlyDeletedPaths), [f.paths[0].path, f.paths[2].path])
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.paths[1].path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.paths[0].path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.paths[2].path))
        let remaining = try await f.store.indexedVideos(includingMissingFor: .show(showID))
        XCTAssertEqual(remaining.map(\.id), [failed.id])
        XCTAssertTrue(remaining[0].isWatched)
        try await db.read { connection in
            XCTAssertEqual(try Int.fetchOne(connection, sql: "SELECT count(*) FROM playback_state"), 1)
            XCTAssertEqual(try Int.fetchOne(connection, sql: "SELECT count(*) FROM item WHERE show_id = ?", arguments: [showID]), 1)
            XCTAssertEqual(try Int64.fetchOne(connection, sql: "SELECT id FROM show WHERE id = ?", arguments: [showID]), showID)
            XCTAssertEqual(try Int.fetchOne(connection, sql: "SELECT count(*) FROM season WHERE show_id = ?", arguments: [showID]), 1)
            XCTAssertEqual(affectedItems.count, 3)
        }
    }

    func testPermanentDatabaseFailureReportsPendingCleanupAndRescanRetriesOnlyOldIdentity() async throws {
        let f = try await fixture(["QA Movie (2024).mkv"])
        let original = f.rows[0]; let db = try DatabaseQueue(path: f.database.path)
        try await db.write { connection in
            try connection.execute(sql: "INSERT INTO playback_state (media_file_id, position, duration, updated_at) VALUES (?, 66, 1600, 1)", arguments: [original.id])
            try connection.execute(sql: "CREATE TRIGGER fixture_abort_purge BEFORE DELETE ON media_file BEGIN SELECT RAISE(ABORT, 'fixture purge failure'); END")
        }
        let plan = try await f.store.prepareDiskRemoval(.video(original.id), expected: [original], folderPaths: f.folders)
        let result = try await f.store.removeDiskFiles(plan, action: .permanent)
        XCTAssertEqual(result.succeededCount, 1, "Filesystem deletion succeeded even if database cleanup did not")
        XCTAssertTrue(result.failures.isEmpty)
        XCTAssertEqual(result.cleanupFailures.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.paths[0].path))
        let before = try await f.store.indexedVideos()
        XCTAssertEqual(before.first?.resumePosition, 66)
        try await db.write { try $0.execute(sql: "DROP TRIGGER fixture_abort_purge") }
        // A new file at the identical path must not inherit the old progress.
        try Data(repeating: 5, count: 1_100_000).write(to: f.paths[0])
        _ = try await f.store.scan()
        let after = try await f.store.indexedVideos()
        XCTAssertEqual(after.count, 1)
        XCTAssertNil(after.first?.resumePosition)
        XCTAssertFalse(after[0].isWatched)
        try await db.read { connection in
            XCTAssertEqual(try Int.fetchOne(connection, sql: "SELECT count(*) FROM media_file"), 1)
            XCTAssertEqual(try Int.fetchOne(connection, sql: "SELECT count(*) FROM playback_state"), 0)
        }
    }

    func testOfflineMissingAndSymlinkedTargetsAreRejectedBeforeAnyFileOperation() async throws {
        let f = try await fixture(["Series/QA Show S01E01.mkv", "Series/QA Show S01E02.mkv"])
        let showID = try XCTUnwrap(f.rows.first?.showID)
        let database = try DatabaseQueue(path: f.database.path)
        let selected = try row(f, file: f.paths[0])
        try await database.write { connection in
            try connection.execute(sql: "UPDATE media_file SET state = 'offline' WHERE id = ?", arguments: [selected.id])
        }
        do { _ = try await f.store.prepareDiskRemoval(.show(showID), expected: f.rows, folderPaths: f.folders); XCTFail("offline file must block bulk") }
        catch { }
        try await database.write { connection in
            try connection.execute(sql: "UPDATE media_file SET state = 'missing' WHERE id = ?", arguments: [selected.id])
        }
        let visible = try await f.store.indexedVideos()
        do { _ = try await f.store.prepareDiskRemoval(.show(showID), expected: visible, folderPaths: f.folders); XCTFail("hidden missing member must block bulk") }
        catch { }
        try await database.write { connection in
            try connection.execute(sql: "UPDATE media_file SET state = 'present' WHERE id = ?", arguments: [selected.id])
        }
        let series = f.paths[0].deletingLastPathComponent(); let outside = f.root.appendingPathComponent("OutsideSeries")
        try FileManager.default.moveItem(at: series, to: outside)
        try FileManager.default.createSymbolicLink(at: series, withDestinationURL: outside)
        do { _ = try await f.store.prepareDiskRemoval(.video(selected.id), expected: [selected], folderPaths: f.folders); XCTFail("intermediate symlink must be refused") }
        catch { }
        XCTAssertTrue(FileManager.default.fileExists(atPath: outside.appendingPathComponent(f.paths[0].lastPathComponent).path))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: f.fakeTrash.path).isEmpty)
    }
}
