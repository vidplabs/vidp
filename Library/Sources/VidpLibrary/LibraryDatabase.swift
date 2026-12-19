// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import GRDB

/// Disk-backed storage for the library. Callers supply schema migrations so
/// opening an existing database never silently resets data.
struct LibraryDatabase {
    enum OpenError: Error, Equatable {
        case integrityCheckFailed([String])
    }

    let pool: DatabasePool

    static func defaultURL(fileManager: FileManager = .default) throws -> URL {
        try fileManager.url(for: .applicationSupportDirectory, in: .userDomainMask,
                            appropriateFor: nil, create: false)
            .appendingPathComponent("com.vidp.vidp", isDirectory: true)
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Library.sqlite", isDirectory: false)
    }

    init(url: URL, migrator: DatabaseMigrator) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        var configuration = Configuration()
        configuration.foreignKeysEnabled = true
        let pool = try DatabasePool(path: url.path, configuration: configuration)
        let result = try pool.read { db in
            try String.fetchAll(db, sql: "PRAGMA quick_check")
        }
        guard result == ["ok"] else { throw OpenError.integrityCheckFailed(result) }
        try migrator.migrate(pool)
        self.pool = pool
    }
}
