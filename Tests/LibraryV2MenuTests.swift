// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import XCTest
@testable import Vidp

final class LibraryV2MenuTests: XCTestCase {
    @MainActor
    func testSingleSettingsCommandRoutesOnlyLoadedPlaybackToHUD() {
        for hasCurrentFile in [false, true] {
            for isFileLoaded in [false, true] {
                for isPiPActive in [false, true] {
                    let expected: AppDelegate.SettingsDestination = !hasCurrentFile ? .library
                        : isFileLoaded && !isPiPActive ? .player : .unavailable
                    XCTAssertEqual(AppDelegate.settingsDestination(hasCurrentFile: hasCurrentFile,
                                                                    isFileLoaded: isFileLoaded,
                                                                    isPiPActive: isPiPActive), expected)
                }
            }
        }
    }

    @MainActor
    func testMenuRetainsNativeCommandsAndMovesAppSpecificActionsToSettings() throws {
        let app = NSApplication.shared
        let oldMain = app.mainMenu, oldWindows = app.windowsMenu, oldHelp = app.helpMenu
        defer { app.mainMenu = oldMain; app.windowsMenu = oldWindows; app.helpMenu = oldHelp }
        let delegate = AppDelegate()
        delegate.setupMainMenu()
        let root = try XCTUnwrap(app.mainMenu)
        let menus = root.items.compactMap(\.submenu)
        let applicationItems = try XCTUnwrap(menus.first).items
        let titles = Set(applicationItems.map(\.title))
        for title in ["About Vidp", "Check for Updates…", "Settings…", "Library Home", "Show Player", "Quit Vidp"] {
            XCTAssertTrue(titles.contains(title))
        }
        XCTAssertEqual(applicationItems.first { $0.title == "Settings…" }?.keyEquivalent, ",")
        let file = try XCTUnwrap(menus.first { $0.title == "File" })
        XCTAssertEqual(file.items.first { $0.title == "Open…" }?.keyEquivalent, "o")
        XCTAssertEqual(file.items.first { $0.title == "Rescan Library" }?.keyEquivalent, "r")
        let allTitles = menus.flatMap(\.items).map(\.title)
        for moved in ["Buy Me a Coffee…", "Make Default Player…", "Remove Vidp…"] {
            XCTAssertFalse(allTitles.contains(moved))
        }
    }
}
