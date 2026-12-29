// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import GRDB
import XCTest
@testable import VidpLibrary

final class LibraryScannerTests: XCTestCase {
    func testDebugBookmarkRecoveryRetriesOnlyScopedDecodeFailure() throws {
        let target = URL(fileURLWithPath: "/example/library")
        let decodeError = CocoaError(.fileReadCorruptFile)
        var attempts: [URL.BookmarkResolutionOptions] = []
        func resolve(_ options: URL.BookmarkResolutionOptions) throws -> (URL, Bool) {
            attempts.append(options)
            if options.contains(.withSecurityScope) { throw decodeError }
            return (target, false)
        }

        let resolved = try LibraryFolderStore.resolveBookmark(scoped: true, allowsOrdinaryFallback: true, resolver: resolve)
        XCTAssertEqual(resolved.0, target)
        XCTAssertEqual(attempts, [[.withoutUI, .withoutMounting, .withSecurityScope], [.withoutUI, .withoutMounting]])

        attempts.removeAll()
        XCTAssertThrowsError(try LibraryFolderStore.resolveBookmark(scoped: true, allowsOrdinaryFallback: false, resolver: resolve))
        XCTAssertEqual(attempts.count, 1)

        attempts.removeAll()
        XCTAssertThrowsError(try LibraryFolderStore.resolveBookmark(scoped: true, allowsOrdinaryFallback: true) { options in
            attempts.append(options)
            throw CocoaError(.fileReadNoPermission)
        })
        XCTAssertEqual(attempts.count, 1)
    }

    private func fixture() throws -> (URL, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let videos = root.appendingPathComponent("Movies")
        try FileManager.default.createDirectory(at: videos, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return (root, videos)
    }

    private func video(_ url: URL, size: UInt64 = 1_100_000) throws {
        FileManager.default.createFile(atPath: url.path, contents: Data([1, 2, 3]))
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.truncate(atOffset: size)
    }

    func testSimultaneousYearSwapKeepsEnrolledShow() async throws {
        for mode in 0...3 {
            let (root, folder) = try fixture()
            let dir = folder.appendingPathComponent("Example Show")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
            let a = dir.appendingPathComponent("Example Show S02E01.mkv")
            let b = dir.appendingPathComponent("Example.Show.2024.S02E02.mkv")
            let newA = dir.appendingPathComponent("Example.Show.2024.S02E01.mkv")
            let newB = dir.appendingPathComponent("Example Show S02E02.mkv")
            try video(a)
            try video(b, size: 1_110_000)
            let database = root.appendingPathComponent("library.sqlite")
            let store = LibraryFolderStore(databaseURL: database)
            try await store.add(folder)
            _ = try await store.scan()
            let initial = try await store.indexedVideos()
            let show = try XCTUnwrap(initial.first?.showID)
            XCTAssertTrue(initial.allSatisfy { $0.showID == show })
            let now = Date(timeIntervalSince1970: 2_000_000_000)
            if mode != 0 {
                try await store.setAutoDeleteMasterEnabled(true)
                let candidate = try await store.autoDeleteCandidate(path: a.path)
                try await store.enableAutoDelete(try XCTUnwrap(candidate), now: now)
                if mode == 2 { try await store.setWatched(initial.map(\.id), watched: true, now: now) }
            }
            let pool = try LibraryDatabase(url: database, migrator: LibrarySchema.migrator).pool
            let before = try await pool.read { try LibraryAutoDeleteState.load($0) }
            if mode == 2 { XCTAssertFalse(before.pending.isEmpty) }
            try FileManager.default.moveItem(at: a, to: newA)
            try FileManager.default.moveItem(at: b, to: newB)
            if mode == 3 {
                try video(dir.appendingPathComponent("Example.Show.2015.S02E03.mkv"), size: 1_120_000)
            }
            _ = try await store.scan()
            let rows = try await store.indexedVideos()
            if mode == 3 {
                // Conflicting explicit evidence prevents revival of an empty
                // enrolled show and any transfer to the unrelated episode.
                XCTAssertFalse(rows.contains { $0.showID == show })
                let conflict = try await store.autoDeleteCandidate(path: dir.appendingPathComponent("Example.Show.2015.S02E03.mkv").path)
                XCTAssertNil(conflict?.ruleID)
            } else {
                XCTAssertEqual(Set(rows.map(\.id)), Set(initial.map(\.id)))
                XCTAssertEqual(Set(rows.compactMap(\.itemID)), Set(initial.compactMap(\.itemID)))
                XCTAssertTrue(rows.allSatisfy { $0.showID == show && $0.showYear == 2024 })
                let inherited = try await store.autoDeleteCandidate(path: newA.path)
                XCTAssertEqual(inherited?.ruleID, before.rules.first?.id)
                let after = try await pool.read { try LibraryAutoDeleteState.load($0) }
                XCTAssertEqual(after.rules.first?.scope, before.rules.first?.scope)
                for pending in before.pending {
                    XCTAssertEqual(after.pending.first { $0.id == pending.id }?.due, pending.due)
                }
            }
        }
    }

    func testAmbiguousBatchCannotInheritRepairedYearlessRule() async throws {
        for conflictingYear in [false, true] {
            for conflictFirst in [false, true] {
                let (root, folder) = try fixture()
                let dir = folder.appendingPathComponent("Example Show")
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
                let a = dir.appendingPathComponent("Example Show S02E01.mkv")
                let b = dir.appendingPathComponent("Example.Show.2024.S02E02.mkv")
                let conflict = dir.appendingPathComponent("Example.Show.2015.S02E03.mkv")
                let arrival = dir.appendingPathComponent("Example Show S02E04.mkv")
                try video(a)
                try video(b, size: 1_110_000)
                let database = root.appendingPathComponent("library.sqlite")
                let store = LibraryFolderStore(databaseURL: database)
                try await store.add(folder)
                _ = try await store.scan()
                let before = try await store.indexedVideos()
                let show = try XCTUnwrap(before.first?.showID)
                XCTAssertTrue(before.allSatisfy { $0.showID == show })
                let now = Date(timeIntervalSince1970: 2_000_000_000)
                try await store.setAutoDeleteMasterEnabled(true)
                let candidate = try await store.autoDeleteCandidate(path: a.path)
                try await store.enableAutoDelete(try XCTUnwrap(candidate), now: now)
                if conflictFirst && conflictingYear { try video(conflict, size: 1_120_000) }
                try video(arrival, size: 1_130_000)
                if !conflictFirst && conflictingYear { try video(conflict, size: 1_120_000) }
                _ = try await store.scan()
                let rows = try await store.indexedVideos()
                let item = try XCTUnwrap(rows.first { $0.relativePath.hasSuffix(arrival.lastPathComponent) })
                XCTAssertTrue(rows.filter { before.map(\.id).contains($0.id) }.allSatisfy { $0.showID == show })
                let inherited = try await store.autoDeleteCandidate(path: arrival.path)
                let pool = try LibraryDatabase(url: database, migrator: LibrarySchema.migrator).pool
                let current = try await pool.read { try LibraryAutoDeleteState.load($0) }
                if conflictingYear {
                    XCTAssertNotEqual(item.showID, show)
                    XCTAssertNil(inherited?.ruleID)
                    try await store.setWatched([item.id], watched: true, now: now)
                    let after = try await pool.read { try LibraryAutoDeleteState.load($0) }
                    XCTAssertFalse(after.pending.contains { $0.eligibility.proof.mediaID == item.id })
                } else {
                    XCTAssertEqual(item.showID, show)
                    XCTAssertNotNil(current.rules.first?.id)
                    XCTAssertEqual(inherited?.ruleID, current.rules.first?.id)
                }
                _ = try await store.scan()
                let repeated = try await store.indexedVideos()
                XCTAssertEqual(repeated.first { $0.id == item.id }?.showID, item.showID)
            }
        }
    }

    func testYearRolloverKeepsCorrectedShowEnrollmentAndDeadlines() async throws {
        let (root, folder) = try fixture()
        let dir = folder.appendingPathComponent("Example Show")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        let dated = dir.appendingPathComponent("Example.Show.2024.S02E02.mkv")
        let first = dir.appendingPathComponent("Example Show S02E01.mkv")
        let corrected = dir.appendingPathComponent("Example.Show.2015.S02E02.mkv")
        try video(dated)
        let database = root.appendingPathComponent("library.sqlite")
        let store = LibraryFolderStore(databaseURL: database)
        try await store.add(folder)
        _ = try await store.scan()
        let initial = try await store.indexedVideos()
        let show = try XCTUnwrap(initial.first?.showID)
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        try await store.setAutoDeleteMasterEnabled(true)
        let candidate = try await store.autoDeleteCandidate(path: dated.path)
        try await store.enableAutoDelete(try XCTUnwrap(candidate), now: now)
        try video(first, size: 1_110_000)
        _ = try await store.scan()
        try FileManager.default.moveItem(at: dated, to: corrected)
        _ = try await store.scan()
        let revised = try await store.indexedVideos()
        XCTAssertTrue(revised.allSatisfy { $0.showID == show && $0.showYear == 2015 })
        try await store.setWatched(revised.map(\.id), watched: true, now: now)
        let pool = try LibraryDatabase(url: database, migrator: LibrarySchema.migrator).pool
        let before = try await pool.read { try LibraryAutoDeleteState.load($0) }
        XCTAssertFalse(before.pending.isEmpty)
        let contexts = try await pool.read { db in
            try String.fetchAll(db, sql: "SELECT local_grouping_context FROM media_file ORDER BY id")
        }
        let registered = try await pool.read { db -> (Int64, String, Data, String?) in
            let row = try XCTUnwrap(Row.fetchOne(db, sql: "SELECT id,last_known_path,bookmark,volume_uuid FROM library_folder"))
            return (row[0], row[1], row[2], row[3])
        }
        let walk = try LibraryScanWalk.walk(.init(id: registered.0, url: URL(fileURLWithPath: registered.1), volume: registered.3), control: LibraryScanControl())
        let input = LibraryScanIndex.Input(result: walk, registeredPath: registered.1, bookmark: registered.2)
        let calendar = Calendar(identifier: .gregorian)
        let year = calendar.component(.year, from: Date())
        let nextYear = try XCTUnwrap(calendar.date(from: DateComponents(year: year + 1, month: 1, day: 1, hour: 12)))
        try await pool.write { db in _ = try LibraryScanIndex.apply([input], at: nextYear, in: db) }
        let reparsed = try await store.indexedVideos()
        XCTAssertEqual(Set(reparsed.map(\.id)), Set(revised.map(\.id)))
        XCTAssertEqual(Set(reparsed.compactMap(\.itemID)), Set(revised.compactMap(\.itemID)))
        XCTAssertTrue(reparsed.allSatisfy { $0.showID == show && $0.showYear == 2015 })
        let newContexts = try await pool.read { db in
            try String.fetchAll(db, sql: "SELECT local_grouping_context FROM media_file ORDER BY id")
        }
        XCTAssertNotEqual(contexts, newContexts)
        let after = try await pool.read { try LibraryAutoDeleteState.load($0) }
        XCTAssertEqual(after.rules.first?.scope, before.rules.first?.scope)
        XCTAssertEqual(after.rules.first?.id, before.rules.first?.id)
        for pending in before.pending {
            XCTAssertEqual(after.pending.first { $0.id == pending.id }?.due, pending.due)
        }
    }

    func testBatchedArrivalsAfterYearCorrectionPreserveOriginalRule() async throws {
        for conflictMode in 0...2 {
            let (root, folder) = try fixture()
            let dir = folder.appendingPathComponent("Example Show")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
            let dated = dir.appendingPathComponent("Example.Show.2024.S02E02.mkv")
            let first = dir.appendingPathComponent("Example Show S02E01.mkv")
            let corrected = dir.appendingPathComponent("Example.Show.2015.S02E02.mkv")
            try video(dated)
            let database = root.appendingPathComponent("library.sqlite")
            let store = LibraryFolderStore(databaseURL: database)
            try await store.add(folder)
            _ = try await store.scan()
            let initial = try await store.indexedVideos()
            let show = try XCTUnwrap(initial.first?.showID)
            try await store.setAutoDeleteMasterEnabled(true)
            let candidate = try await store.autoDeleteCandidate(path: dated.path)
            try await store.enableAutoDelete(try XCTUnwrap(candidate))
            try video(first, size: 1_110_000)
            _ = try await store.scan()
            let joined = try await store.indexedVideos()
            XCTAssertTrue(joined.allSatisfy { $0.showID == show })
            try FileManager.default.moveItem(at: dated, to: corrected)
            _ = try await store.scan()
            let revised = try await store.indexedVideos()
            XCTAssertTrue(revised.allSatisfy { $0.showID == show && $0.showYear == 2015 })
            let pool = try LibraryDatabase(url: database, migrator: LibrarySchema.migrator).pool
            let old = try await pool.read { try LibraryAutoDeleteState.load($0) }
            let a = dir.appendingPathComponent("Example.Show.2015.S02E03.mkv")
            let b = dir.appendingPathComponent(conflictMode == 2 ? "Example Show S02E03.mkv" : "Example Show S02E04.mkv")
            try video(a, size: 1_120_000)
            try video(b, size: 1_130_000)
            if conflictMode == 1 {
                try video(dir.appendingPathComponent("Example.Show.2024.S02E05.mkv"), size: 1_140_000)
            }
            _ = try await store.scan()
            let batch = try await store.indexedVideos()
            XCTAssertEqual(batch.count, conflictMode == 1 ? 5 : 4)
            if conflictMode == 0 {
                XCTAssertTrue(batch.allSatisfy { $0.showID == show && $0.showYear == 2015 })
                XCTAssertTrue(Set(revised.map(\.id)).isSubset(of: Set(batch.map(\.id))))
            } else {
                // A third group's conflicting date or overlapping mixed-year
                // slot prevents any partial merger into the enrolled show.
                XCTAssertTrue(batch.filter { revised.map(\.id).contains($0.id) }.allSatisfy { $0.showID == show })
                XCTAssertNotEqual(batch.first { $0.relativePath.hasSuffix(a.lastPathComponent) }?.showID, show)
                XCTAssertNotEqual(batch.first { $0.relativePath.hasSuffix(b.lastPathComponent) }?.showID, show)
            }
            _ = try await store.scan()
            let repeated = try await store.indexedVideos()
            XCTAssertEqual(Set(repeated.compactMap(\.showID)), Set(batch.compactMap(\.showID)))
            let after = try await pool.read { try LibraryAutoDeleteState.load($0) }
            XCTAssertEqual(after.rules.first?.id, old.rules.first?.id)
            XCTAssertEqual(after.rules.first?.scope, old.rules.first?.scope)
        }
    }

    func testLaterYearlessGapAndSeasonRetainRepairedDatedShow() async throws {
        for (arrival, season, episode) in [("Example Show S02E04.mkv", 2, 4), ("Example Show S03E01.mkv", 3, 1)] {
            for incremental in [false, true] {
                for enrolled in [false, true] {
                    let (root, folder) = try fixture()
                    let dir = folder.appendingPathComponent("Example Show")
                    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
                    let dated = dir.appendingPathComponent("Example.Show.2024.S02E02.mkv")
                    let first = dir.appendingPathComponent("Example Show S02E01.mkv")
                    try video(dated)
                    if !incremental { try video(first, size: 1_110_000); try video(dir.appendingPathComponent(arrival), size: 1_120_000) }
                    let database = root.appendingPathComponent("library.sqlite")
                    let store = LibraryFolderStore(databaseURL: database)
                    try await store.add(folder)
                    _ = try await store.scan()
                    let initial = try await store.indexedVideos()
                    let show = try XCTUnwrap(initial.first?.showID)
                    XCTAssertTrue(initial.allSatisfy { $0.showID == show })
                    if enrolled {
                        try await store.setAutoDeleteMasterEnabled(true)
                        let candidate = try await store.autoDeleteCandidate(path: dated.path)
                        try await store.enableAutoDelete(try XCTUnwrap(candidate))
                    }
                    let pool = try LibraryDatabase(url: database, migrator: LibrarySchema.migrator).pool
                    let before = try await pool.read { try LibraryAutoDeleteState.load($0) }
                    if incremental {
                        try video(first, size: 1_110_000)
                        _ = try await store.scan()
                        let repaired = try await store.indexedVideos()
                        XCTAssertEqual(repaired.count, 2)
                        XCTAssertTrue(repaired.allSatisfy { $0.showID == show })
                        try video(dir.appendingPathComponent(arrival), size: 1_120_000)
                        _ = try await store.scan()
                    }
                    let rows = try await store.indexedVideos()
                    XCTAssertEqual(rows.count, 3)
                    let added = try XCTUnwrap(rows.first { $0.relativePath.hasSuffix(arrival) })
                    XCTAssertEqual(added.seasonNumber, season)
                    XCTAssertEqual(added.episodeNumber, episode)
                    XCTAssertEqual(added.showID, show)
                    XCTAssertTrue(rows.allSatisfy { $0.showID == show && $0.showYear == 2024 })
                    let after = try await pool.read { try LibraryAutoDeleteState.load($0) }
                    XCTAssertEqual(after.rules.first?.id, before.rules.first?.id)
                    XCTAssertEqual(after.rules.first?.scope, before.rules.first?.scope)
                    // Overlapping opposite-year files still do not inherit the
                    // repaired identity regardless of the season or gap.
                    let conflict = dir.appendingPathComponent("Example.Show.2024." + String(format: "S%02dE%02d.mkv", season, episode))
                    try video(conflict, size: 1_130_000)
                    _ = try await store.scan()
                    let conflicting = try await store.indexedVideos()
                    XCTAssertEqual(conflicting.count, 4)
                    XCTAssertTrue(conflicting.filter { !$0.relativePath.hasSuffix(conflict.lastPathComponent) }.allSatisfy { $0.showID == show })
                    XCTAssertNotEqual(conflicting.first { $0.relativePath.hasSuffix(conflict.lastPathComponent) }?.showID, show)
                }
            }
        }
    }

    func testSecondYearlessAlternateEncodeKeepsDatedShow() async throws {
        for incremental in [false, true] {
            for enrolled in [false, true] {
                let (root, folder) = try fixture()
                let dir = folder.appendingPathComponent("Example Show")
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
                let dated = dir.appendingPathComponent("Example.Show.2024.S02E02.mkv")
                let a = dir.appendingPathComponent("Example Show S02E01 1080p.mkv")
                let b = dir.appendingPathComponent("Example Show S02E01 720p.mkv")
                try video(dated)
                if !incremental { try video(a, size: 1_110_000); try video(b, size: 1_120_000) }
                let database = root.appendingPathComponent("library.sqlite")
                let store = LibraryFolderStore(databaseURL: database)
                try await store.add(folder)
                _ = try await store.scan()
                let initial = try await store.indexedVideos()
                let show = try XCTUnwrap(initial.first?.showID)
                XCTAssertEqual(Set(initial.compactMap(\.showID)), [show])
                if enrolled {
                    try await store.setAutoDeleteMasterEnabled(true)
                    let candidate = try await store.autoDeleteCandidate(path: dated.path)
                    try await store.enableAutoDelete(try XCTUnwrap(candidate))
                }
                let pool = try LibraryDatabase(url: database, migrator: LibrarySchema.migrator).pool
                let before = try await pool.read { try LibraryAutoDeleteState.load($0) }
                if incremental {
                    try video(a, size: 1_110_000)
                    _ = try await store.scan()
                    let first = try await store.indexedVideos()
                    XCTAssertEqual(Set(first.compactMap(\.showID)), [show])
                    try video(b, size: 1_120_000)
                    _ = try await store.scan()
                }
                let rows = try await store.indexedVideos()
                XCTAssertEqual(rows.count, 3)
                XCTAssertEqual(Set(rows.compactMap(\.showID)), [show], "incremental=\(incremental)")
                XCTAssertTrue(rows.allSatisfy { $0.showYear == 2024 })
                XCTAssertTrue(Set(initial.map(\.id)).isSubset(of: Set(rows.map(\.id))))
                let after = try await pool.read { try LibraryAutoDeleteState.load($0) }
                XCTAssertEqual(after.rules.first?.id, before.rules.first?.id)
                XCTAssertEqual(after.rules.first?.scope, before.rules.first?.scope)
                // A dated E01 overlaps the two yearless E01s. This is not
                // one of their same-yearless alternate encodes.
                let conflicting = dir.appendingPathComponent("Example.Show.2024.S02E01.mkv")
                try video(conflicting, size: 1_130_000)
                _ = try await store.scan()
                let extended = try await store.indexedVideos()
                XCTAssertEqual(Set(extended.filter { !$0.relativePath.hasSuffix(conflicting.lastPathComponent) }.compactMap(\.showID)), [show])
                XCTAssertNotEqual(extended.first { $0.relativePath.hasSuffix(conflicting.lastPathComponent) }?.showID, show)
            }
        }
    }

    func testSameExplicitYearBridgesGapsAndSeasonsIncrementally() async throws {
        for arrival in ["Example.Show.2024.S02E04.mkv", "Example.Show.2024.S03E01.mkv"] {
            for incremental in [false, true] {
                for enrolled in [false, true] {
                    let (root, folder) = try fixture()
                    let dir = folder.appendingPathComponent("Example Show")
                    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
                    let a = dir.appendingPathComponent("Example Show S02E01.mkv")
                    try video(a)
                    try video(dir.appendingPathComponent("Example.Show.2024.S02E02.mkv"), size: 1_110_000)
                    if !incremental { try video(dir.appendingPathComponent(arrival), size: 1_120_000) }
                    let database = root.appendingPathComponent("library.sqlite")
                    let store = LibraryFolderStore(databaseURL: database)
                    try await store.add(folder)
                    _ = try await store.scan()
                    let initial = try await store.indexedVideos()
                    let show = try XCTUnwrap(initial.first?.showID)
                    XCTAssertEqual(Set(initial.compactMap(\.showID)), [show])
                    if enrolled {
                        try await store.setAutoDeleteMasterEnabled(true)
                        let candidate = try await store.autoDeleteCandidate(path: a.path)
                        try await store.enableAutoDelete(try XCTUnwrap(candidate))
                    }
                    let pool = try LibraryDatabase(url: database, migrator: LibrarySchema.migrator).pool
                    let before = try await pool.read { try LibraryAutoDeleteState.load($0) }
                    if incremental {
                        try video(dir.appendingPathComponent(arrival), size: 1_120_000)
                        _ = try await store.scan()
                    }
                    let rows = try await store.indexedVideos()
                    XCTAssertEqual(rows.count, 3)
                    XCTAssertEqual(Set(rows.compactMap(\.showID)), [show], "arrival=\(arrival), incremental=\(incremental)")
                    XCTAssertTrue(Set(initial.map(\.id)).isSubset(of: Set(rows.map(\.id))))
                    XCTAssertTrue(rows.allSatisfy { $0.showYear == 2024 })
                    let after = try await pool.read { try LibraryAutoDeleteState.load($0) }
                    XCTAssertEqual(after.rules.first?.scope, before.rules.first?.scope)
                    XCTAssertEqual(after.rules.first?.id, before.rules.first?.id)
                    // These same coordinates with a conflicting explicit
                    // year must not join, regardless of adjacency.
                    let other = dir.appendingPathComponent(arrival.replacingOccurrences(of: "2024", with: "2015"))
                    try video(other, size: 1_130_000)
                    _ = try await store.scan()
                    let conflicting = try await store.indexedVideos()
                    XCTAssertEqual(Set(conflicting.filter { !$0.relativePath.hasSuffix(other.lastPathComponent) }.compactMap(\.showID)), [show])
                    XCTAssertNotEqual(conflicting.first { $0.relativePath.hasSuffix(other.lastPathComponent) }?.showID, show)
                }
            }
        }
    }

    func testIncrementalSameYearAlternateEncodeMatchesFreshScan() async throws {
        for incremental in [false, true] {
            for enrolled in [false, true] {
                let (root, folder) = try fixture()
                let dir = folder.appendingPathComponent("Example Show")
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
                let a = dir.appendingPathComponent("Example Show S02E01.mkv")
                let b = dir.appendingPathComponent("Example.Show.2024.S02E02.1080p.mkv")
                let alternate = dir.appendingPathComponent("Example.Show.2024.S02E02.720p.mkv")
                let next = dir.appendingPathComponent("Example.Show.2024.S02E03.mkv")
                let unknown = dir.appendingPathComponent("Example Show S02E02.mkv")
                try video(a)
                try video(b, size: 1_110_000)
                if !incremental { try video(alternate, size: 1_120_000) }
                let database = root.appendingPathComponent("library.sqlite")
                let store = LibraryFolderStore(databaseURL: database)
                try await store.add(folder)
                _ = try await store.scan()
                let initial = try await store.indexedVideos()
                let show = try XCTUnwrap(initial.first?.showID)
                XCTAssertEqual(Set(initial.compactMap(\.showID)), [show])
                if enrolled {
                    try await store.setAutoDeleteMasterEnabled(true)
                    let candidate = try await store.autoDeleteCandidate(path: a.path)
                    try await store.enableAutoDelete(try XCTUnwrap(candidate))
                }
                let pool = try LibraryDatabase(url: database, migrator: LibrarySchema.migrator).pool
                let before = try await pool.read { try LibraryAutoDeleteState.load($0) }
                if incremental {
                    try video(alternate, size: 1_120_000)
                    _ = try await store.scan()
                }
                let rows = try await store.indexedVideos()
                XCTAssertEqual(rows.count, 3)
                XCTAssertEqual(Set(rows.compactMap(\.showID)), [show], "Same-year encodes must remain in one show")
                XCTAssertTrue(Set(initial.map(\.id)).isSubset(of: Set(rows.map(\.id))))
                try video(next, size: 1_130_000)
                _ = try await store.scan()
                let extended = try await store.indexedVideos()
                XCTAssertEqual(Set(extended.compactMap(\.showID)), [show])
                try video(unknown, size: 1_140_000)
                _ = try await store.scan()
                let ambiguous = try await store.indexedVideos()
                XCTAssertEqual(ambiguous.count, 5)
                XCTAssertEqual(Set(ambiguous.filter { !$0.relativePath.hasSuffix(unknown.lastPathComponent) }.compactMap(\.showID)), [show])
                XCTAssertNotEqual(ambiguous.first { $0.relativePath.hasSuffix(unknown.lastPathComponent) }?.showID, show)
                let after = try await pool.read { try LibraryAutoDeleteState.load($0) }
                XCTAssertEqual(after.rules.first?.id, before.rules.first?.id)
                XCTAssertEqual(after.rules.first?.scope, before.rules.first?.scope)
            }
        }
    }

    func testIncrementalMixedYearOverlapMatchesFreshScan() async throws {
        for variant in 0...3 {
            let (root, folder) = try fixture()
            let dir = folder.appendingPathComponent("Example Show")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
            let a = dir.appendingPathComponent(variant == 2 ? "Example.Show.2024.S02E01.mkv" : "Example Show S02E01.mkv")
            let b = dir.appendingPathComponent(variant == 2 ? "Example Show S02E02.mkv"
                : variant == 3 ? "Example.Show.2024.S02E02E04.mkv" : "Example.Show.2024.S02E02.mkv")
            let duplicate = dir.appendingPathComponent(variant == 2 ? "Example.Show.2024.S02E02.mkv"
                : variant == 3 ? "Example Show S02E04.mkv" : "Example Show S02E02.mkv")
            try video(a)
            if variant != 2 { try video(b, size: 1_110_000) }
            if variant == 0 { try video(duplicate, size: 1_120_000) }
            let store = LibraryFolderStore(databaseURL: root.appendingPathComponent("library.sqlite"))
            try await store.add(folder)
            _ = try await store.scan()
            if variant == 2 {
                try video(b, size: 1_110_000)
                _ = try await store.scan()
            }
            if variant != 0 {
                let initial = try await store.indexedVideos()
                XCTAssertEqual(Set(initial.compactMap(\.showID)).count, 1)
                let show = try XCTUnwrap(initial.first?.showID)
                try video(duplicate, size: 1_120_000)
                _ = try await store.scan()
                let updated = try await store.indexedVideos()
                XCTAssertEqual(Set(updated.filter { initial.map(\.id).contains($0.id) }.compactMap(\.showID)), [show])
            }
            let rows = try await store.indexedVideos()
            XCTAssertEqual(rows.count, 3)
            let member = try XCTUnwrap(rows.first { $0.relativePath.hasSuffix(b.lastPathComponent) })
            let added = try XCTUnwrap(rows.first { $0.relativePath.hasSuffix(duplicate.lastPathComponent) })
            XCTAssertNotEqual(member.showID, added.showID, "Mixed-year duplicate must not merge, variant=\(variant)")
            _ = try await store.scan()
            let repeated = try await store.indexedVideos()
            XCTAssertEqual(Set(repeated.compactMap(\.showID)), Set(rows.compactMap(\.showID)))
        }
    }

    func testRemovingOneDateFromOriginallyDatedShowKeepsIdentity() async throws {
        for mode in 0...2 {
            let (root, folder) = try fixture()
            let dir = folder.appendingPathComponent("Example Show")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
            let a = dir.appendingPathComponent("Example.Show.2024.S02E01.mkv")
            let b = dir.appendingPathComponent("Example.Show.2024.S02E02.mkv")
            let corrected = dir.appendingPathComponent("Example Show S02E01.mkv")
            try video(a)
            try video(b, size: 1_110_000)
            let database = root.appendingPathComponent("library.sqlite")
            let store = LibraryFolderStore(databaseURL: database)
            try await store.add(folder)
            _ = try await store.scan()
            let initial = try await store.indexedVideos()
            let show = try XCTUnwrap(initial.first?.showID)
            XCTAssertEqual(Set(initial.compactMap(\.showID)), [show])
            let pool = try LibraryDatabase(url: database, migrator: LibrarySchema.migrator).pool
            let now = Date(timeIntervalSince1970: 2_000_000_000)
            if mode > 0 {
                try await store.setAutoDeleteMasterEnabled(true)
                let candidate = try await store.autoDeleteCandidate(path: a.path)
                try await store.enableAutoDelete(try XCTUnwrap(candidate), now: now)
                if mode == 2 {
                    try await store.setWatched(initial.map(\.id), watched: true, now: now)
                }
            }
            let before = try await pool.read { try LibraryAutoDeleteState.load($0) }
            if mode == 2 { XCTAssertTrue(before.pending.contains { $0.eligibility.episode == 1 }) }
            try FileManager.default.moveItem(at: a, to: corrected)
            _ = try await store.scan()
            let rows = try await store.indexedVideos()
            XCTAssertEqual(Set(rows.compactMap(\.showID)), [show], "Original show must survive (mode=\(mode))")
            XCTAssertEqual(Set(rows.map(\.id)), Set(initial.map(\.id)))
            XCTAssertTrue(rows.allSatisfy { $0.showYear == 2024 })
            let after = try await pool.read { try LibraryAutoDeleteState.load($0) }
            XCTAssertEqual(after.rules.first?.scope, before.rules.first?.scope)
            XCTAssertEqual(after.rules.first?.id, before.rules.first?.id)
            for request in before.pending {
                XCTAssertEqual(after.pending.first { $0.id == request.id }?.due, request.due)
            }
        }
    }

    func testDatedFirstYearCorrectionAndSubsequentArrivals() async throws {
        let (root, folder) = try fixture()
        let dir = folder.appendingPathComponent("Example Show")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        let a = dir.appendingPathComponent("Example Show S02E01.mkv")
        let b = dir.appendingPathComponent("Example.Show.2024.S02E02.mkv")
        let corrected = dir.appendingPathComponent("Example.Show.2015.S02E02.mkv")
        try video(b, size: 1_110_000)
        let database = root.appendingPathComponent("library.sqlite")
        let store = LibraryFolderStore(databaseURL: database)
        try await store.add(folder)
        _ = try await store.scan()
        let initial = try await store.indexedVideos()
        let show = try XCTUnwrap(initial.first?.showID)
        try await store.setAutoDeleteMasterEnabled(true)
        let candidate = try await store.autoDeleteCandidate(path: b.path)
        try await store.enableAutoDelete(try XCTUnwrap(candidate))
        let pool = try LibraryDatabase(url: database, migrator: LibrarySchema.migrator).pool
        let rule = try await pool.read { try LibraryAutoDeleteState.load($0).rules.first }
        try video(a)
        _ = try await store.scan()
        let joined = try await store.indexedVideos()
        XCTAssertEqual(Set(joined.compactMap(\.showID)), [show])
        try FileManager.default.moveItem(at: b, to: corrected)
        _ = try await store.scan()
        let rows = try await store.indexedVideos()
        XCTAssertEqual(Set(rows.map(\.id)), Set(joined.map(\.id)))
        XCTAssertEqual(Set(rows.compactMap(\.showID)), [show])
        XCTAssertTrue(rows.allSatisfy { $0.showYear == 2015 })
        try video(dir.appendingPathComponent("Example.Show.2015.S02E03.mkv"), size: 1_120_000)
        _ = try await store.scan()
        let more = try await store.indexedVideos()
        XCTAssertEqual(Set(more.compactMap(\.showID)), [show])
        try video(dir.appendingPathComponent("Example Show S02E04.mkv"), size: 1_130_000)
        _ = try await store.scan()
        let yearless = try await store.indexedVideos()
        XCTAssertEqual(Set(yearless.compactMap(\.showID)), [show])
        try video(dir.appendingPathComponent("Example.Show.2024.S02E05.mkv"), size: 1_140_000)
        _ = try await store.scan()
        let conflict = try await store.indexedVideos()
        XCTAssertEqual(Set(conflict.filter { ($0.episodeNumber ?? 0) < 5 }.compactMap(\.showID)), [show])
        XCTAssertNotEqual(conflict.first { $0.episodeNumber == 5 }?.showID, show)
        XCTAssertEqual(conflict.first { $0.episodeNumber == 5 }?.showYear, 2024)
        let retained = try await pool.read { try LibraryAutoDeleteState.load($0).rules.first }
        XCTAssertEqual(retained?.id, rule?.id)
        XCTAssertEqual(retained?.scope, rule?.scope)
    }

    func testRemovingOnlyDatedSiblingClearsUnsupportedYear() async throws {
        for datedFirst in [false, true] {
            let (root, folder) = try fixture()
            let dir = folder.appendingPathComponent("Example Show")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
            let a = dir.appendingPathComponent("Example Show S02E01.mkv")
            let b = dir.appendingPathComponent("Example.Show.2024.S02E02.mkv")
            let corrected = dir.appendingPathComponent("Example Show S02E02.mkv")
            try video(b, size: 1_110_000)
            if !datedFirst { try video(a) }
            let store = LibraryFolderStore(databaseURL: root.appendingPathComponent("library.sqlite"))
            try await store.add(folder)
            _ = try await store.scan()
            let first = try await store.indexedVideos()
            let show = try XCTUnwrap(first.first?.showID)
            if datedFirst {
                try video(a)
                _ = try await store.scan()
            }
            let joined = try await store.indexedVideos()
            XCTAssertEqual(Set(joined.compactMap(\.showID)), [show])
            XCTAssertTrue(joined.allSatisfy { $0.showYear == 2024 })
            try FileManager.default.moveItem(at: b, to: corrected)
            _ = try await store.scan()
            let rows = try await store.indexedVideos()
            XCTAssertEqual(Set(rows.map(\.id)), Set(joined.map(\.id)))
            XCTAssertEqual(Set(rows.compactMap(\.showID)), [show])
            XCTAssertTrue(rows.allSatisfy { $0.showYear == nil })
            _ = try await store.scan()
            let repeated = try await store.indexedVideos()
            XCTAssertEqual(Set(repeated.compactMap(\.showID)), [show])
            XCTAssertTrue(repeated.allSatisfy { $0.showYear == nil })
            let redated = dir.appendingPathComponent("Example.Show.2015.S02E02.mkv")
            try FileManager.default.moveItem(at: corrected, to: redated)
            _ = try await store.scan()
            let revived = try await store.indexedVideos()
            XCTAssertEqual(Set(revived.compactMap(\.showID)), [show])
            XCTAssertTrue(revived.allSatisfy { $0.showYear == 2015 })
        }
    }

    func testCorrectingOnlyDatedSiblingKeepsShowAndUpdatesYear() async throws {
        let (root, folder) = try fixture()
        let dir = folder.appendingPathComponent("Example Show")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        let a = dir.appendingPathComponent("Example Show S02E01.mkv")
        let b = dir.appendingPathComponent("Example.Show.2024.S02E02.mkv")
        let corrected = dir.appendingPathComponent("Example.Show.2015.S02E02.mkv")
        try video(a)
        try video(b, size: 1_110_000)
        let database = root.appendingPathComponent("library.sqlite")
        let store = LibraryFolderStore(databaseURL: database)
        try await store.add(folder)
        _ = try await store.scan()
        let first = try await store.indexedVideos()
        let show = try XCTUnwrap(first.first?.showID)
        let original = try XCTUnwrap(first.first { $0.episodeNumber == 2 })
        XCTAssertEqual(Set(first.compactMap(\.showID)), [show])
        XCTAssertTrue(first.allSatisfy { $0.showYear == 2024 })
        let pool = try LibraryDatabase(url: database, migrator: LibrarySchema.migrator).pool
        try await store.setAutoDeleteMasterEnabled(true)
        let candidate = try await store.autoDeleteCandidate(path: a.path)
        try await store.enableAutoDelete(try XCTUnwrap(candidate))
        let before = try await pool.read { try LibraryAutoDeleteState.load($0) }
        try await pool.write { db in
            try db.execute(sql: "INSERT INTO playback_state(media_file_id,position,duration,updated_at) VALUES(?,55,1000,1)",
                           arguments: [original.id])
        }
        try FileManager.default.moveItem(at: b, to: corrected)
        _ = try await store.scan()
        let renamed = try await store.indexedVideos()
        XCTAssertEqual(renamed.count, 2)
        XCTAssertEqual(Set(renamed.map(\.id)), Set(first.map(\.id)))
        XCTAssertEqual(Set(renamed.compactMap(\.showID)), [show])
        XCTAssertTrue(renamed.allSatisfy { $0.showYear == 2015 })
        let recovered = try XCTUnwrap(renamed.first { $0.id == original.id })
        XCTAssertEqual(recovered.itemID, original.itemID)
        XCTAssertEqual(recovered.resumePosition, 55)
        let after = try await pool.read { try LibraryAutoDeleteState.load($0) }
        XCTAssertEqual(after.rules.first?.id, before.rules.first?.id)
        XCTAssertEqual(after.rules.first?.scope, before.rules.first?.scope)
        _ = try await store.scan()
        let repeated = try await store.indexedVideos()
        XCTAssertEqual(Set(repeated.compactMap(\.showID)), [show])
        XCTAssertTrue(repeated.allSatisfy { $0.showYear == 2015 })
    }

    func testYearCorrectionRespectsProtectedMetadataAndExplicitConflicts() async throws {
        for protectedMetadata in [true, false] {
            let (root, folder) = try fixture()
            let dir = folder.appendingPathComponent("Example Show")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
            let a = dir.appendingPathComponent("Example Show S02E01.mkv")
            let b = dir.appendingPathComponent("Example.Show.2024.S02E02.mkv")
            let corrected = dir.appendingPathComponent("Example.Show.2015.S02E02.mkv")
            try video(a)
            try video(b, size: 1_110_000)
            if !protectedMetadata {
                try video(dir.appendingPathComponent("Example.Show.2024.S02E03.mkv"), size: 1_120_000)
            }
            let database = root.appendingPathComponent("library.sqlite")
            let store = LibraryFolderStore(databaseURL: database)
            try await store.add(folder)
            _ = try await store.scan()
            let first = try await store.indexedVideos()
            let show = try XCTUnwrap(first.first?.showID)
            XCTAssertEqual(Set(first.compactMap(\.showID)), [show])
            if protectedMetadata {
                let pool = try LibraryDatabase(url: database, migrator: LibrarySchema.migrator).pool
                try await pool.write { db in
                    try db.execute(sql: "UPDATE show SET overview='Protected metadata' WHERE id=?", arguments: [show])
                }
            }
            try FileManager.default.moveItem(at: b, to: corrected)
            _ = try await store.scan()
            let rows = try await store.indexedVideos()
            XCTAssertEqual(Set(rows.compactMap(\.showID)).count, 2)
            XCTAssertEqual(rows.first { $0.episodeNumber == 1 }?.showYear, 2024)
            XCTAssertEqual(rows.first { $0.episodeNumber == 2 }?.showYear, 2015)
        }
    }

    func testYearOnOneEpisodeInSameFolderDoesNotSplitShow() async throws {
        let (root, folder) = try fixture()
        let series = folder.appendingPathComponent("Example Show")
        try FileManager.default.createDirectory(at: series, withIntermediateDirectories: false)
        try video(series.appendingPathComponent("Example Show S02E06 1080p WEB-DL x265.mkv"))
        try video(series.appendingPathComponent("Example.Show.2024.S02E07.1080p.HEVC.x265.mkv"), size: 1_150_000)
        try video(series.appendingPathComponent("Example Show S02E08 1080p WEB-DL x265.mkv"), size: 1_200_000)
        let store = LibraryFolderStore(databaseURL: root.appendingPathComponent("library.sqlite"))
        try await store.add(folder)
        _ = try await store.scan()
        let rows = try await store.indexedVideos()
        XCTAssertEqual(rows.count, 3)
        XCTAssertEqual(Set(rows.compactMap(\.showID)).count, 1)
        XCTAssertTrue(rows.allSatisfy { $0.showYear == 2024 })
        let before = Set(rows.map(\.id))
        _ = try await store.scan()
        let repeated = try await store.indexedVideos()
        XCTAssertEqual(Set(repeated.map(\.id)), before)
        XCTAssertEqual(Set(repeated.compactMap(\.showID)), Set(rows.compactMap(\.showID)))
    }

    func testLaterDatedSiblingAndLegacySplitRetainExistingShowAndRule() async throws {
        let (root, folder) = try fixture()
        let series = folder.appendingPathComponent("Example Show")
        try FileManager.default.createDirectory(at: series, withIntermediateDirectories: false)
        let a = series.appendingPathComponent("Example Show S02E01.mkv")
        let b = series.appendingPathComponent("Example Show S02E02.mkv")
        let c = series.appendingPathComponent("Example Show S02E03.mkv")
        let d = series.appendingPathComponent("Example.Show.2024.S02E04.mkv")
        try video(a)
        try video(b, size: 1_110_000)
        try video(c, size: 1_120_000)
        let url = root.appendingPathComponent("library.sqlite")
        let store = LibraryFolderStore(databaseURL: url)
        try await store.add(folder)
        _ = try await store.scan()
        let first = try await store.indexedVideos()
        let show = try XCTUnwrap(first.first?.showID)
        let pool = try LibraryDatabase(url: url, migrator: LibrarySchema.migrator).pool
        try await store.setAutoDeleteMasterEnabled(true)
        let candidate = try await store.autoDeleteCandidate(path: a.path)
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        try await store.enableAutoDelete(try XCTUnwrap(candidate), now: now)
        try await store.setWatched(first.filter { ($0.episodeNumber ?? 0) <= 2 }.map(\.id), watched: true, now: now)
        let oldState = try await pool.read { try LibraryAutoDeleteState.load($0) }
        XCTAssertFalse(oldState.pending.isEmpty)

        try video(d, size: 1_130_000)
        _ = try await store.scan()
        let extended = try await store.indexedVideos()
        XCTAssertEqual(Set(extended.compactMap(\.showID)), [show])
        let fourth = try XCTUnwrap(extended.first { $0.episodeNumber == 4 })
        let fourthItem = try XCTUnwrap(fourth.itemID)
        // Recreate a split from the old code while preserving the original
        // exact media/item identity and independent playback data.
        try await pool.write { db in
            try db.execute(sql: "UPDATE show SET year=NULL WHERE id=?", arguments: [show])
            try db.execute(sql: "INSERT INTO show(title,year,local_group_key) VALUES('Example Show',2024,?)",
                           arguments: ["example show\\u{0}2024"])
            let split = db.lastInsertedRowID
            try db.execute(sql: "UPDATE item SET show_id=? WHERE id=?", arguments: [split,fourthItem])
            try db.execute(sql: "INSERT INTO playback_state(media_file_id,position,duration,updated_at) VALUES(?,55,1000,1)",
                           arguments: [fourth.id])
        }
        _ = try await store.scan()
        let repaired = try await store.indexedVideos()
        XCTAssertEqual(repaired.count, 4)
        XCTAssertEqual(Set(repaired.compactMap(\.showID)), [show])
        XCTAssertEqual(Set(repaired.map(\.id)), Set(extended.map(\.id)))
        let recovered = try XCTUnwrap(repaired.first { $0.id == fourth.id })
        XCTAssertEqual(recovered.itemID, fourthItem)
        XCTAssertEqual(recovered.resumePosition, 55)
        let state = try await pool.read { try LibraryAutoDeleteState.load($0) }
        XCTAssertEqual(state.rules.first?.id, oldState.rules.first?.id)
        XCTAssertEqual(state.rules.first?.scope, oldState.rules.first?.scope)
        for request in oldState.pending {
            let retained = try XCTUnwrap(state.pending.first { $0.id == request.id })
            XCTAssertEqual(retained.due, request.due)
        }
    }

    func testYearlessSiblingRetainsPreviouslyDatedShowAndRule() async throws {
        let (root, folder) = try fixture()
        let series = folder.appendingPathComponent("Example Show")
        try FileManager.default.createDirectory(at: series, withIntermediateDirectories: false)
        let a = series.appendingPathComponent("Example.Show.2024.S02E01.mkv")
        let b = series.appendingPathComponent("Example.Show.2024.S02E02.mkv")
        let c = series.appendingPathComponent("Example Show S02E03.mkv")
        try video(a)
        try video(b, size: 1_110_000)
        let url = root.appendingPathComponent("library.sqlite")
        let store = LibraryFolderStore(databaseURL: url)
        try await store.add(folder)
        _ = try await store.scan()
        let first = try await store.indexedVideos()
        let show = try XCTUnwrap(first.first?.showID)
        try await store.setAutoDeleteMasterEnabled(true)
        let candidate = try await store.autoDeleteCandidate(path: a.path)
        try await store.enableAutoDelete(try XCTUnwrap(candidate))
        try await store.setWatched(first.map(\.id), watched: true)
        let pool = try LibraryDatabase(url: url, migrator: LibrarySchema.migrator).pool
        let old = try await pool.read { try LibraryAutoDeleteState.load($0) }
        XCTAssertFalse(old.pending.isEmpty)
        try video(c, size: 1_120_000)
        _ = try await store.scan()
        let rows = try await store.indexedVideos()
        XCTAssertEqual(rows.count, 3)
        XCTAssertEqual(Set(rows.compactMap(\.showID)), [show])
        let updated = try await pool.read { try LibraryAutoDeleteState.load($0) }
        XCTAssertEqual(updated.rules.first?.scope, old.rules.first?.scope)
        for request in old.pending where request.eligibility.episode == 1 {
            XCTAssertEqual(updated.pending.first { $0.id == request.id }?.due, request.due)
        }
        try video(series.appendingPathComponent("Example Show S02E04.mkv"), size: 1_130_000)
        _ = try await store.scan()
        let next = try await store.indexedVideos()
        XCTAssertEqual(next.count, 4)
        XCTAssertEqual(Set(next.compactMap(\.showID)), [show])
        let retained = try await pool.read { try LibraryAutoDeleteState.load($0) }
        XCTAssertEqual(retained.rules.first?.scope, old.rules.first?.scope)
        for request in old.pending where request.eligibility.episode == 1 {
            XCTAssertEqual(retained.pending.first { $0.id == request.id }?.due, request.due)
        }
        // An explicitly conflicting year must still stay separate.
        try video(series.appendingPathComponent("Example.Show.2015.S02E05.mkv"), size: 1_140_000)
        _ = try await store.scan()
        let conflict = try await store.indexedVideos()
        XCTAssertEqual(Set(conflict.filter { ($0.episodeNumber ?? 0) < 5 }.compactMap(\.showID)), [show])
        XCTAssertNotEqual(conflict.first { $0.episodeNumber == 5 }?.showID, show)
    }

    func testSiblingYearGroupingDoesNotMergeConflictingOrAmbiguousShows() async throws {
        let (root, folder) = try fixture()
        let cases: [(String, [String], Int)] = [
            ("DifferentYears", ["DifferentYears S02E01.mkv", "DifferentYears.2015.S02E02.mkv", "DifferentYears.2024.S02E03.mkv"], 3),
            ("Overlap", ["Overlap S02E01.mkv", "Overlap.2024.S02E01.mkv", "Overlap.2024.S02E02.mkv"], 2),
            ("NotAdjacent", ["NotAdjacent S02E01.mkv", "NotAdjacent.2024.S02E09.mkv"], 2),
            ("Noncontiguous", ["Noncontiguous S02E03E05.mkv", "Noncontiguous.2024.S02E04.mkv", "Noncontiguous.2024.S02E05.mkv"], 2),
            ("ContiguousOverlap", ["ContiguousOverlap S02E03E04.mkv", "ContiguousOverlap.2024.S02E04.mkv", "ContiguousOverlap.2024.S02E05.mkv"], 2),
            ("NoncontiguousAdjacent", ["NoncontiguousAdjacent S02E03E05.mkv", "NoncontiguousAdjacent.2024.S02E04.mkv"], 1),
            ("ContiguousAdjacent", ["ContiguousAdjacent S02E03E04.mkv", "ContiguousAdjacent.2024.S02E05.mkv"], 1),
        ]
        var size: UInt64 = 1_100_000
        for (dir, files, _) in cases {
            let destination = folder.appendingPathComponent(dir)
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
            for file in files {
                size += 1
                try video(destination.appendingPathComponent(file), size: size)
            }
        }
        for (dir, file) in [("OtherFolderA", "CrossFolder S02E01.mkv"), ("OtherFolderB", "CrossFolder.2024.S02E02.mkv")] {
            let destination = folder.appendingPathComponent(dir)
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
            size += 1
            try video(destination.appendingPathComponent(file), size: size)
        }
        let store = LibraryFolderStore(databaseURL: root.appendingPathComponent("library.sqlite"))
        try await store.add(folder)
        _ = try await store.scan()
        let rows = try await store.indexedVideos()
        for (dir, files, expected) in cases {
            let members = rows.filter { $0.relativePath.hasPrefix(dir + "/") }
            XCTAssertEqual(members.count, files.count)
            XCTAssertEqual(Set(members.compactMap(\.showID)).count, expected, dir)
        }
        let cross = rows.filter { $0.relativePath.hasPrefix("OtherFolder") }
        XCTAssertEqual(Set(cross.compactMap(\.showID)).count, 2)
    }

    func testSiblingYearGroupingPreservesIndependentlyEnrolledOrLockedShow() async throws {
        let (root, folder) = try fixture()
        let series = folder.appendingPathComponent("Example Show")
        try FileManager.default.createDirectory(at: series, withIntermediateDirectories: false)
        let a = series.appendingPathComponent("Example Show S02E01.mkv")
        let b = series.appendingPathComponent("Example.Show.2024.S02E02.mkv")
        try video(a)
        try video(b, size: 1_110_000)
        let url = root.appendingPathComponent("library.sqlite")
        let store = LibraryFolderStore(databaseURL: url)
        try await store.add(folder)
        _ = try await store.scan()
        let initial = try await store.indexedVideos()
        let target = try XCTUnwrap(initial.first { $0.episodeNumber == 1 })
        let source = try XCTUnwrap(initial.first { $0.episodeNumber == 2 })
        let targetID = try XCTUnwrap(target.showID)
        let sourceItem = try XCTUnwrap(source.itemID)
        let pool = try LibraryDatabase(url: url, migrator: LibrarySchema.migrator).pool
        let split = try await pool.write { db in
            try db.execute(sql: "UPDATE show SET year=NULL WHERE id=?", arguments: [targetID])
            try db.execute(sql: "INSERT INTO show(title,year,local_group_key) VALUES('Example Show',2024,?)",
                           arguments: ["example show\\u{0}2024"])
            let id = db.lastInsertedRowID
            try db.execute(sql: "UPDATE item SET show_id=?, locked=1 WHERE id=?", arguments: [id, sourceItem])
            return id
        }
        _ = try await store.scan()
        let protected = try await store.indexedVideos()
        XCTAssertEqual(Set(protected.compactMap(\.showID)), [targetID, split])
        try await pool.write { try $0.execute(sql: "UPDATE item SET locked=0 WHERE id=?", arguments: [sourceItem]) }
        try await store.setAutoDeleteMasterEnabled(true)
        let candidate = try await store.autoDeleteCandidate(path: b.path)
        try await store.enableAutoDelete(try XCTUnwrap(candidate))
        _ = try await store.scan()
        let enrolled = try await store.indexedVideos()
        XCTAssertEqual(Set(enrolled.compactMap(\.showID)), [targetID, split])
        let state = try await pool.read { try LibraryAutoDeleteState.load($0) }
        XCTAssertEqual(state.rules.first?.scope.showID, split)
    }

    func testWalkerHonorsUserFolderAndSkipRules() throws {
        let (root, folder) = try fixture()
        for name in ["Extras", "Ignore", ".hidden", "Bundle.app", "Nested"] {
            let dir = folder.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
            try video(dir.appendingPathComponent("film.mkv"))
        }
        try Data().write(to: folder.appendingPathComponent("Ignore/.vidpignore"))
        try video(folder.appendingPathComponent("Film.MP4"))
        try video(folder.appendingPathComponent("clip-sample.mkv"))
        try video(folder.appendingPathComponent("Tiny.mov"), size: 20)
        try video(folder.appendingPathComponent("partial.mp4.part"))
        try video(root.appendingPathComponent("Outside.mp4"))
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("shortcut.mp4"),
                                                   withDestinationURL: root.appendingPathComponent("Outside.mp4"))
        let result = try LibraryScanWalk.walk(.init(id: 1, url: folder, volume: nil), control: LibraryScanControl())
        XCTAssertTrue(result.complete)
        XCTAssertEqual(Set(result.files.map(\.path)), ["Film.MP4", "Nested/film.mkv"])
        XCTAssertTrue(result.files.allSatisfy { $0.fingerprint != nil })
    }

    func testIndexedBrowseKeepsOnlyRegisteredPresentAndOfflineFiles() async throws {
        let (root, folder) = try fixture()
        let database = root.appendingPathComponent("library.sqlite")
        let store = LibraryFolderStore(databaseURL: database)
        try await store.add(folder)
        for path in ["Dune (2021).mkv", "Offline.mkv", "Missing.mkv"] {
            try video(folder.appendingPathComponent(path))
        }
        _ = try await store.scan()
        let pool = try LibraryDatabase(url: database, migrator: LibrarySchema.migrator).pool
        try await pool.write { db in
            try db.execute(sql: """
                UPDATE media_file SET state = 'offline' WHERE rel_path = 'Offline.mkv';
                UPDATE media_file SET state = 'missing' WHERE rel_path = 'Missing.mkv';
                INSERT INTO media_file (rel_path, state, added_at) VALUES ('/tmp/Standalone.mkv', 'present', 0);
                """)
        }
        let rows = try await store.indexedVideos()
        XCTAssertEqual(Set(rows.map(\.relativePath)), ["Dune (2021).mkv", "Offline.mkv"])
        XCTAssertEqual(rows.first { $0.relativePath == "Dune (2021).mkv" }?.title, "Dune")
        XCTAssertEqual(rows.first { $0.relativePath == "Dune (2021).mkv" }?.year, 2021)
        XCTAssertEqual(rows.first { $0.relativePath == "Offline.mkv" }?.isOnline, false)
    }

    func testRecentDatePrefersFinderMetadataWithoutChangingImportDate() async throws {
        let (root, folder) = try fixture()
        let database = root.appendingPathComponent("library.sqlite")
        let store = LibraryFolderStore(databaseURL: database)
        try await store.add(folder)
        try video(folder.appendingPathComponent("Movie.mp4"))
        try video(folder.appendingPathComponent("No Date.mp4"))
        let pool = try LibraryDatabase(url: database, migrator: LibrarySchema.migrator).pool
        let row = try await pool.read { db -> (Int64, String, Data) in
            let row = try XCTUnwrap(Row.fetchOne(db, sql: "SELECT id, last_known_path, bookmark FROM library_folder"))
            return (row[0], row[1], row[2])
        }
        let walk = try LibraryScanWalk.walk(.init(id: row.0, url: folder, volume: nil), control: LibraryScanControl())
        let historical = Date(timeIntervalSince1970: 1_700_000_000)
        let imported = Date(timeIntervalSince1970: 1_760_000_000)
        let files = walk.files.map { file -> LibraryScanWalk.File in
            var file = file
            file.finderAddedAt = file.path == "Movie.mp4" ? historical.timeIntervalSince1970 : nil
            return file
        }
        let scan = LibraryScanWalk.Result(root: walk.root, reachable: true, complete: true, files: files)
        try await pool.write { db in
            _ = try LibraryScanIndex.apply([.init(result: scan, registeredPath: row.1, bookmark: row.2)],
                                           at: imported, in: db)
        }

        let indexed = try await store.indexedVideos()
        let withDate = try XCTUnwrap(indexed.first { $0.relativePath == "Movie.mp4" })
        let withoutDate = try XCTUnwrap(indexed.first { $0.relativePath == "No Date.mp4" })
        XCTAssertEqual(withDate.addedAt, imported)
        XCTAssertEqual(withDate.recentAddedAt, historical)
        XCTAssertEqual(withoutDate.recentAddedAt, imported)
    }

    func testNoKeyScanPersistsMoviesShowsSpecialsAndOtherVideos() async throws {
        let (root, folder) = try fixture()
        let database = root.appendingPathComponent("library.sqlite")
        let store = LibraryFolderStore(databaseURL: database)
        try await store.add(folder)
        let paths = ["Example.Movie.2024.mkv", "Example Show/Season 2/02 - Story.mkv",
                     "Example Show/S02/S02E03E05.mkv", "Example Show/Specials/E01.mkv",
                     "Home Videos/Family Vacation 2024.mkv"]
        for path in paths {
            let url = folder.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try video(url)
        }
        _ = try await store.scan()
        _ = try await store.scan() // Idempotent: no duplicate items, shows, or seasons.
        let pool = try LibraryDatabase(url: database, migrator: LibrarySchema.migrator).pool
        try await pool.read { db in
            XCTAssertEqual(try String.fetchAll(db, sql: "SELECT kind FROM item ORDER BY kind"),
                           ["episode", "episode", "episode", "movie", "other"])
            XCTAssertEqual(try String.fetchAll(db, sql: "SELECT title FROM show"), ["Example Show"])
            XCTAssertEqual(try Int.fetchAll(db, sql: "SELECT number FROM season ORDER BY number"), [0, 2])
            let entry = try XCTUnwrap(Row.fetchOne(db, sql: """
                SELECT i.season_number, i.episode_number, i.episode_end, m.parsed
                FROM media_file m JOIN item i ON i.id = m.item_id WHERE m.rel_path LIKE '%S02E03E05.mkv'
                """))
            XCTAssertEqual(entry["season_number"] as Int?, 2)
            XCTAssertEqual(entry["episode_number"] as Int?, 3)
            XCTAssertNil(entry["episode_end"] as Int?)
            let json: String = entry["parsed"]
            let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
            XCTAssertEqual(payload["episodes"] as? [Int], [3, 5])
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM item WHERE match_state = 'needs_review'"), 0)
        }
    }

    func testNoKeyMixedScanDistinguishesMoviesFromNumericClipsAndExtras() async throws {
        let (root, folder) = try fixture()
        let database = root.appendingPathComponent("library.sqlite")
        let store = LibraryFolderStore(databaseURL: database)
        try await store.add(folder)
        let expected = [
            "1917 (2019).mkv": "movie",
            "Dune (2021).mkv": "movie",
            "Dune (2021) trailer.mkv": "other",
            "Dune (2021) [1080p] TV Spot.mkv": "other",
            "The Long Long Trailer (1954).mkv": "movie",
            "300 (2006) [1080p].mkv": "movie",
            "300 (2006).mkv": "movie",
            "300 (2006) trailer.mkv": "other",
            "300.2006.mkv": "other",
            "1917.mkv": "other",
            "00042.mkv": "other",
            "Home Videos/300 (2006).mkv": "other",
        ]
        for (index, path) in expected.keys.sorted().enumerated() {
            let url = folder.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try video(url, size: 1_100_000 + UInt64(index))
        }
        _ = try await store.scan()
        let pool = try LibraryDatabase(url: database, migrator: LibrarySchema.migrator).pool
        try await pool.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT m.rel_path, i.kind FROM media_file m JOIN item i ON i.id = m.item_id
                """)
            let actual = Dictionary(uniqueKeysWithValues: rows.map { ($0["rel_path"] as String, $0["kind"] as String) })
            XCTAssertEqual(actual, expected)
        }
    }

    func testNoKeyScanRespectsFolderHintAndLockedMetadata() async throws {
        let (root, folder) = try fixture()
        let database = root.appendingPathComponent("library.sqlite")
        let store = LibraryFolderStore(databaseURL: database)
        try await store.add(folder)
        try video(folder.appendingPathComponent("Film.mkv"))
        try video(folder.appendingPathComponent("Show.S02E03.mkv"), size: 1_200_000)
        _ = try await store.scan()
        let pool = try LibraryDatabase(url: database, migrator: LibrarySchema.migrator).pool
        try await pool.write { db in
            try db.execute(sql: """
                UPDATE item SET title = 'Manual choice', locked = 1, match_state = 'manual'
                WHERE kind = 'movie';
                UPDATE library_folder SET content_hint = 'other';
                """)
        }
        _ = try await store.scan()
        try await pool.read { db in
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT title FROM item WHERE kind = 'movie'"), "Manual choice")
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM item WHERE kind = 'other'"), 1)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM show"), 0)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM season"), 0)
        }
    }

    func testCaptureTimestampUpgradeReclassifiesUnchangedFileAndPreservesHistory() async throws {
        let (root, folder) = try fixture()
        let database = root.appendingPathComponent("library.sqlite")
        let store = LibraryFolderStore(databaseURL: database)
        try await store.add(folder)
        let capture = "Screen Recording 2024-04-30 at 9.12.34 PM.mov"
        let lockedCapture = "Screen Recording 2024-04-30 at 10.12.34 PM.mov"
        let episode = "Screen Recording S01E01.mkv"
        let dated = "Example Broadcast.2024.04.30.mkv"
        let expected = [capture: "other", lockedCapture: "other", episode: "episode", dated: "episode", "Example Film (2024).mov": "movie"]
        for (index, path) in expected.keys.sorted().enumerated() {
            try video(folder.appendingPathComponent(path), size: 1_100_000 + UInt64(index))
        }
        _ = try await store.scan()
        let pool = try LibraryDatabase(url: database, migrator: LibrarySchema.migrator).pool
        let identifiers = try await pool.write { db -> (Int64, Int64) in
            let rows = try Row.fetchAll(db, sql: "SELECT m.rel_path, i.kind FROM media_file m JOIN item i ON i.id = m.item_id")
            XCTAssertEqual(Dictionary(uniqueKeysWithValues: rows.map { ($0["rel_path"] as String, $0["kind"] as String) }), expected)
            let row = try XCTUnwrap(Row.fetchOne(db, sql: "SELECT id, item_id, local_grouping_context FROM media_file WHERE rel_path = ?", arguments: [capture]))
            let id: Int64 = row["id"]
            let item: Int64 = row["item_id"]
            let context: String = row["local_grouping_context"]
            XCTAssertTrue(context.hasPrefix("4"))
            // Reproduce the previous parser's persisted episode inference.
            try db.execute(sql: "INSERT INTO show (title, local_group_key) VALUES ('Old capture show', 'old-capture')")
            let obsoleteShow = db.lastInsertedRowID
            try db.execute(sql: "UPDATE item SET kind = 'episode', show_id = ?, release_date = '2024-04-30', match_state = 'unmatched' WHERE id = ?", arguments: [obsoleteShow, item])
            try db.execute(sql: "UPDATE media_file SET local_grouping_context = ? WHERE id = ?", arguments: ["3" + context.dropFirst(), id])
            try db.execute(sql: "INSERT INTO playback_state (media_file_id, position, updated_at) VALUES (?, 42, 0)", arguments: [id])
            try db.execute(sql: "UPDATE item SET title = 'Manual capture choice', locked = 1, match_state = 'manual' WHERE id = (SELECT item_id FROM media_file WHERE rel_path = ?)", arguments: [lockedCapture])
            return (id, item)
        }
        _ = try await store.scan()
        try await pool.read { db in
            let row = try XCTUnwrap(Row.fetchOne(db, sql: """
                SELECT m.id, m.item_id, m.local_grouping_context, i.kind, i.title, i.show_id, i.release_date, i.match_state, p.position
                FROM media_file m JOIN item i ON i.id = m.item_id
                LEFT JOIN playback_state p ON p.media_file_id = m.id WHERE m.rel_path = ?
                """, arguments: [capture]))
            XCTAssertEqual(row["id"] as Int64, identifiers.0)
            XCTAssertEqual(row["item_id"] as Int64, identifiers.1)
            XCTAssertEqual(row["kind"] as String, "other")
            XCTAssertEqual(row["title"] as String, "Screen Recording")
            XCTAssertNil(row["show_id"] as Int64?)
            XCTAssertNil(row["release_date"] as String?)
            XCTAssertEqual(row["match_state"] as String, "other")
            XCTAssertEqual(row["position"] as Double?, 42)
            XCTAssertTrue((row["local_grouping_context"] as String).hasPrefix("4"))
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM show WHERE local_group_key = 'old-capture'"), 0)
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT title FROM item WHERE locked = 1"), "Manual capture choice")
        }
    }

    func testParserUpgradeReparsesIndexedSeriesWithoutLosingProgress() async throws {
        let (root, _) = try fixture()
        let folder = root.appendingPathComponent("TV Shows")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let database = root.appendingPathComponent("library.sqlite")
        let store = LibraryFolderStore(databaseURL: database)
        try await store.add(folder)
        let filename = "Example Show 2099 2026 S01E01.mkv"
        try video(folder.appendingPathComponent(filename))
        _ = try await store.scan()
        let pool = try LibraryDatabase(url: database, migrator: LibrarySchema.migrator).pool
        let mediaID = try await pool.write { db in
            let id = try XCTUnwrap(Int64.fetchOne(db, sql: "SELECT id FROM media_file"))
            try db.execute(sql: "UPDATE media_file SET local_grouping_context = 'legacy'")
            try db.execute(sql: "UPDATE item SET year = 2099")
            try db.execute(sql: "UPDATE show SET title = 'Example Show', year = 2099, local_group_key = 'old'")
            try db.execute(sql: "INSERT INTO playback_state (media_file_id, position, updated_at) VALUES (?, 42, 0)", arguments: [id])
            return id
        }
        _ = try await store.scan()
        try await pool.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT m.id AS media_id, s.title AS show_title,
                       COALESCE(s.year, i.year) AS display_year, p.position
                FROM media_file m
                JOIN item i ON i.id = m.item_id
                JOIN show s ON s.id = i.show_id
                LEFT JOIN playback_state p ON p.media_file_id = m.id
                """)
            XCTAssertEqual(rows.count, 1)
            let row = try XCTUnwrap(rows.first)
            XCTAssertEqual(row["media_id"] as Int64, mediaID)
            XCTAssertEqual(row["show_title"] as String, "Example Show 2099")
            XCTAssertEqual(row["display_year"] as Int?, 2026)
            XCTAssertEqual(row["position"] as Double?, 42)
        }
    }

    func testCalendarYearRolloverReparsesUnchangedLocalInferenceWithoutLosingProgress() async throws {
        let (root, folder) = try fixture()
        let database = root.appendingPathComponent("library.sqlite")
        let store = LibraryFolderStore(databaseURL: database)
        try await store.add(folder)
        for (index, name) in ["Example", "Manual", "Locked"].enumerated() {
            try video(folder.appendingPathComponent("\(name) (2027).mkv"), size: 1_100_000 + UInt64(index))
        }
        let pool = try LibraryDatabase(url: database, migrator: LibrarySchema.migrator).pool
        let registered = try await pool.read { db -> (Int64, String, Data, String?) in
            let row = try XCTUnwrap(Row.fetchOne(db, sql: "SELECT id, last_known_path, bookmark, volume_uuid FROM library_folder"))
            return (row[0], row[1], row[2], row[3])
        }
        let result = try LibraryScanWalk.walk(
            .init(id: registered.0, url: URL(fileURLWithPath: registered.1), volume: registered.3),
            control: LibraryScanControl())
        let input = LibraryScanIndex.Input(result: result, registeredPath: registered.1, bookmark: registered.2)
        let calendar = Calendar(identifier: .gregorian)
        let previousYear = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 31, hour: 12)))
        let newYear = try XCTUnwrap(calendar.date(from: DateComponents(year: 2027, month: 1, day: 1, hour: 12)))
        let (mediaID, previousContext) = try await pool.write { db -> (Int64, String) in
            _ = try LibraryScanIndex.apply([input], at: previousYear, in: db)
            let row = try XCTUnwrap(Row.fetchOne(db, sql: """
                SELECT m.id, m.local_grouping_context, i.title, i.year
                FROM media_file m JOIN item i ON i.id = m.item_id WHERE m.rel_path = 'Example (2027).mkv'
                """))
            XCTAssertEqual(row["title"] as String, "Example (2027)")
            XCTAssertNil(row["year"] as Int?)
            let id: Int64 = row["id"]
            try db.execute(sql: "INSERT INTO playback_state (media_file_id, position, updated_at) VALUES (?, 42, 0)", arguments: [id])
            try db.execute(sql: "UPDATE item SET title = 'Manual choice', year = 2030, match_state = 'manual' WHERE title = 'Manual (2027)'")
            try db.execute(sql: "UPDATE item SET title = 'Locked choice', year = 2031, locked = 1 WHERE title = 'Locked (2027)'")
            return (id, row["local_grouping_context"])
        }
        try await pool.write { db in
            // The exact same discovery snapshot (including path, mtime and fingerprint) is reused.
            _ = try LibraryScanIndex.apply([input], at: newYear, in: db)
            let row = try XCTUnwrap(Row.fetchOne(db, sql: """
                SELECT m.id, m.local_grouping_context, i.title, i.year, p.position
                FROM media_file m JOIN item i ON i.id = m.item_id
                LEFT JOIN playback_state p ON p.media_file_id = m.id
                WHERE m.rel_path = 'Example (2027).mkv'
                """))
            XCTAssertEqual(row["id"] as Int64, mediaID)
            XCTAssertNotEqual(row["local_grouping_context"] as String, previousContext)
            XCTAssertEqual(row["title"] as String, "Example")
            XCTAssertEqual(row["year"] as Int?, 2027)
            XCTAssertEqual(row["position"] as Double?, 42)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT year FROM item WHERE title = 'Manual choice' AND match_state = 'manual'"), 2030)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT year FROM item WHERE title = 'Locked choice' AND locked = 1"), 2031)
        }
        LibraryInferenceYear.$snapshot.withValue(2026) {
            // HUD filename parsing intentionally remains independent of the library's year cutoff.
            XCTAssertEqual(MediaNameParser.parse(filename: "Example (2027).mkv").year, 2027)
        }
    }

    func testRegisteredVideoInspectionKeepsBookmarkScopeAndRejectsRemovedFile() async throws {
        let (root, folder) = try fixture()
        let file = folder.appendingPathComponent("Example Film (2024).mp4")
        try video(file)
        let store = LibraryFolderStore(databaseURL: root.appendingPathComponent("library.sqlite"))
        try await store.add(folder)
        _ = try await store.scan()
        let indexed = try await store.indexedVideos()
        let row = try XCTUnwrap(indexed.first)
        let result = try await store.inspectVideo(row) { url in
            FileManager.default.isReadableFile(atPath: url.path) ? url.lastPathComponent : nil
        }
        XCTAssertEqual(result, "Example Film (2024).mp4")
        try FileManager.default.removeItem(at: file)
        let missing = try await store.inspectVideo(row) { _ in "unexpected" }
        XCTAssertNil(missing)
    }

    func testTrackMetadataSurvivesReopenAndInvalidatesOnFileChange() async throws {
        let (root, folder) = try fixture()
        let file = folder.appendingPathComponent("Example Film (2024).mp4")
        try video(file)
        let dbURL = root.appendingPathComponent("library.sqlite")
        let store = LibraryFolderStore(databaseURL: dbURL)
        try await store.add(folder)
        _ = try await store.scan()
        let videos = try await store.indexedVideos()
        let first = try XCTUnwrap(videos.first)
        let metadata = LibraryFolderStore.TrackMetadata(audio: ["English", "Hindi"], subtitles: ["English"], duration: 3750.94,
                                                        width: 1920, height: 1080, videoCodec: "hevc", hdr: "PQ")
        let saved = try await store.saveTrackMetadata(metadata, for: first)
        XCTAssertTrue(saved)
        let reopened = LibraryFolderStore(databaseURL: dbURL)
        let reopenedRows = try await reopened.indexedVideos()
        XCTAssertEqual(reopenedRows.first?.trackMetadata, metadata)
        XCTAssertEqual(reopenedRows.first?.mediaDuration, 3750.94)
        XCTAssertNil(reopenedRows.first?.resumePosition)
        XCTAssertNil(reopenedRows.first?.lastPlayedAt)
        let legacy = LibraryFolderStore.TrackMetadata(audio: metadata.audio, subtitles: metadata.subtitles)
        let legacySaved = try await reopened.saveTrackMetadata(legacy, for: first)
        XCTAssertTrue(legacySaved)
        let failed: Double? = try await reopened.inspectVideo(first) { _ in nil }
        XCTAssertNil(failed)
        let cached = try await reopened.cachedTrackMetadata(for: first)
        XCTAssertEqual(cached, metadata)
        _ = try await reopened.scan()
        let unchanged = try await reopened.indexedVideos()
        XCTAssertEqual(unchanged.first?.trackMetadata, metadata)
        XCTAssertEqual(unchanged.first?.mediaDuration, 3750.94)
        try video(file, size: 1_200_000)
        let staleInspection: String? = try await reopened.inspectVideo(first) { _ in "unexpected" }
        XCTAssertNil(staleInspection, "Changed file before rescan must not be probed under the old indexed version")
        _ = try await reopened.scan()
        let changed = try await reopened.indexedVideos()
        XCTAssertNil(changed.first?.trackMetadata)
        XCTAssertNil(changed.first?.mediaDuration)
        let staleSave = try await reopened.saveTrackMetadata(metadata, for: first)
        XCTAssertFalse(staleSave)
    }

    func testMovePreservesMediaIDAndPlaybackPosition() async throws {
        let (root, folder) = try fixture()
        let database = root.appendingPathComponent("library.sqlite")
        let store = LibraryFolderStore(databaseURL: database)
        try await store.add(folder)
        let initial = folder.appendingPathComponent("Film.mp4")
        try video(initial)
        let report = try await store.scan()
        XCTAssertEqual(report.indexedFiles, 1)
        let pool = try LibraryDatabase(url: database, migrator: LibrarySchema.migrator).pool
        let mediaID = try await pool.write { db in
            let id = try XCTUnwrap(Int64.fetchOne(db, sql: "SELECT id FROM media_file"))
            try db.execute(sql: "INSERT INTO playback_state (media_file_id, position, updated_at) VALUES (?, 42, 0)",
                           arguments: [id])
            return id
        }

        let renamed = folder.appendingPathComponent("Moved.mp4")
        try FileManager.default.moveItem(at: initial, to: renamed)
        _ = try await store.scan()
        try await pool.read { db in
            XCTAssertEqual(try String.fetchAll(db, sql: "SELECT rel_path FROM media_file"), ["Moved.mp4"])
            XCTAssertEqual(try Int64.fetchOne(db, sql: "SELECT media_file_id FROM playback_state"), mediaID)
            XCTAssertEqual(try Double.fetchOne(db, sql: "SELECT position FROM playback_state"), 42)
        }
    }

    func testContinueWatchingRemovePreservesProgressAndMarkWatchedClearsIt() async throws {
        let (root, folder) = try fixture()
        let dbURL = root.appendingPathComponent("library.sqlite")
        let store = LibraryFolderStore(databaseURL: dbURL)
        try await store.add(folder)
        let file = folder.appendingPathComponent("Example (2024).mkv")
        try video(file)
        _ = try await store.scan()
        let pool = try LibraryDatabase(url: dbURL, migrator: LibrarySchema.migrator).pool
        let history = LibraryPlaybackStore(pool: pool)
        try history.savePosition(for: file.path, position: 42, duration: 600, now: Date(timeIntervalSince1970: 10))
        let initial = try await store.indexedVideos()
        let id = try XCTUnwrap(initial.first?.id)
        try await store.updateContinueWatching(id, action: .remove, now: Date(timeIntervalSince1970: 20))
        let removed = try await LibraryFolderStore(databaseURL: dbURL).indexedVideos()
        XCTAssertEqual(removed.first?.resumePosition, 42)
        XCTAssertEqual(removed.first?.isWatched, false)
        XCTAssertEqual(removed.first?.isContinueWatchingDismissed, true)
        try history.savePosition(for: file.path, position: 65, duration: 600, now: Date(timeIntervalSince1970: 30))
        let resumed = try await store.indexedVideos()
        XCTAssertEqual(resumed.first?.isContinueWatchingDismissed, false)
        try await store.updateContinueWatching(id, action: .markWatched, now: Date(timeIntervalSince1970: 40))
        let watched = try await LibraryFolderStore(databaseURL: dbURL).indexedVideos()
        XCTAssertEqual(watched.first?.isWatched, true)
        XCTAssertEqual(watched.first?.resumePosition, 0)
        XCTAssertEqual(watched.first?.lastPlayedAt, Date(timeIntervalSince1970: 30))
        XCTAssertEqual(try history.position(for: file.path)?.position, 0)
        XCTAssertEqual(try history.position(for: file.path)?.watched, true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    }

    func testRenameWithAReplacementAtTheOldPathDoesNotTransferPlayback() async throws {
        let (root, folder) = try fixture()
        let dbURL = root.appendingPathComponent("library.sqlite")
        let store = LibraryFolderStore(databaseURL: dbURL)
        try await store.add(folder)
        let a = folder.appendingPathComponent("A.mp4")
        let b = folder.appendingPathComponent("B.mp4")
        try video(a)
        _ = try await store.scan()
        let pool = try LibraryDatabase(url: dbURL, migrator: LibrarySchema.migrator).pool
        let history = LibraryPlaybackStore(pool: pool)
        try history.savePosition(for: a.path, position: 42, duration: 600)
        try FileManager.default.moveItem(at: a, to: b)
        try video(a, size: 1_200_000)
        _ = try await store.scan()
        XCTAssertEqual(try history.position(for: b.path)?.resumePosition, 42)
        XCTAssertNil(try history.position(for: a.path))
    }

    func testDestinationOnlyScanReconcilesMoveOnTheNextFullScan() async throws {
        let (root, source) = try fixture()
        let destination = root.appendingPathComponent("Other")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let dbURL = root.appendingPathComponent("library.sqlite")
        let store = LibraryFolderStore(databaseURL: dbURL)
        try await store.add(source)
        try await store.add(destination)
        let folders = try await store.folders()
        let target = try XCTUnwrap(folders.first { $0.path == destination.path })
        let original = source.appendingPathComponent("Film.mp4")
        let moved = destination.appendingPathComponent("Film.mp4")
        try video(original)
        _ = try await store.scan()
        let pool = try LibraryDatabase(url: dbURL, migrator: LibrarySchema.migrator).pool
        let originalID = try await pool.read { db in try XCTUnwrap(Int64.fetchOne(db, sql: "SELECT id FROM media_file")) }
        let history = LibraryPlaybackStore(pool: pool)
        try history.savePosition(for: original.path, position: 42, duration: 600)
        try FileManager.default.moveItem(at: original, to: moved)
        _ = try await store.scan(target.id)
        _ = try await store.scan()
        XCTAssertEqual(try history.position(for: moved.path)?.resumePosition, 42)
        XCTAssertNil(try history.position(for: original.path))
        try await pool.read { db in
            XCTAssertEqual(try Int64.fetchAll(db, sql: "SELECT id FROM media_file"), [originalID])
        }
    }

    func testFullScanKeepsNewerHistoryFromAProvisionalDestination() async throws {
        let (root, source) = try fixture()
        let destination = root.appendingPathComponent("Other")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let dbURL = root.appendingPathComponent("library.sqlite")
        let store = LibraryFolderStore(databaseURL: dbURL)
        try await store.add(source)
        try await store.add(destination)
        let folders = try await store.folders()
        let target = try XCTUnwrap(folders.first { $0.path == destination.path })
        let original = source.appendingPathComponent("Film.mp4")
        let moved = destination.appendingPathComponent("Film.mp4")
        try video(original)
        _ = try await store.scan()
        let pool = try LibraryDatabase(url: dbURL, migrator: LibrarySchema.migrator).pool
        let history = LibraryPlaybackStore(pool: pool)
        try history.savePosition(for: original.path, position: 42, duration: 600, now: Date(timeIntervalSince1970: 10))
        try FileManager.default.moveItem(at: original, to: moved)
        _ = try await store.scan(target.id)
        try history.savePosition(for: moved.path, position: 90, duration: 600, now: Date(timeIntervalSince1970: 20))
        _ = try await store.scan()
        XCTAssertEqual(try history.position(for: moved.path)?.resumePosition, 90)
        try await pool.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM playback_state"), 1)
        }
    }

    func testCopyIsNotRecognizedAsMoveWhileTheOriginalRemains() async throws {
        let (root, source) = try fixture()
        let destination = root.appendingPathComponent("Other")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let dbURL = root.appendingPathComponent("library.sqlite")
        let store = LibraryFolderStore(databaseURL: dbURL)
        try await store.add(source)
        try await store.add(destination)
        let folders = try await store.folders()
        let target = try XCTUnwrap(folders.first { $0.path == destination.path })
        let original = source.appendingPathComponent("Film.mp4")
        let duplicate = destination.appendingPathComponent("Copy.mp4")
        try video(original)
        _ = try await store.scan()
        let pool = try LibraryDatabase(url: dbURL, migrator: LibrarySchema.migrator).pool
        let history = LibraryPlaybackStore(pool: pool)
        try history.savePosition(for: original.path, position: 42, duration: 600)
        try FileManager.default.copyItem(at: original, to: duplicate)
        _ = try await store.scan(target.id)
        _ = try await store.scan()
        XCTAssertEqual(try history.position(for: original.path)?.resumePosition, 42)
        XCTAssertNil(try history.position(for: duplicate.path))
    }

    func testDirectPlaybackAtMovedPathWinsOverOldResume() async throws {
        let (root, folder) = try fixture()
        let url = root.appendingPathComponent("library.sqlite")
        let index = LibraryFolderStore(databaseURL: url)
        try await index.add(folder)
        let a = folder.appendingPathComponent("A.mp4")
        let b = folder.appendingPathComponent("B.mp4")
        try video(a)
        _ = try await index.scan()
        let pool = try LibraryDatabase(url: url, migrator: LibrarySchema.migrator).pool
        let history = LibraryPlaybackStore(pool: pool)
        try history.savePosition(for: a.path, position: 42, duration: 600, now: Date(timeIntervalSince1970: 10))
        try history.saveTrack(for: a.path, track: .subtitle, id: 3, now: Date(timeIntervalSince1970: 11))
        try FileManager.default.moveItem(at: a, to: b)
        try history.savePosition(for: b.path, position: 82, duration: 600, now: Date(timeIntervalSince1970: 20))
        _ = try await index.scan()
        XCTAssertEqual(try history.position(for: b.path)?.resumePosition, 82)
        XCTAssertEqual(try history.position(for: b.path)?.subtitleTrackID, 3)
        try await pool.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM media_file"), 1)
        }
    }

    func testTrackOnlyProvisionalHistoryDoesNotResetResumeOrOtherTrack() async throws {
        let (root, source) = try fixture()
        let destination = root.appendingPathComponent("Destination")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let url = root.appendingPathComponent("library.sqlite")
        let index = LibraryFolderStore(databaseURL: url)
        try await index.add(source)
        try await index.add(destination)
        let folders = try await index.folders()
        let target = try XCTUnwrap(folders.first { $0.path == destination.path })
        let a = source.appendingPathComponent("A.mp4")
        let b = destination.appendingPathComponent("B.mp4")
        try video(a)
        _ = try await index.scan()
        let pool = try LibraryDatabase(url: url, migrator: LibrarySchema.migrator).pool
        let history = LibraryPlaybackStore(pool: pool)
        try history.savePosition(for: a.path, position: 42, duration: 600, now: Date(timeIntervalSince1970: 10))
        try history.saveTrack(for: a.path, track: .audio, id: 1, now: Date(timeIntervalSince1970: 40))
        try history.saveTrack(for: a.path, track: .subtitle, id: 3, now: Date(timeIntervalSince1970: 30))
        try FileManager.default.moveItem(at: a, to: b)
        _ = try await index.scan(target.id)
        try history.saveTrack(for: b.path, track: .audio, id: 2, now: Date(timeIntervalSince1970: 20))
        try history.saveTrack(for: b.path, track: .subtitle, id: 0, now: Date(timeIntervalSince1970: 45))
        _ = try await index.scan()
        let saved = try history.position(for: b.path)
        XCTAssertEqual(saved?.resumePosition, 42)
        XCTAssertEqual(saved?.audioTrackID, 1)
        XCTAssertEqual(saved?.subtitleTrackID, 0)
    }

    func testReturningOriginalAtTheSamePathMergesNewerDirectPlayback() async throws {
        let (root, folder) = try fixture()
        let database = root.appendingPathComponent("library.sqlite")
        let index = LibraryFolderStore(databaseURL: database)
        try await index.add(folder)
        let original = folder.appendingPathComponent("Film.mp4")
        let outside = root.appendingPathComponent("Outside.mp4")
        try video(original)
        _ = try await index.scan()
        let pool = try LibraryDatabase(url: database, migrator: LibrarySchema.migrator).pool
        let history = LibraryPlaybackStore(pool: pool)
        try history.savePosition(for: original.path, position: 42, duration: 600, now: Date(timeIntervalSince1970: 10))
        try history.saveTrack(for: original.path, track: .subtitle, id: 3, now: Date(timeIntervalSince1970: 11))

        try FileManager.default.moveItem(at: original, to: outside)
        _ = try await index.scan()
        XCTAssertNil(try history.position(for: original.path))
        try FileManager.default.moveItem(at: outside, to: original)
        let (fresh, _) = try history.bindPlayback(for: original.path)
        try history.savePosition(for: original.path, position: 82, duration: 600, now: Date(timeIntervalSince1970: 20), binding: fresh)
        _ = try await index.scan()

        let restored = try history.position(for: original.path)
        XCTAssertEqual(restored?.resumePosition, 82)
        XCTAssertNil(restored?.subtitleTrackID)
        try await pool.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM media_file"), 1)
        }
    }

    func testReturningOriginalDoesNotAbsorbAnInterveningReplacementHistory() async throws {
        let (root, folder) = try fixture()
        let database = root.appendingPathComponent("library.sqlite")
        let index = LibraryFolderStore(databaseURL: database)
        try await index.add(folder)
        let original = folder.appendingPathComponent("Film.mp4")
        let outside = root.appendingPathComponent("Outside.mp4")
        let replacement = root.appendingPathComponent("Other.mp4")
        try video(original)
        _ = try await index.scan()
        let pool = try LibraryDatabase(url: database, migrator: LibrarySchema.migrator).pool
        let history = LibraryPlaybackStore(pool: pool)
        try history.savePosition(for: original.path, position: 42, duration: 600, now: Date(timeIntervalSince1970: 10))
        try FileManager.default.moveItem(at: original, to: outside)
        _ = try await index.scan()
        try video(original, size: 1_200_000)
        let (fresh, _) = try history.bindPlayback(for: original.path)
        try history.savePosition(for: original.path, position: 82, duration: 600, now: Date(timeIntervalSince1970: 20), binding: fresh)
        try FileManager.default.moveItem(at: original, to: replacement)
        try FileManager.default.moveItem(at: outside, to: original)
        _ = try await index.scan()
        XCTAssertNil(try history.position(for: original.path)?.resumePosition)
    }

    func testOpeningReplacementBeforeRescanBindsPlaybackToTheNewMovie() async throws {
        let (root, folder) = try fixture()
        let database = root.appendingPathComponent("library.sqlite")
        let index = LibraryFolderStore(databaseURL: database)
        try await index.add(folder)
        let a = folder.appendingPathComponent("A.mp4")
        let b = folder.appendingPathComponent("B.mp4")
        try video(a)
        _ = try await index.scan()

        let pool = try LibraryDatabase(url: database, migrator: LibrarySchema.migrator).pool
        let history = LibraryPlaybackStore(pool: pool)
        try history.savePosition(for: a.path, position: 42, duration: 600, now: Date(timeIntervalSince1970: 10))
        try history.saveTrack(for: a.path, track: .subtitle, id: 3, now: Date(timeIntervalSince1970: 11))
        try FileManager.default.moveItem(at: a, to: b)
        try video(a, size: 1_200_000)

        let suite = "vidp-scanner-session-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let session = LibraryPlaybackSession(defaults: defaults, databaseURL: database)
        let loaded = expectation(description: "open replacement without old history")
        session.beginPlayback(path: a.path) { states in
            XCTAssertNil(states?[a.path])
            loaded.fulfill()
        }
        await fulfillment(of: [loaded], timeout: 3)
        session.savePosition(path: a.path, position: 82, duration: 600)
        session.saveTrack(path: a.path, track: .audio, id: 2)
        let flushed = expectation(description: "replacement checkpoint persisted")
        session.flush { flushed.fulfill() }
        await fulfillment(of: [flushed], timeout: 3)

        _ = try await index.scan()
        XCTAssertEqual(try history.position(for: b.path)?.resumePosition, 42)
        XCTAssertEqual(try history.position(for: b.path)?.subtitleTrackID, 3)
        XCTAssertEqual(try history.position(for: a.path)?.resumePosition, 82)
        XCTAssertEqual(try history.position(for: a.path)?.audioTrackID, 2)
        XCTAssertNil(try history.position(for: a.path)?.subtitleTrackID)

        // The scanner can absorb a temporary row while the player stays open.
        // Later checkpoints must still resolve to the replacement.
        session.savePosition(path: a.path, position: 102, duration: 600)
        let postScan = expectation(description: "checkpoint after rescan")
        session.flush { postScan.fulfill() }
        await fulfillment(of: [postScan], timeout: 3)
        XCTAssertEqual(try history.position(for: a.path)?.resumePosition, 102)
        XCTAssertEqual(try history.position(for: b.path)?.resumePosition, 42)
    }

    func testOpenSessionRebindsAfterTheScannerAbsorbsItsStandaloneRow() async throws {
        let (root, folder) = try fixture()
        let database = root.appendingPathComponent("library.sqlite")
        let index = LibraryFolderStore(databaseURL: database)
        try await index.add(folder)
        let original = folder.appendingPathComponent("Film.mp4")
        let outside = root.appendingPathComponent("Outside.mp4")
        try video(original)
        _ = try await index.scan()
        let pool = try LibraryDatabase(url: database, migrator: LibrarySchema.migrator).pool
        let history = LibraryPlaybackStore(pool: pool)
        try history.savePosition(for: original.path, position: 42, duration: 600, now: Date(timeIntervalSince1970: 10))
        try FileManager.default.moveItem(at: original, to: outside)
        _ = try await index.scan()
        try FileManager.default.moveItem(at: outside, to: original)

        let suite = "vidp-scanner-session-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let session = LibraryPlaybackSession(defaults: defaults, databaseURL: database)
        let loaded = expectation(description: "bind standalone before rescan")
        session.beginPlayback(path: original.path) { _ in loaded.fulfill() }
        await fulfillment(of: [loaded], timeout: 3)
        session.savePosition(path: original.path, position: 82, duration: 600)
        let first = expectation(description: "save standalone checkpoint")
        session.flush { first.fulfill() }
        await fulfillment(of: [first], timeout: 3)
        _ = try await index.scan()
        try await pool.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM media_file"), 1)
        }

        session.savePosition(path: original.path, position: 102, duration: 600)
        let second = expectation(description: "flush rebound checkpoint")
        session.flush { second.fulfill() }
        await fulfillment(of: [second], timeout: 3)
        XCTAssertEqual(try history.position(for: original.path)?.resumePosition, 102)
    }

    func testRemoveBeforeRescanKeepsReplacementAndMovedMovieHistoriesSeparate() async throws {
        let (root, folder) = try fixture()
        let database = root.appendingPathComponent("library.sqlite")
        let index = LibraryFolderStore(databaseURL: database)
        try await index.add(folder)
        let folders = try await index.folders()
        let folderID = try XCTUnwrap(folders.first?.id)
        let a = folder.appendingPathComponent("A.mp4")
        let b = folder.appendingPathComponent("B.mp4")
        try video(a)
        _ = try await index.scan()
        let pool = try LibraryDatabase(url: database, migrator: LibrarySchema.migrator).pool
        let history = LibraryPlaybackStore(pool: pool)
        let (original, _) = try history.bindPlayback(for: a.path)
        try history.savePosition(for: a.path, position: 42, duration: 600, binding: original)
        try history.saveTrack(for: a.path, track: .audio, id: 3, binding: original)
        try FileManager.default.moveItem(at: a, to: b)
        try video(a, size: 1_200_000)
        let (replacement, _) = try history.bindPlayback(for: a.path)
        try history.savePosition(for: a.path, position: 82, duration: 600, binding: replacement)

        try await index.remove(folderID)

        let (_, replacementState) = try history.bindPlayback(for: a.path)
        let (_, originalState) = try history.bindPlayback(for: b.path)
        XCTAssertEqual(replacementState?.resumePosition, 82)
        XCTAssertNil(replacementState?.audioTrackID)
        XCTAssertEqual(originalState?.resumePosition, 42)
        XCTAssertEqual(originalState?.audioTrackID, 3)
        try await pool.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM playback_state"), 2)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM library_folder"), 0)
        }
    }

    func testReaddingAndScanningBeforeOpenRecoversBothMovieHistories() async throws {
        let (root, folder) = try fixture()
        let database = root.appendingPathComponent("library.sqlite")
        let index = LibraryFolderStore(databaseURL: database)
        try await index.add(folder)
        let folders = try await index.folders()
        let folderID = try XCTUnwrap(folders.first?.id)
        let a = folder.appendingPathComponent("A.mp4")
        let b = folder.appendingPathComponent("B.mp4")
        try video(a)
        _ = try await index.scan()
        let pool = try LibraryDatabase(url: database, migrator: LibrarySchema.migrator).pool
        let history = LibraryPlaybackStore(pool: pool)
        let (original, _) = try history.bindPlayback(for: a.path)
        try history.savePosition(for: a.path, position: 42, duration: 600, binding: original)
        try history.saveTrack(for: a.path, track: .audio, id: 3, binding: original)
        try FileManager.default.moveItem(at: a, to: b)
        try video(a, size: 1_200_000)
        let (replacement, _) = try history.bindPlayback(for: a.path)
        try history.savePosition(for: a.path, position: 82, duration: 600, binding: replacement)

        try await index.remove(folderID)
        try await index.add(folder)
        _ = try await index.scan()

        // The scan itself must reattach the history, not opening the movie.
        XCTAssertEqual(try history.position(for: b.path)?.resumePosition, 42)
        XCTAssertEqual(try history.position(for: a.path)?.resumePosition, 82)

        let (_, replacementState) = try history.bindPlayback(for: a.path)
        let (_, originalState) = try history.bindPlayback(for: b.path)
        XCTAssertEqual(replacementState?.resumePosition, 82)
        XCTAssertNil(replacementState?.audioTrackID)
        XCTAssertEqual(originalState?.resumePosition, 42)
        XCTAssertEqual(originalState?.audioTrackID, 3)
        try await pool.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM playback_state"), 2)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM library_folder"), 1)
        }
    }

    func testReaddingDoesNotAssignRetainedHistoryWhenTwoDestinationsMatch() async throws {
        let (root, folder) = try fixture()
        let database = root.appendingPathComponent("library.sqlite")
        let index = LibraryFolderStore(databaseURL: database)
        try await index.add(folder)
        let folders = try await index.folders()
        let id = try XCTUnwrap(folders.first?.id)
        let a = folder.appendingPathComponent("A.mp4")
        let b = folder.appendingPathComponent("B.mp4")
        let c = folder.appendingPathComponent("C.mp4")
        try video(a)
        _ = try await index.scan()
        let pool = try LibraryDatabase(url: database, migrator: LibrarySchema.migrator).pool
        let history = LibraryPlaybackStore(pool: pool)
        try history.savePosition(for: a.path, position: 42, duration: 600)
        try FileManager.default.moveItem(at: a, to: b)
        try FileManager.default.copyItem(at: b, to: c)
        try video(a, size: 1_200_000)
        try await index.remove(id)
        try await index.add(folder)
        _ = try await index.scan()
        XCTAssertNil(try history.position(for: b.path))
        XCTAssertNil(try history.position(for: c.path))
        try await pool.read { db in
            XCTAssertEqual(try Double.fetchAll(db, sql: """
                SELECT p.position FROM playback_state p JOIN media_file m ON m.id = p.media_file_id
                WHERE m.playback_detached = 1
                """), [42])
        }
    }

    func testStaleScanDoesNotReplaceNewerQueueObservation() async throws {
        let (root, folder) = try fixture()
        let database = root.appendingPathComponent("library.sqlite")
        let index = LibraryFolderStore(databaseURL: database)
        try await index.add(folder)
        let a = folder.appendingPathComponent("A.mp4")
        try video(a)
        _ = try await index.scan()
        let pool = try LibraryDatabase(url: database, migrator: LibrarySchema.migrator).pool
        let history = LibraryPlaybackStore(pool: pool)
        let (original, _) = try history.bindPlayback(for: a.path)
        try history.savePosition(for: a.path, position: 42, duration: 600, binding: original)
        let row = try await pool.read { db -> (Int64, String, Data) in
            let row = try XCTUnwrap(Row.fetchOne(db, sql: "SELECT id, last_known_path, bookmark FROM library_folder"))
            return (row[0], row[1], row[2])
        }
        let scanRevision = try await pool.write { try LibraryPlaybackStore.nextObservationRevision(in: $0) }
        let captured = try LibraryScanWalk.walk(.init(id: row.0, url: folder, volume: nil), control: LibraryScanControl())
        try FileManager.default.moveItem(at: a, to: root.appendingPathComponent("Original.mp4"))
        try video(a, size: 1_200_000)
        let (replacement, _) = try history.bindPlayback(for: a.path)
        try history.savePosition(for: a.path, position: 82, duration: 600, binding: replacement)
        XCTAssertEqual(try history.positions(for: [a.path])[a.path]?.resumePosition, 82)
        try await pool.write { db in
            _ = try LibraryScanIndex.apply([.init(result: captured, registeredPath: row.1, bookmark: row.2)],
                                           observationRevision: scanRevision, in: db)
        }
        XCTAssertEqual(try history.positions(for: [a.path])[a.path]?.resumePosition, 82)
    }

    func testRestoredOriginalDoesNotDonateHistoryToADuplicate() async throws {
        let (root, folder) = try fixture()
        let database = root.appendingPathComponent("library.sqlite")
        let index = LibraryFolderStore(databaseURL: database)
        try await index.add(folder)
        let folders = try await index.folders()
        let folderID = try XCTUnwrap(folders.first?.id)
        let a = folder.appendingPathComponent("A.mp4")
        let b = folder.appendingPathComponent("B.mp4")
        let saved = root.appendingPathComponent("Original.mp4")
        try video(a)
        _ = try await index.scan()
        let pool = try LibraryDatabase(url: database, migrator: LibrarySchema.migrator).pool
        let history = LibraryPlaybackStore(pool: pool)
        let (original, _) = try history.bindPlayback(for: a.path)
        try history.savePosition(for: a.path, position: 42, duration: 600, binding: original)
        try await index.remove(folderID)
        try FileManager.default.moveItem(at: a, to: saved)
        try video(a, size: 1_200_000)
        let (replacement, _) = try history.bindPlayback(for: a.path)
        try history.savePosition(for: a.path, position: 82, duration: 600, binding: replacement)
        try FileManager.default.removeItem(at: a)
        try FileManager.default.moveItem(at: saved, to: a)
        let (_, restored) = try history.bindPlayback(for: a.path)
        XCTAssertEqual(restored?.resumePosition, 42)
        try FileManager.default.copyItem(at: a, to: b)
        let (_, duplicate) = try history.bindPlayback(for: b.path)
        XCTAssertNil(duplicate)
        let (_, reopened) = try history.bindPlayback(for: a.path)
        XCTAssertEqual(reopened?.resumePosition, 42)
    }

    func testTemporaryReadFailureKeepsFingerprintAndTheNextPlaybackCheckpoint() async throws {
        let (root, folder) = try fixture()
        let database = root.appendingPathComponent("library.sqlite")
        let store = LibraryFolderStore(databaseURL: database)
        try await store.add(folder)
        let clip = folder.appendingPathComponent("Film.mp4")
        try video(clip)
        _ = try await store.scan()
        let pool = try LibraryDatabase(url: database, migrator: LibrarySchema.migrator).pool
        let history = LibraryPlaybackStore(pool: pool)
        let (original, _) = try history.bindPlayback(for: clip.path)
        try history.savePosition(for: clip.path, position: 42, duration: 600, binding: original)
        let row = try await pool.read { db -> (Int64, String, Data) in
            let row = try XCTUnwrap(Row.fetchOne(db, sql: "SELECT id, last_known_path, bookmark FROM library_folder"))
            return (row[0], row[1], row[2])
        }
        let scan = try LibraryScanWalk.walk(.init(id: row.0, url: folder, volume: nil), control: LibraryScanControl())
        let proof = try XCTUnwrap(scan.files.first)
        let unavailable = LibraryScanWalk.File(path: proof.path, size: proof.size, mtime: proof.mtime,
                                               resourceID: proof.resourceID, fingerprint: nil)
        let transient = LibraryScanWalk.Result(root: scan.root, reachable: true, complete: true, files: [unavailable])
        try await pool.write { db in
            _ = try LibraryScanIndex.apply([.init(result: transient, registeredPath: row.1, bookmark: row.2)], in: db)
        }
        let fingerprint = try await pool.read { db in
            try Data.fetchOne(db, sql: "SELECT fingerprint FROM media_file WHERE id = ?", arguments: [original.id])
        }
        XCTAssertEqual(fingerprint, proof.fingerprint)

        let (reopened, resumed) = try history.bindPlayback(for: clip.path)
        XCTAssertEqual(reopened.id, original.id)
        XCTAssertEqual(resumed?.resumePosition, 42)
        try history.savePosition(for: clip.path, position: 82, duration: 600, binding: reopened)
        _ = try await store.scan()
        XCTAssertEqual(try history.position(for: clip.path)?.resumePosition, 82)
        try await pool.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM media_file"), 1)
        }
    }

    func testUnreadableRenamedFilePreservesHistoryUntilVerifiedOnNextScan() async throws {
        let (root, folder) = try fixture()
        let database = root.appendingPathComponent("library.sqlite")
        let store = LibraryFolderStore(databaseURL: database)
        try await store.add(folder)
        let original = folder.appendingPathComponent("Original (2025).mp4")
        let renamed = folder.appendingPathComponent("Renamed (2025).mp4")
        try video(original)
        _ = try await store.scan()
        let pool = try LibraryDatabase(url: database, migrator: LibrarySchema.migrator).pool
        let history = LibraryPlaybackStore(pool: pool)
        let (binding, _) = try history.bindPlayback(for: original.path)
        try history.savePosition(for: original.path, position: 42, duration: 600, binding: binding)
        try await store.setAutoDeleteMasterEnabled(true)
        let candidate = try await store.autoDeleteCandidate(path: original.path)
        try await store.enableAutoDelete(try XCTUnwrap(candidate))
        try await store.setWatched([binding.id], watched: true)
        let pending = try await pool.read { db in try XCTUnwrap(LibraryAutoDeleteState.load(db).pending.first) }
        // Keep a nonzero position while retaining the canonical watched flag.
        try await pool.write { db in try db.execute(sql: "UPDATE playback_state SET position=42 WHERE media_file_id=?", arguments: [binding.id]) }
        try FileManager.default.moveItem(at: original, to: renamed)
        let row = try await pool.read { db -> (Int64, String, Data, String?) in
            let row = try XCTUnwrap(Row.fetchOne(db, sql: "SELECT id,last_known_path,bookmark,volume_uuid FROM library_folder"))
            return (row[0], row[1], row[2], row[3])
        }
        let scan = try LibraryScanWalk.walk(.init(id: row.0, url: folder, volume: row.3), control: LibraryScanControl())
        let files = scan.files.map { file in
            LibraryScanWalk.File(path: file.path, size: file.size, mtime: file.mtime, resourceID: file.resourceID, fingerprint: nil)
        }
        let transient = LibraryScanWalk.Result(root: scan.root, reachable: true, complete: true, files: files)
        try await pool.write { db in
            _ = try LibraryScanIndex.apply([.init(result: transient, registeredPath: row.1, bookmark: row.2)], in: db)
            XCTAssertEqual(try Double.fetchOne(db, sql: "SELECT position FROM playback_state WHERE media_file_id = ?", arguments: [binding.id]), 42)
            let held = try XCTUnwrap(LibraryAutoDeleteState.load(db).pending.first)
            XCTAssertEqual(held.id, pending.id)
            XCTAssertEqual(held.due, pending.due)
        }
        _ = try await store.scan()
        XCTAssertEqual(try history.position(for: renamed.path)?.watched, true)
        try await pool.read { db in
            XCTAssertEqual(try Double.fetchOne(db, sql: "SELECT position FROM playback_state WHERE media_file_id = ?", arguments: [binding.id]), 42)
            let retained = try XCTUnwrap(LibraryAutoDeleteState.load(db).pending.first)
            XCTAssertEqual(retained.id, pending.id)
            XCTAssertEqual(retained.due, pending.due)
        }
        let migrated = try await store.indexedVideos()
        XCTAssertEqual(migrated.first?.id, binding.id)
    }

    func testAnUnreadableOriginalIsNotTreatedAsAMoveToAReadableCopy() async throws {
        let (root, folder) = try fixture()
        let database = root.appendingPathComponent("library.sqlite")
        let store = LibraryFolderStore(databaseURL: database)
        try await store.add(folder)
        let original = folder.appendingPathComponent("Original.mp4")
        let copy = folder.appendingPathComponent("Copy.mp4")
        try video(original)
        _ = try await store.scan()
        let pool = try LibraryDatabase(url: database, migrator: LibrarySchema.migrator).pool
        let history = LibraryPlaybackStore(pool: pool)
        try history.savePosition(for: original.path, position: 42, duration: 600)
        try FileManager.default.copyItem(at: original, to: copy)
        let row = try await pool.read { db -> (Int64, String, Data) in
            let row = try XCTUnwrap(Row.fetchOne(db, sql: "SELECT id, last_known_path, bookmark FROM library_folder"))
            return (row[0], row[1], row[2])
        }
        let scan = try LibraryScanWalk.walk(.init(id: row.0, url: folder, volume: nil), control: LibraryScanControl())
        let files = scan.files.map { file in
            file.path == "Original.mp4" ? LibraryScanWalk.File(path: file.path, size: file.size, mtime: file.mtime,
                                                                resourceID: file.resourceID, fingerprint: nil) : file
        }
        let transient = LibraryScanWalk.Result(root: scan.root, reachable: true, complete: true, files: files)
        try await pool.write { db in
            _ = try LibraryScanIndex.apply([.init(result: transient, registeredPath: row.1, bookmark: row.2)], in: db)
        }
        XCTAssertEqual(try history.position(for: original.path)?.resumePosition, 42)
        XCTAssertNil(try history.position(for: copy.path))
    }

    func testVerifiedPlaybackFindsOfflineHistoryBeforeRemountScan() async throws {
        let (root, folder) = try fixture()
        let database = root.appendingPathComponent("library.sqlite")
        let index = LibraryFolderStore(databaseURL: database)
        try await index.add(folder)
        let clip = folder.appendingPathComponent("Film.mp4")
        try video(clip)
        _ = try await index.scan()
        let pool = try LibraryDatabase(url: database, migrator: LibrarySchema.migrator).pool
        let history = LibraryPlaybackStore(pool: pool)
        let (original, _) = try history.bindPlayback(for: clip.path)
        try history.savePosition(for: clip.path, position: 42, duration: 600, binding: original)
        try history.saveTrack(for: clip.path, track: .subtitle, id: 3, binding: original)
        try await pool.write { db in
            let row = try XCTUnwrap(Row.fetchOne(db, sql: "SELECT id, last_known_path, bookmark FROM library_folder"))
            let scanRoot = LibraryScanRoot(id: row[0], url: folder, volume: nil)
            let offline = LibraryScanWalk.Result(root: scanRoot, reachable: false, complete: false, files: [])
            _ = try LibraryScanIndex.apply([.init(result: offline, registeredPath: row[1], bookmark: row[2])], in: db)
        }
        XCTAssertNil(try history.positions(for: [clip.path])[clip.path])

        let (remounted, saved) = try history.bindPlayback(for: clip.path)
        XCTAssertEqual(remounted.id, original.id)
        XCTAssertEqual(saved?.resumePosition, 42)
        XCTAssertEqual(saved?.subtitleTrackID, 3)
        try history.savePosition(for: clip.path, position: 82, duration: 600, binding: remounted)
        XCTAssertNil(try history.positions(for: [clip.path])[clip.path])
        _ = try await index.scan()
        XCTAssertEqual(try history.position(for: clip.path)?.resumePosition, 82)
        XCTAssertEqual(try history.position(for: clip.path)?.subtitleTrackID, 3)
        try await pool.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM media_file"), 1)
        }
    }

    func testActivePlaybackFollowsSurvivingRowAcrossTwoMoves() async throws {
        let (root, folder) = try fixture()
        let database = root.appendingPathComponent("library.sqlite")
        let index = LibraryFolderStore(databaseURL: database)
        try await index.add(folder)
        let a = folder.appendingPathComponent("A.mp4")
        let b = folder.appendingPathComponent("B.mp4")
        let c = folder.appendingPathComponent("C.mp4")
        try video(a)
        _ = try await index.scan()
        let pool = try LibraryDatabase(url: database, migrator: LibrarySchema.migrator).pool
        let history = LibraryPlaybackStore(pool: pool)
        let (original, _) = try history.bindPlayback(for: a.path)
        try history.savePosition(for: a.path, position: 42, duration: 600, binding: original)
        try FileManager.default.moveItem(at: a, to: b)
        let (active, _) = try history.bindPlayback(for: b.path)
        XCTAssertNotEqual(active.id, original.id)
        try history.savePosition(for: b.path, position: 82, duration: 600, binding: active)
        _ = try await index.scan()
        XCTAssertEqual(try history.position(for: b.path)?.resumePosition, 82)
        try FileManager.default.moveItem(at: b, to: c)
        _ = try await index.scan()
        try history.savePosition(for: b.path, position: 120, duration: 600, binding: active)

        XCTAssertEqual(try history.position(for: c.path)?.resumePosition, 120)
        XCTAssertNil(try history.position(for: b.path))
        try await pool.read { db in
            XCTAssertEqual(try Int64.fetchAll(db, sql: "SELECT id FROM media_file"), [original.id])
        }
    }

    func testRenameUnderOverlappingFoldersKeepsPlaybackHistory() async throws {
        let (root, parent) = try fixture()
        let child = parent.appendingPathComponent("Drama")
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
        let database = root.appendingPathComponent("library.sqlite")
        let index = LibraryFolderStore(databaseURL: database)
        try await index.add(parent)
        try await index.add(child)
        let a = child.appendingPathComponent("A.mp4")
        let b = child.appendingPathComponent("B.mp4")
        try video(a)
        _ = try await index.scan()
        let pool = try LibraryDatabase(url: database, migrator: LibrarySchema.migrator).pool
        let history = LibraryPlaybackStore(pool: pool)
        let (original, _) = try history.bindPlayback(for: a.path)
        try history.savePosition(for: a.path, position: 42, duration: 600, binding: original)
        try history.saveTrack(for: a.path, track: .audio, id: 3, binding: original)
        try FileManager.default.moveItem(at: a, to: b)
        _ = try await index.scan()
        let (moved, state) = try history.bindPlayback(for: b.path)
        XCTAssertEqual(moved.id, original.id)
        XCTAssertEqual(state?.resumePosition, 42)
        XCTAssertEqual(state?.audioTrackID, 3)
        XCTAssertNil(try history.position(for: a.path))
    }

    func testParentOnlyRescanKeepsHistoryStoredOnAnOverlappingChildRow() async throws {
        let (root, parent) = try fixture()
        let child = parent.appendingPathComponent("Drama")
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
        let database = root.appendingPathComponent("library.sqlite")
        let index = LibraryFolderStore(databaseURL: database)
        try await index.add(parent)
        try await index.add(child)
        let a = child.appendingPathComponent("A.mp4")
        let b = child.appendingPathComponent("B.mp4")
        try video(a)
        let initial = try await index.scan()
        XCTAssertEqual(initial.indexedFiles, 1)
        let folders = try await index.folders()
        let parentID = try XCTUnwrap(folders.first { $0.path == parent.path }?.id)
        let childID = try XCTUnwrap(folders.first { $0.path == child.path }?.id)
        let pool = try LibraryDatabase(url: database, migrator: LibrarySchema.migrator).pool
        let history = LibraryPlaybackStore(pool: pool)
        let childMediaID = try await pool.write { db in
            let id = try XCTUnwrap(Int64.fetchOne(db, sql: "SELECT id FROM media_file WHERE folder_id = ?",
                                                  arguments: [childID]))
            try db.execute(sql: """
                INSERT INTO playback_state (media_file_id, position, duration, aid, updated_at)
                VALUES (?, 42, 600, 3, 10)
                """, arguments: [id])
            return id
        }
        try FileManager.default.moveItem(at: a, to: b)
        _ = try await index.scan(parentID)
        let (moved, saved) = try history.bindPlayback(for: b.path)
        XCTAssertEqual(moved.id, childMediaID)
        XCTAssertEqual(saved?.resumePosition, 42)
        XCTAssertEqual(saved?.audioTrackID, 3)
    }

    func testRemovingParentKeepsHistoryAndActivePlaybackInItsChildFolder() async throws {
        let (root, parent) = try fixture()
        let child = parent.appendingPathComponent("Drama")
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
        let database = root.appendingPathComponent("library.sqlite")
        let index = LibraryFolderStore(databaseURL: database)
        try await index.add(parent)
        try await index.add(child)
        let folders = try await index.folders()
        let parentID = try XCTUnwrap(folders.first { $0.path == parent.path }?.id)
        let childID = try XCTUnwrap(folders.first { $0.path == child.path }?.id)
        let a = child.appendingPathComponent("A.mp4")
        let b = child.appendingPathComponent("B.mp4")
        try video(a)
        _ = try await index.scan()

        let pool = try LibraryDatabase(url: database, migrator: LibrarySchema.migrator).pool
        let history = LibraryPlaybackStore(pool: pool)
        let (original, _) = try history.bindPlayback(for: a.path)
        try history.savePosition(for: a.path, position: 42, duration: 600, binding: original)
        try history.saveTrack(for: a.path, track: .audio, id: 3, binding: original)

        try await index.remove(parentID)
        try FileManager.default.moveItem(at: a, to: b)
        _ = try await index.scan(childID)

        // No new playback session at B: the original active token still has
        // to resolve through the parent removal and subsequent child rename.
        XCTAssertEqual(try history.position(for: b.path)?.resumePosition, 42)
        XCTAssertEqual(try history.position(for: b.path)?.audioTrackID, 3)
        try history.savePosition(for: a.path, position: 82, duration: 600, binding: original)
        XCTAssertEqual(try history.position(for: b.path)?.resumePosition, 82)
        XCTAssertNil(try history.position(for: a.path))
        try await pool.read { db in
            XCTAssertEqual(try Int64.fetchAll(db, sql: "SELECT folder_id FROM media_file"), [childID])
        }
    }

    func testRemovingParentRebindsPlaybackBeforeTheFirstCheckpoint() async throws {
        let (root, parent) = try fixture()
        let child = parent.appendingPathComponent("Drama")
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
        let database = root.appendingPathComponent("library.sqlite")
        let index = LibraryFolderStore(databaseURL: database)
        try await index.add(parent)
        try await index.add(child)
        let folders = try await index.folders()
        let parentID = try XCTUnwrap(folders.first { $0.path == parent.path }?.id)
        let a = child.appendingPathComponent("A.mp4")
        let b = child.appendingPathComponent("B.mp4")
        try video(a)
        _ = try await index.scan()
        let pool = try LibraryDatabase(url: database, migrator: LibrarySchema.migrator).pool
        let history = LibraryPlaybackStore(pool: pool)
        let (active, saved) = try history.bindPlayback(for: a.path)
        XCTAssertNil(saved)
        try await index.remove(parentID)
        try FileManager.default.moveItem(at: a, to: b)
        _ = try await index.scan()
        try history.savePosition(for: a.path, position: 82, duration: 600, binding: active)
        XCTAssertEqual(try history.position(for: b.path)?.resumePosition, 82)
        XCTAssertNil(try history.position(for: a.path))
    }

    func testSecondRenameAfterDestinationOnlyScanKeepsTheOriginalHistory() async throws {
        let (root, source) = try fixture()
        let destination = root.appendingPathComponent("Other")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let database = root.appendingPathComponent("library.sqlite")
        let index = LibraryFolderStore(databaseURL: database)
        try await index.add(source)
        try await index.add(destination)
        let folders = try await index.folders()
        let target = try XCTUnwrap(folders.first { $0.path == destination.path })
        let a = source.appendingPathComponent("A.mp4")
        let b = destination.appendingPathComponent("B.mp4")
        let c = destination.appendingPathComponent("C.mp4")
        try video(a)
        _ = try await index.scan()
        let pool = try LibraryDatabase(url: database, migrator: LibrarySchema.migrator).pool
        let history = LibraryPlaybackStore(pool: pool)
        let (original, _) = try history.bindPlayback(for: a.path)
        try history.savePosition(for: a.path, position: 42, duration: 600, binding: original)
        try history.saveTrack(for: a.path, track: .audio, id: 3, binding: original)
        try FileManager.default.moveItem(at: a, to: b)
        _ = try await index.scan(target.id)
        try FileManager.default.moveItem(at: b, to: c)
        _ = try await index.scan()
        XCTAssertEqual(try history.position(for: c.path)?.resumePosition, 42)
        XCTAssertEqual(try history.position(for: c.path)?.audioTrackID, 3)
        try await pool.read { db in
            XCTAssertEqual(try Int64.fetchAll(db, sql: "SELECT id FROM media_file"), [original.id])
        }
    }

    func testRepeatedMovesKeepHistoryWithAnUnrelatedFolderOffline() async throws {
        let (root, source) = try fixture()
        let destination = root.appendingPathComponent("Destination")
        let offline = root.appendingPathComponent("Offline")
        let database = root.appendingPathComponent("library.sqlite")
        let index = LibraryFolderStore(databaseURL: database)
        try await index.add(source)
        for folder in [destination, offline] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            try await index.add(folder)
        }
        let folders = try await index.folders()
        let destinationID = try XCTUnwrap(folders.first { $0.path == destination.path }).id
        let offlineID = try XCTUnwrap(folders.first { $0.path == offline.path }).id
        let pool = try LibraryDatabase(url: database, migrator: LibrarySchema.migrator).pool
        let history = LibraryPlaybackStore(pool: pool)
        let registry = try await pool.read { db -> [(Int64, String, Data, String?)] in
            try Row.fetchAll(db, sql: "SELECT id, last_known_path, bookmark, volume_uuid FROM library_folder")
                .map { ($0[0], $0[1], $0[2], $0[3]) }
        }
        func scanWithOfflineFolder() async throws {
            let inputs = try registry.map { id, path, bookmark, volume in
                let registered = LibraryScanRoot(id: id, url: URL(fileURLWithPath: path), volume: volume)
                let result = id == offlineID
                    ? LibraryScanWalk.Result(root: registered, reachable: false, complete: false, files: [])
                    : try LibraryScanWalk.walk(registered, control: LibraryScanControl())
                return LibraryScanIndex.Input(result: result, registeredPath: path, bookmark: bookmark)
            }
            let report = try await pool.write { db in try LibraryScanIndex.apply(inputs, in: db) }
            XCTAssertEqual(report.unreachable, 1)
        }

        let a = source.appendingPathComponent("New.mp4")
        let b = destination.appendingPathComponent("Moved.mp4")
        let c = destination.appendingPathComponent("Renamed.mp4")
        try video(a)
        try await scanWithOfflineFolder()
        let (original, _) = try history.bindPlayback(for: a.path)
        try history.savePosition(for: a.path, position: 42, duration: 600, binding: original)
        try history.saveTrack(for: a.path, track: .audio, id: 3, binding: original)

        try FileManager.default.moveItem(at: a, to: b)
        _ = try await index.scan(destinationID)
        let (intermediate, _) = try history.bindPlayback(for: b.path)
        XCTAssertNotEqual(intermediate.id, original.id)
        try history.saveTrack(for: b.path, track: .subtitle, id: 2, binding: intermediate)
        try FileManager.default.moveItem(at: b, to: c)
        try await scanWithOfflineFolder()
        XCTAssertEqual(try history.position(for: c.path)?.resumePosition, 42)
        XCTAssertEqual(try history.position(for: c.path)?.audioTrackID, 3)
        XCTAssertEqual(try history.position(for: c.path)?.subtitleTrackID, 2)

        _ = try await index.scan()
        XCTAssertEqual(try history.position(for: c.path)?.resumePosition, 42)
        XCTAssertEqual(try history.position(for: c.path)?.audioTrackID, 3)
        XCTAssertEqual(try history.position(for: c.path)?.subtitleTrackID, 2)
        try await pool.read { db in
            XCTAssertEqual(try Int64.fetchAll(db, sql: "SELECT id FROM media_file"), [original.id])
        }
    }

    func testSecondRenameKeepsHistoryAfterCrossVolumeMove() async throws {
        try await assertCrossVolumeRenameKeepsSeparateHistory(removesSource: true)
    }

    func testSecondRenameDoesNotTakeHistoryFromAVisibleCrossVolumeCopy() async throws {
        try await assertCrossVolumeRenameKeepsSeparateHistory(removesSource: false)
    }

    private func assertCrossVolumeRenameKeepsSeparateHistory(removesSource: Bool) async throws {
        let (root, source) = try fixture()
        let destination = root.appendingPathComponent("OtherVolume")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let database = root.appendingPathComponent("library.sqlite")
        let index = LibraryFolderStore(databaseURL: database, volumeUUID: {
            $0.lastPathComponent == "OtherVolume" ? "volume-C" : "volume-B"
        })
        try await index.add(source)
        try await index.add(destination)
        let folders = try await index.folders()
        let target = try XCTUnwrap(folders.first { $0.path == destination.path })
        let a = source.appendingPathComponent("A.mp4")
        let b = destination.appendingPathComponent("B.mp4")
        let c = destination.appendingPathComponent("C.mp4")
        let modification = Date(timeIntervalSince1970: 1_700_000_000)
        try video(a)
        try FileManager.default.setAttributes([.modificationDate: modification], ofItemAtPath: a.path)
        let pool = try LibraryDatabase(url: database, migrator: LibrarySchema.migrator).pool
        let registry = try await pool.read { db -> [(Int64, String, Data, String?)] in
            try Row.fetchAll(db, sql: "SELECT id, last_known_path, bookmark, volume_uuid FROM library_folder")
                .map { ($0[0], $0[1], $0[2], $0[3]) }
        }
        func scan(_ folderID: Int64? = nil) async throws {
            let inputs = try registry.filter { folderID == nil || $0.0 == folderID }.map { id, path, bookmark, volume in
                let url = URL(fileURLWithPath: path)
                let walk = try LibraryScanWalk.walk(.init(id: id, url: url, volume: nil), control: LibraryScanControl())
                let simulated = LibraryScanWalk.Result(root: .init(id: id, url: url, volume: volume),
                    reachable: walk.reachable, complete: walk.complete, files: walk.files)
                return LibraryScanIndex.Input(result: simulated, registeredPath: path, bookmark: bookmark)
            }
            try await pool.write { db in
                _ = try LibraryScanIndex.apply(inputs, in: db)
            }
        }
        try await scan()
        let history = LibraryPlaybackStore(pool: pool, volumeUUID: {
            $0.deletingLastPathComponent().lastPathComponent == "OtherVolume" ? "volume-C" : "volume-B"
        })
        let (original, _) = try history.bindPlayback(for: a.path)
        try history.savePosition(for: a.path, position: 42, duration: 600, binding: original)
        try history.saveTrack(for: a.path, track: .audio, id: 3, binding: original)

        // A move across volumes copies the bytes to a new filesystem ID.
        try FileManager.default.copyItem(at: a, to: b)
        try FileManager.default.setAttributes([.modificationDate: modification], ofItemAtPath: b.path)
        if removesSource { try FileManager.default.removeItem(at: a) }
        try await scan(target.id)
        let (intermediate, _) = try history.bindPlayback(for: b.path)
        XCTAssertNotEqual(intermediate.id, original.id)
        try history.saveTrack(for: b.path, track: .subtitle, id: 2, binding: intermediate)
        try FileManager.default.moveItem(at: b, to: c)
        try await scan()
        let (resolved, state) = try history.bindPlayback(for: c.path)
        XCTAssertEqual(resolved.id, removesSource ? original.id : intermediate.id)
        XCTAssertEqual(state?.resumePosition, removesSource ? 42 : 0)
        XCTAssertEqual(state?.audioTrackID, removesSource ? 3 : nil)
        XCTAssertEqual(state?.subtitleTrackID, 2)
        if !removesSource { XCTAssertEqual(try history.position(for: a.path)?.resumePosition, 42) }
    }

    func testRepeatedDestinationOnlyScansKeepTheOriginalHistoryAfterRename() async throws {
        let (root, source) = try fixture()
        let destination = root.appendingPathComponent("Other")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let database = root.appendingPathComponent("library.sqlite")
        let index = LibraryFolderStore(databaseURL: database)
        try await index.add(source)
        try await index.add(destination)
        let folders = try await index.folders()
        let target = try XCTUnwrap(folders.first { $0.path == destination.path })
        let a = source.appendingPathComponent("A.mp4")
        let b = destination.appendingPathComponent("B.mp4")
        let c = destination.appendingPathComponent("C.mp4")
        try video(a)
        _ = try await index.scan()
        let pool = try LibraryDatabase(url: database, migrator: LibrarySchema.migrator).pool
        let history = LibraryPlaybackStore(pool: pool)
        let (original, _) = try history.bindPlayback(for: a.path)
        try history.savePosition(for: a.path, position: 42, duration: 600, binding: original)
        try history.saveTrack(for: a.path, track: .audio, id: 3, binding: original)
        try FileManager.default.moveItem(at: a, to: b)
        _ = try await index.scan(target.id)
        try FileManager.default.moveItem(at: b, to: c)
        _ = try await index.scan(target.id)
        _ = try await index.scan()
        XCTAssertEqual(try history.position(for: c.path)?.resumePosition, 42)
        XCTAssertEqual(try history.position(for: c.path)?.audioTrackID, 3)
        try await pool.read { db in
            XCTAssertEqual(try Int64.fetchAll(db, sql: "SELECT id FROM media_file"), [original.id])
        }
    }

    func testMoveReconciliationPreservesProtectedGroupingAndOriginalMediaID() async throws {
        for sourceLocked in [false, true] {
            let (root, source) = try fixture()
            let destination = root.appendingPathComponent("Other")
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
            let database = root.appendingPathComponent("library.sqlite")
            let store = LibraryFolderStore(databaseURL: database)
            try await store.add(source)
            try await store.add(destination)
            let folders = try await store.folders()
            let target = try XCTUnwrap(folders.first { $0.path == destination.path })
            let a = source.appendingPathComponent("Source Film.mp4")
            let b = destination.appendingPathComponent("Example Show/S02/S02E03E05.mp4")
            try FileManager.default.createDirectory(at: b.deletingLastPathComponent(), withIntermediateDirectories: true)
            try video(a)
            _ = try await store.scan()
            let pool = try LibraryDatabase(url: database, migrator: LibrarySchema.migrator).pool
            let original = try await pool.write { db in
                let row = try XCTUnwrap(Row.fetchOne(db, sql: "SELECT id, item_id, parsed, local_grouping_context FROM media_file"))
                let item: Int64 = row["item_id"]
                if sourceLocked {
                    try db.execute(sql: "UPDATE item SET title = 'Locked source', locked = 1 WHERE id = ?",
                                   arguments: [item])
                }
                return (row["id"] as Int64, item, row["parsed"] as String, row["local_grouping_context"] as String)
            }
            try FileManager.default.moveItem(at: a, to: b)
            _ = try await store.scan(target.id)
            let selected = try await pool.write { db in
                let row = try XCTUnwrap(Row.fetchOne(db, sql: """
                    SELECT id, item_id, scan_provisional, parsed, local_grouping_context FROM media_file WHERE folder_id = ?
                    """, arguments: [target.id]))
                XCTAssertNotEqual(row["id"] as Int64, original.0)
                XCTAssertTrue(row["scan_provisional"] as Bool)
                let item: Int64 = row["item_id"]
                try db.execute(sql: "UPDATE item SET title = 'Locked destination', locked = 1 WHERE id = ?",
                               arguments: [item])
                let parsed: String = row["parsed"]
                let metadata = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(parsed.utf8)) as? [String: Any])
                XCTAssertEqual(metadata["episodes"] as? [Int], [3, 5])
                return (item, parsed, row["local_grouping_context"] as String)
            }
            _ = try await store.scan()
            _ = try await store.scan()
            try await pool.read { db in
                let rows = try Row.fetchAll(db, sql: """
                    SELECT m.id, m.item_id, m.rel_path, m.parsed, m.local_grouping_context, i.title, i.locked
                    FROM media_file m JOIN item i ON i.id = m.item_id
                    """)
                XCTAssertEqual(rows.count, 1)
                let row = try XCTUnwrap(rows.first)
                XCTAssertEqual(row["id"] as Int64, original.0)
                XCTAssertEqual(row["rel_path"] as String, "Example Show/S02/S02E03E05.mp4")
                XCTAssertEqual(row["item_id"] as Int64, sourceLocked ? original.1 : selected.0)
                XCTAssertEqual(row["title"] as String, sourceLocked ? "Locked source" : "Locked destination")
                XCTAssertTrue(row["locked"] as Bool)
                let parsed: String = row["parsed"]
                let metadata = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(parsed.utf8)) as? [String: Any])
                XCTAssertEqual(metadata["episodes"] as? [Int], sourceLocked ? [] : [3, 5])
                XCTAssertEqual(parsed, sourceLocked ? original.2 : selected.1)
                XCTAssertEqual(row["local_grouping_context"] as String, sourceLocked ? original.3 : selected.2)
            }
        }
    }

    func testSecondRenameAbsorbsNewerProvisionalPlaybackWithoutLosingTrackChoice() async throws {
        let (root, source) = try fixture()
        let destination = root.appendingPathComponent("Other")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let database = root.appendingPathComponent("library.sqlite")
        let index = LibraryFolderStore(databaseURL: database)
        try await index.add(source)
        try await index.add(destination)
        let folders = try await index.folders()
        let target = try XCTUnwrap(folders.first { $0.path == destination.path })
        let a = source.appendingPathComponent("A.mp4")
        let b = destination.appendingPathComponent("B.mp4")
        let c = destination.appendingPathComponent("C.mp4")
        try video(a)
        _ = try await index.scan()
        let pool = try LibraryDatabase(url: database, migrator: LibrarySchema.migrator).pool
        let history = LibraryPlaybackStore(pool: pool)
        let (original, _) = try history.bindPlayback(for: a.path)
        try history.savePosition(for: a.path, position: 42, duration: 600, binding: original)
        try history.saveTrack(for: a.path, track: .audio, id: 3, binding: original)
        try FileManager.default.moveItem(at: a, to: b)
        _ = try await index.scan(target.id)
        let (provisional, _) = try history.bindPlayback(for: b.path)
        try history.savePosition(for: b.path, position: 82, duration: 600, binding: provisional)
        try FileManager.default.moveItem(at: b, to: c)
        _ = try await index.scan()
        XCTAssertEqual(try history.position(for: c.path)?.resumePosition, 82)
        XCTAssertEqual(try history.position(for: c.path)?.audioTrackID, 3)
        try await pool.read { db in
            XCTAssertEqual(try Int64.fetchAll(db, sql: "SELECT id FROM media_file"), [original.id])
        }
    }

    func testSecondRenameDoesNotAbsorbASeparateCopyWithADifferentFileIdentity() async throws {
        let (root, source) = try fixture()
        let destination = root.appendingPathComponent("Other")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let database = root.appendingPathComponent("library.sqlite")
        let index = LibraryFolderStore(databaseURL: database)
        try await index.add(source)
        try await index.add(destination)
        let folders = try await index.folders()
        let target = try XCTUnwrap(folders.first { $0.path == destination.path })
        let a = source.appendingPathComponent("A.mp4")
        let b = destination.appendingPathComponent("B.mp4")
        let c = destination.appendingPathComponent("C.mp4")
        try video(a)
        _ = try await index.scan()
        let pool = try LibraryDatabase(url: database, migrator: LibrarySchema.migrator).pool
        let history = LibraryPlaybackStore(pool: pool)
        let (original, _) = try history.bindPlayback(for: a.path)
        try history.savePosition(for: a.path, position: 42, duration: 600, binding: original)
        try history.saveTrack(for: a.path, track: .audio, id: 3, binding: original)
        try FileManager.default.copyItem(at: a, to: b)
        _ = try await index.scan(target.id)
        try FileManager.default.moveItem(at: a, to: root.appendingPathComponent("Original outside.mp4"))
        try FileManager.default.moveItem(at: b, to: c)
        _ = try await index.scan()
        XCTAssertNil(try history.position(for: c.path))
        try await pool.read { db in
            XCTAssertNil(try Double.fetchOne(db, sql: "SELECT position FROM playback_state WHERE media_file_id = ?",
                                              arguments: [original.id]))
        }
    }

    func testRepeatedDestinationOnlyScansKeepSeparateCopyPlayback() async throws {
        let (root, source) = try fixture()
        let destination = root.appendingPathComponent("Other")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let database = root.appendingPathComponent("library.sqlite")
        let index = LibraryFolderStore(databaseURL: database)
        try await index.add(source)
        try await index.add(destination)
        let folders = try await index.folders()
        let target = try XCTUnwrap(folders.first { $0.path == destination.path })
        let a = source.appendingPathComponent("A.mp4")
        let b = destination.appendingPathComponent("B.mp4")
        let c = destination.appendingPathComponent("C.mp4")
        try video(a)
        let modification = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: modification], ofItemAtPath: a.path)
        _ = try await index.scan()
        let pool = try LibraryDatabase(url: database, migrator: LibrarySchema.migrator).pool
        let history = LibraryPlaybackStore(pool: pool)
        let (original, _) = try history.bindPlayback(for: a.path)
        try history.savePosition(for: a.path, position: 42, duration: 600, binding: original)
        try history.saveTrack(for: a.path, track: .audio, id: 3, binding: original)
        try FileManager.default.copyItem(at: a, to: b)
        try FileManager.default.setAttributes([.modificationDate: modification], ofItemAtPath: b.path)
        _ = try await index.scan(target.id)
        let (copy, _) = try history.bindPlayback(for: b.path)
        XCTAssertNotEqual(copy.id, original.id)
        try history.savePosition(for: b.path, position: 82, duration: 600, binding: copy)
        try FileManager.default.moveItem(at: a, to: root.appendingPathComponent("Original outside.mp4"))
        try FileManager.default.moveItem(at: b, to: c)
        _ = try await index.scan(target.id)
        _ = try await index.scan()
        XCTAssertEqual(try history.position(for: c.path)?.resumePosition, 82)
        XCTAssertNil(try history.position(for: c.path)?.audioTrackID)
        try await pool.read { db in
            XCTAssertNil(try Double.fetchOne(db, sql: "SELECT position FROM playback_state WHERE media_file_id = ?",
                                              arguments: [original.id]))
            XCTAssertEqual(try Int64.fetchOne(db, sql: "SELECT id FROM media_file WHERE rel_path = 'C.mp4'"), copy.id)
        }
    }

    func testIdenticalCopiesKeepPlaybackWhenNamesAreReassigned() async throws {
        try await assertIdenticalCopiesKeepPlayback(swappingNames: false)
    }

    func testIdenticalCopiesKeepPlaybackWhenNamesAreSwapped() async throws {
        try await assertIdenticalCopiesKeepPlayback(swappingNames: true)
    }

    func testIdenticalCopyKeepsPlaybackWhenOriginalLeavesLibrary() async throws {
        try await assertIdenticalCopiesKeepPlayback(swappingNames: false, originalLeavesLibrary: true)
    }

    func testIdenticalCopyKeepsPlaybackWhenItsOldNameIsReused() async throws {
        try await assertIdenticalCopiesKeepPlayback(swappingNames: false, originalLeavesLibrary: true,
                                                    reuseIncomingName: true)
    }

    func testUnreadableReplacementDefersReassigningIdenticalCopyHistory() async throws {
        try await assertIdenticalCopiesKeepPlayback(swappingNames: false, originalLeavesLibrary: true,
                                                    reuseIncomingName: true, initiallyUnreadable: true)
    }

    func testDestinationOnlyScanDefersConflictingIdentityUntilSourceIsScanned() async throws {
        try await assertIdenticalCopiesKeepPlayback(swappingNames: false, originalLeavesLibrary: true,
                                                    reuseIncomingName: true, initialDestinationOnlyScan: true)
    }

    func testIdenticalCopyKeepsHistoryThroughAnIntermediateFolder() async throws {
        let (root, destination) = try fixture()
        let source = root.appendingPathComponent("Source")
        let intermediate = root.appendingPathComponent("Intermediate")
        let database = root.appendingPathComponent("library.sqlite")
        let index = LibraryFolderStore(databaseURL: database)
        try await index.add(destination)
        for folder in [source, intermediate] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            try await index.add(folder)
        }
        let folders = try await index.folders()
        let intermediateID = try XCTUnwrap(folders.first { $0.path == intermediate.path }).id
        let a = destination.appendingPathComponent("A.mp4")
        let b = source.appendingPathComponent("B.mp4")
        let c = intermediate.appendingPathComponent("C.mp4")
        let outside = root.appendingPathComponent("Outside.mp4")
        try video(a)
        try FileManager.default.copyItem(at: a, to: b)
        _ = try await index.scan()
        let pool = try LibraryDatabase(url: database, migrator: LibrarySchema.migrator).pool
        let history = LibraryPlaybackStore(pool: pool)
        let (original, _) = try history.bindPlayback(for: a.path)
        let (copy, _) = try history.bindPlayback(for: b.path)
        XCTAssertNotEqual(original.id, copy.id)
        try history.savePosition(for: a.path, position: 42, duration: 600, binding: original)
        try history.saveTrack(for: a.path, track: .audio, id: 3, binding: original)
        try history.savePosition(for: b.path, position: 82, duration: 600, binding: copy)
        try history.saveTrack(for: b.path, track: .audio, id: 4, binding: copy)
        try FileManager.default.moveItem(at: b, to: c)
        _ = try await index.scan(intermediateID)
        let (provisional, _) = try history.bindPlayback(for: c.path)
        try history.saveTrack(for: c.path, track: .subtitle, id: 2, binding: provisional)
        try FileManager.default.moveItem(at: a, to: outside)
        try FileManager.default.moveItem(at: c, to: a)
        _ = try await index.scan()

        let (incoming, state) = try history.bindPlayback(for: a.path)
        XCTAssertEqual(incoming.id, copy.id)
        XCTAssertEqual(state?.resumePosition, 82)
        XCTAssertEqual(state?.audioTrackID, 4)
        XCTAssertEqual(state?.subtitleTrackID, 2)
        let restored = destination.appendingPathComponent("Restored.mp4")
        try FileManager.default.moveItem(at: outside, to: restored)
        _ = try await index.scan()
        let (returned, originalState) = try history.bindPlayback(for: restored.path)
        XCTAssertEqual(returned.id, original.id)
        XCTAssertEqual(originalState?.resumePosition, 42)
        XCTAssertEqual(originalState?.audioTrackID, 3)
    }

    private func assertIdenticalCopiesKeepPlayback(swappingNames: Bool,
                                                   originalLeavesLibrary: Bool = false,
                                                   reuseIncomingName: Bool = false,
                                                   initiallyUnreadable: Bool = false,
                                                   initialDestinationOnlyScan: Bool = false) async throws {
        let (root, folder) = try fixture()
        let database = root.appendingPathComponent("library.sqlite")
        let index = LibraryFolderStore(databaseURL: database)
        try await index.add(folder)
        let a = folder.appendingPathComponent("A.mp4")
        let source = initialDestinationOnlyScan ? root.appendingPathComponent("Other") : folder
        if initialDestinationOnlyScan {
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
            try await index.add(source)
        }
        let b = source.appendingPathComponent("B.mp4")
        let c = (originalLeavesLibrary ? root : folder).appendingPathComponent("C.mp4")
        try video(a)
        try FileManager.default.copyItem(at: a, to: b)
        _ = try await index.scan()
        let pool = try LibraryDatabase(url: database, migrator: LibrarySchema.migrator).pool
        let history = LibraryPlaybackStore(pool: pool)
        let (first, _) = try history.bindPlayback(for: a.path)
        let (second, _) = try history.bindPlayback(for: b.path)
        XCTAssertNotEqual(first.id, second.id)
        try history.savePosition(for: a.path, position: 42, duration: 600, binding: first)
        try history.saveTrack(for: a.path, track: .audio, id: 3, binding: first)
        try history.savePosition(for: b.path, position: 82, duration: 600, binding: second)
        try history.saveTrack(for: b.path, track: .audio, id: 4, binding: second)
        try FileManager.default.moveItem(at: a, to: c)
        try FileManager.default.moveItem(at: b, to: a)
        if swappingNames { try FileManager.default.moveItem(at: c, to: b) }
        if reuseIncomingName { try video(b, size: 1_200_000) }
        if initialDestinationOnlyScan {
            let folders = try await index.folders()
            let destination = try XCTUnwrap(folders.first { $0.path == folder.path })
            _ = try await index.scan(destination.id)
        }
        if initiallyUnreadable {
            let row = try await pool.read { db -> (Int64, String, Data, String?) in
                let row = try XCTUnwrap(Row.fetchOne(db, sql:
                    "SELECT id, last_known_path, bookmark, volume_uuid FROM library_folder"))
                return (row[0], row[1], row[2], row[3])
            }
            let scan = try LibraryScanWalk.walk(.init(id: row.0, url: folder, volume: row.3),
                                                control: LibraryScanControl())
            let files = scan.files.map { file in
                file.path == "B.mp4" ? LibraryScanWalk.File(path: file.path, size: file.size,
                    mtime: file.mtime, resourceID: file.resourceID, fingerprint: nil) : file
            }
            let transient = LibraryScanWalk.Result(root: scan.root, reachable: true, complete: true, files: files)
            try await pool.write { db in
                _ = try LibraryScanIndex.apply([.init(result: transient, registeredPath: row.1, bookmark: row.2)], in: db)
                XCTAssertEqual(try Int64.fetchOne(db, sql: "SELECT id FROM media_file WHERE rel_path = 'A.mp4'"), first.id)
                XCTAssertEqual(try Int64.fetchOne(db, sql: "SELECT id FROM media_file WHERE rel_path = 'B.mp4'"), second.id)
            }
        }
        _ = try await index.scan()

        if reuseIncomingName { XCTAssertNil(try history.position(for: b.path)) }
        if originalLeavesLibrary {
            let (incoming, state) = try history.bindPlayback(for: a.path)
            XCTAssertEqual(incoming.id, second.id)
            XCTAssertEqual(state?.resumePosition, 82)
            XCTAssertEqual(state?.audioTrackID, 4)
            let restored = folder.appendingPathComponent("Restored.mp4")
            try FileManager.default.moveItem(at: c, to: restored)
            _ = try await index.scan()
            let (returned, originalState) = try history.bindPlayback(for: restored.path)
            XCTAssertEqual(returned.id, first.id)
            XCTAssertEqual(originalState?.resumePosition, 42)
            XCTAssertEqual(originalState?.audioTrackID, 3)
            return
        }

        let (movedFirst, firstState) = try history.bindPlayback(for: (swappingNames ? b : c).path)
        let (movedSecond, secondState) = try history.bindPlayback(for: a.path)
        XCTAssertEqual(movedFirst.id, first.id)
        XCTAssertEqual(movedSecond.id, second.id)
        XCTAssertEqual(firstState?.resumePosition, 42)
        XCTAssertEqual(firstState?.audioTrackID, 3)
        XCTAssertEqual(secondState?.resumePosition, 82)
        XCTAssertEqual(secondState?.audioTrackID, 4)
    }

    func testOfflineAndUnprovenAbsencePreservePlaybackButConfirmedAbsencePurges() async throws {
        let (root, folder) = try fixture()
        let database = root.appendingPathComponent("library.sqlite")
        let store = LibraryFolderStore(databaseURL: database)
        try await store.add(folder)
        let initial = folder.appendingPathComponent("Film.mp4")
        try video(initial)
        _ = try await store.scan()
        let pool = try LibraryDatabase(url: database, migrator: LibrarySchema.migrator).pool
        let registered = try await pool.read { db -> (Int64, String, Data) in
            let row = try XCTUnwrap(Row.fetchOne(db, sql: "SELECT id, last_known_path, bookmark FROM library_folder"))
            return (row[0], row[1], row[2])
        }
        let scanRoot = LibraryScanRoot(id: registered.0, url: folder, volume: nil)
        let unavailable = LibraryScanWalk.Result(root: scanRoot, reachable: false, complete: false, files: [])
        let absent = LibraryScanWalk.Result(root: scanRoot, reachable: true, complete: true, files: [])
        let offline = LibraryScanIndex.Input(result: unavailable, registeredPath: registered.1, bookmark: registered.2)
        let missing = LibraryScanIndex.Input(result: absent, registeredPath: registered.1, bookmark: registered.2)
        try await pool.write { db in
            try db.execute(sql: "INSERT INTO playback_state (media_file_id, position, updated_at) SELECT id, 42, 0 FROM media_file")
            _ = try LibraryScanIndex.apply([offline], at: Date(timeIntervalSince1970: 0), in: db)
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT state FROM media_file"), "offline")
            XCTAssertNil(try Double.fetchOne(db, sql: "SELECT missing_since FROM media_file"))
            _ = try LibraryScanIndex.apply([missing], at: Date(timeIntervalSince1970: 10), in: db)
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT state FROM media_file"), "missing")
            _ = try LibraryScanIndex.apply([missing], at: Date(timeIntervalSince1970: 31 * 24 * 60 * 60), in: db)
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT state FROM media_file"), "missing")
            XCTAssertEqual(try Double.fetchOne(db, sql: "SELECT position FROM playback_state"), 42)
        }
        _ = try await store.scan()
        try await pool.read { db in
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT state FROM media_file"), "present")
            XCTAssertEqual(try Double.fetchOne(db, sql: "SELECT position FROM playback_state"), 42)
        }
        try FileManager.default.removeItem(at: initial)
        _ = try await store.scan()
        try await pool.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM media_file"), 0)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM playback_state"), 0)
        }
    }

    func testTenThousandSyntheticVideoWalkIsUnderTenSeconds() throws {
        let (_, folder) = try fixture()
        for index in 0..<10_000 {
            try video(folder.appendingPathComponent("film-\(index).mp4"))
        }
        let start = ContinuousClock.now
        let result = try LibraryScanWalk.walk(.init(id: 1, url: folder, volume: nil), control: LibraryScanControl())
        let duration = start.duration(to: .now)
        print("10,000-file library walk: \(duration)")
        XCTAssertEqual(result.files.count, 10_000)
        XCTAssertLessThan(duration, .seconds(10))
    }

    func testPausedWalkCanResume() async throws {
        let (_, folder) = try fixture()
        try video(folder.appendingPathComponent("Film.mp4"))
        let control = LibraryScanControl()
        control.setPaused(true)
        let work = Task.detached {
            try LibraryScanWalk.walk(.init(id: 1, url: folder, volume: nil), control: control)
        }
        defer { control.setPaused(false); work.cancel() }
        try await Task.sleep(for: .milliseconds(35))
        control.setPaused(false)
        let result = try await work.value
        XCTAssertEqual(result.files.count, 1)
    }
}
