// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import XCTest
@testable import Vidp

final class AutoPiPSpaceTests: XCTestCase {
    func testModalResumeCannotSurviveSystemSleepButFreshModalCanResume() {
        var power = PlaybackPowerState()
        let openedWhilePlaying = power.sleepGeneration
        XCTAssertTrue(power.permitsModalResume(capturedGeneration: openedWhilePlaying))
        power.systemWillSleep()
        XCTAssertFalse(power.permitsModalResume(capturedGeneration: openedWhilePlaying))
        XCTAssertFalse(power.permitsModalResume(capturedGeneration: power.sleepGeneration))
        power.systemDidWake()
        XCTAssertFalse(power.permitsModalResume(capturedGeneration: openedWhilePlaying))
        XCTAssertTrue(power.permitsModalResume(capturedGeneration: power.sleepGeneration))
        // A display event alone is not system sleep.
        let fresh = power.sleepGeneration
        power.displaysDidSleep()
        power.displaysDidWake()
        XCTAssertTrue(power.permitsModalResume(capturedGeneration: fresh))
    }

    func testSleepSuppressesSpaceEventsUntilBothPowerTransitionsHaveEnded() {
        var power = PlaybackPowerState()
        XCTAssertFalse(power.suppressAutomaticPiP)
        power.displaysDidSleep()
        XCTAssertTrue(power.suppressAutomaticPiP)
        power.systemWillSleep()
        XCTAssertTrue(power.systemSleeping)
        power.displaysDidWake()
        XCTAssertTrue(power.suppressAutomaticPiP)
        power.systemDidWake()
        XCTAssertFalse(power.suppressAutomaticPiP)

        power.systemWillSleep()
        power.displaysDidSleep()
        power.systemDidWake()
        XCTAssertTrue(power.suppressAutomaticPiP)
        power.displaysDidWake()
        XCTAssertFalse(power.suppressAutomaticPiP)
    }

    func testSleepRebasesOcclusionAndResumingAllowsRealNextSpaceDeparture() {
        var power = PlaybackPowerState()
        var spaces = AutoPiPSpace(wasOnSpace: true)
        // The existing early PiP callback may race the sleep notification.
        XCTAssertTrue(spaces.observeVisibility(isVisible: false, canPrepare: !power.suppressAutomaticPiP))
        power.systemWillSleep()
        // AppDelegate dismisses automatic PiP, cancels timers and drops the
        // provisional departure while the system sleeps.
        spaces = AutoPiPSpace()
        XCTAssertFalse(spaces.observeVisibility(isVisible: false, canPrepare: !power.suppressAutomaticPiP))
        XCTAssertEqual(spaces.update(isOnSpace: false, automaticPiPIsOpen: false,
                                     canOpen: !power.suppressAutomaticPiP), .none)
        power.systemDidWake()
        spaces = AutoPiPSpace(wasOnSpace: true)
        // Wake does not resume playback or open a PiP.
        XCTAssertEqual(spaces.update(isOnSpace: true, isVisible: true, automaticPiPIsOpen: false, canOpen: false), .none)
        // After an explicit resume, a real subsequent swipe still works.
        XCTAssertTrue(spaces.observeVisibility(isVisible: false, canPrepare: !power.suppressAutomaticPiP))
    }

    func testDepartureOpensOnceAndReturnCloses() {
        var space = AutoPiPSpace(wasOnSpace: true)
        XCTAssertEqual(space.update(isOnSpace: false, automaticPiPIsOpen: false, canOpen: true), .open)
        XCTAssertEqual(space.update(isOnSpace: false, automaticPiPIsOpen: true, canOpen: false), .none)
        XCTAssertEqual(space.update(isOnSpace: true, automaticPiPIsOpen: true, canOpen: false), .close)
    }

    func testPlaylistAdvanceWhileAwayKeepsTheCurrentPiPSession() {
        XCTAssertTrue(AutoPiPSpace.keepsPiPOpenForVideoChange(
            advancingPlaylist: true, automaticPiPIsOpen: true, isOnFullscreenSpace: false
        ))
        // Coming back after the advance still returns playback to fullscreen.
        var space = AutoPiPSpace(wasOnSpace: false)
        XCTAssertEqual(space.update(isOnSpace: true, automaticPiPIsOpen: true, canOpen: false), .close)
    }

    func testExplicitOpenOrReturningToFullscreenDoesNotRetainAutoPiP() {
        XCTAssertFalse(AutoPiPSpace.keepsPiPOpenForVideoChange(
            advancingPlaylist: false, automaticPiPIsOpen: true, isOnFullscreenSpace: false
        ))
        XCTAssertFalse(AutoPiPSpace.keepsPiPOpenForVideoChange(
            advancingPlaylist: true, automaticPiPIsOpen: true, isOnFullscreenSpace: true
        ))
        XCTAssertFalse(AutoPiPSpace.keepsPiPOpenForVideoChange(
            advancingPlaylist: true, automaticPiPIsOpen: false, isOnFullscreenSpace: false
        ))
    }

    func testRemainingOnTheSameSpaceDoesNotOpen() {
        var space = AutoPiPSpace(wasOnSpace: true)
        XCTAssertEqual(space.update(isOnSpace: true, automaticPiPIsOpen: false, canOpen: true), .none)
    }

    func testBecomingEligibleWhileAwayDoesNotOpenUntilAnotherDeparture() {
        var space = AutoPiPSpace(wasOnSpace: true)
        XCTAssertEqual(space.update(isOnSpace: false, automaticPiPIsOpen: false, canOpen: false), .none)
        XCTAssertEqual(space.update(isOnSpace: false, automaticPiPIsOpen: false, canOpen: true), .none)
        XCTAssertEqual(space.update(isOnSpace: true, automaticPiPIsOpen: false, canOpen: true), .none)
        XCTAssertEqual(space.update(isOnSpace: false, automaticPiPIsOpen: false, canOpen: true), .open)
    }

    func testDismissalStaysClosedWhileAwayButReopensAfterReturningAndResuming() {
        var space = AutoPiPSpace(wasOnSpace: true)
        XCTAssertEqual(space.update(isOnSpace: false, automaticPiPIsOpen: false, canOpen: true), .open)
        // PiP was closed and the video paused. Switching between other
        // Spaces (even if playback resumes there) is not a fullscreen departure.
        XCTAssertEqual(space.update(isOnSpace: false, automaticPiPIsOpen: false, canOpen: false), .none)
        XCTAssertEqual(space.update(isOnSpace: false, automaticPiPIsOpen: false, canOpen: true), .none)
        XCTAssertEqual(space.update(isOnSpace: true, automaticPiPIsOpen: false, canOpen: false), .none)
        XCTAssertEqual(space.update(isOnSpace: false, automaticPiPIsOpen: false, canOpen: true), .open)
    }

    func testDisabledAutoPiPOrManualPiPIgnoresSwitchesInBothDirections() {
        var space = AutoPiPSpace(wasOnSpace: false)
        for active in [true, false, true, false] {
            XCTAssertEqual(space.update(isOnSpace: active, automaticPiPIsOpen: false, canOpen: false), .none)
        }
    }

    func testPreparedNativePiPStaysOpenAcrossTheDepartureAndClosesOnReturn() {
        var spaces = AutoPiPSpace(wasOnSpace: true)
        XCTAssertTrue(spaces.observeVisibility(isVisible: false, canPrepare: true))
        XCTAssertEqual(spaces.update(isOnSpace: true, automaticPiPIsOpen: true, canOpen: false), .none)
        XCTAssertEqual(spaces.update(isOnSpace: false, automaticPiPIsOpen: true, canOpen: false), .none)
        XCTAssertEqual(spaces.update(isOnSpace: true, automaticPiPIsOpen: true, canOpen: false), .close)
    }

    func testEndingPreparationDoesNotRetryUntilVisibleAgain() {
        var spaces = AutoPiPSpace(wasOnSpace: true)
        XCTAssertTrue(spaces.observeVisibility(isVisible: false, canPrepare: true))
        // Explicit dismissal clears preparation, but keeps the occlusion latch.
        spaces.endDeparturePreparation()
        XCTAssertFalse(spaces.awaitingDeparture)
        XCTAssertFalse(spaces.observeVisibility(isVisible: false, canPrepare: true))
        XCTAssertFalse(spaces.observeVisibility(isVisible: true, canPrepare: true))
        XCTAssertTrue(spaces.observeVisibility(isVisible: false, canPrepare: true))
    }

    func testIneligibleEarlyHandoffKeepsTheNormalSpaceChangeFallback() {
        var spaces = AutoPiPSpace(wasOnSpace: true)
        XCTAssertFalse(spaces.observeVisibility(isVisible: false, canPrepare: false))
        XCTAssertEqual(spaces.update(isOnSpace: false, automaticPiPIsOpen: false, canOpen: true), .open)
    }

    func testVisibilityReturningOnOriginalSpaceRestoresFullscreen() {
        var spaces = AutoPiPSpace(wasOnSpace: true)
        XCTAssertTrue(spaces.observeVisibility(isVisible: false, canPrepare: true))
        XCTAssertFalse(spaces.observeVisibility(isVisible: true, canPrepare: false))
        XCTAssertEqual(spaces.update(isOnSpace: true, isVisible: true,
                                     automaticPiPIsOpen: true, canOpen: false), .close)
    }

    func testProvisionalPiPStaysOpenThroughDelayedDeparture() {
        var spaces = AutoPiPSpace(wasOnSpace: true)
        XCTAssertTrue(spaces.observeVisibility(isVisible: false, canPrepare: true))

        // Repeated settled checks while a swipe is held must not end preparation.
        for _ in 0..<10 {
            XCTAssertEqual(spaces.update(isOnSpace: true, isVisible: false,
                                         automaticPiPIsOpen: true, canOpen: false), .none)
            XCTAssertTrue(spaces.awaitingDeparture)
        }

        XCTAssertEqual(spaces.update(isOnSpace: false, isVisible: false,
                                     automaticPiPIsOpen: true, canOpen: false), .none)
        XCTAssertFalse(spaces.awaitingDeparture)
        XCTAssertEqual(spaces.update(isOnSpace: true, isVisible: true,
                                     automaticPiPIsOpen: true, canOpen: false), .close)
    }

    func testFleetingVisibilityDoesNotDismissPiPWhenDepartureContinues() {
        var spaces = AutoPiPSpace(wasOnSpace: true)
        XCTAssertTrue(spaces.observeVisibility(isVisible: false, canPrepare: true))
        XCTAssertFalse(spaces.observeVisibility(isVisible: true, canPrepare: false))
        XCTAssertFalse(spaces.observeVisibility(isVisible: false, canPrepare: false))
        XCTAssertEqual(spaces.update(isOnSpace: true, isVisible: false,
                                     automaticPiPIsOpen: true, canOpen: false), .none)
        XCTAssertEqual(spaces.update(isOnSpace: false, isVisible: false,
                                     automaticPiPIsOpen: true, canOpen: false), .none)
        XCTAssertEqual(spaces.update(isOnSpace: true, isVisible: true,
                                     automaticPiPIsOpen: true, canOpen: false), .close)
    }
}
