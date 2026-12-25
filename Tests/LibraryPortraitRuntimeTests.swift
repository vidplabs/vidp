// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import GRDB
import SwiftUI
import VidpLibrary
import XCTest
@testable import Vidp

final class LibraryPortraitRuntimeTests: XCTestCase {
    private final class ProbeCount: @unchecked Sendable {
        let lock = NSLock()
        private var value = 0
        func record() { lock.lock(); value += 1; lock.unlock() }
        var count: Int { lock.lock(); defer { lock.unlock() }; return value }
    }

    private func synthetic(_ path: URL, seconds: Int, fill: UInt8) throws {
        var data = Data("YUV4MPEG2 W128 H128 F1:1 Ip A1:1 C420jpeg\n".utf8)
        let frame = Data(repeating: fill, count: 128 * 128 * 3 / 2)
        for _ in 0..<seconds { data.append(Data("FRAME\n".utf8)); data.append(frame) }
        try data.write(to: path)
    }

    @MainActor
    func testVisibleNestedPortraitHydratesRuntimeWithoutOpeningDetailAndHiddenShelfDoesNotProbe() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let media = root.appendingPathComponent("QA Media")
        let season = media.appendingPathComponent("QA Show/Season 01")
        try FileManager.default.createDirectory(at: season, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let other = media.appendingPathComponent("Screen Recording 2026-12-25 at 10.15.00.mov")
        let movie = media.appendingPathComponent("QA Movie (2024).mkv")
        let episode = season.appendingPathComponent("QA Show S01E01.mkv")
        try synthetic(other, seconds: 60, fill: 60)
        try synthetic(movie, seconds: 120, fill: 90)
        try synthetic(episode, seconds: 60, fill: 70)
        let store = LibraryFolderStore(databaseURL: root.appendingPathComponent("Library.sqlite"))
        try await store.add(media); _ = try await store.scan()
        let rows = try await store.indexedVideos()
        let otherRow = try XCTUnwrap(rows.first { $0.relativePath == other.lastPathComponent })
        let movieRow = try XCTUnwrap(rows.first { $0.relativePath == movie.lastPathComponent })
        let episodeRow = try XCTUnwrap(rows.first { $0.kind == "episode" })
        XCTAssertEqual(otherRow.kind, "other")
        XCTAssertEqual(movieRow.kind, "movie")
        XCTAssertNil(otherRow.mediaDuration)
        XCTAssertNil(movieRow.mediaDuration)
        let otherEntry = try XCTUnwrap(LibraryPosterEntry.grouped([otherRow]).first)
        let movieEntry = try XCTUnwrap(LibraryPosterEntry.grouped([movieRow]).first)
        let showEntry = try XCTUnwrap(LibraryPosterEntry.grouped([episodeRow]).first)
        XCTAssertNil(LibraryVideoCard.portraitMetadata(video: otherRow, seriesMetadata: nil))
        XCTAssertEqual(LibraryVideoCard.portraitMetadata(video: showEntry.video, seriesMetadata: showEntry.seriesMetadata), "1 Season")
        XCTAssertNil(LibraryPortraitCard.probeKey(for: showEntry, canPlay: true))
        XCTAssertNil(LibraryPortraitCard.probeKey(for: otherEntry, canPlay: false))
        let count = ProbeCount()
        let load: (LibraryFolderStore.IndexedVideo) async -> LibraryTrackDetails? = { video in
            await LibraryTrackMetadataLoader.load(for: video, store: store, inspect: { url in
                count.record(); return LibraryTrackProbe.inspect(url)
            })
        }
        let fixture = ScrollView {
            VStack(spacing: 20) {
                LibraryCardShelf(title: "Visible", heading: .headline) {
                    LibraryPortraitCard(entry: otherEntry, loadTracks: load, markWatched: { _,_ in XCTFail("Must not change watched state") }) { XCTFail("Must not start playback") }
                    LibraryPortraitCard(entry: showEntry, loadTracks: load, markWatched: { _,_ in }) {}
                }
                Color.clear.frame(height: 550)
                LibraryCardShelf(title: "Below viewport", heading: .headline) {
                    LibraryPortraitCard(entry: movieEntry, loadTracks: load, markWatched: { _,_ in }) {}
                }
            }
        }.frame(width: 620, height: 360)
        let host = NSHostingView(rootView: fixture)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: CGSize(width: 620, height: 360)), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host; window.alphaValue = 0; window.orderBack(nil)
        defer { window.close() }
        var hydrated: LibraryTrackDetails?
        for _ in 0..<120 {
            hydrated = try await store.cachedTrackMetadata(for: otherRow)
            if hydrated?.duration != nil { break }
            try await Task.sleep(for: .milliseconds(25)); host.layoutSubtreeIfNeeded()
        }
        let duration = try XCTUnwrap(hydrated?.duration)
        XCTAssertEqual(duration, 60, accuracy: 0.5)
        XCTAssertEqual(LibraryVideoCard.portraitMetadata(video: otherRow, seriesMetadata: nil, probedDuration: duration), "1m")
        // Rendering the existing card label slot with the exact loaded duration
        // must not change the portrait footprint or invent a show runtime.
        let card = LibraryVideoCard(video: otherRow, probedDuration: duration) {}
        let image = try XCTUnwrap(ImageRenderer(content: card).cgImage)
        XCTAssertEqual(image.width, 168); XCTAssertEqual(image.height, 296)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(count.count, 1, "Only the visible exact Other Video should probe")
        let hiddenCache = try await store.cachedTrackMetadata(for: movieRow)
        let seriesCache = try await store.cachedTrackMetadata(for: episodeRow)
        XCTAssertNil(hiddenCache); XCTAssertNil(seriesCache)
        let hydratedRows = try await store.indexedVideos()
        let fresh = try XCTUnwrap(hydratedRows.first { $0.id == otherRow.id })
        XCTAssertNil(fresh.resumePosition); XCTAssertNil(fresh.playbackDuration); XCTAssertNil(fresh.lastPlayedAt)
        XCTAssertNil(LibraryPortraitCard.probeKey(for: LibraryPosterEntry.grouped([fresh])[0], canPlay: true))
        let cached = await load(otherRow)
        XCTAssertEqual(cached?.duration, duration); XCTAssertEqual(count.count, 1)
    }

    @MainActor
    func testVisibleGridPortraitAndVersionCoalescingAndFailedOrStaleProbe() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let media = root.appendingPathComponent("QA Media")
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let movie = media.appendingPathComponent("QA Movie (2024).mkv")
        let second = media.appendingPathComponent("QA Second (2024).mkv")
        let broken = media.appendingPathComponent("QA Broken (2024).mkv")
        try synthetic(movie, seconds: 120, fill: 70)
        try synthetic(second, seconds: 90, fill: 80)
        try Data(repeating: 99, count: 1_100_001).write(to: broken)
        let database = root.appendingPathComponent("Library.sqlite")
        let store = LibraryFolderStore(databaseURL: database)
        try await store.add(media); _ = try await store.scan()
        let rows = try await store.indexedVideos()
        let movieRow = try XCTUnwrap(rows.first { $0.relativePath == movie.lastPathComponent })
        let secondRow = try XCTUnwrap(rows.first { $0.relativePath == second.lastPathComponent })
        let badRow = try XCTUnwrap(rows.first { $0.relativePath == broken.lastPathComponent })
        let entry = try XCTUnwrap(LibraryPosterEntry.grouped([movieRow]).first)
        let originalKey = try XCTUnwrap(LibraryPortraitCard.probeKey(for: entry, canPlay: true))
        let host = NSHostingView(rootView: ScrollView {
            LibraryPortraitCard(entry: entry, loadTracks: { await LibraryTrackMetadataLoader.load(for: $0, store: store) },
                                markWatched: { _,_ in XCTFail("Must not modify playback") }) { XCTFail("Must not play") }
        }.frame(width: 250, height: 330))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 250, height: 330), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host; window.alphaValue = 0; window.orderBack(nil)
        defer { window.close() }
        var hydrated: LibraryTrackDetails?
        for _ in 0..<120 {
            hydrated = try await store.cachedTrackMetadata(for: movieRow)
            if hydrated?.duration != nil { break }
            try await Task.sleep(for: .milliseconds(25)); host.layoutSubtreeIfNeeded()
        }
        let duration = try XCTUnwrap(hydrated?.duration)
        XCTAssertEqual(duration, 120, accuracy: 0.5)
        XCTAssertEqual(LibraryVideoCard.portraitMetadata(video: movieRow, seriesMetadata: nil, probedDuration: duration), "2024 · 2m")

        // A stale resume beyond the actual duration must not invent remaining time
        // or erase a known total runtime from the portrait label.
        let playbackDB = try DatabaseQueue(path: database.path)
        try await playbackDB.write { connection in
            try connection.execute(sql: "INSERT INTO playback_state (media_file_id, position, duration, updated_at) VALUES (?, 130, 120, 1)", arguments: [movieRow.id])
        }
        let stalePositionRows = try await store.indexedVideos()
        let stalePosition = try XCTUnwrap(stalePositionRows.first { $0.id == movieRow.id })
        XCTAssertTrue(LibraryVideoCard.isInProgress(stalePosition))
        XCTAssertNil(LibraryVideoCard.timeLeft(stalePosition))
        XCTAssertEqual(LibraryVideoCard.portraitMetadata(video: stalePosition, seriesMetadata: nil), "2024 · 2m")

        // A simultaneous second card and Get Info share the single exact-version
        // probe, not just the global two-concurrent throttle.
        let count = ProbeCount()
        let inspect: @Sendable (URL) -> LibraryTrackDetails? = { url in
            count.record(); Thread.sleep(forTimeInterval: 0.15)
            return LibraryTrackProbe.inspect(url)
        }
        async let first = LibraryTrackMetadataLoader.load(for: secondRow, store: store, inspect: inspect)
        async let info = LibraryTrackMetadataLoader.load(for: secondRow, store: store, requiresTechnicalDetails: true, inspect: inspect)
        let pair = await (first, info)
        XCTAssertEqual(pair.0?.duration, pair.1?.duration)
        XCTAssertEqual(try XCTUnwrap(pair.0?.duration), 90, accuracy: 0.5)
        XCTAssertEqual(count.count, 1)
        let failed = await LibraryTrackMetadataLoader.load(for: badRow, store: store)
        XCTAssertNil(failed)
        let badCache = try await store.cachedTrackMetadata(for: badRow)
        XCTAssertNil(badCache)
        // Replacement invalidates metadata and the request identity.
        try synthetic(movie, seconds: 121, fill: 72)
        _ = try await store.scan()
        let changedRows = try await store.indexedVideos()
        let replacement = try XCTUnwrap(changedRows.first { $0.relativePath == movie.lastPathComponent })
        XCTAssertNil(replacement.mediaDuration)
        XCTAssertNotEqual(LibraryPortraitCard.probeKey(for: LibraryPosterEntry.grouped([replacement])[0], canPlay: true), originalKey)
        let stale = await LibraryTrackMetadataLoader.load(for: movieRow, store: store, inspect: { _ in XCTFail("Stale identity opened"); return nil })
        XCTAssertNil(stale)
        let db = try DatabaseQueue(path: database.path)
        try await db.write { connection in
            try connection.execute(sql: "UPDATE media_file SET state = 'offline' WHERE id = ?", arguments: [replacement.id])
        }
        let offlineRows = try await store.indexedVideos()
        let offline = try XCTUnwrap(offlineRows.first { $0.id == replacement.id })
        XCTAssertNil(LibraryPortraitCard.probeKey(for: LibraryPosterEntry.grouped([offline])[0], canPlay: true))
        let offlineLoad = await LibraryTrackMetadataLoader.load(for: offline, store: store, inspect: { _ in XCTFail("Offline probe"); return nil })
        XCTAssertNil(offlineLoad)
    }
}
