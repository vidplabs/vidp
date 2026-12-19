// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import XCTest
@testable import Vidp

final class HUDPlaylistSourceTests: XCTestCase {
    private func fixture(_ body: (URL) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try body(directory)
    }

    func testFolderExcludesVideoNamedDirectoriesAndRefreshesAroundCurrentItem() throws {
        try fixture { folder in
            let deceptive = folder.appendingPathComponent("0.mp4")
            try FileManager.default.createDirectory(at: deceptive, withIntermediateDirectories: false)
            let files = ["A.mp4", "B.mp4", "C.mp4"].map { folder.appendingPathComponent($0) }
            for file in files { try Data().write(to: file) }
            let sources = [HUDPlaylistSource.folder(folder.path)]
            func listing(retaining: String? = nil) -> [String] {
                HUDPlaylistSource.paths(from: sources, extensions: ["mp4"], retaining: retaining)
            }
            XCTAssertEqual(listing(), files.map(\.path))
            try FileManager.default.removeItem(at: files[1])
            let added = folder.appendingPathComponent("D.mp4")
            try Data().write(to: added)
            XCTAssertEqual(listing(), [files[0].path, files[2].path, added.path])
            try FileManager.default.removeItem(at: files[0])
            XCTAssertEqual(listing(retaining: files[0].path), [files[0].path, files[2].path, added.path])
        }
    }

    func testExplicitSelectionRetainsUserOrderWhileSkippingUnavailableEntries() throws {
        try fixture { folder in
            let files = ["C.mp4", "B.mp4", "A.mp4"].map { folder.appendingPathComponent($0) }
            for file in files { try Data().write(to: file) }
            let sources = files.map { HUDPlaylistSource.file($0.path) }
            XCTAssertEqual(HUDPlaylistSource.paths(from: sources, extensions: ["mp4"]), files.map(\.path))
            try FileManager.default.removeItem(at: files[1])
            try FileManager.default.createDirectory(at: files[1], withIntermediateDirectories: false)
            XCTAssertEqual(HUDPlaylistSource.paths(from: sources, extensions: ["mp4"], retaining: files[0].path),
                           [files[0].path, files[2].path])
        }
    }

    func testUnavailableFileDoesNotTurnMultiFileSelectionIntoFolderPlayback() throws {
        try fixture { folder in
            let a = folder.appendingPathComponent("A.mp4")
            let b = folder.appendingPathComponent("B.mp4")
            let c = folder.appendingPathComponent("C.mp4")
            try Data().write(to: a)
            try Data().write(to: c)

            let multi = HUDPlaylistSource.resolveSelection([a.path, b.path])
            let explicit = try XCTUnwrap(multi.explicit)
            XCTAssertEqual(HUDPlaylistSource.paths(from: explicit, extensions: ["mp4"], retaining: a.path), [a.path])
            XCTAssertNil(HUDPlaylistSource.resolveSelection([a.path]).explicit)
        }
    }
}
