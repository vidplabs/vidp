// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import GRDB
@testable import VidpLibrary
import XCTest

final class LibraryDatabaseTests: XCTestCase {
    func testOpensDiskDatabaseInWALAndPreservesDataAcrossReopen() throws {
        let root = try fixtureDirectory()
        let url = root.appendingPathComponent("Nested/Library.sqlite")
        var migrator = DatabaseMigrator()
        migrator.registerMigration("fixture") { db in
            try db.execute(sql: "CREATE TABLE fixture (value TEXT NOT NULL)")
        }
        do {
            let database = try LibraryDatabase(url: url, migrator: migrator)
            let mode = try database.pool.read { try String.fetchOne($0, sql: "PRAGMA journal_mode") }
            XCTAssertEqual(mode, "wal")
            try database.pool.write { try $0.execute(sql: "INSERT INTO fixture VALUES ('saved')") }
        }
        let reopened = try LibraryDatabase(url: url, migrator: migrator)
        let values = try reopened.pool.read { try String.fetchAll($0, sql: "SELECT value FROM fixture") }
        XCTAssertEqual(values, ["saved"])
    }

    func testDefaultDatabaseLocationUsesVidpApplicationSupport() throws {
        let url = try LibraryDatabase.defaultURL()
        XCTAssertEqual(url.pathComponents.suffix(3), ["Application Support", "Vidp", "Library.sqlite"])
    }

    func testServiceUsesInjectedDatabaseLocation() async throws {
        let url = try fixtureDirectory().appendingPathComponent("Library.sqlite")
        let service = try LibraryService(databaseURL: url, migrator: DatabaseMigrator())
        let location = await service.databaseURL
        XCTAssertEqual(location, url)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    }

    func testInvalidDatabaseIsNotReplacedOrDeletedOnOpen() throws {
        let url = try fixtureDirectory().appendingPathComponent("Library.sqlite")
        let fixture = Data("not a SQLite file".utf8)
        try fixture.write(to: url)
        XCTAssertThrowsError(try LibraryDatabase(url: url, migrator: DatabaseMigrator()))
        XCTAssertEqual(try Data(contentsOf: url), fixture)
    }

    private func fixtureDirectory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root
    }
}
