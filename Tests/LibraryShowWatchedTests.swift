// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import GRDB
import XCTest
import VidpLibrary
@testable import Vidp

final class LibraryShowWatchedTests: XCTestCase {
    private typealias Video = LibraryFolderStore.IndexedVideo

    private func fixture(_ filenames: [String]) async throws -> (URL, LibraryFolderStore, DatabasePool) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("Library")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let db = root.appendingPathComponent("library.sqlite")
        let store = LibraryFolderStore(databaseURL: db)
        try await store.add(folder)
        for (i, name) in filenames.enumerated() {
            let url = folder.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: UInt8(i + 1), count: 1_100_000 + i).write(to: url)
        }
        _ = try await store.scan()
        // The store remains responsible for migrations. The second connection
        // simulates scanner/metadata changes taking place during an alert.
        return (folder, store, try DatabasePool(path: db.path))
    }

    @MainActor
    func testWholeShowIncludesMissingOfflineAndNoneOfTheExcludedFiles() async throws {
        let (folder, store, pool) = try await fixture([
            "Example Show S01E01.mkv", "Example Show S02E02.mkv",
            "Example Show S01E03.mkv", "Example Show S01E04.mkv", "Different Show S01E01.mkv"
        ])
        let rows = try await store.indexedVideos()
        func episode(_ n: Int) throws -> Video {
            try XCTUnwrap(rows.first { $0.showTitle == "Example Show" && $0.episodeNumber == n })
        }
        let first = try episode(1), missing = try episode(2), ignored = try episode(3), hidden = try episode(4)
        let showID = try XCTUnwrap(first.showID)
        XCTAssertEqual(missing.showID, showID)
        XCTAssertEqual(first.showPlaybackStatus, .new)
        try await store.setWatched([first.id], watched: true)
        try await pool.write { db in
            try db.execute(sql: """
                INSERT INTO playback_state (media_file_id, position, duration, watched, play_count, last_played_at, aid, sid, updated_at)
                VALUES (?, 25, 100, 0, 3, 1234, 2, 3, 1234)
                """, arguments: [missing.id])
        }
        _ = try await store.setUserIgnored(mediaID: ignored.id, ignored: true)
        _ = try await store.setLibraryHidden(.video(hidden.id), hidden: true)
        let parked = folder.deletingLastPathComponent().appendingPathComponent("temporarily-unavailable")
        try FileManager.default.moveItem(at: folder.appendingPathComponent(missing.relativePath), to: parked)
        // Preserve the incomplete-scan case, not confirmed external deletion.
        try await pool.write { db in
            try db.execute(sql: "UPDATE media_file SET state = 'missing', missing_since = 1 WHERE id = ?", arguments: [missing.id])
        }

        let browse = try await store.indexedVideos().filter { $0.showID == showID }
        let detail = try await store.indexedVideos(includingMissingFor: .show(showID)).filter { $0.showID == showID }
        XCTAssertEqual(browse.map(\.id), [first.id], "Missing members must not create browse cards")
        XCTAssertEqual(Set(detail.map(\.id)), Set([first.id, missing.id]))
        XCTAssertTrue(try XCTUnwrap(detail.first { $0.id == missing.id }).isMissing)
        XCTAssertEqual(browse.first?.showPlaybackStatus, .mixed)
        let folders = try await store.folders()
        let projection = LibraryItemRows(try await store.indexedVideos(includingMissingShowMembers: true))
        let home = try XCTUnwrap(LibraryItemActionContext(selection: .show(showID), rows: projection.action(for: .show(showID), detail: nil), folders: folders, canPlay: { $0.isOnline }))
        XCTAssertEqual(home.commands.first { $0.action == .toggleWatched }?.title, "Mark All Episodes as Watched…")
        XCTAssertNil(LibraryPosterEntry.grouped(browse).first?.portraitStatus)
        XCTAssertEqual(Set(home.videos.map(\.id)), Set([first.id, missing.id]))
        XCTAssertEqual(home.snapshot().detailRows.first { $0.label == "Playback" }?.value, "1 of 2 watched")
        XCTAssertEqual(home.snapshot().detailRows.first { $0.label == "Availability" }?.value, "Partially Available")
        XCTAssertEqual(home.snapshot().detailRows.first { $0.label == "Episodes" }?.value, "2")
        XCTAssertEqual(home.snapshot().fileRows.first { $0.label == "Files" }?.value, "2")
        let complete = try XCTUnwrap(LibraryItemActionContext(selection: .show(showID), rows: detail, folders: folders, canPlay: { $0.isOnline }))
        XCTAssertEqual(home.snapshot(), complete.snapshot())
        XCTAssertEqual(home.commands.first { $0.action == .deletePermanently }?.enabled, false, "A missing member must not permit bulk disk mutation")

        let plan = try await store.prepareShowWatched(showID, expected: home.videos, nextWatched: !home.watched)
        XCTAssertTrue(plan.nextWatched)
        XCTAssertEqual(plan.title, "Example Show")
        XCTAssertEqual(plan.fileCount, 2); XCTAssertEqual(plan.unavailableCount, 1); XCTAssertEqual(plan.seasonCount, 2)
        try await store.setShowWatched(plan)
        try await pool.read { db in
            let restored = try XCTUnwrap(Row.fetchOne(db, sql: "SELECT * FROM playback_state WHERE media_file_id = ?", arguments: [missing.id]))
            XCTAssertTrue(restored["watched"] as Bool); XCTAssertEqual(restored["position"] as Double, 0)
            XCTAssertEqual(restored["duration"] as Double, 100); XCTAssertEqual(restored["play_count"] as Int, 3)
            XCTAssertEqual(restored["last_played_at"] as Double, 1234)
            XCTAssertEqual(restored["aid"] as Int, 2); XCTAssertEqual(restored["sid"] as Int, 3)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM playback_state WHERE media_file_id IN (?, ?)", arguments: [ignored.id, hidden.id]), 0)
        }
        try FileManager.default.moveItem(at: parked, to: folder.appendingPathComponent(missing.relativePath))
        _ = try await store.scan()
        let restored = try await store.indexedVideos().filter { $0.showID == showID }
        XCTAssertEqual(restored.count, 2)
        XCTAssertTrue(restored.allSatisfy(\.isWatched))
        XCTAssertEqual(LibraryPosterEntry.grouped(restored).first?.portraitStatus, .watched)
        // An offline registered episode must be counted and reset too.
        try await pool.write { db in
            try db.execute(sql: "UPDATE media_file SET state = 'offline' WHERE id = ?", arguments: [missing.id])
        }
        let offline = try await store.indexedVideos().filter { $0.showID == showID }
        let allWatched = try XCTUnwrap(LibraryItemActionContext(selection: .show(showID), rows: offline, folders: folders, canPlay: { $0.isOnline }))
        XCTAssertEqual(allWatched.commands.first { $0.action == .toggleWatched }?.title, "Mark All Episodes as Unwatched…")
        let reset = try await store.prepareShowWatched(showID, expected: allWatched.videos, nextWatched: !allWatched.watched)
        XCTAssertFalse(reset.nextWatched); XCTAssertEqual(reset.fileCount, 2); XCTAssertEqual(reset.unavailableCount, 1)
        try await store.setShowWatched(reset)
        let after = try await store.indexedVideos()
        XCTAssertTrue(after.filter { $0.showID == showID }.allSatisfy { !$0.isWatched && $0.resumePosition == 0 })
        XCTAssertFalse(try XCTUnwrap(after.first { $0.showTitle == "Different Show" }).isWatched)
        let exact = try XCTUnwrap(LibraryItemActionContext(selection: .video(first.id, activityID: first.id), rows: after, folders: folders, canPlay: { $0.isOnline }))
        XCTAssertEqual(exact.commands.first { $0.action == .toggleWatched }?.title, "Mark as Watched")
        XCTAssertEqual(exact.videos.map(\.id), [first.id])
    }

    func testConfirmedShowRejectsConcurrentMemberIdentityAndPlaybackChangesAtomically() async throws {
        let (folder, store, pool) = try await fixture(["Example Show S01E01.mkv", "Example Show S01E02.mkv"])
        let initial = try await store.indexedVideos()
        let first = try XCTUnwrap(initial.first { $0.episodeNumber == 1 })
        let second = try XCTUnwrap(initial.first { $0.episodeNumber == 2 })
        let showID = try XCTUnwrap(first.showID)
        func prepare() async throws -> LibraryFolderStore.ShowWatchedPlan {
            let rows = try await store.indexedVideos()
            return try await store.prepareShowWatched(showID, expected: rows, nextWatched: true)
        }
        func reject(_ plan: LibraryFolderStore.ShowWatchedPlan) async throws {
            let before = try await store.indexedVideos(includingMissingFor: .show(showID))
            do { try await store.setShowWatched(plan); XCTFail("Stale confirmation was accepted") }
            catch is LibraryFolderStore.ShowWatchedSelectionChanged {}
            let after = try await store.indexedVideos(includingMissingFor: .show(showID))
            XCTAssertEqual(after.map(\.id), before.map(\.id))
            XCTAssertEqual(after.map(\.isWatched), before.map(\.isWatched))
            XCTAssertEqual(after.map(\.resumePosition), before.map(\.resumePosition))
        }
        let newMember = try await prepare()
        try Data(repeating: 3, count: 1_100_003).write(to: folder.appendingPathComponent("Example Show S01E03.mkv"))
        _ = try await store.scan()
        try await reject(newMember)

        _ = try await store.setUserIgnored(mediaID: second.id, ignored: true)
        let equalCount = try await prepare()
        let current = try await store.indexedVideos()
        let third = try XCTUnwrap(current.first { $0.episodeNumber == 3 })
        _ = try await store.setUserIgnored(mediaID: second.id, ignored: false)
        _ = try await store.setUserIgnored(mediaID: third.id, ignored: true)
        try await reject(equalCount)

        let sameID = try await prepare()
        try await pool.write { db in
            try db.execute(sql: "UPDATE media_file SET fingerprint = ? WHERE id = ?", arguments: [Data(repeating: 9, count: 32), first.id])
        }
        try await reject(sameID)

        let state = try await prepare()
        try await pool.write { db in
            try db.execute(sql: "UPDATE media_file SET state = 'offline' WHERE id = ?", arguments: [second.id])
        }
        try await reject(state)

        let watchState = try await prepare()
        try await store.setWatched([first.id], watched: true)
        try await reject(watchState)

        let title = try await prepare()
        try await pool.write { db in
            try db.execute(sql: "UPDATE show SET title = 'Renamed Show' WHERE id = ?", arguments: [showID])
        }
        try await reject(title)

        let final = try await prepare()
        try await store.setShowWatched(final)
        let after = try await store.indexedVideos()
        XCTAssertTrue(after.filter { $0.showID == showID }.allSatisfy(\.isWatched))
    }

    @MainActor
    func testPortraitAccessibilityUsesSharedWholeShowAndExactFileRouting() async throws {
        let (_, store, _) = try await fixture(["Example Show S01E01.mkv", "Example Show S01E02.mkv", "Movie (2024).mkv"])
        let rows = try await store.indexedVideos()
        let portraits = LibraryPosterEntry.grouped(rows)
        let show = try XCTUnwrap(portraits.first { $0.showTitle != nil })
        let movie = try XCTUnwrap(portraits.first { $0.showTitle == nil })
        var selections: [LibraryItemSelection] = []
        let routing = LibraryItemActionRouting(context: { _ in nil }, perform: { selection, action in
            XCTAssertEqual(action, .toggleWatched)
            selections.append(selection)
        }, focus: { _, _ in })
        XCTAssertTrue(LibraryPortraitCard.routeWatched(show, through: routing))
        XCTAssertTrue(LibraryPortraitCard.routeWatched(movie, through: routing))
        XCTAssertEqual(selections, [LibraryItemSelection(show), LibraryItemSelection(movie)])
        XCTAssertFalse(LibraryPortraitCard.routeWatched(show, through: nil))
    }
}
