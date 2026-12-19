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
            .appendingPathComponent("Vidp", isDirectory: true)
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
    static func isCorruption(_ error: Error) -> Bool {
        if error is OpenError { return true }
        guard let databaseError = error as? DatabaseError else { return false }
        return databaseError.resultCode == .SQLITE_CORRUPT || databaseError.resultCode == .SQLITE_NOTADB
    }

    /// Preserve the original and any SQLite sidecars together; never rebuild
    /// over a file that failed to move. The unique suffix avoids overwrites.
    static func quarantine(at url: URL, fileManager: FileManager = .default) throws -> URL {
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let destination = url.deletingLastPathComponent()
            .appendingPathComponent("Library-corrupt-" + stamp + "-" + UUID().uuidString + ".sqlite")
        var moved: [(source: URL, destination: URL)] = []
        do {
            for suffix in ["", "-wal", "-shm", "-journal"] {
                let source = URL(fileURLWithPath: url.path + suffix)
                let target = URL(fileURLWithPath: destination.path + suffix)
                if !suffix.isEmpty && !fileManager.fileExists(atPath: source.path) { continue }
                try fileManager.moveItem(at: source, to: target)
                moved.append((source, target))
            }
        } catch {
            for pair in moved.reversed() {
                try? fileManager.moveItem(at: pair.destination, to: pair.source)
            }
            throw error
        }
        return destination
    }
}
