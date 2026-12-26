// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import XCTest
import VidpLibrary
@testable import Vidp

final class LibraryAutoDeleteReconciliationTests: XCTestCase {
    @MainActor
    func testBurstRequiresOneInFlightAndOneTrailingPassBeforeReturning() async {
        var started = 0
        var completed = 0
        var requested = 0
        var pending: CheckedContinuation<Void, Never>?
        let reconciler = LibraryAutoDeleteReconciliation {
            started += 1
            await withCheckedContinuation { continuation in
                XCTAssertNil(pending, "A second reconciliation must never run concurrently")
                pending = continuation
            }
        }
        func consumePass() {
            let continuation = pending
            pending = nil
            continuation?.resume()
        }
        func request() -> Task<Void, Never> {
            Task { @MainActor in
                requested += 1
                await reconciler.request()
                completed += 1
            }
        }
        let first = request()
        while started < 1 { await Task.yield() }
        let burst = (0..<50).map { _ in request() }
        while requested < 51 { await Task.yield() }
        XCTAssertEqual(started, 1)
        XCTAssertEqual(completed, 0)
        consumePass()
        while started < 2 { await Task.yield() }
        XCTAssertEqual(completed, 0, "The idle scheduler must await the trailing pass")
        // A request during the trailing pass must itself get a fresh pass.
        let idleRequest = request()
        while requested < 52 { await Task.yield() }
        consumePass()
        while started < 3 { await Task.yield() }
        XCTAssertEqual(completed, 0)
        consumePass()
        await first.value
        for request in burst { await request.value }
        await idleRequest.value
        XCTAssertEqual(started, 3)
        XCTAssertEqual(completed, 52)
        let later = request()
        while started < 4 { await Task.yield() }
        consumePass()
        await later.value
        XCTAssertEqual(started, 4, "A later request restarts the completed drain")
        XCTAssertEqual(completed, 53)
    }

    @MainActor
    func testIdleTimerEntryPublishesChangedScheduleAndLeavesStableRevision() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("QA Movies")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let movie = folder.appendingPathComponent("QA Movie (2024).mkv")
        try Data(repeating: 0x47, count: 1_100_000).write(to: movie)
        let db = root.appendingPathComponent("Library.sqlite")
        let store = LibraryFolderStore(databaseURL: db)
        try await store.add(folder)
        _ = try await store.scan()
        try await store.setAutoDeleteMasterEnabled(true)
        let choice = try await store.autoDeleteCandidate(path: movie.path)
        let candidate = try XCTUnwrap(choice)
        try await store.enableAutoDelete(candidate)
        let scanner = LibraryScanActions(store: store)
        let suite = "vidp-idle-poll-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let playback = LibraryPlaybackSession(defaults: defaults, databaseURL: db)
        _ = await withCheckedContinuation { continuation in
            playback.beginPlayback(path: movie.path) { continuation.resume(returning: $0) }
        }
        playback.savePosition(path: movie.path, position: 1030, duration: 1200)
        await withCheckedContinuation { continuation in playback.flush { continuation.resume() } }
        let now = Date()
        let due = try await scanner.pollAutoDelete(now: now)
        XCTAssertFalse(due)
        XCTAssertGreaterThan(scanner.revision, 0)
        let scheduledRevision = scanner.revision
        let entries = try await store.autoDeleteEntries()
        XCTAssertEqual(entries.filter { !$0.isRule }.count, 1)
        let stillEarly = try await scanner.pollAutoDelete(now: now.addingTimeInterval(30))
        XCTAssertFalse(stillEarly)
        XCTAssertEqual(scanner.revision, scheduledRevision)
        let dueLater = try await scanner.pollAutoDelete(now: now.addingTimeInterval(24 * 3600 + 1))
        XCTAssertTrue(dueLater)
        XCTAssertTrue(FileManager.default.fileExists(atPath: movie.path), "Polling never authorizes physical deletion")
    }

    @MainActor
    func testPausedScanDefersWatchedReconciliationUntilQueuedFullScanFinishes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("QA Movies")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let movie = folder.appendingPathComponent("QA Movie (2024).mkv")
        try Data(repeating: 0x47, count: 1_100_000).write(to: movie)
        let db = root.appendingPathComponent("Library.sqlite")
        let store = LibraryFolderStore(databaseURL: db)
        try await store.add(folder)
        _ = try await store.scan()
        try await store.setAutoDeleteMasterEnabled(true)
        let candidate = try await store.autoDeleteCandidate(path: movie.path)
        try await store.enableAutoDelete(XCTUnwrap(candidate))
        let folders = try await store.folders()
        let id = try XCTUnwrap(folders.first?.id)
        let scanner = LibraryScanActions(store: store)
        let suite = "vidp-scanning-reconcile-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let playback = LibraryPlaybackSession(defaults: defaults, databaseURL: db)
        _ = await withCheckedContinuation { continuation in
            playback.beginPlayback(path: movie.path) { continuation.resume(returning: $0) }
        }
        scanner.scan(id)
        scanner.togglePause()
        defer { if scanner.isPaused { scanner.togglePause() } }
        var active = false
        for _ in 0..<100 {
            // Candidate lookup intentionally returns nil while the real store scan is active.
            if try await store.autoDeleteCandidate(path: movie.path) == nil { active = true; break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(active)
        guard active else { return }
        playback.savePosition(path: movie.path, position: 1030, duration: 1200)
        await withCheckedContinuation { continuation in playback.flush { continuation.resume() } }
        await scanner.refreshAutoDeleteEligibility()
        let deferred = try await store.autoDeleteEntries()
        XCTAssertTrue(deferred.allSatisfy(\.isRule), "An active scan defers scheduling")
        scanner.scan()
        scanner.togglePause()
        for _ in 0..<250 {
            if !scanner.isScanning && scanner.revision >= 3 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(scanner.isScanning)
        XCTAssertEqual(scanner.revision, 3, "Two scan completions and one reconciled item change")
        let settled = try await store.autoDeleteEntries()
        XCTAssertEqual(settled.filter { !$0.isRule }.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: movie.path))
    }

}
