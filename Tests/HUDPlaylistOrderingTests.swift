// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import XCTest
@testable import Vidp

final class HUDPlaylistOrderingTests: XCTestCase {
    func testMoviesKeepFinderStyleOrder() {
        let movies = ["Movie 10.mp4", "Zebra.mkv", "Movie 2.mkv", "Alpha.mov"]
        XCTAssertEqual(HUDPlaylistOrdering.folderOrder(movies),
                       ["Alpha.mov", "Movie 2.mkv", "Movie 10.mp4", "Zebra.mkv"])
    }

    func testDifferentEpisodeNamingConventionsStillPlaySixThenSeven() throws {
        let expected = ["Sample Show S01E01.mkv", "Sample.Show.S01E06.1080p.mkv",
                        "Sample Show 1x7.mp4", "Sample.Show.S01E10.mkv", "Sample Show 2x1.mkv"]
        let ordered = HUDPlaylistOrdering.folderOrder(Array(expected.reversed()))
        XCTAssertEqual(ordered, expected)
        let current = expected[1]
        let snapshot = HUDQueueSnapshot(paths: ordered, currentPath: current)
        let position = try XCTUnwrap(snapshot.items.firstIndex(where: \.isPlaying))
        XCTAssertEqual(snapshot.items[position + 1].path, "Sample Show 1x7.mp4")
    }

    func testMixedDirectoryKeepsSeriesTogetherAndDoesNotMixShows() {
        let files = ["Z Film.mkv", "Alpha Show S01E07.mp4", "Beta Show S01E01.mkv",
                     "Alpha.Show.1x6.mkv", "A Film.mkv", "Beta.Show.S01E02.mkv"]
        XCTAssertEqual(HUDPlaylistOrdering.folderOrder(files),
                       ["A Film.mkv", "Alpha.Show.1x6.mkv", "Alpha Show S01E07.mp4",
                        "Beta Show S01E01.mkv", "Beta.Show.S01E02.mkv", "Z Film.mkv"])
    }
}
