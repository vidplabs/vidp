// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import GRDB
import XCTest
@testable import VidpLibrary
@testable import Vidp

final class LibraryExactInfoTests: XCTestCase {
    typealias Video = LibraryFolderStore.IndexedVideo

    private struct Fixture {
        let folder: URL
        let store: LibraryFolderStore
        let pool: DatabasePool
        let folders: [LibraryFolderStore.Folder]
        let videos: [Video]

        func rows(retaining id: Int64? = nil) async throws -> LibraryItemRows {
            LibraryItemRows(try await store.indexedVideos(includingMissingShowMembers: true, retainingInfoVideoID: id))
        }
    }

    private func fixture(_ names: [String]) async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        let folder = root.appendingPathComponent("Videos")
        let trash = root.appendingPathComponent("FakeTrash")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        for (i, name) in names.enumerated() {
            try Data(repeating: UInt8(i + 1), count: 1_100_000 + i).write(to: folder.appendingPathComponent(name))
        }
        // Actual store removal/undo paths, but move only temporary synthetic
        // files into a dedicated fixture directory, never the user's Trash.
        let ops = LibraryDiskOperations(trash: { url in
            let destination = trash.appendingPathComponent(UUID().uuidString + "-" + url.lastPathComponent)
            try LibraryDiskOperations.native.restore(url, destination)
            return destination
        }, delete: LibraryDiskOperations.native.delete, restore: LibraryDiskOperations.native.restore)
        let database = root.appendingPathComponent("library.sqlite")
        let store = LibraryFolderStore(databaseURL: database, volumeUUID: {
            try $0.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
        }, diskOperations: ops)
        try await store.add(folder)
        _ = try await store.scan()
        return .init(folder: folder, store: store, pool: try DatabasePool(path: database.path),
                     folders: try await store.folders(), videos: try await store.indexedVideos())
    }

    @MainActor
    private func context(_ video: Video, in rows: LibraryItemRows, folders: [LibraryFolderStore.Folder],
                         activityID: Int64? = nil) throws -> LibraryItemActionContext {
        let selection = LibraryItemSelection.video(video.id, activityID: activityID)
        return try XCTUnwrap(LibraryItemActionContext(selection: selection, rows: rows.action(for: selection, detail: nil),
                                                      folders: folders, canPlay: { $0.isOnline }))
    }

    @MainActor
    func testExactOpenInfoUpdatesWatchedTrashUndoAndPermanentDeletionWithoutRetargetingLinkedCopy() async throws {
        let f = try await fixture(["Example Movie (2024).mkv", "Example Movie (2024).mp4"])
        let a = try XCTUnwrap(f.videos.first { $0.relativePath.hasSuffix(".mkv") })
        let b = try XCTUnwrap(f.videos.first { $0.relativePath.hasSuffix(".mp4") })
        let item = try XCTUnwrap(a.itemID)
        try await f.pool.write { db in
            try db.execute(sql: "UPDATE media_file SET item_id = ? WHERE id = ?", arguments: [item, b.id])
        }
        let technical = LibraryTrackDetails(audio: ["English"], subtitles: ["French"], duration: 600, width: 1920, height: 1080, videoCodec: "h264")
        let saved = try await f.store.saveTrackMetadata(technical, for: a)
        XCTAssertTrue(saved)
        var rows = try await f.rows()
        let initial = try context(a, in: rows, folders: f.folders)
        let panel = LibraryItemInfoWindow()
        defer { panel.close() }
        var metadata: [String] = [], files: [String] = [], reveals = 0, closes = 0
        panel.configure(snapshot: initial.snapshot(), copyMetadata: { metadata.append($0) }, copyFileInfo: { files.append($0) }, showInFinder: { reveals += 1 })
        panel.onClose = { closes += 1 }
        let info = LibraryOpenItemInfo(context: initial, panel: panel)
        panel.model.tab = .file
        let staleBeforeWatch = try XCTUnwrap(info.probe(for: initial, panel: panel))
        try await f.store.setWatched([a.id], watched: true)
        rows = try await f.rows(retaining: info.retainedVideoID)
        let watched = try XCTUnwrap(info.refresh(panel: panel, rows: rows, folders: f.folders, canPlay: { $0.isOnline }))
        XCTAssertEqual(panel.model.tab, .file)
        XCTAssertEqual(panel.model.snapshot?.metadataCopyText, try context(a, in: rows, folders: f.folders).snapshot().metadataCopyText)
        panel.model.copyMetadata(); panel.model.copyFileInfo()
        XCTAssertTrue(try XCTUnwrap(metadata.last).contains("Playback: Watched"))
        XCTAssertTrue(try XCTUnwrap(files.last).contains("Resolution: 1920 × 1080"))
        XCTAssertFalse(try context(b, in: rows, folders: f.folders).watched)
        let staleTracks = LibraryTrackDetails(audio: ["Stale"], subtitles: [], duration: 5)
        XCTAssertFalse(info.apply(staleTracks, probe: staleBeforeWatch, panel: panel, rows: rows, folders: f.folders, canPlay: { $0.isOnline }))
        XCTAssertEqual(panel.model.snapshot, watched.snapshot())

        let paths = Dictionary(uniqueKeysWithValues: f.folders.map { ($0.id, $0.path) })
        let plan = try await f.store.prepareDiskRemoval(.video(a.id), expected: [try XCTUnwrap(watched.exactVideo)], folderPaths: paths)
        let oldProbe = try XCTUnwrap(info.probe(for: watched, panel: panel))
        let trashed = try await f.store.removeDiskFiles(plan, action: .trash)
        XCTAssertEqual(trashed.succeededCount, 1)
        rows = try await f.rows(retaining: info.retainedVideoID)
        XCTAssertEqual(rows.browse.map(\.id), [b.id])
        XCTAssertEqual(rows.detail(for: nil).map(\.id), [b.id], "Retaining open Info does not expose an extra card")
        XCTAssertNotNil(info.refresh(panel: panel, rows: rows, folders: f.folders, canPlay: { $0.isOnline }))
        XCTAssertEqual(panel.model.snapshot?.status, "Missing")
        XCTAssertFalse(try XCTUnwrap(panel.model.snapshot).canReveal)
        XCTAssertEqual(panel.model.tab, .file)
        panel.model.copyMetadata(); panel.model.copyFileInfo(); panel.model.showInFinder()
        XCTAssertTrue(try XCTUnwrap(metadata.last).contains("Availability: Missing"))
        XCTAssertTrue(try XCTUnwrap(files.last).contains("Resolution: 1920 × 1080"))
        XCTAssertEqual(reveals, 0)
        XCTAssertFalse(info.apply(staleTracks, probe: oldProbe, panel: panel, rows: rows, folders: f.folders, canPlay: { $0.isOnline }))

        let undo = try await f.store.restoreTrashedFiles(trashed.trashReceipts)
        XCTAssertEqual(undo.restoredCount, 1)
        rows = try await f.rows(retaining: info.retainedVideoID)
        let restored = try XCTUnwrap(info.refresh(panel: panel, rows: rows, folders: f.folders, canPlay: { $0.isOnline }))
        XCTAssertEqual(restored.exactVideo?.fileVersion, a.fileVersion)
        XCTAssertEqual(panel.model.snapshot?.status, "Available")
        panel.model.showInFinder()
        XCTAssertEqual(reveals, 1)
        let currentProbe = try XCTUnwrap(info.probe(for: restored, panel: panel))
        XCTAssertTrue(info.apply(technical, probe: currentProbe, panel: panel, rows: rows, folders: f.folders, canPlay: { $0.isOnline }))
        let permanent = try await f.store.prepareDiskRemoval(.video(a.id), expected: [try XCTUnwrap(restored.exactVideo)], folderPaths: paths)
        let deleted = try await f.store.removeDiskFiles(permanent, action: .permanent)
        XCTAssertEqual(deleted.succeededCount, 1)
        rows = try await f.rows(retaining: info.retainedVideoID)
        XCTAssertNil(info.refresh(panel: panel, rows: rows, folders: f.folders, canPlay: { $0.isOnline }))
        XCTAssertNil(panel.model.snapshot)
        XCTAssertEqual(closes, 1)
        let counts = (metadata.count, files.count, reveals)
        panel.model.copyMetadata(); panel.model.copyFileInfo(); panel.model.showInFinder()
        XCTAssertEqual(metadata.count, counts.0); XCTAssertEqual(files.count, counts.1); XCTAssertEqual(reveals, counts.2)
        XCTAssertFalse(info.apply(technical, probe: currentProbe, panel: panel, rows: rows, folders: f.folders, canPlay: { $0.isOnline }))
        XCTAssertEqual(rows.browse.map(\.id), [b.id])
        XCTAssertFalse(try context(b, in: rows, folders: f.folders).watched)

        let linked = try context(b, in: rows, folders: f.folders)
        panel.configure(snapshot: linked.snapshot(), copyMetadata: { metadata.append($0) }, copyFileInfo: { files.append($0) }, showInFinder: { reveals += 1 })
        XCTAssertEqual(panel.model.tab, .details)
        let linkedInfo = LibraryOpenItemInfo(context: linked, panel: panel)
        XCTAssertTrue(linkedInfo.isActive(in: panel))
        XCTAssertFalse(info.apply(technical, probe: currentProbe, panel: panel, rows: rows, folders: f.folders, canPlay: { $0.isOnline }))
        panel.model.copyFileInfo()
        XCTAssertTrue(try XCTUnwrap(files.last).contains(".mp4"))
        XCTAssertFalse(try XCTUnwrap(files.last).contains(".mkv"))
        panel.window?.close() // native close invalidates actions too
        XCTAssertNil(panel.model.snapshot)
        XCTAssertFalse(linkedInfo.isActive(in: panel))
    }

    @MainActor
    func testReplacementAndVisibilityInvalidateOpenExactInfoAndProbeCannotWriteStaleVersion() async throws {
        let f = try await fixture(["Example Show S01E01.mkv", "Other Movie (2024).mkv"])
        let episode = try XCTUnwrap(f.videos.first { $0.kind == "episode" })
        var rows = try await f.rows()
        let first = try context(episode, in: rows, folders: f.folders, activityID: episode.id)
        let panel = LibraryItemInfoWindow()
        defer { panel.close() }
        var copyCount = 0
        panel.configure(snapshot: first.snapshot(), copyMetadata: { _ in copyCount += 1 }, copyFileInfo: { _ in copyCount += 1 }, showInFinder: {})
        let info = LibraryOpenItemInfo(context: first, panel: panel)
        let stale = try XCTUnwrap(info.probe(for: first, panel: panel))
        // Same ID, same path/size/mtime/fingerprint, but a different indexed
        // resource identity. It must not be mistaken for the previous file.
        let racingRead = try await f.store.inspectVideo(episode) { _ in
            // The preflight physical identity was valid, but another index
            // writer replaced the identity during this outstanding read.
            do {
                try f.pool.write { db in
                    try db.execute(sql: "UPDATE media_file SET file_resource_id = ? WHERE id = ?", arguments: [Data("replacement".utf8), episode.id])
                }
                return true
            } catch { return nil }
        }
        XCTAssertNil(racingRead, "Post-inspection identity must also be current")
        rows = try await f.rows(retaining: info.retainedVideoID)
        let new = try XCTUnwrap(rows.browse.first { $0.id == episode.id })
        XCTAssertNotEqual(new.fileVersion, episode.fileVersion)
        let staleTracks = LibraryTrackDetails(audio: ["Stale"], subtitles: [], duration: 20)
        let saved = try await f.store.saveTrackMetadata(staleTracks, for: episode)
        XCTAssertFalse(saved)
        let cached = try await f.store.cachedTrackMetadata(for: episode)
        XCTAssertNil(cached)
        let inspected = try await f.store.inspectVideo(episode) { _ in true }
        XCTAssertNil(inspected)
        XCTAssertNil(info.refresh(panel: panel, rows: rows, folders: f.folders, canPlay: { $0.isOnline }))
        XCTAssertNil(panel.model.snapshot)
        XCTAssertFalse(info.apply(staleTracks, probe: stale, panel: panel, rows: rows, folders: f.folders, canPlay: { $0.isOnline }))
        panel.model.copyMetadata(); panel.model.copyFileInfo()
        XCTAssertEqual(copyCount, 0)
        let next = try context(new, in: rows, folders: f.folders)
        panel.configure(snapshot: next.snapshot(), copyMetadata: { _ in copyCount += 1 }, copyFileInfo: { _ in copyCount += 1 }, showInFinder: {})
        let nextInfo = LibraryOpenItemInfo(context: next, panel: panel)
        let pending = try XCTUnwrap(nextInfo.probe(for: next, panel: panel))
        try await f.store.setWatched([new.id], watched: true)
        rows = try await f.rows(retaining: nextInfo.retainedVideoID)
        XCTAssertNotNil(nextInfo.refresh(panel: panel, rows: rows, folders: f.folders, canPlay: { $0.isOnline }))
        XCTAssertTrue(try XCTUnwrap(panel.model.snapshot).metadataCopyText.contains("Playback: Watched"))
        XCTAssertFalse(nextInfo.apply(staleTracks, probe: pending, panel: panel, rows: rows, folders: f.folders, canPlay: { $0.isOnline }))
        _ = try await f.store.setUserIgnored(mediaID: new.id, ignored: true)
        rows = try await f.rows(retaining: nextInfo.retainedVideoID)
        XCTAssertNil(nextInfo.refresh(panel: panel, rows: rows, folders: f.folders, canPlay: { $0.isOnline }))
        XCTAssertNil(panel.model.snapshot)
        _ = try await f.store.setUserIgnored(mediaID: new.id, ignored: false)
        rows = try await f.rows()
        let unignored = try context(new, in: rows, folders: f.folders)
        panel.configure(snapshot: unignored.snapshot(), copyMetadata: { _ in copyCount += 1 }, copyFileInfo: { _ in copyCount += 1 }, showInFinder: {})
        let last = LibraryOpenItemInfo(context: unignored, panel: panel)
        _ = try await f.store.setLibraryHidden(.video(new.id), hidden: true)
        rows = try await f.rows(retaining: last.retainedVideoID)
        XCTAssertNil(last.refresh(panel: panel, rows: rows, folders: f.folders, canPlay: { $0.isOnline }))
        XCTAssertNil(panel.model.snapshot)
        panel.model.copyFileInfo(); XCTAssertEqual(copyCount, 0)
    }
    @MainActor
    func testFilesystemSamePathReplacementDoesNotAttachToAlreadyOpenInfo() async throws {
        let f = try await fixture(["Example Movie (2024).mkv"])
        let old = try XCTUnwrap(f.videos.first)
        let initial = try context(old, in: try await f.rows(), folders: f.folders)
        let panel = LibraryItemInfoWindow()
        defer { panel.close() }
        panel.configure(snapshot: initial.snapshot(), copyMetadata: { _ in }, copyFileInfo: { _ in }, showInFinder: {})
        let info = LibraryOpenItemInfo(context: initial, panel: panel)
        let stale = try XCTUnwrap(info.probe(for: initial, panel: panel))
        let url = f.folder.appendingPathComponent(old.relativePath)
        // Replace the physical object at the original path, then reconcile.
        // The previous identity may be retained missing during grace but
        // must never silently show the new video's details.
        try FileManager.default.removeItem(at: url)
        try Data(repeating: 42, count: 1_200_000).write(to: url)
        _ = try await f.store.scan()
        let rows = try await f.rows(retaining: info.retainedVideoID)
        let replacement = try XCTUnwrap(rows.browse.first)
        XCTAssertNotEqual(replacement.fileVersion, old.fileVersion)
        let refreshed = info.refresh(panel: panel, rows: rows, folders: f.folders, canPlay: { $0.isOnline })
        if let refreshed {
            XCTAssertEqual(refreshed.exactVideo?.fileVersion, old.fileVersion)
            XCTAssertEqual(panel.model.snapshot?.status, "Missing")
            XCTAssertFalse(try XCTUnwrap(panel.model.snapshot).canReveal)
        } else {
            XCTAssertNil(panel.model.snapshot)
        }
        XCTAssertFalse(info.apply(.init(audio: ["Stale"], subtitles: [], duration: 60), probe: stale,
                                  panel: panel, rows: rows, folders: f.folders, canPlay: { $0.isOnline }))
        let next = try context(replacement, in: rows, folders: f.folders)
        panel.configure(snapshot: next.snapshot(), copyMetadata: { _ in }, copyFileInfo: { _ in }, showInFinder: {})
        let current = LibraryOpenItemInfo(context: next, panel: panel)
        XCTAssertEqual(current.fileVersion, replacement.fileVersion)
        XCTAssertEqual(panel.model.snapshot?.status, "Available")
        XCTAssertFalse(info.apply(nil, probe: stale, panel: panel, rows: rows, folders: f.folders, canPlay: { $0.isOnline }))
    }

}
