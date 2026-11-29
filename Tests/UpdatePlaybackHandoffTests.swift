// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import XCTest
@testable import Vidp

final class UpdatePlaybackHandoffTests: XCTestCase {
    private func withFixture(_ test: (UpdatePlaybackHandoff, String) throws -> Void) throws {
        let suite = "vidp.tests.update.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try Data().write(to: file)
        defer {
            try? FileManager.default.removeItem(at: file)
            defaults.removePersistentDomain(forName: suite)
        }
        try test(UpdatePlaybackHandoff(defaults: defaults), file.path)
    }

    func testUpgradeReopensVideoOnce() throws {
        try withFixture { handoff, path in
            handoff.record(path: path, currentBuild: "1.0.0")
            XCTAssertEqual(handoff.takeLaunchFile(explicit: nil, currentBuild: nil), nil)
            XCTAssertEqual(handoff.takeLaunchFile(explicit: nil, currentBuild: "1.1.0"), path)
            XCTAssertNil(handoff.takeLaunchFile(explicit: nil, currentBuild: "1.1.0"))
        }
    }

    func testExplicitFileWinsAndConsumesHandoff() throws {
        try withFixture { handoff, path in
            handoff.record(path: path, currentBuild: "1.0.0")
            XCTAssertEqual(handoff.takeLaunchFile(explicit: "/explicit", currentBuild: "1.1.0"), "/explicit")
            XCTAssertNil(handoff.takeLaunchFile(explicit: nil, currentBuild: "1.1.0"))
        }
    }

    func testRelativeVideoUsesTheOriginalDirectoryAfterRelaunch() throws {
        try withFixture { handoff, path in
            let video = URL(fileURLWithPath: path).resolvingSymlinksInPath()
            let leaf = "./\(video.lastPathComponent)"
            let beforeRestart = UpdatePlaybackHandoff.absolutePath(
                for: leaf, workingDirectory: video.deletingLastPathComponent().path
            )
            XCTAssertEqual(beforeRestart, video.path)
            handoff.record(path: beforeRestart, currentBuild: "1.0.0")
            let reopened = try XCTUnwrap(handoff.takeLaunchFile(explicit: nil, currentBuild: "1.1.0"))
            XCTAssertEqual(UpdatePlaybackHandoff.absolutePath(for: reopened, workingDirectory: "/"), beforeRestart)
        }
    }

    func testFailedUpdateMissingFileAndStaleHandoffDoNotReopen() throws {
        try withFixture { handoff, path in
            handoff.record(path: path, currentBuild: "1.0.0")
            XCTAssertNil(handoff.takeLaunchFile(explicit: nil, currentBuild: "1.0.0"))
            handoff.record(path: "\(path)/missing", currentBuild: "1.0.0")
            XCTAssertNil(handoff.takeLaunchFile(explicit: nil, currentBuild: "1.1.0"))
            handoff.record(path: path, currentBuild: "1.0.0", now: .now.addingTimeInterval(-90_000))
            XCTAssertNil(handoff.takeLaunchFile(explicit: nil, currentBuild: "1.1.0"))
        }
    }
}
