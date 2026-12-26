// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import XCTest
@testable import Vidp

final class HUDDisplayTimerTests: XCTestCase {
    private final class Counts: @unchecked Sendable {
        var refresh = 0
        var interpolation = 0
        var defaultOnly = 0
    }

    @MainActor
    func testTimelineTimersContinueInNativeMenuTrackingModeAndInvalidate() {
        _ = NSApplication.shared
        let counts = Counts()
        let refresh = HUDOverlayView.scheduleDisplayTimer(interval: 0.25) { _ in counts.refresh += 1 }
        let interpolation = HUDOverlayView.scheduleDisplayTimer(interval: 1.0 / 60.0) { _ in counts.interpolation += 1 }
        let defaultOnly = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { _ in counts.defaultOnly += 1 }
        defer { refresh.invalidate(); interpolation.invalidate(); defaultOnly.invalidate() }

        func advance(_ mode: RunLoop.Mode, until condition: () -> Bool) {
            let deadline = Date(timeIntervalSinceNow: 1.5)
            while !condition(), Date() < deadline {
                _ = RunLoop.main.run(mode: mode, before: min(deadline, Date(timeIntervalSinceNow: 0.025)))
            }
        }
        advance(.eventTracking) { counts.refresh >= 2 && counts.interpolation >= 4 }
        XCTAssertGreaterThanOrEqual(counts.refresh, 2)
        XCTAssertGreaterThanOrEqual(counts.interpolation, 4)
        XCTAssertEqual(counts.defaultOnly, 0, "Control fixture proves native tracking mode is not the default mode")

        let trackedRefresh = counts.refresh, trackedInterpolation = counts.interpolation
        advance(.default) { counts.refresh > trackedRefresh && counts.interpolation > trackedInterpolation && counts.defaultOnly > 0 }
        XCTAssertGreaterThan(counts.refresh, trackedRefresh)
        XCTAssertGreaterThan(counts.interpolation, trackedInterpolation)
        XCTAssertGreaterThan(counts.defaultOnly, 0)

        refresh.invalidate()
        interpolation.invalidate()
        let stopped = (counts.refresh, counts.interpolation)
        let deadline = Date(timeIntervalSinceNow: 0.3)
        while Date() < deadline {
            _ = RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.025))
            _ = RunLoop.main.run(mode: .eventTracking, before: Date(timeIntervalSinceNow: 0.025))
        }
        XCTAssertEqual(counts.refresh, stopped.0)
        XCTAssertEqual(counts.interpolation, stopped.1)
    }
}
