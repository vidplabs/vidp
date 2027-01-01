// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import XCTest
import VidpLibrary
@testable import Vidp

final class LibraryPlaybackRequestTests: XCTestCase {
    @MainActor
    func testLibraryMovieIsSingleAndSeriesUsesIndexedEpisodeOrderAcrossFolders() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let media = root.appendingPathComponent("Videos")
        let movie = media.appendingPathComponent("Example Movie (2024).mkv")
        let anotherMovie = media.appendingPathComponent("Another Movie (2024).mkv")
        let e1 = media.appendingPathComponent("Example Show/Season 01/Example Show S01E01.mkv")
        let e2 = media.appendingPathComponent("Example Show/Season 01/Example Show S01E02.mkv")
        let e2Copy = media.appendingPathComponent("Example Show/Season 01/Example Show S01E02 1080p.mkv")
        let e3 = media.appendingPathComponent("Example Show/Season 02/Example Show S02E01.mkv")
        let unrelated = media.appendingPathComponent("Other Show/Season 01/Other Show S01E01.mkv")
        for (index, file) in [e3, unrelated, movie, e2Copy, e1, anotherMovie, e2].enumerated() {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: UInt8(index), count: 1_100_000 + index).write(to: file)
        }
        let store = LibraryFolderStore(databaseURL: root.appendingPathComponent("Library.sqlite"))
        try await store.add(media)
        _ = try await store.scan()
        let rows = try await store.indexedVideos()
        let folders = try await store.folders()
        func row(_ file: URL) throws -> LibraryFolderStore.IndexedVideo {
            try XCTUnwrap(rows.first { media.appendingPathComponent($0.relativePath).path == file.path })
        }
        let movieRow = try row(movie)
        XCTAssertEqual(movieRow.kind, "movie")
        let singleRequest = await LibraryPlaybackRequest.make(selectedID: movieRow.id, rows: rows, folders: folders)
        let single = try XCTUnwrap(singleRequest)
        XCTAssertEqual(single.mode, .single)
        XCTAssertEqual(single.orderedPaths, [movie.path])
        XCTAssertEqual(HUDPlaylistSource.paths(from: try XCTUnwrap(single.sources), extensions: ["mkv"]), [movie.path])
        let optInRequest = await LibraryPlaybackRequest.make(selectedID: movieRow.id, rows: rows, folders: folders,
                                                               automaticFolderPlaylists: true)
        let optIn = try XCTUnwrap(optInRequest)
        XCTAssertEqual(optIn.mode, .folder)
        XCTAssertNil(optIn.sources)
        let episode = try row(e2Copy)
        XCTAssertEqual(episode.kind, "episode")
        let seriesRequest = await LibraryPlaybackRequest.make(selectedID: episode.id, rows: rows, folders: folders,
                                                                startOver: true, automaticFolderPlaylists: true,
                                                                isRegularFile: { url in
            XCTAssertFalse(Thread.isMainThread, "Each episode's filesystem validation must be off the main thread")
            return (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
        })
        let request = try XCTUnwrap(seriesRequest)
        XCTAssertEqual(request.mode, .series)
        XCTAssertTrue(request.startOver)
        XCTAssertEqual(request.path, e2Copy.path)
        XCTAssertEqual(request.orderedPaths, [e1.path, e2Copy.path, e3.path])
        let snapshot = HUDQueueSnapshot(paths: request.orderedPaths, currentPath: request.path)
        XCTAssertEqual(snapshot.items.map(\.status), [.earlier, .playing, .upcoming])
        try FileManager.default.removeItem(at: e3)
        let missingRequest = await LibraryPlaybackRequest.make(selectedID: episode.id, rows: rows, folders: folders)
        let missing = try XCTUnwrap(missingRequest)
        XCTAssertEqual(missing.orderedPaths, [e1.path, e2Copy.path])
        // A refresh reuses the verified session snapshot without a physical
        // lookup; a vanished candidate is rejected on actual navigation.
        XCTAssertEqual(HUDPlaylistSource.prevalidatedFilePaths(from: try XCTUnwrap(request.sources)),
                       [e1.path, e2Copy.path, e3.path])
        XCTAssertFalse(HUDPlaylistSource.isFile(e3.path))
        let unavailable = await LibraryPlaybackRequest.make(selectedID: movieRow.id, rows: rows, folders: [])
        XCTAssertNil(unavailable)
        // Explicit multi-file Open remains a separate flow.
        let selection = HUDPlaylistSource.resolveSelection([anotherMovie.path, movie.path])
        XCTAssertEqual(HUDPlaylistSource.paths(from: try XCTUnwrap(selection.explicit), extensions: ["mkv"]),
                       [anotherMovie.path, movie.path])
    }

    @MainActor
    func testQueueSidebarShowsSameVerifiedLibraryMetadataAsPlayer() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Videos")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let paths = ["Example Show 2022 S02 E01 1080p.mp4", "Example Show 2022 S02 E02 1080p.mp4"].map { folder.appendingPathComponent($0).path }
        for (i, path) in paths.enumerated() { try Data(repeating: UInt8(i + 1), count: 1_100_000 + i).write(to: URL(fileURLWithPath: path)) }
        let database = root.appendingPathComponent("Library.sqlite")
        let store = LibraryFolderStore(databaseURL: database)
        try await store.add(folder)
        _ = try await store.scan()
        let suite = "vidp-queue-metadata-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let playback = LibraryPlaybackSession(defaults: defaults, databaseURL: database)
        var cancelledCallback = false
        let cancelled = playback.loadQueueMetadata(paths: paths) { _ in cancelledCallback = true }
        cancelled.cancel()
        let metadata: [String: ParsedMedia] = await withCheckedContinuation { continuation in
            playback.loadQueueMetadata(paths: paths) { continuation.resume(returning: $0) }
        }
        XCTAssertFalse(cancelledCallback, "Superseded verification must not publish stale labels")
        XCTAssertEqual(metadata.count, 2)
        let snapshot = HUDQueueSnapshot(paths: paths, currentPath: paths[0], indexedMetadata: metadata)
        XCTAssertEqual(snapshot.items.map(\.metadata), ["2022 · S02E01", "2022 · S02E02"])
        let playing: ParsedMedia? = await withCheckedContinuation { continuation in
            playback.beginPlayback(path: paths[0], metadata: { continuation.resume(returning: $0) }) { _ in }
        }
        XCTAssertEqual(playing, metadata[paths[0]])
        _ = NSApplication.shared
        let sidebar = HUDQueueSidebar()
        sidebar.update(snapshot, currentDuration: nil)
        func descendants(_ view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + descendants($0) } }
        let labels = descendants(sidebar).compactMap { ($0 as? NSTextField)?.stringValue }
        XCTAssertTrue(labels.contains { $0.contains("S02E01") })
        XCTAssertTrue(labels.contains { $0.contains("S02E02") })
    }

    @MainActor
    func testPlaybackRequestGenerationRejectsNewPlaybackAndCompletedDiskActions() throws {
        let gate = LibraryDiskActionGate()
        let first = try XCTUnwrap(gate.beginPlaybackRequest())
        XCTAssertTrue(gate.isCurrentPlaybackRequest(first))
        let newest = try XCTUnwrap(gate.beginPlaybackRequest())
        XCTAssertFalse(gate.isCurrentPlaybackRequest(first))
        XCTAssertTrue(gate.isCurrentPlaybackRequest(newest))
        gate.isActive = true
        XCTAssertFalse(gate.isCurrentPlaybackRequest(newest))
        XCTAssertNil(gate.beginPlaybackRequest())
        gate.isActive = false
        XCTAssertFalse(gate.isCurrentPlaybackRequest(newest), "Completed disk actions must not allow stale queue results")
        let next = try XCTUnwrap(gate.beginPlaybackRequest())
        gate.invalidatePlaybackRequests()
        XCTAssertFalse(gate.isCurrentPlaybackRequest(next), "External playback must supersede a slow Library request")
    }

    @MainActor
    func testSinglePlaybackHidesPlaylistAndCannotOpenItByShortcut() throws {
        _ = NSApplication.shared
        let hud = HUDOverlayView(frame: NSRect(x: 0, y: 0, width: 1000, height: 620))
        let snapshot = HUDQueueSnapshot(paths: ["/fake/A.mkv", "/fake/B.mkv"], currentPath: "/fake/A.mkv")
        var requested = false
        hud.queueSnapshot = { requested = true; return snapshot }
        hud.playlistAvailable = false
        hud.setFileLoaded(true)
        defer { hud.setFileLoaded(false) }
        hud.revealControls()
        hud.layoutSubtreeIfNeeded()
        func descendants(_ view: NSView) -> [NSView] {
            view.subviews.flatMap { [$0] + descendants($0) }
        }
        let queue = try XCTUnwrap(descendants(hud).first { $0.identifier?.rawValue == "HUDDockQueue" })
        XCTAssertTrue(queue.isHiddenOrHasHiddenAncestor)
        hud.toggleQueueSidebar()
        XCTAssertFalse(requested)
        XCTAssertFalse(hud.isQueueOpen)
        hud.playlistAvailable = true
        hud.layoutSubtreeIfNeeded()
        XCTAssertFalse(queue.isHiddenOrHasHiddenAncestor)
        hud.toggleQueueSidebar()
        XCTAssertTrue(requested)
        XCTAssertTrue(hud.isQueueOpen)
    }
}
