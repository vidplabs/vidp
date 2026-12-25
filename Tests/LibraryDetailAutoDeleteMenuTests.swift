// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import XCTest
@testable import Vidp

final class LibraryDetailAutoDeleteMenuTests: XCTestCase {
    func testOnlyExplicitDetailProjectionAddsCheckedScopedCommand() {
        let base = [LibraryItemMenuCommand(.play, "Play"), .init(.toggleWatched, "Mark as Watched")]
        let movie = LibraryItemActionContext.detailHeroCommands(base, isSeries: false, enabled: false)
        let series = LibraryItemActionContext.detailHeroCommands(base, isSeries: true, enabled: true)
        XCTAssertEqual(Array(movie.prefix(base.count)), base)
        XCTAssertEqual(Array(series.prefix(base.count)), base)
        XCTAssertFalse(base.contains { $0.action == .autoDelete })
        XCTAssertEqual(movie.last?.title, "Auto-delete after watching")
        XCTAssertEqual(movie.last?.checked, false)
        XCTAssertEqual(series.last?.title, "Auto-delete completed episodes of this series")
        XCTAssertEqual(series.last?.checked, true)
    }
}
