// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

@testable import VidpLibrary
import XCTest

final class LegacyPlaybackSnapshotTests: XCTestCase {
    func testGroupsPerFileKeysWithoutTouchingGlobalTrackPreferences() {
        let path = "/fixtures/A: Part 1.mkv"
        let plan = LegacyPlaybackSnapshot(defaults: [
            "pos:" + path: 22.5, "aid:" + path: 2, "sid:" + path: 0,
            "aid:last": 5, "sid:last": 7, "volume": 70
        ], fileExists: { $0 == path })
        XCTAssertEqual(plan.entries, [
            .init(path: path, position: 22.5, audioTrackID: 2, subtitleTrackID: 0,
                  sourceKeys: ["aid:" + path, "pos:" + path, "sid:" + path])
        ])
    }

    func testSkipsMissingPathsAndInvalidValuesButKeepsTrackOnlyEntries() {
        let path = "/fixtures/track-only.mp4"
        let plan = LegacyPlaybackSnapshot(defaults: [
            "pos:/offline.mkv": 99, "pos:/broken.mkv": Double.infinity,
            "pos:/negative.mkv": -1, "pos:/not-a-number.mkv": "20", "pos:/flag.mkv": true,
            "aid:" + path: 3, "sid:" + path: 1.5, "pos:relative.mkv": 10
        ], fileExists: { $0 != "/offline.mkv" })
        XCTAssertEqual(plan.entries, [
            .init(path: path, position: nil, audioTrackID: 3, subtitleTrackID: nil,
                  sourceKeys: ["aid:" + path])
        ])
        XCTAssertEqual(plan.unavailableEntries, [.init(path: "/offline.mkv", position: 99, audioTrackID: nil, subtitleTrackID: nil, sourceKeys: ["pos:/offline.mkv"])])
        XCTAssertFalse(LegacyPlaybackSnapshot.sameNumericValue(NSNumber(value: 1), NSNumber(value: true)))
        XCTAssertFalse(LegacyPlaybackSnapshot.sameNumericValue(NSNumber(value: 2), NSNumber(value: 3)))
    }
}
