// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import XCTest
@testable import Vidp

final class HUDQueueProgressTests: XCTestCase {
    func testPartialProgressPersistsAndNaturalEndRecordsFullProgress() throws {
        let name = "HUDQueueProgressTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let progress = HUDQueueProgress(defaults: defaults)
        progress.recordDeparture(path: "/video//One.mp4", position: 2400, duration: 3000)
        let reopened = HUDQueueProgress(defaults: try XCTUnwrap(UserDefaults(suiteName: name)))
        XCTAssertEqual(reopened.fractions["/video/One.mp4"], 0.8)
        progress.recordDeparture(path: "/video/One.mp4", position: nil, duration: nil)
        XCTAssertEqual(reopened.fractions["/video/One.mp4"], 0.8)
        progress.recordDeparture(path: "/video/One.mp4", position: nil, duration: nil, reachedEnd: true)
        XCTAssertEqual(reopened.fractions["/video/One.mp4"], 1)
    }

    func testPermanentRemovalClearsOnlyExactQueuePath() throws {
        let name = "HUDQueueProgressTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let progress = HUDQueueProgress(defaults: defaults)
        progress.recordDeparture(path: "/video/One.mp4", position: 100, duration: 400)
        progress.recordDeparture(path: "/video/Versions/One.mp4", position: 200, duration: 400)
        progress.recordDeparture(path: "/video/Another.mp4", position: 300, duration: 400)
        progress.removePermanentlyDeleted(paths: ["/video//One.mp4"])
        XCTAssertNil(progress.fractions["/video/One.mp4"])
        XCTAssertEqual(progress.fractions["/video/Versions/One.mp4"], 0.5)
        XCTAssertEqual(progress.fractions["/video/Another.mp4"], 0.75)
    }

    func testProgressClampsAndRejectsInvalidTime() {
        XCTAssertNil(HUDQueueProgress.fraction(position: .infinity, duration: 600))
        XCTAssertNil(HUDQueueProgress.fraction(position: 20, duration: 0))
        XCTAssertEqual(HUDQueueProgress.fraction(position: 601, duration: 600), 1)
    }
}
