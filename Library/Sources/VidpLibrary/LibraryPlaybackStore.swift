// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import CryptoKit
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

    private static let obsoleteReceiptKey = "legacy-playback-import-v1"
    // Legacy defaults carry no historical timestamp. This reserved field
    // clock denotes an imported fallback, not an observed playback event.
    // NULL still means no recorded value; real checkpoints always replace
    // this provenance with their actual clock, even for zero resume/sid 0.
    static let legacyFieldClock: Double = -1
    let pool: DatabasePool
    private let volumeUUID: (URL) -> String?

    init(pool: DatabasePool, volumeUUID: @escaping (URL) -> String? = {
        try? $0.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
    }) {
        self.pool = pool
        self.volumeUUID = volumeUUID
    }

    struct LegacyImportOutcome {
        var imported: [String] = []
        var superseded: [String] = []
        var permanentlyRemoved: [String] = []
        var deferred: [String] = []
        var cleanupKeys: [String] { (imported + superseded + permanentlyRemoved).sorted() }
    }

    /// Each startup reconciles the calling defaults domain's actual snapshot.
    /// Existing valid SQLite fields (including explicit watched/zero resume
    /// and subtitle-off) win, while unrecorded fields and new files can import.
    /// The database transaction itself makes retries idempotent: after a crash
    /// between commit and defaults cleanup those same fields are authoritative.
    /// An old v1 database-wide list of key names proves nothing about a new
    /// defaults domain or changed values, so it must never be used for cleanup.
    func importLegacy(_ snapshot: LegacyPlaybackSnapshot, now: Date = Date(),
                      observe: (String) -> LibraryScanWalk.PlaybackObservation? = LibraryScanWalk.stablePlaybackObservation(at:)) throws -> LegacyImportOutcome {
        let entries = snapshot.entries + snapshot.unavailableEntries
        // Reserve observation ordering before reading the real file bytes,
        // just like scan/open. Sampling is bounded and outside the writer.
        let revision = snapshot.entries.isEmpty ? 0 : try pool.write { try Self.nextObservationRevision(in: $0) }
        let observations = Dictionary(uniqueKeysWithValues: snapshot.entries.compactMap { entry in
            observe(entry.path).map { (entry.path, $0) }
        })
        let observationVolumes = observations.compactMapValues { observation in
            volumeUUID(URL(fileURLWithPath: observation.canonicalPath))
        }
        // Resolve path aliases outside the database transaction. The stored
        // permanent-removal marker is a path hash only, not former media data.
        let canonical = Dictionary(uniqueKeysWithValues: entries.map { entry in
            (entry.path, URL(fileURLWithPath: entry.path).standardizedFileURL.resolvingSymlinksInPath().path)
        })
        return try pool.write { db in
            let timestamp = now.timeIntervalSince1970
            var outcome = LegacyImportOutcome()
            for entry in entries {
                let keys = [Self.permanentRemovalPathKey(entry.path), Self.permanentRemovalPathKey(canonical[entry.path] ?? entry.path)]
                if try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM permanent_removal_path_epoch WHERE path_hash IN (?, ?))", arguments: StatementArguments(keys)) == true {
                    // Legacy path-only values have no generation or file
                    // fingerprint. A prior explicit permanent deletion wins;
                    // never attach its old history to a newly acquired file.
                    // Normal new SQLite playback is unaffected by this rule.
                    outcome.permanentlyRemoved += entry.sourceKeys
                    continue
                }
                guard let observation = observations[entry.path], observation.stillCurrent(at: entry.path) else {
                    outcome.deferred += entry.sourceKeys
                    continue
                }
                let fingerprint = observation.fingerprint
                let volume = observationVolumes[entry.path]
                // A newer conflicting scan/open makes this observation stale.
                guard try Bool.fetchOne(db, sql: """
                    SELECT EXISTS(SELECT 1 FROM playback_path_identity WHERE path = ? AND revision > ? AND fingerprint != ?)
                    """, arguments: [entry.path, revision, fingerprint]) != true else {
                    outcome.deferred += entry.sourceKeys
                    continue
                }
                let exact = try Int64.fetchOne(db, sql: Self.resolvedPathsSQL(count: 1, requireFingerprint: true, includeUnavailable: true, volumeScoped: true) + "SELECT media_id FROM resolved", arguments: [entry.path, volume, fingerprint])
                let id: Int64
                if let exact {
                    // Match the actual content, not a cached path observation.
                    // If indexed version evidence changed, wait for scanner
                    // reconciliation rather than consuming the legacy values.
                    guard let row = try Row.fetchOne(db, sql: "SELECT state, size, mtime, file_resource_id FROM media_file WHERE id = ?", arguments: [exact]),
                          (row["state"] as String) != "ignored",
                          (row["size"] as Int64?).map({ $0 == observation.identity.size }) != false,
                          (row["mtime"] as Double?).map({ observation.mtime == $0 }) != false,
                          (row["file_resource_id"] as Data?).map({ observation.resourceID == $0 }) != false else {
                        outcome.deferred += entry.sourceKeys
                        continue
                    }
                    id = exact
                } else {
                    // An older path-only row, indexed or standalone, has no
                    // evidence tying its existing history to today's file.
                    // Preserve both sources until a normal scan/open latches
                    // the identity. A known *different* fingerprint is not a
                    // conflict: create a distinct row for this current file.
                    let known = try Int64.fetchOne(db, sql: Self.resolvedPathsSQL(count: 1, includeUnavailable: true, volumeScoped: true) + "SELECT media_id FROM resolved", arguments: [entry.path, volume])
                    let knownRow = try known.flatMap { try Row.fetchOne(db, sql: "SELECT fingerprint, state FROM media_file WHERE id = ?", arguments: [$0]) }
                    if let knownRow, (knownRow["fingerprint"] as Data?) == nil, (knownRow["state"] as String) != "ignored" {
                        outcome.deferred += entry.sourceKeys
                        continue
                    }
                    // The scanner subsequently adopts/merges this exact
                    // fingerprinted standalone row, without touching old A.
                    try db.execute(sql: "INSERT INTO media_file (rel_path, added_at, fingerprint, detached_volume_uuid) VALUES (?, ?, ?, ?)", arguments: [entry.path, timestamp, fingerprint, volume])
                    id = db.lastInsertedRowID
                }
                try Self.claimStandaloneVolume(id, volume: volume, in: db)
                try db.execute(sql: """
                    INSERT INTO playback_path_identity(path, fingerprint, revision, volume_uuid) VALUES (?, ?, ?, ?)
                    ON CONFLICT(path) DO UPDATE SET fingerprint = excluded.fingerprint, revision = excluded.revision,
                        volume_uuid = excluded.volume_uuid
                    WHERE excluded.revision > playback_path_identity.revision
                    """, arguments: [entry.path, fingerprint, revision, volume])
                // Preserve any effective clocks from older rows before a
                // fallback import advances the row's bookkeeping updated_at.
                try Self.normalizeFieldClocks(for: id, in: db)
                let existing = try Row.fetchOne(db, sql: """
                    SELECT position, duration, watched, play_count, last_played_at, aid, sid,
                           position_updated_at FROM playback_state WHERE media_file_id = ?
                    """, arguments: [id])
                let hasPosition: Bool
                if let existing {
                    let position: Double = existing["position"]
                    hasPosition = (existing["watched"] as Bool) || (position.isFinite && position >= 0 &&
                        ((existing["position_updated_at"] as Double?) != nil || position != 0 ||
                         (existing["duration"] as Double?) != nil || (existing["last_played_at"] as Double?) != nil ||
                         (existing["play_count"] as Int) != 0))
                } else { hasPosition = false }
                let audio: Int? = existing.flatMap { $0["aid"] as Int? }
                let subtitle: Int? = existing.flatMap { $0["sid"] as Int? }
                let position = hasPosition ? nil : entry.position
                let aid = audio.map { $0 > 0 } == true ? nil : entry.audioTrackID
                let sid = subtitle.map { $0 >= 0 } == true ? nil : entry.subtitleTrackID
                if existing == nil {
                    try db.execute(sql: """
                        INSERT INTO playback_state (media_file_id, position, aid, sid, updated_at,
                            position_updated_at, aid_updated_at, sid_updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                        """, arguments: [id, position ?? 0, aid, sid, timestamp,
                            position.map { _ in Self.legacyFieldClock }, aid.map { _ in Self.legacyFieldClock }, sid.map { _ in Self.legacyFieldClock }])
                } else if position != nil || aid != nil || sid != nil {
                    // Fill only genuinely unrecorded fields, never overwrite
                    // a more recent checkpoint or invent duration/watched data.
                    try db.execute(sql: """
                        UPDATE playback_state SET position = coalesce(?, position), aid = coalesce(?, aid), sid = coalesce(?, sid),
                            position_updated_at = coalesce(?, position_updated_at), aid_updated_at = coalesce(?, aid_updated_at),
                            sid_updated_at = coalesce(?, sid_updated_at), updated_at = max(updated_at, ?) WHERE media_file_id = ?
                        """, arguments: [position, aid, sid, position.map { _ in Self.legacyFieldClock }, aid.map { _ in Self.legacyFieldClock },
                            sid.map { _ in Self.legacyFieldClock }, timestamp, id])
                }
                for key in entry.sourceKeys {
                    let imported = key.hasPrefix("pos:") ? position != nil : key.hasPrefix("aid:") ? aid != nil : sid != nil
                    if imported { outcome.imported.append(key) }
                    else { outcome.superseded.append(key) }
                }
            }
            // This obsolete receipt contained paths and only key names. Clear
            // it transactionally, without replaying any cleanup from it.
            try db.execute(sql: "DELETE FROM settings_kv WHERE key = ?", arguments: [Self.obsoleteReceiptKey])
            return outcome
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
                let rows = try Row.fetchAll(db, sql: Self.resolvedPathsSQL(count: batch.count, preferObserved: true) + """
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

    func saveTrack(for path: String, track: LibraryPlaybackSession.Track, id: Int, now: Date = Date(), binding: Binding? = nil) throws {
        guard path.hasPrefix("/"), id >= (track == .audio ? 1 : 0) else { return }
        let timestamp = now.timeIntervalSince1970
        let column = track == .audio ? "aid" : "sid"
        let fingerprint = try binding == nil ? fingerprintForNewFile(path) : nil
        try pool.write { db in
            let mediaID = try binding.map { try Self.mediaID(for: $0, timestamp: timestamp, in: db) }
                ?? Self.ensureMediaFile(path: path, timestamp: timestamp, fingerprint: fingerprint, in: db)
            try db.execute(sql: """
                INSERT INTO playback_state (media_file_id, position, \(column), updated_at, \(column)_updated_at)
                VALUES (?, 0, ?, ?, ?)
                ON CONFLICT(media_file_id) DO UPDATE SET
                    \(column) = excluded.\(column),
                    \(column)_updated_at = excluded.\(column)_updated_at, updated_at = excluded.updated_at
                """, arguments: [mediaID, id, timestamp, timestamp])
        }
    }

    /// Return whether a committed checkpoint needs auto-delete reconciliation.
    /// Ordinary progress writes must not trigger another filesystem eligibility pass.
    @discardableResult
    func savePosition(for path: String, position: Double, duration: Double, now: Date = Date(), binding: Binding? = nil,
                      trackAutoDeleteChange: Bool = false) throws -> Bool {
        guard path.hasPrefix("/"), position.isFinite, position >= 0, duration.isFinite, duration > 0 else { return false }
        let timestamp = now.timeIntervalSince1970
        let position = min(position, duration)
        let watched = position > 0 && (position / duration >= 0.9 || duration - position < 180)
        let fingerprint = try binding == nil ? fingerprintForNewFile(path) : nil
        return try pool.write { db in
            let id = try binding.map { try Self.mediaID(for: $0, timestamp: timestamp, in: db) }
                ?? Self.ensureMediaFile(path: path, timestamp: timestamp, fingerprint: fingerprint, in: db)
            let previouslyWatched = try Bool.fetchOne(db, sql: "SELECT watched FROM playback_state WHERE media_file_id = ?", arguments: [id]) ?? false
            try db.execute(sql: """
                INSERT INTO playback_state (media_file_id, position, duration, watched, last_played_at,
                    updated_at, position_updated_at)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(media_file_id) DO UPDATE SET
                    position = excluded.position, duration = excluded.duration, watched = excluded.watched,
                    last_played_at = excluded.last_played_at, updated_at = excluded.updated_at,
                    position_updated_at = excluded.position_updated_at
                """, arguments: [id, position, duration, watched, timestamp, timestamp, timestamp])
            if previouslyWatched && !watched {
                try LibraryFolderStore.invalidateAutoDeleteAfterUnwatch([id], in: db)
            }
            guard trackAutoDeleteChange else { return false }
            if previouslyWatched != watched { return true }
            // A fresh canonical checkpoint can release cancellation/replay
            // suppression even when the watched flag stays true. Read the
            // durable state in this transaction rather than guessing from UI.
            guard watched else { return false }
            // A corrupt scheduler record must not roll back playback history.
            guard let state = try? LibraryAutoDeleteState.load(db) else { return true }
            return state.configuration.enabled && state.suppressions.contains {
                $0.proof.mediaID == id && timestamp > ($0.positionClock ?? -.infinity)
            }
        }
    }


    /// Old rows may contain actual values before independent field clocks
    /// were introduced. Freeze their existing effective timestamps before
    /// a merge or legacy import changes row metadata. Explicit field clocks
    /// (including legacy provenance) are never reinterpreted or promoted.
    private static func normalizeFieldClocks(for id: Int64, in db: Database) throws {
        try db.execute(sql: """
            UPDATE playback_state SET
                position_updated_at = coalesce(position_updated_at, last_played_at,
                    CASE WHEN position != 0 OR duration IS NOT NULL OR watched != 0 OR play_count != 0 THEN updated_at END),
                aid_updated_at = coalesce(aid_updated_at, CASE WHEN aid > 0 THEN updated_at END),
                sid_updated_at = coalesce(sid_updated_at, CASE WHEN sid >= 0 THEN updated_at END)
            WHERE media_file_id = ? AND (
                (position_updated_at IS NULL AND (last_played_at IS NOT NULL OR position != 0 OR duration IS NOT NULL OR watched != 0 OR play_count != 0))
                OR (aid_updated_at IS NULL AND aid > 0) OR (sid_updated_at IS NULL AND sid >= 0))
            """, arguments: [id])
    }

    /// Merge proven identities field by field. An unknown-time legacy value
    /// fills only an absent field; actual recorded playback always outranks
    /// fallback data in either direction. When both values are real use their
    /// own clocks; when both are legacy retain the existing target value.
    static func mergePlayback(from source: Int64, into target: Int64, in db: Database) throws {
        guard source != target else { return }
        try normalizeFieldClocks(for: source, in: db)
        try normalizeFieldClocks(for: target, in: db)
        // Callers merge only proven aliases of one media identity. Preserve
        // the most recent explicit visibility decision without changing
        // playback state, paths, or scanner availability.
        try LibraryItemVisibilityStore.mergeDecision(from: source, into: target, in: db)
        let groups = [
            ("position_updated_at", ["position", "duration", "watched", "play_count", "last_played_at"]),
            ("aid_updated_at", ["aid"]),
            ("sid_updated_at", ["sid"])
        ]
        let updates = groups.flatMap { clock, fields in
            let incoming = "excluded.\(clock)", current = "playback_state.\(clock)"
            let legacy = Self.legacyFieldClock
            let newer = "\(incoming) IS NOT NULL AND (\(current) IS NULL OR (\(incoming) != \(legacy) AND (\(current) = \(legacy) OR \(incoming) > \(current))))"
            return (fields + [clock]).map { field in
                "\(field) = CASE WHEN \(newer) THEN excluded.\(field) ELSE playback_state.\(field) END"
            }
        }
        try db.execute(sql: """
            INSERT INTO playback_state (media_file_id, position, duration, watched, play_count,
                last_played_at, aid, sid, speed, updated_at, position_updated_at, aid_updated_at, sid_updated_at,
                continue_watching_dismissed_at)
            SELECT ?, position, duration, watched, play_count, last_played_at, aid, sid, speed, updated_at,
                position_updated_at, aid_updated_at, sid_updated_at, continue_watching_dismissed_at
            FROM playback_state WHERE media_file_id = ?
            ON CONFLICT(media_file_id) DO UPDATE SET
                \(updates.joined(separator: ", ")),
                speed = coalesce(playback_state.speed, excluded.speed),
                continue_watching_dismissed_at = CASE
                    WHEN playback_state.continue_watching_dismissed_at IS NULL THEN excluded.continue_watching_dismissed_at
                    WHEN excluded.continue_watching_dismissed_at IS NULL THEN playback_state.continue_watching_dismissed_at
                    ELSE max(playback_state.continue_watching_dismissed_at, excluded.continue_watching_dismissed_at) END,
                updated_at = max(playback_state.updated_at, excluded.updated_at)
            """, arguments: [target, source])
        // Keep every live session attached through subsequent moves/merges.
        // Updating tokens in this transaction avoids obsolete path and row-ID reuse.
        try db.execute(sql: "UPDATE media_playback_binding SET media_file_id = ? WHERE media_file_id = ?",
                       arguments: [target, source])
    }

    struct Binding: Sendable {
        let path: String
        let id: Int64
        let fingerprint: Data?
        let volume: String?
        let token: String
        let metadataObservation: LibraryScanWalk.PlaybackObservation?
    }

    /// Non-content hash of the canonical path, used only to invalidate
    /// observations begun before a permanent deletion. No removed file data.
    static func permanentRemovalPathKey(_ path: String) -> Data {
        Data(SHA256.hash(data: Data(path.utf8)))
    }

    /// Reserve observation order before touching the filesystem, so a slow
    /// scan/open cannot publish an older observation after a newer one.
    static func nextObservationRevision(in db: Database) throws -> Int64 {
        guard let revision = try Int64.fetchOne(db, sql: """
            UPDATE playback_observation_clock SET revision = revision + 1 WHERE singleton = 1 RETURNING revision
            """) else { throw CocoaError(.fileReadCorruptFile) }
        return revision
    }

    func bindPlayback(for path: String, captureMetadataIdentity: Bool = false) throws -> (Binding, State?) {
        let revision = try pool.write { try Self.nextObservationRevision(in: $0) }
        // Sample the file once with stable identity evidence for physical
        // survival and, when requested, indexed HUD metadata. Preserve the
        // existing playback fallback if stable identity cannot be proven.
        let url = URL(fileURLWithPath: path)
        let initialVolume = volumeUUID(url)
        let verifiedObservation = LibraryScanWalk.stablePlaybackObservation(at: path)
        let observation = captureMetadataIdentity ? verifiedObservation : nil
        let fingerprint = verifiedObservation?.fingerprint ?? LibraryScanWalk.playbackFingerprint(at: path)
        let finalVolume = volumeUUID(URL(fileURLWithPath: path))
        guard initialVolume == finalVolume else { throw CocoaError(.fileReadUnknown) }
        let volume = finalVolume
        return try pool.write { db in
            if let deletedAt = try Int64.fetchOne(db, sql: "SELECT revision FROM permanent_removal_path_epoch WHERE path_hash = ?",
                                                    arguments: [Self.permanentRemovalPathKey(path)]),
               deletedAt > revision || fingerprint == nil {
                // A queued open from before deletion, or an unavailable path
                // after deletion, may not re-create its former playback row.
                throw CocoaError(.fileNoSuchFile)
            }
            let id = try Self.boundMediaFile(path: path, fingerprint: fingerprint, volume: volume,
                                            timestamp: Date().timeIntervalSince1970, in: db)
            // Only an actual, verified open may restore physical survival
            // to retained displaced history. A checkpoint can reuse a row
            // for watch history, but cannot prove that a file returned.
            if let verifiedObservation, let volume,
               try Bool.fetchOne(db, sql: """
                    SELECT EXISTS(SELECT 1 FROM media_file WHERE id=? AND folder_id IS NULL
                      AND rel_path=? AND fingerprint=? AND detached_volume_uuid=?
                      AND detached_displaced=1 AND app_trashed=0 AND app_undo_pending=0)
                    """, arguments: [id, path, verifiedObservation.fingerprint, volume]) == true,
               verifiedObservation.stillCurrent(at: path) {
                try db.execute(sql: "UPDATE media_file SET detached_displaced=0 WHERE id=?", arguments: [id])
            }
            if let fingerprint {
                // Only opening or scanning can establish what is on disk at
                // this path. A checkpoint from an already-open stream cannot.
                try db.execute(sql: """
                    INSERT INTO playback_path_identity(path, fingerprint, revision, volume_uuid) VALUES (?, ?, ?, ?)
                    ON CONFLICT(path) DO UPDATE SET fingerprint = excluded.fingerprint, revision = excluded.revision,
                        volume_uuid = excluded.volume_uuid
                    WHERE excluded.revision > playback_path_identity.revision
                    """, arguments: [path, fingerprint, revision, volume])
            }
            let row = try Row.fetchOne(db, sql: """
                SELECT position, duration, watched, aid, sid FROM playback_state WHERE media_file_id = ?
                """, arguments: [id])
            let state = row.map {
                State(position: $0["position"], duration: $0["duration"], watched: $0["watched"],
                      audioTrackID: $0["aid"], subtitleTrackID: $0["sid"])
            }
            let token = try Self.playbackToken(for: id, in: db)
            return (Binding(path: path, id: id, fingerprint: fingerprint, volume: volume, token: token,
                            metadataObservation: observation), state)
        }
    }

    /// Resolve the same registered item that owns this playback binding.
    /// Read only existing Library fields; no parser, scan or metadata writes.
    /// A replaced, unavailable, excluded or standalone file remains on the
    /// existing filename-based HUD behavior.
    func playerMetadata(for binding: Binding) throws -> ParsedMedia? {
        guard let observation = binding.metadataObservation,
              observation.stillCurrent(at: binding.path) else { return nil }
        return try playerMetadata(at: binding.path, observation: observation, token: binding.token, volume: binding.volume)
    }

    /// Queue presentation uses the same verified indexed metadata as a loaded
    /// player, without creating playback bindings or modifying playback state.
    func queueMetadata(for paths: [String],
                       observe: (String) -> LibraryScanWalk.PlaybackObservation? = LibraryScanWalk.stablePlaybackObservation(at:),
                       isCancelled: () -> Bool = { false }) throws -> [String: ParsedMedia] {
        var result: [String: ParsedMedia] = [:]
        let paths = Array(Set(paths)).sorted()
        // The exact registered-path index is cheap to query. Do not even
        // stat or sample unrelated files, and keep all file reads outside
        // SQLite transactions. Chunk the lookup to bound bind parameters.
        for start in stride(from: 0, to: paths.count, by: 200) {
            guard !isCancelled() else { return [:] }
            let batch = Array(paths[start..<min(start + 200, paths.count)])
            let placeholders = batch.indices.map { "(\($0), ?)" }.joined(separator: ", ")
            let indices = try pool.read { db in
                try Int.fetchAll(db, sql: """
                    WITH requested(idx, path) AS (VALUES \(placeholders))
                    SELECT DISTINCT r.idx FROM requested r
                    CROSS JOIN library_folder f
                    CROSS JOIN media_file m
                    JOIN item i ON i.id = m.item_id
                    LEFT JOIN show s ON s.id = i.show_id
                    WHERE f.enabled = 1
                      AND substr(r.path, 1, length(rtrim(f.last_known_path, '/')) + 1) = rtrim(f.last_known_path, '/') || '/'
                      AND m.folder_id = f.id
                      AND m.rel_path = substr(r.path, length(rtrim(f.last_known_path, '/')) + 2)
                      AND m.state = 'present' AND m.fingerprint IS NOT NULL AND m.user_ignored = 0
                      AND i.user_hidden = 0 AND coalesce(s.user_hidden, 0) = 0
                    ORDER BY r.idx
                    """, arguments: StatementArguments(batch))
            }
            for index in indices {
                guard !isCancelled() else { return [:] }
                let path = batch[index]
                let initialVolume = volumeUUID(URL(fileURLWithPath: path))
                guard !isCancelled(), let observation = observe(path),
                      !isCancelled(), initialVolume == volumeUUID(URL(fileURLWithPath: path)) else { continue }
                if let media = try playerMetadata(at: path, observation: observation, token: nil, volume: initialVolume) {
                    result[path] = media
                }
            }
        }
        return isCancelled() ? [:] : result
    }

    private func playerMetadata(at path: String, observation: LibraryScanWalk.PlaybackObservation,
                                token: String?, volume: String?) throws -> ParsedMedia? {
        let metadata: ParsedMedia? = try pool.read { db in
            let id: Int64?
            if let token {
                id = try Int64.fetchOne(db, sql: "SELECT media_file_id FROM media_playback_binding WHERE token = ?", arguments: [token])
            } else {
                id = try Int64.fetchOne(db, sql: Self.resolvedPathsSQL(count: 1, requireFingerprint: true, includeUnavailable: true, volumeScoped: true) + "SELECT media_id FROM resolved", arguments: [path, volume, observation.fingerprint])
            }
            guard let id, let row = try Row.fetchOne(db, sql: """
                SELECT i.kind, i.title, i.year, i.season_number, i.episode_number,
                       s.title AS show_title, s.year AS show_year,
                       m.size, m.mtime, m.file_resource_id
                FROM media_file m
                JOIN library_folder f ON f.id = m.folder_id
                JOIN item i ON i.id = m.item_id
                LEFT JOIN show s ON s.id = i.show_id
                WHERE m.id = ? AND m.fingerprint = ?
                  AND (rtrim(f.last_known_path, '/') || '/' || m.rel_path) = ?
                  AND f.enabled = 1 AND m.state = 'present' AND m.user_ignored = 0
                  AND i.user_hidden = 0 AND coalesce(s.user_hidden, 0) = 0
                """, arguments: [id, observation.fingerprint, observation.canonicalPath]),
                (row["size"] as Int64?) == observation.identity.size,
                let modified: Double = row["mtime"], observation.mtime == modified,
                (row["file_resource_id"] as Data?).map({ $0 == observation.resourceID }) != false
            else { return nil }
            let title: String = row["title"]
            let kind: String = row["kind"]
            guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            if kind == "episode" {
                guard let show: String = row["show_title"],
                      !show.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
                let showYear: Int? = row["show_year"], itemYear: Int? = row["year"]
                return ParsedMedia(title: show, year: showYear ?? itemYear,
                                   season: row["season_number"], episode: row["episode_number"],
                                   episodeTitle: title == show ? nil : title)
            }
            guard kind == "movie" || kind == "other" else { return nil }
            return ParsedMedia(title: title, year: row["year"], season: nil, episode: nil)
        }
        return observation.stillCurrent(at: path) ? metadata : nil
    }

    private static func playbackToken(for id: Int64, in db: Database) throws -> String {
        if let existing = try String.fetchOne(db, sql: """
            SELECT token FROM media_playback_binding WHERE media_file_id = ? ORDER BY token LIMIT 1
            """, arguments: [id]) { return existing }
        let token = UUID().uuidString
        try db.execute(sql: "INSERT INTO media_playback_binding (token, media_file_id) VALUES (?, ?)",
                       arguments: [token, id])
        return token
    }

    private static func mediaID(for binding: Binding, timestamp: Double, in db: Database) throws -> Int64 {
        guard try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM permanent_removal_revoked_binding WHERE token = ?)",
                                arguments: [binding.token]) != true else { throw CocoaError(.fileNoSuchFile) }
        if let row = try Row.fetchOne(db, sql: """
            SELECT m.id, m.folder_id, m.rel_path, m.fingerprint
            FROM media_playback_binding b JOIN media_file m ON m.id = b.media_file_id
            WHERE b.token = ?
            """, arguments: [binding.token]) {
            let id: Int64 = row["id"]
            let digest: Data? = row["fingerprint"]
            let folder: Int64? = row["folder_id"]
            let path: String = row["rel_path"]
            if let expected = binding.fingerprint, digest == expected { return id }
            if binding.fingerprint == nil, digest == nil, folder == nil, path == binding.path { return id }
        }
        let id = try boundMediaFile(path: binding.path, fingerprint: binding.fingerprint, volume: binding.volume,
                                    timestamp: timestamp, in: db)
        try db.execute(sql: """
            INSERT INTO media_playback_binding (token, media_file_id) VALUES (?, ?)
            ON CONFLICT(token) DO NOTHING
            """, arguments: [binding.token, id])
        return id
    }

    /// Use observed file content when scanning; direct playback falls back
    /// to evidence from a different movie opened at the old path. Never
    /// enumerate a folder that the user removed or claim an ambiguous match.
    static func detachedHistoryID(
        at path: String, fingerprint: Data, observed: [String: Data] = [:],
        observedVolumes: [String: String] = [:],
        volumeScoped: Bool = false, volume: String? = nil, in db: Database
    ) throws -> Int64? {
        let rows = try Row.fetchAll(db, sql: """
            SELECT id, rel_path, detached_volume_uuid FROM media_file
            WHERE folder_id IS NULL AND playback_detached = 1 AND fingerprint = ? AND rel_path != ?
            """, arguments: [fingerprint, path])
        var match: Int64?
        for row in rows {
            let oldPath: String = row["rel_path"]
            let originalVolume: String? = row["detached_volume_uuid"]
            if volumeScoped, let originalVolume, originalVolume != volume { continue }
            let replaced: Bool
            if let fresh = observed[oldPath] {
                replaced = fresh != fingerprint && (originalVolume == nil || observedVolumes[oldPath] == originalVolume)
            } else {
                replaced = try Bool.fetchOne(db, sql: """
                    SELECT EXISTS(SELECT 1 FROM playback_path_identity WHERE path = ? AND fingerprint != ?
                        AND (? IS NULL OR volume_uuid IS ?))
                    """, arguments: [oldPath, fingerprint, originalVolume, originalVolume]) == true
            }
            if replaced {
                guard match == nil else { return nil }
                match = row["id"]
            }
        }
        return match
    }

    private static func boundMediaFile(path: String, fingerprint: Data?, volume: String?, timestamp: Double, in db: Database) throws -> Int64 {
        if let fingerprint {
            if let id = try Int64.fetchOne(db, sql: resolvedPathsSQL(count: 1, requireFingerprint: true,
                                                                   includeUnavailable: true, volumeScoped: true) + """
                SELECT media_id FROM resolved
                """, arguments: [path, volume, fingerprint]) {
                // Keep progress saved by an earlier direct session if both
                // rows have already been verified as the same movie.
                if try Bool.fetchOne(db, sql: "SELECT folder_id IS NOT NULL FROM media_file WHERE id = ?",
                                     arguments: [id]) == true {
                    let duplicates = try Int64.fetchAll(db, sql: """
                        SELECT d.id FROM media_file d
                        JOIN media_file registered ON registered.id=?
                        JOIN library_folder f ON f.id=registered.folder_id
                        WHERE d.folder_id IS NULL AND d.rel_path=? AND d.fingerprint=?
                          AND (d.detached_volume_uuid IS NULL OR d.detached_volume_uuid IS f.volume_uuid)
                        """, arguments: [id, path, fingerprint])
                    for duplicate in duplicates {
                        let hasLogicalVisibility = try Bool.fetchOne(db, sql: """
                            SELECT EXISTS(SELECT 1 FROM media_file m JOIN item i ON i.id = m.item_id
                                LEFT JOIN show s ON s.id = i.show_id WHERE m.id = ?
                                AND (i.user_visibility_updated_at IS NOT NULL OR s.user_visibility_updated_at IS NOT NULL))
                            """, arguments: [duplicate]) == true
                        if hasLogicalVisibility {
                            try LibraryScanIndex.absorbPlayback(from: duplicate, into: id, in: db)
                        } else {
                            try mergePlayback(from: duplicate, into: id, in: db)
                        }
                        try db.execute(sql: "DELETE FROM media_file WHERE id = ?", arguments: [duplicate])
                    }
                }
                try claimStandaloneVolume(id, volume: volume, in: db)
                return id
            }

            if let id = try detachedHistoryID(at: path, fingerprint: fingerprint, volumeScoped: true, volume: volume, in: db) {
                try db.execute(sql: "UPDATE media_file SET rel_path = ?, playback_detached = 0 WHERE id = ?",
                               arguments: [path, id])
                try claimStandaloneVolume(id, volume: volume, in: db)
                return id
            }
        }

        let indexedID = try Int64.fetchOne(db, sql: resolvedPathsSQL(count: 1, volumeScoped: true) + """
            SELECT m.id FROM resolved r JOIN media_file m ON m.id = r.media_id WHERE m.folder_id IS NOT NULL
            """, arguments: [path, volume])
        // Only upgrade unproven legacy path history when no indexed movie
        // claims this path. Never inherit a known different indexed movie.
        if indexedID == nil || fingerprint == nil,
           let old = try Int64.fetchOne(db, sql: """
                SELECT id FROM media_file WHERE folder_id IS NULL AND rel_path = ?
                    AND fingerprint IS NULL AND playback_detached = 0
                    AND (detached_volume_uuid IS NULL OR detached_volume_uuid IS ?)
                ORDER BY id LIMIT 1
                """, arguments: [path, volume]) {
            if let fingerprint {
                try db.execute(sql: "UPDATE media_file SET fingerprint = ? WHERE id = ?", arguments: [fingerprint, old])
            }
            try claimStandaloneVolume(old, volume: volume, in: db)
            return old
        }
        try db.execute(sql: "INSERT INTO media_file (rel_path, added_at, fingerprint, detached_volume_uuid) VALUES (?, ?, ?, ?)",
                       arguments: [path, timestamp, fingerprint, volume])
        return db.lastInsertedRowID
    }

    /// A legacy standalone record can be adopted on its first verified
    /// playback/import, but subsequent mounts must never rewrite that claim.
    private static func claimStandaloneVolume(_ id: Int64, volume: String?, in db: Database) throws {
        guard let volume else { return }
        try db.execute(sql: """
            UPDATE media_file SET detached_volume_uuid = ?
            WHERE id = ? AND folder_id IS NULL AND detached_volume_uuid IS NULL
            """, arguments: [volume, id])
    }

    private static func mediaFileID(path: String, in db: Database) throws -> Int64? {
        try Int64.fetchOne(db, sql: resolvedPathsSQL(count: 1) + "SELECT media_id FROM resolved",
                           arguments: [path])
    }

    private static func resolvedPathsSQL(count: Int, requireFingerprint: Bool = false,
                                         preferObserved: Bool = false, includeUnavailable: Bool = false,
                                         volumeScoped: Bool = false) -> String {
        let stateClause = includeUnavailable ? "" : " AND m.state = 'present'"
        let indexedID = includeUnavailable
            ? "coalesce(min(CASE WHEN m.state = 'present' THEN m.id END), min(m.id))"
            : "min(m.id)"
        let fingerprintClause: String
        if requireFingerprint {
            fingerprintClause = " AND m.fingerprint = r.observed"
        } else if preferObserved {
            fingerprintClause = " AND (r.observed IS NULL OR m.fingerprint = r.observed)"
        } else {
            fingerprintClause = ""
        }
        var columns: [String] = ["idx", "path"]
        if volumeScoped { columns.append("volume") }
        if requireFingerprint { columns.append("observed") }
        let parameters = String(repeating: ", ?", count: columns.count - 1)
        let placeholders = (0..<count).map { "(\($0)\(parameters))" }.joined(separator: ", ")
        // Resolve roots first, then look up the suffix through the existing
        // (folder_id, rel_path) index. CROSS JOIN fixes the loop order so SQLite
        // does not start with every media row and reconstruct absolute paths.
        // Preserve scanned precedence and the lowest media ID on overlapping
        // roots; prefer that row even if it has no playback state yet.
        let requested = preferObserved ? """
            input(idx, path) AS (VALUES \(placeholders)),
            requested AS (
                SELECT i.idx, i.path, p.fingerprint AS observed, p.volume_uuid AS volume
                FROM input i LEFT JOIN playback_path_identity p ON p.path = i.path
            )
            """ : "requested(\(columns.joined(separator: ", "))) AS (VALUES \(placeholders))"
        let indexedVolume = preferObserved
            ? " AND (r.volume IS NULL OR f.volume_uuid IS NULL OR f.volume_uuid IS r.volume)"
            : (volumeScoped ? " AND (f.volume_uuid IS NULL OR f.volume_uuid IS r.volume)" : "")
        let standaloneVolume = preferObserved
            ? " AND (r.volume IS NULL OR m.detached_volume_uuid IS NULL OR m.detached_volume_uuid IS r.volume)"
            : (volumeScoped ? " AND (m.detached_volume_uuid IS NULL OR m.detached_volume_uuid IS r.volume)" : "")
        // Both playback opens and batch loads prefer an explicitly
        // volume-matched row over an older row without volume provenance;
        // when no observation exists, retain the original lookup order.
        let verifyVolume = preferObserved || volumeScoped
        let matchesVolume = "r.volume IS NOT NULL AND f.volume_uuid = r.volume"
        let verifiedID = includeUnavailable
            ? "coalesce(min(CASE WHEN \(matchesVolume) AND m.state = 'present' THEN m.id END), min(CASE WHEN \(matchesVolume) THEN m.id END))"
            : "min(CASE WHEN \(matchesVolume) THEN m.id END)"
        let verifiedIndexed = verifyVolume ? ", \(verifiedID) AS verified_id" : ""
        let verifiedCandidates = verifyVolume ? """
            s.verified_id, (
                SELECT m.id FROM media_file m
                WHERE r.volume IS NOT NULL AND m.folder_id IS NULL AND m.rel_path = r.path
                  AND m.detached_volume_uuid IS r.volume\(fingerprintClause)
                ORDER BY m.playback_detached, m.id LIMIT 1
            ),
            """ : ""
        return """
            WITH \(requested),
            scanned AS (
                SELECT r.idx, \(indexedID) AS media_id\(verifiedIndexed)
                FROM requested r
                CROSS JOIN library_folder f
                CROSS JOIN media_file m
                WHERE substr(r.path, 1, length(rtrim(f.last_known_path, '/')) + 1)
                        = rtrim(f.last_known_path, '/') || '/'
                  AND f.enabled = 1\(stateClause)\(fingerprintClause)\(indexedVolume)
                  AND m.folder_id = f.id
                  AND m.rel_path = substr(r.path, length(rtrim(f.last_known_path, '/')) + 2)
                GROUP BY r.idx
            ),
            resolved AS (
                SELECT r.idx, coalesce(\(verifiedCandidates)s.media_id, (
                    SELECT m.id FROM media_file m
                    WHERE m.folder_id IS NULL AND m.rel_path = r.path\(fingerprintClause)\(standaloneVolume)
                    ORDER BY m.playback_detached, m.id LIMIT 1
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
