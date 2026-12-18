// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import XCTest
@testable import Vidp

final class HUDQueueCompletionTests: XCTestCase {
    func testNinetyPercentAppliesOnlyOnNextSuccessfulOpenAndSurvivesRelaunch() throws {
        let name = "HUDQueueCompletionTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let completion = HUDQueueCompletion(defaults: defaults)
        let file = "/video//One.mp4"
        completion.recordDeparture(path: file, position: 2699.99, duration: 3000)
        completion.applyPendingOnOpen()
        XCTAssertTrue(completion.completed.isEmpty)
        completion.recordDeparture(path: file, position: 2700, duration: 3000)
        XCTAssertTrue(completion.completed.isEmpty)
        let reopened = HUDQueueCompletion(defaults: try XCTUnwrap(UserDefaults(suiteName: name)))
        XCTAssertTrue(reopened.completed.isEmpty)
        reopened.applyPendingOnOpen()
        XCTAssertEqual(reopened.completed, ["/video/One.mp4"])

        let paths = ["/video/One.mp4", "/video/Two.mp4"]
        XCTAssertEqual(HUDQueueSnapshot(paths: paths, currentPath: paths[1],
                                        completed: reopened.completed).items.map(\.status), [.watched, .playing])
        XCTAssertEqual(HUDQueueSnapshot(paths: paths, currentPath: paths[0],
                                        completed: reopened.completed).items.map(\.status), [.playing, .upcoming])
    }

    func testRealEndQualifiesEvenWhenPositionIsNoLongerAvailable() throws {
        let name = "HUDQueueCompletionTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let completion = HUDQueueCompletion(defaults: defaults)
        let file = "/video/One.mp4"
        completion.recordDeparture(path: file, position: nil, duration: nil)
        completion.applyPendingOnOpen()
        XCTAssertTrue(completion.completed.isEmpty)
        completion.recordDeparture(path: file, position: nil, duration: nil, reachedEnd: true)
        XCTAssertTrue(completion.completed.isEmpty)
        completion.applyPendingOnOpen()
        XCTAssertEqual(completion.completed, [file])
    }
}
