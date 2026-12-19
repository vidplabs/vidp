// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

@testable import Vidp
import XCTest

final class PlaybackResumeGateTests: XCTestCase {
    func testLateBookmarkCannotBeOverwrittenByIncidentalPlayback() {
        var gate = PlaybackResumeGate()
        XCTAssertFalse(gate.canCheckpoint)
        XCTAssertFalse(gate.resolveLookup(succeeded: true, hasBookmark: true, beforeDeadline: false, scrubbing: false))
        XCTAssertFalse(gate.canCheckpoint)
        gate.startUserSeek()
        XCTAssertFalse(gate.canCheckpoint)
        gate.completeSeek()
        XCTAssertTrue(gate.canCheckpoint)
    }

    func testCompletedUserSeekCanCheckpointBeforeLookupAndPreventsLaterRestore() {
        var gate = PlaybackResumeGate()
        gate.startUserSeek()
        gate.completeSeek()
        XCTAssertTrue(gate.canCheckpoint)
        XCTAssertFalse(gate.resolveLookup(succeeded: true, hasBookmark: true, beforeDeadline: true, scrubbing: false))
        XCTAssertTrue(gate.canCheckpoint)
    }

    func testTimelyResumeProtectsBookmarkUntilSeekSettles() {
        var gate = PlaybackResumeGate()
        XCTAssertTrue(gate.resolveLookup(succeeded: true, hasBookmark: true, beforeDeadline: true, scrubbing: false))
        XCTAssertFalse(gate.canCheckpoint)
        gate.completeSeek()
        XCTAssertTrue(gate.canCheckpoint)
    }

    func testFailedReadIsNotEquivalentToAnEmptyResult() {
        var failed = PlaybackResumeGate()
        XCTAssertFalse(failed.resolveLookup(succeeded: false, hasBookmark: false, beforeDeadline: false, scrubbing: false))
        XCTAssertFalse(failed.canCheckpoint)
        var empty = PlaybackResumeGate()
        XCTAssertFalse(empty.resolveLookup(succeeded: true, hasBookmark: false, beforeDeadline: false, scrubbing: false))
        XCTAssertTrue(empty.canCheckpoint)
    }

    func testActiveScrubSuppressesResumeAndProtectsUntilSeekCompletes() {
        var gate = PlaybackResumeGate()
        XCTAssertFalse(gate.resolveLookup(succeeded: true, hasBookmark: true, beforeDeadline: true, scrubbing: true))
        XCTAssertFalse(gate.canCheckpoint)
        gate.startUserSeek()
        gate.completeSeek()
        XCTAssertTrue(gate.canCheckpoint)
    }
}
