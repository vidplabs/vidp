// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import XCTest
import VidpLibrary
@testable import Vidp

final class LibraryAutoDeletePlaybackTests: XCTestCase {
    @MainActor
    func testAutomaticDiskGateNeverStartsDuringPlaybackAndSerializesIdleMutation() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vidp-auto-delete-gate-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let scanner = LibraryScanActions(store: LibraryFolderStore(databaseURL: root.appendingPathComponent("Library.sqlite")))
        let shell = LibraryWindowShellView(playerContainer: NSView(), scanner: scanner, startLocation: .library, openFiles: { _ in })
        shell.setPlaybackActive(true)
        XCTAssertFalse(shell.beginAutomaticDiskAction()); XCTAssertFalse(shell.isDiskActionActive)
        shell.setPlaybackActive(false)
        XCTAssertTrue(shell.beginAutomaticDiskAction()); XCTAssertTrue(shell.isDiskActionActive)
        XCTAssertFalse(shell.beginAutomaticDiskAction())
        shell.endAutomaticDiskAction(); XCTAssertFalse(shell.isDiskActionActive)
    }

    @MainActor
    func testCommittedCanonicalCheckpointDuringCreditsSchedulesAndEarlyCheckpointCancels() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vidp-auto-delete-checkpoint-" + UUID().uuidString)
        let folder = root.appendingPathComponent("QA Movies")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = folder.appendingPathComponent("QA Movie (2024).mkv")
        try Data(repeating: 0x42, count: 1_100_000).write(to: file)
        let database = root.appendingPathComponent("Library.sqlite")
        let store = LibraryFolderStore(databaseURL: database)
        try await store.add(folder)
        _ = try await store.scan()
        try await store.setAutoDeleteMasterEnabled(true)
        let candidate = try await store.autoDeleteCandidate(path: file.path)
        try await store.enableAutoDelete(XCTUnwrap(candidate))
        let scanner = LibraryScanActions(store: store)
        let suite = "vidp-auto-delete-checkpoint-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let playback = LibraryPlaybackSession(defaults: defaults, databaseURL: database)
        _ = await withCheckedContinuation { continuation in
            playback.beginPlayback(path: file.path) { continuation.resume(returning: $0) }
        }

        func checkpoint(_ position: Double, expectChange: Bool) async {
            let notification = AutoDeleteCheckpointNotification()
            playback.savePosition(path: file.path, position: position, duration: 1200) { notification.record() }
            await withCheckedContinuation { continuation in playback.flush { continuation.resume() } }
            XCTAssertEqual(notification.count, expectChange ? 1 : 0)
            if notification.count > 0 { await scanner.refreshAutoDeleteEligibility(afterCheckpoint: true) }
        }
        await checkpoint(100, expectChange: false)
        let early = try await store.indexedVideos()
        XCTAssertFalse(try XCTUnwrap(early.first).isWatched)
        let before = try await store.autoDeleteEntries()
        XCTAssertEqual(before.count, 1, "Unwatched opt-in has no pending deletion")

        // 170 seconds remain and only ~86% is played. The existing watched
        // rule marks it watched; Auto-delete must not add EOF/90% coverage.
        await checkpoint(1030, expectChange: true)
        let credits = try await store.indexedVideos()
        XCTAssertTrue(try XCTUnwrap(credits.first).isWatched)
        let pending = try await store.autoDeleteEntries()
        XCTAssertEqual(pending.filter { !$0.isRule }.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        let scheduledRevision = scanner.revision
        XCTAssertGreaterThan(scheduledRevision, 0)
        await checkpoint(1040, expectChange: false)
        XCTAssertEqual(scanner.revision, scheduledRevision)

        let control = LibraryScanControl(); control.setPaused(true)
        let scan = Task { try await store.scan(control: control) }
        defer { control.setPaused(false); scan.cancel() }
        let afterDeadline = Date().addingTimeInterval(48 * 3600)
        var active = false
        for _ in 0..<100 {
            if try await store.hasDueAutoDelete(now: afterDeadline, reconcile: false) == false { active = true; break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(active)
        await checkpoint(250, expectChange: true)
        let replay = try await store.indexedVideos()
        XCTAssertFalse(try XCTUnwrap(replay.first).isWatched)
        let canceled = try await store.autoDeleteEntries()
        XCTAssertTrue(canceled.allSatisfy(\.isRule))
        XCTAssertGreaterThan(scanner.revision, scheduledRevision, "Publish atomically canceled requests during a paused scan")
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        control.setPaused(false); _ = try await scan.value
    }

}


private final class AutoDeleteCheckpointNotification: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.lock(); defer { lock.unlock() }; return value }
    func record() { lock.lock(); defer { lock.unlock() }; value += 1 }
}
