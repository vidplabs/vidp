// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import GRDB
import XCTest
@testable import VidpLibrary

final class LibraryPlayerMetadataTests: XCTestCase {
    private func fixture(_ names: [String]) async throws -> (URL, URL, LibraryFolderStore, DatabasePool, [URL]) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        let folder = root.appendingPathComponent("Videos")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let files = names.map { folder.appendingPathComponent($0) }
        for (index, file) in files.enumerated() {
            try Data(repeating: UInt8(index + 1), count: 1_100_000 + index).write(to: file)
        }
        let db = root.appendingPathComponent("Library.sqlite")
        let store = LibraryFolderStore(databaseURL: db)
        try await store.add(folder)
        _ = try await store.scan()
        return (root, db, store, try LibraryDatabase(url: db, migrator: LibrarySchema.migrator).pool, files)
    }

    func testIndexedMovieEpisodeAndOtherUseSavedMetadata() async throws {
        let (_, _, store, pool, files) = try await fixture([
            "Original Film (2024).mkv", "Original Show S02E03 - An Episode.mkv", "Personal Video (2023).mkv"
        ])
        let rows = try await store.indexedVideos()
        let movie = try XCTUnwrap(rows.first { $0.relativePath == files[0].lastPathComponent })
        let episode = try XCTUnwrap(rows.first { $0.relativePath == files[1].lastPathComponent })
        let other = try XCTUnwrap(rows.first { $0.relativePath == files[2].lastPathComponent })
        _ = try await store.markNotMovieOrShow(.video(other.id))
        try await pool.write { db in
            try db.execute(sql: "UPDATE item SET title = 'Saved Film', year = 2020 WHERE id = ?", arguments: [movie.itemID])
            try db.execute(sql: "UPDATE item SET title = 'Saved Episode', year = 2021 WHERE id = ?", arguments: [episode.itemID])
            try db.execute(sql: "UPDATE show SET title = 'Saved Series', year = 2019 WHERE id = ?", arguments: [episode.showID])
            try db.execute(sql: "UPDATE item SET title = 'Saved Local Clip' WHERE id = (SELECT item_id FROM media_file WHERE id = ?)", arguments: [other.id])
        }
        let playback = LibraryPlaybackStore(pool: pool)
        func read(_ file: URL) throws -> ParsedMedia {
            let (binding, _) = try playback.bindPlayback(for: file.path, captureMetadataIdentity: true)
            return try XCTUnwrap(playback.playerMetadata(for: binding))
        }
        let film = try read(files[0])
        XCTAssertEqual(film.title, "Saved Film")
        XCTAssertEqual(film.year, 2020)
        XCTAssertNil(film.season)
        XCTAssertNil(film.episodeTitle)
        let show = try read(files[1])
        XCTAssertEqual(show.title, "Saved Series")
        XCTAssertEqual(show.year, 2019)
        XCTAssertEqual(show.season, 2)
        XCTAssertEqual(show.episode, 3)
        XCTAssertEqual(show.episodeTitle, "Saved Episode")
        let clip = try read(files[2])
        XCTAssertEqual(clip.title, "Saved Local Clip")
        XCTAssertNil(clip.year)
        XCTAssertNil(clip.episode)
        try await pool.write { db in
            try db.execute(sql: "UPDATE item SET title = 'Saved Series' WHERE id = ?", arguments: [episode.itemID])
        }
        XCTAssertNil(try read(files[1]).episodeTitle, "Do not invent an episode name or repeat the series title")
    }

    func testQueueUsesExactlyTheIndexedPlayerMetadataWithoutBindingOrPlaybackWrites() async throws {
        let (root, _, store, pool, files) = try await fixture([
            "Example Show 2022 S02 E01 1080p.mp4", "Example Show 2022 S02 E02 1080p.mp4"
        ])
        let rows = try await store.indexedVideos()
        let first = try XCTUnwrap(rows.first { $0.relativePath == files[0].lastPathComponent })
        let second = try XCTUnwrap(rows.first { $0.relativePath == files[1].lastPathComponent })
        XCTAssertEqual(first.episodeNumber, 1)
        XCTAssertEqual(second.episodeNumber, 2)
        try await pool.write { db in
            try db.execute(sql: "UPDATE show SET title = 'Saved Show' WHERE id = ?", arguments: [first.showID])
            try db.execute(sql: "UPDATE item SET title = 'Saved Show' WHERE id = ?", arguments: [first.itemID])
            try db.execute(sql: "UPDATE item SET title = 'Second Episode' WHERE id = ?", arguments: [second.itemID])
        }
        let playback = LibraryPlaybackStore(pool: pool)
        let outside = root.appendingPathComponent("Standalone S02E03.mp4")
        try Data(repeating: 8, count: 1_100_003).write(to: outside)
        let queue = try playback.queueMetadata(for: files.map(\.path) + [outside.path])
        XCTAssertEqual(queue.count, 2)
        XCTAssertEqual(queue[files[0].path]?.title, "Saved Show")
        XCTAssertEqual(queue[files[0].path]?.metaLine, "2022 · S02E01")
        XCTAssertEqual(queue[files[1].path]?.episodeTitle, "Second Episode")
        XCTAssertNil(queue[outside.path])
        try await pool.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM media_playback_binding"), 0)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM playback_state"), 0)
        }
        for file in files {
            let (binding, _) = try playback.bindPlayback(for: file.path, captureMetadataIdentity: true)
            XCTAssertEqual(queue[file.path], try playback.playerMetadata(for: binding))
        }
        _ = try await store.setUserIgnored(mediaID: second.id, ignored: true)
        XCTAssertNil(try playback.queueMetadata(for: [files[1].path])[files[1].path])
        let bytes = try Data(contentsOf: files[0])
        try bytes.write(to: files[0], options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(600)], ofItemAtPath: files[0].path)
        XCTAssertNil(try playback.queueMetadata(for: [files[0].path])[files[0].path])
    }

    func testQueueSkipsFingerprintingUnindexedPaths() async throws {
        let (root, _, _, pool, files) = try await fixture(["Indexed Show S02E01.mp4"])
        let unindexed = (1...1000).map { root.appendingPathComponent("Unregistered/Video \($0).mp4").path }
        var observed: [String] = []
        let playback = LibraryPlaybackStore(pool: pool)
        let queue = try playback.queueMetadata(for: unindexed + files.map(\.path), observe: { path in
            observed.append(path)
            return LibraryScanWalk.stablePlaybackObservation(at: path)
        })
        XCTAssertEqual(observed, files.map(\.path))
        XCTAssertEqual(queue.count, 1)
    }

    func testCancelledQueueStopsAfterCurrentObservationAndDiscardsPartialResults() async throws {
        let (_, _, _, pool, files) = try await fixture([
            "Example Show S02E01.mp4", "Example Show S02E02.mp4", "Example Show S02E03.mp4"
        ])
        let playback = LibraryPlaybackStore(pool: pool)
        let request = LibraryPlaybackSession.MetadataRequest()
        var observed: [String] = []
        let queue = try playback.queueMetadata(for: files.map(\.path), observe: { path in
            observed.append(path)
            let observation = LibraryScanWalk.stablePlaybackObservation(at: path)
            request.cancel()
            return observation
        }, isCancelled: { request.isCancelled })
        XCTAssertEqual(observed, [files[0].path])
        XCTAssertTrue(queue.isEmpty)
        XCTAssertTrue(try playback.queueMetadata(for: files.map(\.path), observe: { _ in
            XCTFail("Already cancelled requests must not read files")
            return nil
        }, isCancelled: { request.isCancelled }).isEmpty)
    }

    func testUnmatchedExcludedAndReplacedFileKeepsFilenameFallback() async throws {
        let (root, _, store, pool, files) = try await fixture(["Original Film (2024).mkv"])
        let indexed = try await store.indexedVideos()
        let movie = try XCTUnwrap(indexed.first)
        try await pool.write { db in
            try db.execute(sql: "UPDATE item SET title = 'Prior Indexed Title' WHERE id = ?", arguments: [movie.itemID])
        }
        let playback = LibraryPlaybackStore(pool: pool)
        func read(_ file: URL) throws -> ParsedMedia? {
            let (binding, _) = try playback.bindPlayback(for: file.path, captureMetadataIdentity: true)
            return try playback.playerMetadata(for: binding)
        }
        XCTAssertEqual(try read(files[0])?.title, "Prior Indexed Title")
        let outside = root.appendingPathComponent("Unmatched Film (2022).mkv")
        try Data(repeating: 7, count: 1_100_002).write(to: outside)
        XCTAssertNil(try read(outside))
        _ = try await store.setLibraryHidden(.video(movie.id), hidden: true)
        XCTAssertNil(try read(files[0]))
        _ = try await store.setLibraryHidden(.video(movie.id), hidden: false)
        _ = try await store.setUserIgnored(mediaID: movie.id, ignored: true)
        XCTAssertNil(try read(files[0]))
        _ = try await store.setUserIgnored(mediaID: movie.id, ignored: false)
        // A same-sampled-content replacement with a new indexed version
        // must not borrow the preceding file's saved Library title.
        let sameBytes = try Data(contentsOf: files[0])
        try sameBytes.write(to: files[0], options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(600)], ofItemAtPath: files[0].path)
        XCTAssertNil(try read(files[0]))
    }
}
