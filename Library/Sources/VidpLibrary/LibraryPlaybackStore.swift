// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import GRDB

public struct LibraryPlaybackState: Equatable, Sendable {
    public let position: Double
    public let duration: Double?
    public let watched: Bool
    public let audioTrackID: Int?
    public let subtitleTrackID: Int?

    public var resumePosition: Double { watched ? 0 : position }
}

struct LibraryPlaybackStore {
    typealias State = LibraryPlaybackState

    private static let receiptKey = "legacy-playback-import-v1"
    let pool: DatabasePool

    /// The receipt and imported rows share one transaction. If the caller
    /// stops before removing defaults, a retry returns the same cleanup keys.
    func importLegacy(_ snapshot: @autoclosure () -> LegacyPlaybackSnapshot, now: Date = Date()) throws -> [String] {
        try pool.write { db in
            if let receipt = try Data.fetchOne(db, sql: "SELECT value FROM settings_kv WHERE key = ?",
                                              arguments: [Self.receiptKey]) {
                return try JSONDecoder().decode([String].self, from: receipt)
            }
            let timestamp = now.timeIntervalSince1970
            var cleanup: [String] = []
            for entry in snapshot().entries {
                let id = try Self.ensureMediaFile(path: entry.path, timestamp: timestamp, in: db)
                try db.execute(sql: """
                    INSERT INTO playback_state (media_file_id, position, aid, sid, updated_at)
                    VALUES (?, ?, ?, ?, ?) ON CONFLICT(media_file_id) DO NOTHING
                    """, arguments: [id, entry.position ?? 0, entry.audioTrackID, entry.subtitleTrackID, timestamp])
                cleanup.append(contentsOf: entry.sourceKeys)
            }
            let receipt = try JSONEncoder().encode(cleanup)
            try db.execute(sql: "INSERT INTO settings_kv (key, value) VALUES (?, ?)",
                           arguments: [Self.receiptKey, String(decoding: receipt, as: UTF8.self)])
            return cleanup
        }
    }

    func position(for path: String) throws -> State? {
        try pool.read { try Self.position(for: path, in: $0) }
    }

    func positions(for paths: [String]) throws -> [String: State] {
        try pool.read { db in
            var result: [String: State] = [:]
            for path in paths { result[path] = try Self.position(for: path, in: db) }
            return result
        }
    }

    private static func position(for path: String, in db: Database) throws -> State? {
        guard let id = try mediaFileID(path: path, in: db),
              let row = try Row.fetchOne(db, sql: """
                SELECT position, duration, watched, aid, sid FROM playback_state WHERE media_file_id = ?
                """, arguments: [id]) else { return nil }
        return State(position: row["position"], duration: row["duration"], watched: row["watched"],
                     audioTrackID: row["aid"], subtitleTrackID: row["sid"])
    }

    func saveTrack(for path: String, track: LibraryPlaybackSession.Track, id: Int, now: Date = Date()) throws {
        guard path.hasPrefix("/"), id >= (track == .audio ? 1 : 0) else { return }
        let timestamp = now.timeIntervalSince1970
        let column = track == .audio ? "aid" : "sid"
        try pool.write { db in
            let mediaID = try Self.ensureMediaFile(path: path, timestamp: timestamp, in: db)
            try db.execute(sql: """
                INSERT INTO playback_state (media_file_id, position, \(column), updated_at)
                VALUES (?, 0, ?, ?)
                ON CONFLICT(media_file_id) DO UPDATE SET
                    \(column) = excluded.\(column), updated_at = excluded.updated_at
                """, arguments: [mediaID, id, timestamp])
        }
    }

    func savePosition(for path: String, position: Double, duration: Double, now: Date = Date()) throws {
        guard path.hasPrefix("/"), position.isFinite, position >= 0, duration.isFinite, duration > 0 else { return }
        let timestamp = now.timeIntervalSince1970
        let position = min(position, duration)
        let watched = position > 0 && (position / duration >= 0.9 || duration - position < 180)
        try pool.write { db in
            let id = try Self.ensureMediaFile(path: path, timestamp: timestamp, in: db)
            try db.execute(sql: """
                INSERT INTO playback_state (media_file_id, position, duration, watched, last_played_at, updated_at)
                VALUES (?, ?, ?, ?, ?, ?)
                ON CONFLICT(media_file_id) DO UPDATE SET
                    position = excluded.position, duration = excluded.duration, watched = excluded.watched,
                    last_played_at = excluded.last_played_at, updated_at = excluded.updated_at
                """, arguments: [id, position, duration, watched, timestamp, timestamp])
        }
    }

    private static func mediaFileID(path: String, in db: Database) throws -> Int64? {
        try Int64.fetchOne(db, sql: """
            SELECT m.id FROM media_file m
            LEFT JOIN library_folder f ON f.id = m.folder_id
            WHERE (m.folder_id IS NULL AND m.rel_path = ?)
                OR (m.folder_id IS NOT NULL AND rtrim(f.last_known_path, '/') || '/' || m.rel_path = ?)
            ORDER BY m.folder_id IS NULL, m.id LIMIT 1
            """, arguments: [path, path])
    }

    private static func ensureMediaFile(path: String, timestamp: Double, in db: Database) throws -> Int64 {
        if let existing = try mediaFileID(path: path, in: db) { return existing }
        try db.execute(sql: "INSERT INTO media_file (rel_path, added_at) VALUES (?, ?)", arguments: [path, timestamp])
        return db.lastInsertedRowID
    }
}
