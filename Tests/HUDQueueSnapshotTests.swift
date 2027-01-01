// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import XCTest
@testable import Vidp

final class HUDQueueSnapshotTests: XCTestCase {
    func testQueueKeepsWholeFolderOrderAndLabelsRowsByPosition() {
        let paths = ["/videos/Example.Show.S01E01.1080p.mkv",
                     "/videos/Example.Show.S01E02.1080p.mkv",
                     "/videos/Example.Show.S01E03.1080p.mkv",
                     "/videos/Example.Show.S01E10.1080p.mkv"]
        let queue = HUDQueueSnapshot(paths: paths, currentPath: paths[2])
        XCTAssertEqual(queue.items.map(\.path), paths)
        XCTAssertEqual(queue.items.map(\.title), Array(repeating: "Example Show", count: 4))
        XCTAssertEqual(queue.items.map(\.metadata), ["S01E01", "S01E02", "S01E03", "S01E10"])
        XCTAssertEqual(queue.items.map(\.status), [.earlier, .earlier, .playing, .upcoming])
        XCTAssertEqual(queue.upcomingCount, 1)
    }

    func testQueueRecognizesSeparatedSeasonAndEpisodeMarkers() {
        let paths = ["/videos/Example Show 2022 S02 E01 1080p.mp4",
                     "/videos/Example Show 2022 S02 E02 1080p.mp4"]
        let queue = HUDQueueSnapshot(paths: paths, currentPath: paths[0])
        XCTAssertEqual(queue.items.map(\.metadata), ["2022 · S02E01", "2022 · S02E02"])
    }

    func testEquivalentFilePathsStillFindTheCurrentItem() {
        let queue = HUDQueueSnapshot(paths: ["/videos/Clip 1.mp4", "/videos/Clip 2.mp4"],
                                     currentPath: "/videos//Clip 2.mp4")
        XCTAssertEqual(queue.items.map(\.status), [.earlier, .playing])
    }

    func testSingleItemIsStillShownWhenDirectoryQueueIsUnavailable() {
        let queue = HUDQueueSnapshot(paths: [], currentPath: "/videos/Movie.mp4")
        XCTAssertEqual(queue.items.count, 1)
        XCTAssertEqual(queue.upcomingCount, 0)
        XCTAssertTrue(queue.items[0].isPlaying)
    }
}
