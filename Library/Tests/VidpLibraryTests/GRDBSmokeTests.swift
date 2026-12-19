// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import GRDB
import VidpLibrary
import XCTest

final class GRDBSmokeTests: XCTestCase {
    func testPinnedDependencyCanQueryAnInMemoryDatabase() throws {
        let queue = try DatabaseQueue()
        let value = try queue.read { db in try Int.fetchOne(db, sql: "SELECT 1") }
        XCTAssertEqual(value, 1)
    }
}
