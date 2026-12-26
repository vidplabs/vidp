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
        let single = try XCTUnwrap(LibraryPlaybackRequest.make(selectedID: movieRow.id, rows: rows, folders: folders))
        XCTAssertEqual(single.mode, .single)
        XCTAssertEqual(single.orderedPaths, [movie.path])
        XCTAssertEqual(HUDPlaylistSource.paths(from: try XCTUnwrap(single.sources), extensions: ["mkv"]), [movie.path])
        let optIn = try XCTUnwrap(LibraryPlaybackRequest.make(selectedID: movieRow.id, rows: rows, folders: folders,
                                                               automaticFolderPlaylists: true))
        XCTAssertEqual(optIn.mode, .folder)
        XCTAssertNil(optIn.sources)
        let episode = try row(e2Copy)
        XCTAssertEqual(episode.kind, "episode")
        let request = try XCTUnwrap(LibraryPlaybackRequest.make(selectedID: episode.id, rows: rows, folders: folders,
                                                                startOver: true, automaticFolderPlaylists: true))
        XCTAssertEqual(request.mode, .series)
        XCTAssertTrue(request.startOver)
        XCTAssertEqual(request.path, e2Copy.path)
        XCTAssertEqual(request.orderedPaths, [e1.path, e2Copy.path, e3.path])
        let snapshot = HUDQueueSnapshot(paths: request.orderedPaths, currentPath: request.path)
        XCTAssertEqual(snapshot.items.map(\.status), [.earlier, .playing, .upcoming])
        try FileManager.default.removeItem(at: e3)
        let missing = try XCTUnwrap(LibraryPlaybackRequest.make(selectedID: episode.id, rows: rows, folders: folders))
        XCTAssertEqual(missing.orderedPaths, [e1.path, e2Copy.path])
        XCTAssertNil(LibraryPlaybackRequest.make(selectedID: movieRow.id, rows: rows, folders: []))
        // Explicit multi-file Open remains a separate flow.
        let selection = HUDPlaylistSource.resolveSelection([anotherMovie.path, movie.path])
        XCTAssertEqual(HUDPlaylistSource.paths(from: try XCTUnwrap(selection.explicit), extensions: ["mkv"]),
                       [anotherMovie.path, movie.path])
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
