// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import GRDB

enum LibraryScanIndex {
    struct Input: Sendable {
        let result: LibraryScanWalk.Result
        let registeredPath: String
        let bookmark: Data
    }

    struct Report: Sendable {
        var indexed = 0
        var unreachable = 0
    }

    private struct Path: Hashable {
        let folder: Int64
        let relative: String
    }

    private struct Identity: Hashable {
        let volume: String
        let resource: Data
    }

    private struct Fingerprint: Hashable {
        let bytes: Data
        let size: Int64
        let mtime: Double
    }

    private struct Entry {
        let id: Int64
        let path: Path
        let volume: String?
        let resource: Data?
        let fingerprint: Data?
        let size: Int64?
        let mtime: Double?
        let state: String

        var identity: Identity? {
            guard let volume, let resource else { return nil }
            return Identity(volume: volume, resource: resource)
        }

        var fallback: Fingerprint? {
            guard let fingerprint, let size, let mtime else { return nil }
            return Fingerprint(bytes: fingerprint, size: size, mtime: mtime)
        }
    }

    private struct Discovery {
        let root: LibraryScanRoot
        let file: LibraryScanWalk.File

        var path: Path { Path(folder: root.id, relative: file.path) }
        var identity: Identity? {
            guard let volume = root.volume, let resource = file.resourceID else { return nil }
            return Identity(volume: volume, resource: resource)
        }
        var fallback: Fingerprint? {
            file.fingerprint.map { Fingerprint(bytes: $0, size: file.size, mtime: file.mtime) }
        }
    }

    static func apply(_ inputs: [Input], at now: Date = Date(), in db: Database) throws -> Report {
        let timestamp = now.timeIntervalSince1970
        var report = Report()
        var available: [Input] = []
        var scanned: Set<Int64> = []
        for input in inputs {
            let result = input.result
            let id = result.root.id
            // The picker can remove or reauthorize a folder while I/O runs.
            guard try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM library_folder
                              WHERE id = ? AND enabled = 1 AND last_known_path = ? AND bookmark = ?)
                """, arguments: [id, input.registeredPath, input.bookmark]) == true else { continue }

            if result.reachable {
                available.append(input)
                if result.complete { scanned.insert(id) }
            } else {
                report.unreachable += 1
                try db.execute(sql: """
                    UPDATE media_file SET state = 'offline'
                    WHERE folder_id = ? AND state = 'present'
                    """, arguments: [id])
            }
        }

        let discoveries = available.flatMap { input in
            input.result.files.map { Discovery(root: input.result.root, file: $0) }
        }
        let discovered = Set(discoveries.map(\.path))
        let previous = try Row.fetchAll(db, sql: """
            SELECT m.id, m.folder_id, m.rel_path, m.file_resource_id, m.fingerprint,
                   m.size, m.mtime, m.state, f.volume_uuid
            FROM media_file m JOIN library_folder f ON f.id = m.folder_id
            WHERE f.enabled = 1
            """).map { row in
            Entry(id: row["id"], path: Path(folder: row["folder_id"], relative: row["rel_path"]),
                  volume: row["volume_uuid"], resource: row["file_resource_id"], fingerprint: row["fingerprint"],
                  size: row["size"], mtime: row["mtime"], state: row["state"])
        }
        let exact = Dictionary(uniqueKeysWithValues: previous.map { ($0.path, $0) })
        let candidates = previous.filter {
            !discovered.contains($0.path)
                && (scanned.contains($0.path.folder) || $0.state == "missing" || $0.state == "ignored")
        }
        let byIdentity = Dictionary(grouping: candidates.compactMap { row in row.identity.map { ($0, row) } }, by: { $0.0 })
        let byFingerprint = Dictionary(grouping: candidates.compactMap { row in row.fallback.map { ($0, row) } }, by: { $0.0 })
        let arriving = discoveries.filter { exact[$0.path] == nil }
        let arrivingIDs = Dictionary(grouping: arriving.compactMap(\.identity), by: { $0 })
        let arrivingFingerprints = Dictionary(grouping: arriving.compactMap(\.fallback), by: { $0 })
        var reused: Set<Int64> = []

        for entry in discoveries {
            try Task.checkCancellation()
            let file = entry.file
            var matchID = exact[entry.path]?.id
            if matchID == nil, let identity = entry.identity,
               arrivingIDs[identity]?.count == 1, let matches = byIdentity[identity], matches.count == 1 {
                let match = matches[0].1
                // An inode can be reused after deletion. Prefer the inode only
                // when the sampled content agrees, if both fingerprints exist.
                if match.fingerprint == nil || file.fingerprint == nil || match.fingerprint == file.fingerprint {
                    matchID = match.id
                }
            }
            if matchID == nil, let fingerprint = entry.fallback,
               arrivingFingerprints[fingerprint]?.count == 1,
               let matches = byFingerprint[fingerprint], matches.count == 1 {
                matchID = matches[0].1.id
            }
            if let id = matchID, reused.contains(id) { matchID = nil }
            if matchID == nil {
                let absolute = entry.root.url.appendingPathComponent(file.path).standardizedFileURL.path
                matchID = try Int64.fetchOne(db, sql: """
                    SELECT id FROM media_file WHERE folder_id IS NULL AND rel_path = ? ORDER BY id LIMIT 1
                    """, arguments: [absolute])
            }

            if let id = matchID {
                try db.execute(sql: """
                    UPDATE media_file SET folder_id = ?, rel_path = ?, size = ?, mtime = ?,
                      file_resource_id = ?, fingerprint = ?, state = 'present', missing_since = NULL
                    WHERE id = ?
                    """, arguments: [entry.root.id, file.path, file.size, file.mtime,
                                      file.resourceID, file.fingerprint, id])
                reused.insert(id)
            } else {
                try db.execute(sql: """
                    INSERT INTO media_file (folder_id, rel_path, size, mtime, file_resource_id,
                                           fingerprint, state, added_at)
                    VALUES (?, ?, ?, ?, ?, ?, 'present', ?)
                    """, arguments: [entry.root.id, file.path, file.size, file.mtime, file.resourceID,
                                      file.fingerprint, timestamp])
            }
            report.indexed += 1
        }

        for old in previous where scanned.contains(old.path.folder)
            && !discovered.contains(old.path) && !reused.contains(old.id) && old.state != "ignored" {
            try db.execute(sql: """
                UPDATE media_file SET state = 'missing', missing_since = coalesce(missing_since, ?)
                WHERE id = ?
                """, arguments: [timestamp, old.id])
        }
        for id in scanned {
            let deadline = timestamp - 30 * 24 * 60 * 60
            // Keep history and hand-edited matches available to a later move
            // while dropping the old slot from the active library.
            try db.execute(sql: """
                UPDATE media_file SET state = 'ignored'
                WHERE folder_id = ? AND state = 'missing' AND missing_since <= ?
                  AND (item_id IS NOT NULL OR EXISTS (SELECT 1 FROM playback_state WHERE media_file_id = media_file.id))
                """, arguments: [id, deadline])
            try db.execute(sql: """
                DELETE FROM media_file WHERE folder_id = ? AND state = 'missing' AND missing_since <= ?
                """, arguments: [id, deadline])
            try db.execute(sql: "UPDATE library_folder SET last_scan_at = ? WHERE id = ?", arguments: [timestamp, id])
        }
        return report
    }
}
