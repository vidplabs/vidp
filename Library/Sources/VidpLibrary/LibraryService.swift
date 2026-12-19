// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import GRDB

/// Owns a single Library database. The application can keep this service
/// separate from playback, and tests can use a temporary database.
actor LibraryService {
    private enum RebuildError: Error { case checkpointBusy }

    let databaseURL: URL
    let quarantinedDatabaseURL: URL?
    private let database: LibraryDatabase

    init(databaseURL: URL, migrator: DatabaseMigrator = LibrarySchema.migrator) throws {
        self.databaseURL = databaseURL
        quarantinedDatabaseURL = nil
        database = try LibraryDatabase(url: databaseURL, migrator: migrator)
    }

    /// Call at startup, before anyone else opens the same file. The caller
    /// supplies separately saved folder grants and uses the quarantine URL
    /// as the signal to log/show the one-time loss-of-watch-state notice.
    init(rebuildingCorruptDatabaseAt url: URL, restoreFolders: (Database) throws -> Void) throws {
        databaseURL = url
        do {
            database = try LibraryDatabase(url: url, migrator: LibrarySchema.migrator)
            quarantinedDatabaseURL = nil
        } catch where LibraryDatabase.isCorruption(error) {
            // Seed and checkpoint the replacement before moving the original.
            // If seeding fails, the canonical database remains intact.
            let manager = FileManager.default
            let scratch = url.deletingLastPathComponent()
                .appendingPathComponent(".Library-rebuild-" + UUID().uuidString, isDirectory: true)
            try manager.createDirectory(at: scratch, withIntermediateDirectories: false)
            defer { try? manager.removeItem(at: scratch) }
            let stagedURL = scratch.appendingPathComponent("Library.sqlite")
            do {
                let staged = try LibraryDatabase(url: stagedURL, migrator: LibrarySchema.migrator)
                try staged.pool.write(restoreFolders)
                try staged.pool.writeWithoutTransaction { db in
                    let checkpoint = try Row.fetchOne(db, sql: "PRAGMA wal_checkpoint(TRUNCATE)")
                    guard let checkpoint, (checkpoint[0] as Int) == 0 else {
                        throw RebuildError.checkpointBusy
                    }
                }
            }
            quarantinedDatabaseURL = try LibraryDatabase.quarantine(at: url)
            try manager.moveItem(at: stagedURL, to: url)
            database = try LibraryDatabase(url: url, migrator: LibrarySchema.migrator)
        }
    }

    func rebuildSearchIndex() throws {
        try database.pool.write { try LibrarySchema.rebuildSearchIndex(in: $0) }
    }
}
