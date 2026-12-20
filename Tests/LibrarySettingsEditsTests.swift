// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import XCTest
@testable import Vidp

final class LibrarySettingsEditsTests: XCTestCase {
    @MainActor
    func testAcceptedEditDuringSlowOperationWaitsAndStillRuns() async {
        let edits = LibrarySettingsEdits()
        let started = expectation(description: "first edit started")
        let secondFinished = expectation(description: "second edit finished")
        var release: CheckedContinuation<Void, Never>?
        var order: [String] = []

        edits.enqueue {
            order.append("first started")
            await withCheckedContinuation { continuation in
                release = continuation
                started.fulfill()
            }
            order.append("first finished")
        }
        XCTAssertTrue(edits.isBusy)
        await fulfillment(of: [started], timeout: 2)
        edits.enqueue {
            order.append("second finished")
            secondFinished.fulfill()
        }

        XCTAssertEqual(order, ["first started"])
        XCTAssertTrue(edits.isBusy)
        release?.resume()
        await fulfillment(of: [secondFinished], timeout: 2)
        XCTAssertEqual(order, ["first started", "first finished", "second finished"])
        XCTAssertFalse(edits.isBusy)
    }
}
