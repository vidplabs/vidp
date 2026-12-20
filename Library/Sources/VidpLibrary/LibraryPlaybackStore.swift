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
                    INSERT INTO playback_state (media_file_id, position, aid, sid, updated_at,
                        position_updated_at, aid_updated_at, sid_updated_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?) ON CONFLICT(media_file_id) DO NOTHING
                    """, arguments: [id, entry.position ?? 0, entry.audioTrackID, entry.subtitleTrackID, timestamp,
                        entry.position.map { _ in timestamp }, entry.audioTrackID.map { _ in timestamp },
                        entry.subtitleTrackID.map { _ in timestamp }])
                cleanup.append(contentsOf: entry.sourceKeys)
            }
            let receipt = try JSONEncoder().encode(cleanup)
            try db.execute(sql: "INSERT INTO settings_kv (key, value) VALUES (?, ?)",
                           arguments: [Self.receiptKey, String(decoding: receipt, as: UTF8.self)])
            return cleanup
        }
    }

    func position(for path: String) throws -> State? {
        try positions(for: [path])[path]
    }

    func positions(for paths: [String]) throws -> [String: State] {
        guard !paths.isEmpty else { return [:] }
        return try pool.read { db in
            var result: [String: State] = [:]
            // Bound SQLite bind parameters and share resolution across each batch.
            for start in stride(from: 0, to: paths.count, by: 200) {
                let batch = Array(paths[start..<min(start + 200, paths.count)])
                let rows = try Row.fetchAll(db, sql: Self.resolvedPathsSQL(count: batch.count) + """
                    SELECT r.idx, p.position, p.duration, p.watched, p.aid, p.sid
                    FROM resolved r JOIN playback_state p ON p.media_file_id = r.media_id
                    """, arguments: StatementArguments(batch))
                for row in rows {
                    let index: Int = row["idx"]
                    result[batch[index]] = State(position: row["position"], duration: row["duration"],
                        watched: row["watched"], audioTrackID: row["aid"], subtitleTrackID: row["sid"])
                }
            }
            return result
        }
    }

    func saveTrack(for path: String, track: LibraryPlaybackSession.Track, id: Int, now: Date = Date()) throws {
        guard path.hasPrefix("/"), id >= (track == .audio ? 1 : 0) else { return }
        let timestamp = now.timeIntervalSince1970
        let column = track == .audio ? "aid" : "sid"
        let fingerprint = try fingerprintForNewFile(path)
        try pool.write { db in
            let mediaID = try Self.ensureMediaFile(path: path, timestamp: timestamp, fingerprint: fingerprint, in: db)
            try db.execute(sql: """
                INSERT INTO playback_state (media_file_id, position, \(column), updated_at, \(column)_updated_at)
                VALUES (?, 0, ?, ?, ?)
                ON CONFLICT(media_file_id) DO UPDATE SET
                    \(column) = excluded.\(column),
                    \(column)_updated_at = excluded.\(column)_updated_at, updated_at = excluded.updated_at
                """, arguments: [mediaID, id, timestamp, timestamp])
        }
    }

    func savePosition(for path: String, position: Double, duration: Double, now: Date = Date()) throws {
        guard path.hasPrefix("/"), position.isFinite, position >= 0, duration.isFinite, duration > 0 else { return }
        let timestamp = now.timeIntervalSince1970
        let position = min(position, duration)
        let watched = position > 0 && (position / duration >= 0.9 || duration - position < 180)
        let fingerprint = try fingerprintForNewFile(path)
        try pool.write { db in
            let id = try Self.ensureMediaFile(path: path, timestamp: timestamp, fingerprint: fingerprint, in: db)
            try db.execute(sql: """
                INSERT INTO playback_state (media_file_id, position, duration, watched, last_played_at,
                    updated_at, position_updated_at)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(media_file_id) DO UPDATE SET
                    position = excluded.position, duration = excluded.duration, watched = excluded.watched,
                    last_played_at = excluded.last_played_at, updated_at = excluded.updated_at,
                    position_updated_at = excluded.position_updated_at
                """, arguments: [id, position, duration, watched, timestamp, timestamp, timestamp])
        }
    }


    /// Merge only fields that were actually written, each by its own timestamp.
    /// An audio selection never stands in for a position or subtitle update.
    static func mergePlayback(from source: Int64, into target: Int64, in db: Database) throws {
        guard source != target else { return }
        let groups = [
            ("position_updated_at", ["position", "duration", "watched", "play_count", "last_played_at"]),
            ("aid_updated_at", ["aid"]),
            ("sid_updated_at", ["sid"])
        ]
        let updates = groups.flatMap { clock, fields in
            let newer = "excluded.\(clock) IS NOT NULL AND (playback_state.\(clock) IS NULL OR excluded.\(clock) > playback_state.\(clock))"
            return (fields + [clock]).map { field in
                "\(field) = CASE WHEN \(newer) THEN excluded.\(field) ELSE playback_state.\(field) END"
            }
        }
        try db.execute(sql: """
            INSERT INTO playback_state (media_file_id, position, duration, watched, play_count,
                last_played_at, aid, sid, speed, updated_at, position_updated_at, aid_updated_at, sid_updated_at)
            SELECT ?, position, duration, watched, play_count, last_played_at, aid, sid, speed, updated_at,
                coalesce(position_updated_at, last_played_at,
                    CASE WHEN position != 0 OR duration IS NOT NULL OR watched != 0 OR play_count != 0 THEN updated_at END),
                coalesce(aid_updated_at, CASE WHEN aid IS NOT NULL THEN updated_at END),
                coalesce(sid_updated_at, CASE WHEN sid IS NOT NULL THEN updated_at END)
            FROM playback_state WHERE media_file_id = ?
            ON CONFLICT(media_file_id) DO UPDATE SET
                \(updates.joined(separator: ", ")),
                speed = coalesce(playback_state.speed, excluded.speed),
                updated_at = max(playback_state.updated_at, excluded.updated_at)
            """, arguments: [target, source])
    }

    private static func mediaFileID(path: String, in db: Database) throws -> Int64? {
        try Int64.fetchOne(db, sql: resolvedPathsSQL(count: 1) + "SELECT media_id FROM resolved",
                           arguments: [path])
    }

    private static func resolvedPathsSQL(count: Int) -> String {
        let placeholders = (0..<count).map { "(\($0), ?)" }.joined(separator: ", ")
        // Resolve roots first, then look up the suffix through the existing
        // (folder_id, rel_path) index. CROSS JOIN fixes the loop order so SQLite
        // does not start with every media row and reconstruct absolute paths.
        // Preserve scanned precedence and the lowest media ID on overlapping
        // roots; prefer that row even if it has no playback state yet.
        return """
            WITH requested(idx, path) AS (VALUES \(placeholders)),
            scanned AS (
                SELECT r.idx, min(m.id) AS media_id
                FROM requested r
                CROSS JOIN library_folder f
                CROSS JOIN media_file m
                WHERE substr(r.path, 1, length(rtrim(f.last_known_path, '/')) + 1)
                        = rtrim(f.last_known_path, '/') || '/'
                  AND f.enabled = 1 AND m.state = 'present'
                  AND m.folder_id = f.id
                  AND m.rel_path = substr(r.path, length(rtrim(f.last_known_path, '/')) + 2)
                GROUP BY r.idx
            ),
            resolved AS (
                SELECT r.idx, coalesce(s.media_id, (
                    SELECT m.id FROM media_file m
                    WHERE m.folder_id IS NULL AND m.rel_path = r.path
                    ORDER BY m.id LIMIT 1
                )) AS media_id
                FROM requested r LEFT JOIN scanned s ON s.idx = r.idx
            )

            """
    }

    private func fingerprintForNewFile(_ path: String) throws -> Data? {
        guard try pool.read({ try Self.mediaFileID(path: path, in: $0) }) == nil else { return nil }
        // File I/O must not hold a SQLite transaction while a drive responds.
        return LibraryScanWalk.playbackFingerprint(at: path)
    }

    private static func ensureMediaFile(
        path: String, timestamp: Double, fingerprint: Data? = nil, in db: Database
    ) throws -> Int64 {
        if let existing = try mediaFileID(path: path, in: db) { return existing }
        try db.execute(sql: "INSERT INTO media_file (rel_path, added_at, fingerprint) VALUES (?, ?, ?)",
                       arguments: [path, timestamp, fingerprint])
        return db.lastInsertedRowID
    }
}
