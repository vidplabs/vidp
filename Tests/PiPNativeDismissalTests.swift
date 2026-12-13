// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import XCTest
@testable import Vidp

final class PiPNativeDismissalTests: XCTestCase {
    func testNativeReturnBringsPlayerForwardWhenNoStopWasRequested() {
        XCTAssertTrue(PiPNativeDismissal().returnsToPlayer)
    }

    func testStopDoesNotBringPlayerForwardAndDoesNotCarryIntoNextPresentation() {
        var dismissal = PiPNativeDismissal()
        dismissal.recordStop()
        XCTAssertFalse(dismissal.returnsToPlayer)
        XCTAssertTrue(PiPNativeDismissal().returnsToPlayer)
    }
}
