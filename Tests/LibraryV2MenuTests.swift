// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import XCTest
@testable import Vidp

final class LibraryV2MenuTests: XCTestCase {
    @MainActor
    func testSingleSettingsCommandRoutesOnlyActualLoadedKeyPlaybackToHUD() {
        // All other contexts, including idle player, pending loads, Library
        // Home, and another key window, must open native Library Settings.
        for hasCurrentFile in [false, true] {
            for isFileLoaded in [false, true] {
                for isMainWindowKey in [false, true] {
                    XCTAssertEqual(
                        AppDelegate.settingsUsesPlayerPopover(hasCurrentFile: hasCurrentFile,
                                                              isFileLoaded: isFileLoaded,
                                                              isMainWindowKey: isMainWindowKey),
                        hasCurrentFile && isFileLoaded && isMainWindowKey
                    )
                }
            }
        }
    }
}
