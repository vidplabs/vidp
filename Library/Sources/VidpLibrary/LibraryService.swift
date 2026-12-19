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
        quarantinedDatabaseURL = try LibraryDatabase.resolvePendingRecovery(at: databaseURL)
        database = try LibraryDatabase(url: databaseURL, migrator: migrator)
        if quarantinedDatabaseURL != nil { try LibraryDatabase.clearPendingRecovery(at: databaseURL) }
    }

    /// Call at startup, before anyone else opens the same file. The caller
    /// supplies separately saved folder grants and uses the quarantine URL
    /// as the signal to log/show the one-time loss-of-watch-state notice.
    init(
        rebuildingCorruptDatabaseAt url: URL,
        installReplacement: (URL, URL) throws -> Void = { try FileManager.default.moveItem(at: $0, to: $1) },
        restoreFolders: (Database) throws -> Void
    ) throws {
        databaseURL = url
        let previousArchive = try LibraryDatabase.resolvePendingRecovery(at: url)
        do {
            let opened = try LibraryDatabase(url: url, migrator: LibrarySchema.migrator)
            if previousArchive != nil { try LibraryDatabase.clearPendingRecovery(at: url) }
            database = opened
            quarantinedDatabaseURL = previousArchive
        } catch where previousArchive == nil && LibraryDatabase.isCorruption(error) {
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
            let archive = try LibraryDatabase.quarantine(at: url)
            do {
                try installReplacement(stagedURL, url)
            } catch {
                // Keep the marker if rollback also fails. A later startup must
                // resolve or report that interrupted recovery before opening.
                try LibraryDatabase.restoreQuarantine(archive, to: url)
                throw error
            }
            database = try LibraryDatabase(url: url, migrator: LibrarySchema.migrator)
            try LibraryDatabase.clearPendingRecovery(at: url)
            quarantinedDatabaseURL = archive
        }
    }

    func rebuildSearchIndex() throws {
        try database.pool.write { try LibrarySchema.rebuildSearchIndex(in: $0) }
    }
}
