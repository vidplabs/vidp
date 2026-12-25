// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

@testable import Vidp
import XCTest

final class PlaybackResumeGateTests: XCTestCase {
    func testStartOverBypassesTimelyBookmarkAndAllowsOrdinaryCheckpoints() {
        var gate = PlaybackResumeGate(startOver: true)
        XCTAssertFalse(gate.canCheckpoint, "No bookmark mutation before an actual load lookup")
        XCTAssertFalse(gate.resolveLookup(succeeded: true, hasBookmark: true, beforeDeadline: true, scrubbing: false))
        XCTAssertTrue(gate.canCheckpoint, "Actual playback may checkpoint normally once the record is bound")
    }

    func testStartOverAlsoBypassesLateBookmarkAndDoesNotFailClosedUntilSeek() {
        var gate = PlaybackResumeGate(startOver: true)
        XCTAssertFalse(gate.resolveLookup(succeeded: true, hasBookmark: true, beforeDeadline: false, scrubbing: false))
        XCTAssertTrue(gate.canCheckpoint, "The explicit start intent does not depend on the automatic-resume deadline")
    }

    func testStartOverDoesNotTreatFailedLookupAsPermissionToOverwrite() {
        var gate = PlaybackResumeGate(startOver: true)
        XCTAssertFalse(gate.resolveLookup(succeeded: false, hasBookmark: true, beforeDeadline: true, scrubbing: false))
        XCTAssertFalse(gate.canCheckpoint)
        gate.startUserSeek()
        gate.completeSeek()
        XCTAssertTrue(gate.canCheckpoint)
    }

    func testStartOverIsOneShotAndFreshLoadResumesNormally() {
        var gate = PlaybackResumeGate(startOver: true)
        XCTAssertFalse(gate.resolveLookup(succeeded: true, hasBookmark: true, beforeDeadline: true, scrubbing: false))
        gate = PlaybackResumeGate()
        XCTAssertTrue(gate.resolveLookup(succeeded: true, hasBookmark: true, beforeDeadline: true, scrubbing: false))
        XCTAssertFalse(gate.canCheckpoint)
        gate.completeSeek()
        XCTAssertTrue(gate.canCheckpoint)
    }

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
