// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
@testable import VidpLibrary
import XCTest

final class LibraryPlaybackSessionTests: XCTestCase {
    func testMigratesDefaultsAndRestoresNewCheckpointAcrossSessions() throws {
        let (url, path, defaults) = try fixture()
        defaults.set(90.0, forKey: "pos:" + path)
        defaults.set(2, forKey: "aid:" + path)
        defaults.set(0, forKey: "sid:" + path)
        defaults.set(3, forKey: "aid:last")
        defaults.set(4, forKey: "sid:last")
        let session = LibraryPlaybackSession(defaults: defaults, databaseURL: url)
        session.prepare()
        let migrated = expectation(description: "migration completes before lookup")
        session.load(paths: [path]) { states in
            XCTAssertEqual(states[path]?.resumePosition, 90)
            XCTAssertEqual(states[path]?.audioTrackID, 2)
            XCTAssertEqual(states[path]?.subtitleTrackID, 0)
            for prefix in ["pos:", "aid:", "sid:"] { XCTAssertNil(defaults.object(forKey: prefix + path)) }
            XCTAssertEqual(defaults.integer(forKey: "aid:last"), 3)
            XCTAssertEqual(defaults.integer(forKey: "sid:last"), 4)
            migrated.fulfill()
        }
        wait(for: [migrated], timeout: 5)

        session.saveTrack(path: path, track: .audio, id: 5)
        session.savePosition(path: path, position: 190, duration: 2_000)
        let flushed = expectation(description: "quit flush follows pending writes")
        session.flush { flushed.fulfill() }
        wait(for: [flushed], timeout: 5)

        let reopened = LibraryPlaybackSession(defaults: defaults, databaseURL: url)
        let loaded = expectation(description: "checkpoint resumes after reopen")
        reopened.load(paths: [path]) { states in
            XCTAssertEqual(states[path]?.resumePosition, 190)
            XCTAssertEqual(states[path]?.audioTrackID, 5)
            XCTAssertEqual(states[path]?.subtitleTrackID, 0)
            loaded.fulfill()
        }
        wait(for: [loaded], timeout: 5)
    }

    func testCorruptDatabaseDoesNotClearLegacyDefaultsOrReplaceFile() throws {
        let (url, path, defaults) = try fixture()
        let corrupt = Data("not SQLite".utf8)
        try corrupt.write(to: url)
        defaults.set(90.0, forKey: "pos:" + path)
        let session = LibraryPlaybackSession(defaults: defaults, databaseURL: url)
        let loaded = expectation(description: "read fails open")
        session.load(paths: [path]) { states in
            XCTAssertTrue(states.isEmpty)
            XCTAssertEqual(defaults.double(forKey: "pos:" + path), 90)
            XCTAssertEqual(try? Data(contentsOf: url), corrupt)
            loaded.fulfill()
        }
        wait(for: [loaded], timeout: 5)
    }

    func testInterruptedRecoveryDoesNotCreateEmptyDatabase() throws {
        let (url, path, defaults) = try fixture()
        let marker = url.appendingPathExtension("recovery")
        let archive = "Library-corrupt-fixture.sqlite"
        try Data(archive.utf8).write(to: marker)
        let session = LibraryPlaybackSession(defaults: defaults, databaseURL: url)
        let loaded = expectation(description: "recovery belongs to Library service")
        session.load(paths: [path]) { states in
            XCTAssertTrue(states.isEmpty)
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
            XCTAssertEqual(try? String(contentsOf: marker, encoding: .utf8), archive)
            loaded.fulfill()
        }
        wait(for: [loaded], timeout: 5)
    }

    private func fixture() throws -> (URL, String, UserDefaults) {
        let name = "vidp-tests-" + UUID().uuidString
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock {
            defaults.removePersistentDomain(forName: name)
            try FileManager.default.removeItem(at: root)
        }
        let clip = root.appendingPathComponent("fixture.mp4")
        try Data().write(to: clip)
        return (root.appendingPathComponent("Library.sqlite"), clip.path, defaults)
    }
}
