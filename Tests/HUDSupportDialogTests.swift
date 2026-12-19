// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import XCTest
@testable import Vidp

final class HUDSupportDialogTests: XCTestCase {
    @MainActor
    func testSupportUsesNativeAlertWithoutAmountPicker() throws {
        _ = NSApplication.shared
        let alert = NSAlert()
        HUDSupportDialog.configure(alert)
        XCTAssertEqual(alert.messageText, "Support Vidp")
        XCTAssertNil(alert.accessoryView)
        XCTAssertEqual(alert.buttons.map(\.title), ["Open Buy Me a Coffee", "Cancel"])
        XCTAssertEqual(alert.buttons.last?.keyEquivalent, "\u{1b}")
    }
}
