// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import GRDB
import XCTest
@testable import VidpLibrary

final class LibraryManualClassificationTests: XCTestCase {
    private func fixture(_ filenames: [String]) async throws -> (URL, LibraryFolderStore, DatabasePool) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("Library")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let database = root.appendingPathComponent("library.sqlite")
        let store = LibraryFolderStore(databaseURL: database)
        try await store.add(folder)
        for (index, filename) in filenames.enumerated() {
            try Data(repeating: UInt8(index + 1), count: 1_100_000 + index).write(to: folder.appendingPathComponent(filename))
        }
        _ = try await store.scan()
        return (folder, store, try LibraryDatabase(url: database, migrator: LibrarySchema.migrator).pool)
    }

    func testManualOtherRetainsIdentityAndHistoryAcrossRenameAndRescan() async throws {
        let (folder, store, pool) = try await fixture(["Golden Gate.mov", "Example Film (2024).mkv"])
        let (mediaID, itemID) = try await pool.write { db -> (Int64, Int64) in
            let row = try XCTUnwrap(Row.fetchOne(db, sql: "SELECT m.id, m.item_id, i.kind FROM media_file m JOIN item i ON i.id = m.item_id WHERE m.rel_path = 'Golden Gate.mov'"))
            XCTAssertEqual(row["kind"] as String, "movie")
            let mediaID: Int64 = row["id"]
            let itemID: Int64 = row["item_id"]
            try db.execute(sql: """
                INSERT INTO playback_state (media_file_id, position, duration, watched, play_count, last_played_at, aid, sid, updated_at)
                VALUES (?, 42, 60, 0, 3, 1234, 2, 3, 1234)
                """, arguments: [mediaID])
            return (mediaID, itemID)
        }
        let changed = try await store.markNotMovieOrShow(.video(mediaID))
        XCTAssertEqual(changed?.fileCount, 1)
        let renamed = folder.appendingPathComponent("Golden Gate renamed.mov")
        try FileManager.default.moveItem(at: folder.appendingPathComponent("Golden Gate.mov"), to: renamed)
        _ = try await store.scan()
        try await pool.read { db in
            let row = try XCTUnwrap(Row.fetchOne(db, sql: """
                SELECT m.id, m.item_id, m.rel_path, i.kind, i.title, i.locked, i.match_state, p.position, p.duration,
                       p.play_count, p.last_played_at, p.aid, p.sid
                FROM media_file m JOIN item i ON i.id = m.item_id LEFT JOIN playback_state p ON p.media_file_id = m.id
                WHERE m.rel_path = 'Golden Gate renamed.mov'
                """))
            XCTAssertEqual(row["id"] as Int64, mediaID)
            XCTAssertEqual(row["item_id"] as Int64, itemID)
            XCTAssertEqual(row["kind"] as String, "other")
            XCTAssertEqual(row["title"] as String, "Golden Gate")
            XCTAssertTrue(row["locked"] as Bool)
            XCTAssertEqual(row["match_state"] as String, "other")
            XCTAssertEqual(row["position"] as Double, 42)
            XCTAssertEqual(row["duration"] as Double, 60)
            XCTAssertEqual(row["play_count"] as Int, 3)
            XCTAssertEqual(row["last_played_at"] as Double, 1234)
            XCTAssertEqual(row["aid"] as Int, 2)
            XCTAssertEqual(row["sid"] as Int, 3)
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT i.kind FROM media_file m JOIN item i ON i.id = m.item_id WHERE m.rel_path = 'Example Film (2024).mkv'"), "movie")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: renamed.path))
        let overrides = try await store.classificationOverrides()
        XCTAssertEqual(overrides, [try XCTUnwrap(changed)])
        let repeated = try await store.markNotMovieOrShow(.video(mediaID))
        XCTAssertNil(repeated, "An already-other item is not re-labelled")
        let reset = try await store.resetOtherClassification(try XCTUnwrap(changed?.id))
        XCTAssertEqual(reset, 1)
        let restored = try await store.indexedVideos().first { $0.id == mediaID }
        XCTAssertEqual(restored?.kind, "movie")
        XCTAssertEqual(restored?.resumePosition, 42)
        let remaining = try await store.classificationOverrides()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testExactEpisodeAndExplicitWholeShowTargetsAreDistinct() async throws {
        let (_, store, pool) = try await fixture(["Example Show S01E01.mkv", "Example Show S01E02.mkv", "Example Show S01E03.mkv", "Different Show S01E01.mkv"])
        let rows = try await store.indexedVideos()
        let first = try XCTUnwrap(rows.first { $0.relativePath == "Example Show S01E01.mkv" })
        let showID = try XCTUnwrap(first.showID)
        let singleChanged = try await store.markNotMovieOrShow(.video(first.id))
        XCTAssertEqual(singleChanged?.fileCount, 1)
        let afterFirst = try await store.indexedVideos()
        XCTAssertEqual(afterFirst.first { $0.id == first.id }?.kind, "other")
        XCTAssertEqual(afterFirst.filter { $0.showID == showID }.count, 2)
        let groupPlan = try await store.prepareClassification(.show(showID))
        let groupChanged = try await store.markNotMovieOrShow(XCTUnwrap(groupPlan))
        XCTAssertEqual(groupChanged?.fileCount, 2)
        _ = try await store.scan()
        let final = try await store.indexedVideos()
        XCTAssertEqual(final.filter { $0.relativePath.hasPrefix("Example Show") && $0.kind == "other" && $0.showID == nil }.count, 3)
        XCTAssertEqual(final.first { $0.relativePath.hasPrefix("Different Show") }?.kind, "episode")
        try await pool.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM show WHERE id = ?", arguments: [showID]), 0)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM item WHERE kind = 'other' AND locked = 1 AND match_state = 'other'"), 3)
        }
    }

    func testSharedProviderItemIsNotChangedForUnselectedFileVersion() async throws {
        let (_, store, pool) = try await fixture(["Example Movie (2024).mkv", "Example Movie (2024).mp4"])
        let (selectedID, otherID, sharedItem) = try await pool.write { db -> (Int64, Int64, Int64) in
            let selected = try XCTUnwrap(Row.fetchOne(db, sql: "SELECT id, item_id FROM media_file WHERE rel_path LIKE '%.mkv'"))
            let other = try XCTUnwrap(Row.fetchOne(db, sql: "SELECT id, item_id FROM media_file WHERE rel_path LIKE '%.mp4'"))
            let sharedItem: Int64 = other["item_id"]
            let selectedID: Int64 = selected["id"]
            let otherID: Int64 = other["id"]
            try db.execute(sql: "UPDATE media_file SET item_id = ? WHERE id = ?", arguments: [sharedItem, selectedID])
            try db.execute(sql: "UPDATE item SET provider = 'tmdb', provider_id = '12345', title = 'Provider Movie', overview = 'Incorrect provider data', locked = 1, local_grouping = 0, match_state = 'manual' WHERE id = ?", arguments: [sharedItem])
            try db.execute(sql: "INSERT INTO playback_state (media_file_id, position, updated_at) VALUES (?, 17, 0)", arguments: [selectedID])
            return (selectedID, otherID, sharedItem)
        }
        let count = try await store.markNotMovieOrShow(.video(selectedID))
        XCTAssertEqual(count?.fileCount, 1)
        try await pool.read { db in
            let selected = try XCTUnwrap(Row.fetchOne(db, sql: "SELECT m.item_id, i.kind, i.provider, i.overview, i.locked, p.position FROM media_file m JOIN item i ON i.id = m.item_id LEFT JOIN playback_state p ON p.media_file_id = m.id WHERE m.id = ?", arguments: [selectedID]))
            XCTAssertNotEqual(selected["item_id"] as Int64, sharedItem)
            XCTAssertEqual(selected["kind"] as String, "other")
            XCTAssertNil(selected["provider"] as String?)
            XCTAssertNil(selected["overview"] as String?)
            XCTAssertTrue(selected["locked"] as Bool)
            XCTAssertEqual(selected["position"] as Double, 17)
            let other = try XCTUnwrap(Row.fetchOne(db, sql: "SELECT m.item_id, i.kind, i.provider, i.title FROM media_file m JOIN item i ON i.id = m.item_id WHERE m.id = ?", arguments: [otherID]))
            XCTAssertEqual(other["item_id"] as Int64, sharedItem)
            XCTAssertEqual(other["kind"] as String, "movie")
            XCTAssertEqual(other["provider"] as String, "tmdb")
            XCTAssertEqual(other["title"] as String, "Provider Movie")
        }
    }

    func testIgnoredFilesAreNotRelabelledByGroupAction() async throws {
        let (_, store, pool) = try await fixture(["Example Show S01E01.mkv", "Example Show S01E02.mkv"])
        let rows = try await store.indexedVideos()
        let ignored = try XCTUnwrap(rows.first { $0.episodeNumber == 1 })
        let showID = try XCTUnwrap(ignored.showID)
        try await pool.write { db in
            try db.execute(sql: "UPDATE media_file SET user_ignored = 1 WHERE id = ?", arguments: [ignored.id])
        }
        let groupPlan = try await store.prepareClassification(.show(showID))
        let count = try await store.markNotMovieOrShow(XCTUnwrap(groupPlan))
        XCTAssertEqual(count?.fileCount, 1)
        try await pool.read { db in
            let row = try XCTUnwrap(Row.fetchOne(db, sql: "SELECT i.kind, i.show_id, i.locked FROM media_file m JOIN item i ON i.id = m.item_id WHERE m.id = ?", arguments: [ignored.id]))
            XCTAssertEqual(row["kind"] as String, "episode")
            XCTAssertEqual(row["show_id"] as Int64, showID)
            XCTAssertFalse(row["locked"] as Bool)
        }
    }

    func testShowConfirmationIncludesKnownMissingFilesAndPreservesHistory() async throws {
        let (folder, store, pool) = try await fixture(["Example Show S01E01.mkv", "Example Show S01E02.mkv"])
        let rows = try await store.indexedVideos()
        let missing = try XCTUnwrap(rows.first { $0.episodeNumber == 2 })
        let showID = try XCTUnwrap(missing.showID)
        try await pool.write { db in
            try db.execute(sql: "INSERT INTO playback_state (media_file_id, position, updated_at) VALUES (?, 25, 1)", arguments: [missing.id])
        }
        try FileManager.default.removeItem(at: folder.appendingPathComponent(missing.relativePath))
        try await pool.write { db in
            try db.execute(sql: "UPDATE media_file SET state = 'missing', missing_since = 1 WHERE id = ?", arguments: [missing.id])
        }
        let visible = try await store.indexedVideos().filter { $0.showID == showID }
        XCTAssertEqual(visible.count, 1)
        let prepared = try await store.prepareClassification(.show(showID), expected: visible)
        let plan = try XCTUnwrap(prepared)
        XCTAssertEqual(plan.fileCount, 2); XCTAssertEqual(plan.unavailableCount, 1)
        let result = try await store.markNotMovieOrShow(plan)
        XCTAssertEqual(result?.fileCount, 2)
        try await pool.read { db in
            let row = try XCTUnwrap(Row.fetchOne(db, sql: "SELECT i.kind, i.locked, p.position, m.state FROM media_file m JOIN item i ON i.id = m.item_id LEFT JOIN playback_state p ON p.media_file_id = m.id WHERE m.id = ?", arguments: [missing.id]))
            XCTAssertEqual(row["kind"] as String, "other"); XCTAssertTrue(row["locked"] as Bool)
            XCTAssertEqual(row["position"] as Double, 25); XCTAssertEqual(row["state"] as String, "missing")
        }
    }

    func testShowConfirmationRejectsAddedAndEqualCountReplacementMembersAtomically() async throws {
        let (folder, store, pool) = try await fixture(["Example Show S01E01.mkv", "Example Show S01E02.mkv"])
        let rows = try await store.indexedVideos()
        let first = try XCTUnwrap(rows.first { $0.episodeNumber == 1 })
        let showID = try XCTUnwrap(first.showID)
        let initial = try await store.prepareClassification(.show(showID))
        let plan = try XCTUnwrap(initial)
        XCTAssertEqual(plan.fileCount, 2)
        try Data(repeating: 91, count: 1_100_003).write(to: folder.appendingPathComponent("Example Show S01E03.mkv"))
        _ = try await store.scan()
        do { _ = try await store.markNotMovieOrShow(plan); XCTFail("Unconfirmed new episode classified") }
        catch is LibraryFolderStore.ClassificationSelectionChanged {}
        try await pool.write { db in
            // Exchange one eligible identity for a new one, preserving count.
            try db.execute(sql: "UPDATE media_file SET user_ignored = 1 WHERE id = ?", arguments: [first.id])
        }
        let substituted = try await store.prepareClassification(.show(showID))
        XCTAssertEqual(substituted?.fileCount, plan.fileCount)
        do { _ = try await store.markNotMovieOrShow(plan); XCTFail("Equal-count substitution classified") }
        catch is LibraryFolderStore.ClassificationSelectionChanged {}
        try await pool.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM item WHERE user_other_override = 1 OR kind = 'other'"), 0)
        }
        // The now-confirmed set succeeds; ignored member is not altered.
        let fresh = try XCTUnwrap(substituted)
        let applied = try await store.markNotMovieOrShow(fresh)
        XCTAssertEqual(applied?.fileCount, 2)
        try await pool.read { db in
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT i.kind FROM media_file m JOIN item i ON i.id = m.item_id WHERE m.id = ?", arguments: [first.id]), "episode")
        }
    }

    func testConfirmationRejectsSameIDReplacedFileAndExactEpisodeScope() async throws {
        let (_, store, pool) = try await fixture(["Example Show S01E01.mkv", "Example Show S01E02.mkv"])
        let rows = try await store.indexedVideos()
        let first = try XCTUnwrap(rows.first { $0.episodeNumber == 1 })
        let second = try XCTUnwrap(rows.first { $0.episodeNumber == 2 })
        let prior = try await store.prepareClassification(.video(first.id))
        let plan = try XCTUnwrap(prior)
        try await pool.write { db in
            try db.execute(sql: "UPDATE media_file SET size = size + 1, mtime = mtime + 1 WHERE id = ?", arguments: [first.id])
        }
        do { _ = try await store.markNotMovieOrShow(plan); XCTFail("Replaced identity classified") }
        catch is LibraryFolderStore.ClassificationSelectionChanged {}
        do { _ = try await store.prepareClassification(.video(first.id), expected: [first]); XCTFail("Stale card prepared for confirmation") }
        catch is LibraryFolderStore.ClassificationSelectionChanged {}
        let after = try await store.prepareClassification(.video(first.id))
        let exact = try XCTUnwrap(after)
        XCTAssertEqual(exact.fileCount, 1)
        let applied = try await store.markNotMovieOrShow(exact)
        XCTAssertEqual(applied?.fileCount, 1)
        try await pool.read { db in
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT i.kind FROM media_file m JOIN item i ON i.id = m.item_id WHERE m.id = ?", arguments: [second.id]), "episode")
        }
    }
}
