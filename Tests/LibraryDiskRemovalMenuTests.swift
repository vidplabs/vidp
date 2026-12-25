// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import XCTest
import VidpLibrary
@testable import Vidp

final class LibraryDiskRemovalMenuTests: XCTestCase {
    @MainActor
    func testPermanentConfirmationHasExactFilenameAndCancelDefault() {
        let alert = LibraryDiskRemovalConfirmation.alert(action: .permanent, filename: "QA Clip.mkv", title: "Other Title", count: 1, isShow: false)
        XCTAssertTrue(alert.messageText.contains("QA Clip.mkv"))
        XCTAssertFalse(alert.messageText.contains("Other Title"))
        XCTAssertTrue(alert.informativeText.contains("cannot be undone"))
        XCTAssertTrue(alert.informativeText.contains("not moved to Trash"))
        XCTAssertTrue(alert.informativeText.contains("watch history"))
        XCTAssertFalse(alert.informativeText.contains("file(s)"))
        XCTAssertFalse(alert.informativeText.contains("1 selected video files"))
        XCTAssertEqual(alert.buttons.map(\.title), ["Cancel", "Delete Permanently"])
        XCTAssertEqual(alert.buttons.first?.keyEquivalent, "\r")
        XCTAssertEqual(alert.buttons.last?.keyEquivalent, "")
        XCTAssertTrue(alert.buttons.last?.hasDestructiveAction == true)
    }

    @MainActor
    func testGroupedShowConfirmationNamesExactScopeAndCountForBothActions() {
        for action: LibraryDiskRemovalAction in [.trash, .permanent] {
            let alert = LibraryDiskRemovalConfirmation.alert(action: action, filename: nil, title: "QA Show", count: 3, isShow: true)
            XCTAssertTrue(alert.messageText.contains("all 3 indexed video files in ‘QA Show’"))
            XCTAssertEqual(alert.buttons.first?.title, "Cancel")
            XCTAssertEqual(alert.buttons.first?.keyEquivalent, "\r")
            XCTAssertEqual(alert.buttons.last?.keyEquivalent, "")
            XCTAssertTrue(alert.informativeText.contains("3 selected video files"))
            XCTAssertFalse(alert.informativeText.contains("file(s)"))
        }
    }
}
