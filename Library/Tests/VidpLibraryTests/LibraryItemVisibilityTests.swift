// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import GRDB
import XCTest
@testable import VidpLibrary

final class LibraryItemVisibilityTests: XCTestCase {
    private struct Fixture {
        let root: URL
        let folder: URL
        let db: URL
        let store: LibraryFolderStore
    }

    private func fixture() async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("Movies")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let db = root.appendingPathComponent("library.sqlite")
        let store = LibraryFolderStore(databaseURL: db)
        try await store.add(folder)
        return Fixture(root: root, folder: folder, db: db, store: store)
    }

    private func video(_ folder: URL, _ name: String, bytes: UInt8 = 7) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try Data(repeating: bytes, count: 1_100_000).write(to: url)
        return url
    }

    func testMigrationKeepsScannerRetirementSeparateFromUserIgnore() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let db = root.appendingPathComponent("Library.sqlite")
        let old = try DatabaseQueue(path: db.path)
        try LibrarySchema.migrator.migrate(old, upTo: "library-v10-continue-watching-dismissal")
        try old.write { db in
            try db.execute(sql: """
                INSERT INTO media_file(id, rel_path, state, added_at) VALUES (1, 'Retired.mkv', 'ignored', 0);
                INSERT INTO playback_state(media_file_id, position, duration, updated_at)
                    VALUES (1, 70, 1000, 1);
                """)
        }
        let upgraded = try LibraryDatabase(url: db, migrator: LibrarySchema.migrator)
        try upgraded.pool.read { db in
            let row = try XCTUnwrap(Row.fetchOne(db, sql: """
                SELECT m.state, m.user_ignored, m.user_visibility_updated_at, p.position
                FROM media_file m JOIN playback_state p ON p.media_file_id = m.id WHERE m.id = 1
                """))
            XCTAssertEqual(row["state"] as String, "ignored")
            XCTAssertEqual(row["user_ignored"] as Bool, false)
            XCTAssertNil(row["user_visibility_updated_at"] as Double?)
            XCTAssertEqual(row["position"] as Double, 70)
        }
    }

    func testIgnoreExcludesBrowseCountProbeAndSearchButDirectHistorySurvivesRestore() async throws {
        let f = try await fixture()
        let file = try video(f.folder, "Aster (2024).mkv")
        let second = try video(f.folder, "Juniper (2024).mkv", bytes: 8)
        let firstScan = try await f.store.scan()
        XCTAssertEqual(firstScan.indexedFiles, 2)
        let rows = try await f.store.indexedVideos()
        let row = try XCTUnwrap(rows.first { $0.relativePath == file.lastPathComponent })
        let pool = try LibraryDatabase(url: f.db, migrator: LibrarySchema.migrator).pool
        let playback = LibraryPlaybackStore(pool: pool)
        try playback.savePosition(for: file.path, position: 121, duration: 1000)
        let metadata = LibraryFolderStore.TrackMetadata(audio: ["English"], subtitles: ["French"], duration: 1000)
        let saved = try await f.store.saveTrackMetadata(metadata, for: row)
        XCTAssertTrue(saved)
        let changed = try await f.store.setUserIgnored(mediaID: row.id, ignored: true)
        XCTAssertTrue(changed)
        let repeated = try await f.store.setUserIgnored(mediaID: row.id, ignored: true)
        XCTAssertFalse(repeated)
        let unknown = try await f.store.setUserIgnored(mediaID: -1, ignored: true)
        XCTAssertFalse(unknown)

        let browse = try await f.store.indexedVideos()
        XCTAssertEqual(browse.map(\.relativePath), [second.lastPathComponent])
        let detail = try await f.store.indexedVideos(includingMissingFor: .video(row.id))
        XCTAssertFalse(detail.contains { $0.id == row.id })
        let count = try await f.store.videoCount(for: row.folderID)
        XCTAssertEqual(count, 1)
        let check = try await f.store.inspectVideo(row) { _ in "should not be inspected" }
        XCTAssertNil(check)
        let cached = try await f.store.cachedTrackMetadata(for: row)
        XCTAssertNil(cached)
        let staleSave = try await f.store.saveTrackMetadata(metadata, for: row)
        XCTAssertFalse(staleSave)

        try await pool.read { db in
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT state FROM media_file WHERE id = ?", arguments: [row.id]), "present")
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM search_fts WHERE search_fts MATCH 'Aster'"), 0)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM search_fts WHERE search_fts MATCH 'Juniper'"), 1)
        }
        // Direct playback still uses the media identity, not the browse
        // visibility flag; neither ignore nor direct playback deletes history.
        try playback.savePosition(for: file.path, position: 240, duration: 1000)
        XCTAssertEqual(try playback.position(for: file.path)?.resumePosition, 240)
        let rescanned = try await f.store.scan()
        XCTAssertEqual(rescanned.indexedFiles, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))

        let reopened = LibraryFolderStore(databaseURL: f.db)
        let restored = try await reopened.setUserIgnored(mediaID: row.id, ignored: false)
        XCTAssertTrue(restored)
        let visible = try await reopened.indexedVideos()
        let restoredRow = try XCTUnwrap(visible.first { $0.id == row.id })
        XCTAssertEqual(restoredRow.resumePosition, 240)
        XCTAssertEqual(restoredRow.trackMetadata?.audio, ["English"])
        let restoredCount = try await reopened.videoCount(for: row.folderID)
        XCTAssertEqual(restoredCount, 2)
        try await pool.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM search_fts WHERE search_fts MATCH 'Aster'"), 1)
        }
    }

    func testProvenMoveKeepsIgnoreAndProtectedClassificationButReplacementAndCopyStayVisible() async throws {
        let f = try await fixture()
        let old = try video(f.folder, "Original (2024).mkv")
        _ = try await f.store.scan()
        let before = try await f.store.indexedVideos()
        let id = try XCTUnwrap(before.first?.id)
        let folderID = try XCTUnwrap(before.first?.folderID)
        let pool = try LibraryDatabase(url: f.db, migrator: LibrarySchema.migrator).pool
        try await pool.write { db in
            try db.execute(sql: """
                UPDATE item SET locked = 1, match_state = 'manual', kind = 'other',
                    title = 'Protected' WHERE id = (SELECT item_id FROM media_file WHERE id = ?)
                """, arguments: [id])
        }
        let ignored = try await f.store.setUserIgnored(mediaID: id, ignored: true)
        XCTAssertTrue(ignored)
        let moved = f.folder.appendingPathComponent("Moved (2025).mkv")
        try FileManager.default.moveItem(at: old, to: moved)
        _ = try video(f.folder, old.lastPathComponent, bytes: 9)
        let replacementScan = try await f.store.scan()
        XCTAssertEqual(replacementScan.indexedFiles, 1)
        let replacementRows = try await f.store.indexedVideos()
        XCTAssertEqual(replacementRows.map(\.relativePath), [old.lastPathComponent])
        XCTAssertNotEqual(replacementRows.first?.id, id)
        try await pool.read { db in
            let stored = try XCTUnwrap(Row.fetchOne(db, sql: """
                SELECT m.user_ignored, m.rel_path, i.title, i.locked
                FROM media_file m JOIN item i ON i.id = m.item_id WHERE m.id = ?
                """, arguments: [id]))
            XCTAssertTrue(stored["user_ignored"] as Bool)
            XCTAssertEqual(stored["rel_path"] as String, moved.lastPathComponent)
            XCTAssertEqual(stored["title"] as String, "Protected")
            XCTAssertTrue(stored["locked"] as Bool)
        }
        let copied = f.folder.appendingPathComponent("Copy (2024).mkv")
        try FileManager.default.copyItem(at: moved, to: copied)
        let copyScan = try await f.store.scan()
        XCTAssertEqual(copyScan.indexedFiles, 2)
        let visible = try await f.store.indexedVideos()
        XCTAssertEqual(Set(visible.map(\.relativePath)), [old.lastPathComponent, copied.lastPathComponent])
        let count = try await f.store.videoCount(for: folderID)
        XCTAssertEqual(count, 2)
        let restored = try await f.store.setUserIgnored(mediaID: id, ignored: false)
        XCTAssertTrue(restored)
        let all = try await f.store.indexedVideos()
        XCTAssertEqual(all.first { $0.id == id }?.relativePath, moved.lastPathComponent)
        XCTAssertEqual(all.first { $0.id == id }?.kind, "other")
        XCTAssertEqual(all.first { $0.id == id }?.title, "Protected")
    }

    func testIgnoredWithoutPlaybackSurvivesMissingRetirementAndReturn() async throws {
        let f = try await fixture()
        let file = try video(f.folder, "Quiet (2024).mkv")
        _ = try await f.store.scan()
        let first = try await f.store.indexedVideos()
        let id = try XCTUnwrap(first.first?.id)
        let changed = try await f.store.setUserIgnored(mediaID: id, ignored: true)
        XCTAssertTrue(changed)
        let outside = f.root.appendingPathComponent("Holding.mkv")
        try FileManager.default.moveItem(at: file, to: outside)
        _ = try await f.store.scan()
        let pool = try LibraryDatabase(url: f.db, migrator: LibrarySchema.migrator).pool
        try await pool.write { db in
            try db.execute(sql: "UPDATE media_file SET missing_since = 0 WHERE id = ?", arguments: [id])
        }
        _ = try await f.store.scan()
        try await pool.read { db in
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT state FROM media_file WHERE id = ?", arguments: [id]), "ignored")
            XCTAssertEqual(try Bool.fetchOne(db, sql: "SELECT user_ignored FROM media_file WHERE id = ?", arguments: [id]), true)
        }
        try FileManager.default.moveItem(at: outside, to: file)
        let returned = try await f.store.scan()
        XCTAssertEqual(returned.indexedFiles, 0)
        let hidden = try await f.store.indexedVideos()
        XCTAssertTrue(hidden.isEmpty)
        let restored = try await f.store.setUserIgnored(mediaID: id, ignored: false)
        XCTAssertTrue(restored)
        let visible = try await f.store.indexedVideos()
        XCTAssertEqual(visible.map(\.id), [id])
        XCTAssertEqual(visible.first?.isOnline, true)
    }

    func testFolderReRegistrationRetainsIgnoreWithoutCreatingPlaybackHistory() async throws {
        let f = try await fixture()
        let file = try video(f.folder, "Silent (2024).mkv")
        _ = try await f.store.scan()
        let rows = try await f.store.indexedVideos()
        let row = try XCTUnwrap(rows.first)
        let changed = try await f.store.setUserIgnored(mediaID: row.id, ignored: true)
        XCTAssertTrue(changed)
        try await f.store.remove(row.folderID)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        let pool = try LibraryDatabase(url: f.db, migrator: LibrarySchema.migrator).pool
        try await pool.read { db in
            XCTAssertEqual(try Bool.fetchOne(db, sql: "SELECT user_ignored FROM media_file WHERE id = ?", arguments: [row.id]), true)
            XCTAssertNil(try Int64.fetchOne(db, sql: "SELECT folder_id FROM media_file WHERE id = ?", arguments: [row.id]))
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM playback_state"), 0)
        }
        try await f.store.add(f.folder)
        let scan = try await f.store.scan()
        XCTAssertEqual(scan.indexedFiles, 0)
        let hidden = try await f.store.indexedVideos()
        XCTAssertTrue(hidden.isEmpty)
        let restored = try await f.store.setUserIgnored(mediaID: row.id, ignored: false)
        XCTAssertTrue(restored)
        let visible = try await f.store.indexedVideos()
        XCTAssertEqual(visible.map(\.id), [row.id])
    }

    func testProvenAliasMergeUsesNewestExplicitDecisionWithoutMixingPlaybackFields() async throws {
        let f = try await fixture()
        let folder = try await f.store.folders()
        let folderID = try XCTUnwrap(folder.first?.id)
        let pool = try LibraryDatabase(url: f.db, migrator: LibrarySchema.migrator).pool
        try await pool.write { db in
            try db.execute(sql: """
                INSERT INTO media_file (id, folder_id, rel_path, added_at) VALUES
                  (11, ?, 'A.mkv', 0), (12, ?, 'B.mkv', 0);
                INSERT INTO playback_state(media_file_id, position, duration, updated_at, position_updated_at)
                  VALUES (11, 44, 1000, 1, 1);
                """, arguments: [folderID, folderID])
            XCTAssertTrue(try LibraryItemVisibilityStore.setIgnored(mediaID: 11, ignored: true, at: Date(timeIntervalSince1970: 10), in: db))
            XCTAssertTrue(try LibraryItemVisibilityStore.setIgnored(mediaID: 12, ignored: true, at: Date(timeIntervalSince1970: 11), in: db))
            XCTAssertTrue(try LibraryItemVisibilityStore.setIgnored(mediaID: 12, ignored: false, at: Date(timeIntervalSince1970: 12), in: db))
            try LibraryScanIndex.absorbPlayback(from: 12, into: 11, in: db)
            XCTAssertEqual(try Bool.fetchOne(db, sql: "SELECT user_ignored FROM media_file WHERE id = 11"), false)
            XCTAssertEqual(try Double.fetchOne(db, sql: "SELECT user_visibility_updated_at FROM media_file WHERE id = 11"), 12)
            XCTAssertEqual(try Double.fetchOne(db, sql: "SELECT position FROM playback_state WHERE media_file_id = 11"), 44)
            XCTAssertTrue(try LibraryItemVisibilityStore.setIgnored(mediaID: 12, ignored: true, at: Date(timeIntervalSince1970: 13), in: db))
            try LibraryScanIndex.absorbPlayback(from: 12, into: 11, in: db)
            XCTAssertEqual(try Bool.fetchOne(db, sql: "SELECT user_ignored FROM media_file WHERE id = 11"), true)
        }
    }

    func testHideLogicalItemCoversActualSharedVersionsNotTitleGuessAndRestoreKeepsFileIgnore() async throws {
        let f = try await fixture()
        let first = try video(f.folder, "Aster (2024).mkv")
        let second = try video(f.folder, "Aster (2024) [720p].mkv", bytes: 8)
        let separate = try video(f.folder, "Aster (2024) [1080p].mkv", bytes: 9)
        _ = try await f.store.scan()
        let rows = try await f.store.indexedVideos()
        let one = try XCTUnwrap(rows.first { $0.relativePath == first.lastPathComponent })
        let two = try XCTUnwrap(rows.first { $0.relativePath == second.lastPathComponent })
        let other = try XCTUnwrap(rows.first { $0.relativePath == separate.lastPathComponent })
        let pool = try LibraryDatabase(url: f.db, migrator: LibrarySchema.migrator).pool
        // Simulate two actual metadata versions sharing a logical item. A
        // similarly named third movie deliberately retains its own item ID.
        let sharedItem = try await pool.write { db -> Int64 in
            let itemID = try XCTUnwrap(Int64.fetchOne(db, sql: "SELECT item_id FROM media_file WHERE id = ?", arguments: [one.id]))
            try db.execute(sql: "UPDATE media_file SET item_id = ? WHERE id = ?", arguments: [itemID, two.id])
            return itemID
        }
        let linked = try await f.store.indexedVideos()
        XCTAssertEqual(linked.first { $0.id == one.id }?.linkedVersionCount, 2)
        XCTAssertEqual(linked.first { $0.id == two.id }?.linkedVersionCount, 2)
        XCTAssertEqual(linked.first { $0.id == other.id }?.linkedVersionCount, 1)
        let playback = LibraryPlaybackStore(pool: pool)
        try playback.savePosition(for: first.path, position: 150, duration: 1000)
        let hidden = try await f.store.setLibraryHidden(.video(one.id), hidden: true)
        XCTAssertTrue(hidden)
        let ignored = try await f.store.setUserIgnored(mediaID: two.id, ignored: true)
        XCTAssertTrue(ignored)
        let visible = try await f.store.indexedVideos()
        XCTAssertEqual(visible.map(\.id), [other.id])
        let entries = try await f.store.libraryVisibilityEntries()
        XCTAssertEqual(Set(entries.map(\.id)), [.item(sharedItem), .file(two.id)])
        XCTAssertTrue(entries.allSatisfy { $0.availability == .online })
        let count = try await f.store.videoCount(for: one.folderID)
        XCTAssertEqual(count, 1)
        let probe = try await f.store.inspectVideo(one) { _ in "hidden item" }
        XCTAssertNil(probe)
        let rescanned = try await f.store.scan()
        XCTAssertEqual(rescanned.indexedFiles, 1)

        let restored = try await f.store.restoreLibraryVisibility(.item(sharedItem))
        XCTAssertTrue(restored)
        let after = try await f.store.indexedVideos()
        XCTAssertEqual(Set(after.map(\.id)), [one.id, other.id])
        XCTAssertEqual(after.first { $0.id == one.id }?.resumePosition, 150)
        XCTAssertEqual(after.first { $0.id == one.id }?.linkedVersionCount, 1)
        let restoredEntries = try await f.store.libraryVisibilityEntries()
        XCTAssertEqual(restoredEntries.map(\.id), [.file(two.id)])
        let restoredFile = try await f.store.restoreLibraryVisibility(.file(two.id))
        XCTAssertTrue(restoredFile)
        let all = try await f.store.indexedVideos()
        XCTAssertEqual(Set(all.map(\.id)), [one.id, two.id, other.id])
        XCTAssertEqual(all.first { $0.id == one.id }?.linkedVersionCount, 2)
        XCTAssertEqual(all.first { $0.id == two.id }?.linkedVersionCount, 2)
        XCTAssertEqual(all.first { $0.id == other.id }?.linkedVersionCount, 1)
    }

    func testIgnorePrecedenceDoesNotDuplicateSingleHiddenItemAndRestoreIsIndependent() async throws {
        let f = try await fixture()
        _ = try video(f.folder, "Aster (2024).mkv")
        _ = try await f.store.scan()
        let rows = try await f.store.indexedVideos()
        let row = try XCTUnwrap(rows.first)
        let pool = try LibraryDatabase(url: f.db, migrator: LibrarySchema.migrator).pool
        let itemID = try await pool.read { db in
            try XCTUnwrap(Int64.fetchOne(db, sql: "SELECT item_id FROM media_file WHERE id = ?", arguments: [row.id]))
        }
        let hidden = try await f.store.setLibraryHidden(.video(row.id), hidden: true)
        let ignored = try await f.store.setUserIgnored(mediaID: row.id, ignored: true)
        XCTAssertTrue(hidden && ignored)
        let before = try await f.store.libraryVisibilityEntries()
        XCTAssertEqual(before.map(\.id), [.file(row.id)])
        let restoredIgnore = try await f.store.restoreLibraryVisibility(.file(row.id))
        XCTAssertTrue(restoredIgnore)
        let after = try await f.store.libraryVisibilityEntries()
        XCTAssertEqual(after.map(\.id), [.item(itemID)])
        let hiddenBrowse = try await f.store.indexedVideos()
        XCTAssertTrue(hiddenBrowse.isEmpty)
        let restoredHide = try await f.store.restoreLibraryVisibility(.item(itemID))
        XCTAssertTrue(restoredHide)
        let visible = try await f.store.indexedVideos()
        XCTAssertEqual(visible.map(\.id), [row.id])
    }

    func testHiddenShowCoversNewEpisodesAndMovedIdentityWithIndependentRestore() async throws {
        let f = try await fixture()
        let season = f.folder.appendingPathComponent("Example Series/Season 01")
        try FileManager.default.createDirectory(at: season, withIntermediateDirectories: true)
        let firstFile = try video(season, "Example Series S01E01.mkv")
        _ = try await f.store.scan()
        let initial = try await f.store.indexedVideos()
        let first = try XCTUnwrap(initial.first)
        let showID = try XCTUnwrap(first.showID)
        let changed = try await f.store.setLibraryHidden(.show(showID), hidden: true)
        XCTAssertTrue(changed)
        _ = try video(season, "Example Series S01E02.mkv", bytes: 8)
        let scan = try await f.store.scan()
        XCTAssertEqual(scan.indexedFiles, 0, "A new matching episode belongs to the already hidden group")
        let detail = try await f.store.indexedVideos(includingMissingFor: .show(showID))
        XCTAssertTrue(detail.isEmpty)
        let count = try await f.store.videoCount(for: first.folderID)
        XCTAssertEqual(count, 0)

        let moved = f.folder.appendingPathComponent("Relocated (2025).mkv")
        try FileManager.default.moveItem(at: firstFile, to: moved)
        _ = try await f.store.scan()
        let hiddenBrowse = try await f.store.indexedVideos()
        XCTAssertTrue(hiddenBrowse.isEmpty)
        let pool = try LibraryDatabase(url: f.db, migrator: LibrarySchema.migrator).pool
        try await pool.read { db in
            XCTAssertEqual(try Int64.fetchOne(db, sql: """
                SELECT i.show_id FROM item i JOIN media_file m ON m.item_id = i.id WHERE m.id = ?
                """, arguments: [first.id]), showID)
        }
        let entries = try await f.store.libraryVisibilityEntries()
        XCTAssertEqual(entries.map(\.id), [.show(showID)])
        XCTAssertEqual(entries.first?.availability, .online)
        let restored = try await f.store.restoreLibraryVisibility(.show(showID))
        XCTAssertTrue(restored)
        let visible = try await f.store.indexedVideos()
        XCTAssertEqual(visible.count, 2)
        XCTAssertEqual(visible.first { $0.id == first.id }?.relativePath, moved.lastPathComponent)
    }

    func testHiddenOrphanShowRetainsStableGroupForLaterEpisodesAndMissingAvailability() async throws {
        let f = try await fixture()
        let season = f.folder.appendingPathComponent("Example Series/Season 01")
        try FileManager.default.createDirectory(at: season, withIntermediateDirectories: true)
        let old = try video(season, "Example Series S01E01.mkv")
        _ = try await f.store.scan()
        let first = try await f.store.indexedVideos()
        let showID = try XCTUnwrap(first.first?.showID)
        let hidden = try await f.store.setLibraryHidden(.show(showID), hidden: true)
        XCTAssertTrue(hidden)

        // Synthetic detached/orphan state; preserve independently restorable
        // show identity even when nothing currently anchors it on disk.
        try FileManager.default.removeItem(at: old)
        let pool = try LibraryDatabase(url: f.db, migrator: LibrarySchema.migrator).pool
        try await pool.write { db in
            try db.execute(sql: """
                DELETE FROM media_file;
                DELETE FROM item WHERE show_id = ?;
                """, arguments: [showID])
        }
        _ = try await f.store.scan()
        let unavailable = try await f.store.libraryVisibilityEntries()
        XCTAssertEqual(unavailable.first?.id, .show(showID))
        XCTAssertEqual(unavailable.first?.availability, .missing)

        _ = try video(season, "Example Series S01E02.mkv", bytes: 9)
        let scanned = try await f.store.scan()
        XCTAssertEqual(scanned.indexedFiles, 0)
        let newMarker = try await f.store.libraryVisibilityEntries()
        XCTAssertEqual(newMarker.first?.id, .show(showID))
        XCTAssertEqual(newMarker.first?.availability, .online)
        let restored = try await f.store.restoreLibraryVisibility(.show(showID))
        XCTAssertTrue(restored)
        let visible = try await f.store.indexedVideos()
        XCTAssertEqual(visible.map(\.showID), [showID])
    }
}
