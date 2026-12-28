// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import GRDB
import XCTest
import VidpLibrary
@testable import Vidp

final class LibraryShowInfoTests: XCTestCase {
    @MainActor
    func testCompleteShowMetadataCopyAndOpenInfoRefreshNeverExposeMissingBrowseCards() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("Videos")
        let showFolder = folder.appendingPathComponent("Example Show")
        let s1 = showFolder.appendingPathComponent("Season 01")
        let s2 = showFolder.appendingPathComponent("Season 02")
        try FileManager.default.createDirectory(at: s1, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: s2, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let present = s1.appendingPathComponent("Example Show S01E01.mkv")
        let version = s1.appendingPathComponent("Example Show S01E01.mp4")
        let missing = s2.appendingPathComponent("Example Show S02E02.mkv")
        let hidden = s2.appendingPathComponent("Example Show S02E03.mkv")
        let ignored = s2.appendingPathComponent("Example Show S02E04.mkv")
        let retired = s2.appendingPathComponent("Example Show S02E05.mkv")
        let missingMovie = folder.appendingPathComponent("Different Movie (2024).mkv")
        let files = [present, version, missing, hidden, ignored, retired, missingMovie]
        for (i, file) in files.enumerated() {
            try Data(repeating: UInt8(i + 1), count: 1_100_000 + i).write(to: file)
        }
        let database = root.appendingPathComponent("library.sqlite")
        let store = LibraryFolderStore(databaseURL: database)
        try await store.add(folder)
        _ = try await store.scan()
        let original = try await store.indexedVideos()
        func video(_ file: URL) throws -> LibraryFolderStore.IndexedVideo {
            try XCTUnwrap(original.first { $0.relativePath == String(file.path.dropFirst(folder.path.count + 1)) })
        }
        let a = try video(present), b = try video(version), c = try video(missing)
        let h = try video(hidden), i = try video(ignored), r = try video(retired), m = try video(missingMovie)
        let showID = try XCTUnwrap(a.showID)
        let item = try XCTUnwrap(a.itemID)
        let pool = try DatabasePool(path: database.path)
        try await pool.write { db in
            // A proven shared metadata item's versions are distinct files,
            // not two logical episodes inferred by filename.
            try db.execute(sql: "UPDATE media_file SET item_id = ? WHERE id = ?", arguments: [item, b.id])
            try db.execute(sql: "UPDATE media_file SET state = 'ignored' WHERE id = ?", arguments: [r.id])
        }
        _ = try await store.setLibraryHidden(.video(h.id), hidden: true)
        _ = try await store.setUserIgnored(mediaID: i.id, ignored: true)
        try await store.setWatched([a.id], watched: true)
        let parked = root.appendingPathComponent("parked")
        let parkedMovie = root.appendingPathComponent("parkedMovie")
        try FileManager.default.moveItem(at: missing, to: parked)
        try FileManager.default.moveItem(at: missingMovie, to: parkedMovie)
        // Model a still-unconfirmed absence (e.g. an incomplete scan).
        // A complete successful rescan now permanently purges these missing rows.
        try await pool.write { db in
            try db.execute(sql: "UPDATE media_file SET state = 'missing', missing_since = 1 WHERE id IN (?, ?)", arguments: [c.id, m.id])
            try db.execute(sql: "UPDATE media_file SET state = 'ignored' WHERE id = ?", arguments: [r.id])
        }

        let folders = try await store.folders()
        let selection = LibraryItemSelection.show(showID)
        func projection(scope: LibraryFolderStore.DetailScope? = nil) async throws -> LibraryItemRows {
            LibraryItemRows(try await store.indexedVideos(includingMissingFor: scope, includingMissingShowMembers: true))
        }
        func context(_ rows: LibraryItemRows, detail: LibraryDetailDestination? = nil) throws -> LibraryItemActionContext {
            try XCTUnwrap(LibraryItemActionContext(selection: selection, rows: rows.action(for: selection, detail: detail),
                                                   folders: folders, canPlay: { $0.isOnline && !$0.isMissing }))
        }
        var rows = try await projection()
        XCTAssertEqual(Set(rows.browse.map(\.id)), Set([a.id, b.id]))
        XCTAssertEqual(Set(rows.members.map(\.id)), Set([a.id, b.id, c.id]))
        XCTAssertEqual(Set(rows.detail(for: nil).map(\.id)), Set([a.id, b.id]))
        XCTAssertEqual(Set(rows.detail(for: .series(showID)).map(\.id)), Set([a.id, b.id, c.id]))
        let exact = try XCTUnwrap(LibraryItemActionContext(selection: .video(a.id, activityID: a.id), rows: rows.action(for: .video(a.id), detail: nil), folders: folders, canPlay: { $0.isOnline }))
        XCTAssertEqual(exact.videos.map(\.id), [a.id]); XCTAssertTrue(exact.watched)
        let missingMovieRows = try await projection(scope: .video(m.id))
        XCTAssertEqual(Set(missingMovieRows.detail(for: .video(m.id)).map(\.id)), Set([a.id, b.id, m.id]))
        XCTAssertEqual(Set(missingMovieRows.action(for: selection, detail: .video(m.id)).map(\.id)), Set([a.id, b.id, c.id]))
        XCTAssertEqual(LibraryPosterEntry.grouped(rows.browse, allVideos: rows.members).count, 1)
        XCTAssertEqual(LibraryPosterEntry.grouped([a], allVideos: rows.members).first?.seriesMetadata, ["2 Seasons"])
        let recent = LibraryRecentWindow(now: Date()).flattenedEntries(from: rows.browse, allVideos: rows.members)
        XCTAssertEqual(recent.count, 1)
        XCTAssertEqual(recent.first?.seriesMetadata, ["2 Seasons"])
        let show = try context(rows)
        XCTAssertEqual(show.snapshot(), try context(rows, detail: .series(showID)).snapshot())
        let snapshot = show.snapshot()
        XCTAssertEqual(snapshot.detailRows.first { $0.label == "Seasons" }?.value, "2")
        XCTAssertEqual(snapshot.detailRows.first { $0.label == "Episodes" }?.value, "2")
        XCTAssertEqual(snapshot.fileRows.first { $0.label == "Files" }?.value, "3")
        XCTAssertEqual(snapshot.detailRows.first { $0.label == "Playback" }?.value, "1 of 3 files watched")
        XCTAssertEqual(snapshot.detailRows.first { $0.label == "Availability" }?.value, "Partially Available")
        XCTAssertEqual(snapshot.availabilityReason, "Some episodes are unavailable.")
        XCTAssertEqual(show.commonFolderURL?.standardizedFileURL.path, showFolder.standardizedFileURL.path)
        XCTAssertTrue(snapshot.canReveal)
        let witness = try XCTUnwrap(show.revealWitness)
        XCTAssertTrue([a.id, b.id].contains(witness.id))
        let witnessURL = try await store.inspectVideo(witness, inspect: { $0 })
        XCTAssertTrue(try XCTUnwrap(witnessURL).path.hasPrefix(showFolder.path + "/"))
        XCTAssertTrue(snapshot.metadataCopyText.contains("Episodes: 2"))
        XCTAssertTrue(snapshot.metadataCopyText.contains("Availability: Partially Available"))
        XCTAssertTrue(snapshot.metadataCopyText.contains("Playback: 1 of 3 files watched"))
        XCTAssertTrue(snapshot.fileCopyText.contains("Files: 3"))
        XCTAssertEqual(snapshot.metadataCopyText, snapshot.detailRows.map { "\($0.label): \($0.value)" }.joined(separator: "\n"))
        XCTAssertEqual(snapshot.fileCopyText, snapshot.fileRows.map { "\($0.label): \($0.value)" }.joined(separator: "\n"))

        // Exercise the actual native utility model update without ordering
        // any window on screen or mutating the system pasteboard.
        let panel = LibraryItemInfoWindow()
        defer { panel.close() }
        var copiedMetadata: String?, copiedFiles: String?
        panel.configure(snapshot: snapshot, copyMetadata: { copiedMetadata = $0 }, copyFileInfo: { copiedFiles = $0 }, showInFinder: {})
        let info = LibraryOpenItemInfo(context: show, panel: panel)
        panel.model.tab = .file
        panel.model.copyMetadata(); panel.model.copyFileInfo()
        XCTAssertEqual(copiedMetadata, snapshot.metadataCopyText)
        XCTAssertEqual(copiedFiles, snapshot.fileCopyText)

        try FileManager.default.moveItem(at: parked, to: missing)
        _ = try await store.scan()
        try await pool.write { db in
            try db.execute(sql: "UPDATE media_file SET state = 'ignored' WHERE id = ?", arguments: [r.id])
        }
        rows = try await projection()
        XCTAssertEqual(Set(rows.browse.map(\.id)), Set([a.id, b.id, c.id]))
        XCTAssertNotNil(info.refresh(panel: panel, rows: rows, folders: folders, canPlay: { $0.isOnline }))
        XCTAssertEqual(panel.model.tab, .file, "Open File tab is retained while metadata refreshes")
        XCTAssertEqual(panel.model.snapshot?.detailRows.first { $0.label == "Availability" }?.value, "Available")
        XCTAssertEqual(panel.model.snapshot?.metadataCopyText, try context(rows).snapshot().metadataCopyText)
        panel.model.copyMetadata(); panel.model.copyFileInfo()
        XCTAssertTrue(try XCTUnwrap(copiedMetadata).contains("Availability: Available"))
        XCTAssertEqual(copiedFiles, try context(rows).snapshot().fileCopyText)

        // Known offline/missing rows retain facts but neither reveal nor
        // create additional ordinary-card targets.
        try await pool.write { db in
            try db.execute(sql: "UPDATE media_file SET state = 'missing' WHERE id IN (?, ?, ?)", arguments: [a.id, b.id, c.id])
        }
        rows = try await projection()
        XCTAssertTrue(rows.browse.isEmpty)
        XCTAssertNotNil(info.refresh(panel: panel, rows: rows, folders: folders, canPlay: { $0.isOnline }))
        XCTAssertEqual(panel.model.snapshot?.status, "Missing")
        XCTAssertFalse(try XCTUnwrap(panel.model.snapshot).canReveal)
        XCTAssertNil(try context(rows).revealWitness)
        XCTAssertEqual(panel.model.snapshot?.fileRows.first { $0.label == "Files" }?.value, "3")
        XCTAssertEqual(panel.model.snapshot?.fileRows.first { $0.label == "Location" }?.value, snapshot.fileRows.first { $0.label == "Location" }?.value)
        _ = try await store.setLibraryHidden(.show(showID), hidden: true)
        rows = try await projection()
        XCTAssertNil(info.refresh(panel: panel, rows: rows, folders: folders, canPlay: { $0.isOnline }))
        XCTAssertNil(panel.model.snapshot)
    }
}
