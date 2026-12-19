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

    private enum RecoveryError: Error {
        case pendingRecovery
        case invalidMarker
        case missingOriginalAndArchive
    }

    private static let sidecars = ["-wal", "-shm", "-journal"]

    private static func marker(at url: URL) -> URL {
        url.appendingPathExtension("recovery")
    }

    /// Playback alone cannot finish recovery without the saved folder grants.
    static func requireNoPendingRecovery(at url: URL) throws {
        do {
            _ = try Data(contentsOf: marker(at: url))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return
        }
        throw RecoveryError.pendingRecovery
    }

    /// Write the recovery marker before moving anything. If both the rollback
    /// and the next startup fail, never mistake a missing database for first launch.
    static func quarantine(at url: URL, fileManager: FileManager = .default) throws -> URL {
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let destination = url.deletingLastPathComponent()
            .appendingPathComponent("Library-corrupt-" + stamp + "-" + UUID().uuidString + ".sqlite")
        let markerURL = marker(at: url)
        guard !fileManager.fileExists(atPath: markerURL.path) else { throw RecoveryError.invalidMarker }
        try Data(destination.lastPathComponent.utf8).write(to: markerURL, options: .atomic)
        do {
            try fileManager.moveItem(at: url, to: destination)
            for suffix in sidecars {
                let source = URL(fileURLWithPath: url.path + suffix)
                if fileManager.fileExists(atPath: source.path) {
                    try fileManager.moveItem(at: source, to: URL(fileURLWithPath: destination.path + suffix))
                }
            }
        } catch {
            // Leave the marker on failure. Startup will restore whatever made
            // it to quarantine before the interrupted move.
            _ = try? resolvePendingRecovery(at: url, fileManager: fileManager)
            throw error
        }
        return destination
    }

    /// Called before opening SQLite so that an interrupted replacement never
    /// implicitly creates a fresh database. Returns an archive to report when
    /// the replacement was installed but its recovery notice was not delivered.
    static func resolvePendingRecovery(at url: URL, fileManager: FileManager = .default) throws -> URL? {
        let markerURL = marker(at: url)
        let data: Data
        do {
            data = try Data(contentsOf: markerURL)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        }
        guard let name = String(data: data, encoding: .utf8),
              name.hasPrefix("Library-corrupt-"), name.hasSuffix(".sqlite"),
              name == URL(fileURLWithPath: name).lastPathComponent else {
            throw RecoveryError.invalidMarker
        }
        let archive = url.deletingLastPathComponent().appendingPathComponent(name)
        let originalExists = fileManager.fileExists(atPath: url.path)
        let archiveExists = fileManager.fileExists(atPath: archive.path)
        if originalExists && archiveExists { return archive }
        if archiveExists {
            try restoreQuarantine(archive, to: url, fileManager: fileManager)
        } else if originalExists {
            try clearPendingRecovery(at: url, fileManager: fileManager)
        } else {
            throw RecoveryError.missingOriginalAndArchive
        }
        return nil
    }

    static func restoreQuarantine(_ archive: URL, to url: URL, fileManager: FileManager = .default) throws {
        // Restore sidecars first and the database last. If any move fails, the
        // original path stays absent and the durable marker can retry safely.
        for suffix in sidecars {
            let source = URL(fileURLWithPath: archive.path + suffix)
            if fileManager.fileExists(atPath: source.path) {
                try fileManager.moveItem(at: source, to: URL(fileURLWithPath: url.path + suffix))
            }
        }
        try fileManager.moveItem(at: archive, to: url)
        try clearPendingRecovery(at: url, fileManager: fileManager)
    }

    static func clearPendingRecovery(at url: URL, fileManager: FileManager = .default) throws {
        try fileManager.removeItem(at: marker(at: url))
    }
}
