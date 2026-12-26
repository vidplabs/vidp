// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import XCTest
@testable import VidpLibrary

final class LibraryDetailAutoDeleteTests: XCTestCase {
    func testDetailCandidateMatchesExactIndexedVersionAndSharedSeriesRule() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("QA Media")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let names = ["QA Movie (2024).mkv", "QA Show/Season 01/QA Show S01E01.mkv", "QA Show/Season 01/QA Show S01E02.mkv"]
        for (index, name) in names.enumerated() {
            let file = folder.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: UInt8(index + 31), count: 1_100_000 + index).write(to: file)
        }
        let store = LibraryFolderStore(databaseURL: root.appendingPathComponent("Library.sqlite"))
        try await store.add(folder); _ = try await store.scan()
        try await store.setAutoDeleteMasterEnabled(true)
        try await store.setAutoDeleteDefaults(delayHours: 24, retainedEpisodes: 2)
        let rows = try await store.indexedVideos()
        let movie = try XCTUnwrap(rows.first { $0.kind == "movie" })
        let e1 = try XCTUnwrap(rows.first { $0.episodeNumber == 1 })
        let e2 = try XCTUnwrap(rows.first { $0.episodeNumber == 2 })
        let movieResult = try await store.autoDeleteCandidate(for: movie, folderPath: folder.path)
        let movieCandidate = try XCTUnwrap(movieResult)
        XCTAssertFalse(movieCandidate.isSeries)
        let seriesResult = try await store.autoDeleteCandidate(for: e1, folderPath: folder.path)
        let seriesCandidate = try XCTUnwrap(seriesResult)
        XCTAssertTrue(seriesCandidate.isSeries)
        try await store.enableAutoDelete(seriesCandidate)
        let next = try await store.autoDeleteCandidate(for: e2, folderPath: folder.path)
        XCTAssertEqual(next?.enabled, true)
        XCTAssertEqual(next?.scopeTitle, seriesCandidate.scopeTitle)
        let independent = try await store.autoDeleteCandidate(for: movie, folderPath: folder.path)
        XCTAssertEqual(independent?.enabled, false)
        let wrongRoot = try await store.autoDeleteCandidate(for: e1, folderPath: root.path)
        XCTAssertNil(wrongRoot)
        // A new occupant at the displayed movie path cannot inherit consent.
        let changed = folder.appendingPathComponent(movie.relativePath)
        try Data(repeating: 99, count: 1_100_200).write(to: changed, options: .atomic)
        _ = try await store.scan()
        let stale = try await store.autoDeleteCandidate(for: movie, folderPath: folder.path)
        XCTAssertNil(stale)
        let freshRows = try await store.indexedVideos()
        let fresh = try XCTUnwrap(freshRows.first { $0.relativePath == movie.relativePath })
        let freshCandidate = try await store.autoDeleteCandidate(for: fresh, folderPath: folder.path)
        XCTAssertEqual(freshCandidate?.enabled, false)
        XCTAssertTrue(FileManager.default.fileExists(atPath: changed.path))
    }
}
