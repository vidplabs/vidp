// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import GRDB

/// Keep manual classification independent of playback and filesystem changes.
enum LibraryManualClassificationStore {
    struct Selection: Sendable, Equatable {
        let mediaID: Int64
        let itemID: Int64?
        let path: String
        let folderID: Int64
        let folderPath: String
        let volume: String?
        let state: String
        let addedAt: Double
        let size: Int64?
        let mtime: Double?
        let fingerprint: Data?
        let resourceID: Data?
        let kind: String?
        let showID: Int64?
        let season: Int?
        let episode: Int?

        init(_ row: Row) {
            mediaID = row["id"]; itemID = row["item_id"]; path = row["rel_path"]
            folderID = row["folder_id"]; folderPath = row["last_known_path"]; volume = row["volume_uuid"]
            state = row["state"]; addedAt = row["added_at"]; size = row["size"]; mtime = row["mtime"]
            fingerprint = row["fingerprint"]; resourceID = row["file_resource_id"]
            kind = row["kind"]; showID = row["show_id"]
            season = row["season_number"]; episode = row["episode_number"]
        }

        func matches(_ video: LibraryFolderStore.IndexedVideo) -> Bool {
            mediaID == video.id && folderID == video.folderID && path == video.relativePath
                && kind == video.kind && showID == video.showID && season == video.seasonNumber
                && episode == video.episodeNumber && addedAt == video.addedAt.timeIntervalSince1970
                && size == video.fileSize && mtime == video.fileModifiedAt && fingerprint == video.fileFingerprint
        }
    }

    // Shared by whole-show metadata and playback consent. Keep the exact
    // registered membership policy independent of current browse visibility.
    static let eligibleMembership = """
        f.enabled = 1 AND m.user_ignored = 0
          AND coalesce(i.user_hidden, 0) = 0 AND coalesce(s.user_hidden, 0) = 0
          AND m.state IN ('present','offline','missing')
        """

    static func eligibleRows(_ target: LibraryFolderStore.ItemActionTarget, in db: Database) throws -> [Row] {
        let predicate: String
        let identifier: Int64
        switch target {
        case .video(let mediaID):
            predicate = "m.id = ?"
            identifier = mediaID
        case .show(let showID):
            predicate = "i.show_id = ? AND i.kind = 'episode'"
            identifier = showID
        }
        // Only an explicitly selected registered file or confirmed show can be
        // changed; inactive retired tombstones and explicitly ignored files
        // must not be relabelled as a side effect of a visible item action.
        return try Row.fetchAll(db, sql: """
            SELECT m.id, m.item_id, m.rel_path, m.folder_id, m.state, m.added_at,
                   m.size, m.mtime, m.fingerprint, m.file_resource_id,
                   f.last_known_path, f.volume_uuid, i.kind, i.show_id,
                   i.title, i.season_number, i.episode_number, s.title AS show_title,
                   coalesce(p.watched, 0) AS watched FROM media_file m
            JOIN library_folder f ON f.id = m.folder_id
            LEFT JOIN item i ON i.id = m.item_id LEFT JOIN show s ON s.id = i.show_id
            LEFT JOIN playback_state p ON p.media_file_id = m.id
            WHERE \(eligibleMembership)
              AND (i.kind IS NULL OR i.kind IN ('movie','episode')) AND \(predicate)
            ORDER BY m.id
            """, arguments: [identifier])
    }

    static func prepare(_ target: LibraryFolderStore.ItemActionTarget, in db: Database) throws -> LibraryFolderStore.ClassificationPlan? {
        let rows = try eligibleRows(target, in: db)
        let selected = rows.map(Selection.init)
        guard let first = rows.first else { return nil }
        let label: String
        switch target {
        case .show: label = (first["show_title"] as String?) ?? "TV Show"
        case .video: label = (first["title"] as String?) ?? ((selected[0].path as NSString).lastPathComponent as NSString).deletingPathExtension
        }
        return .init(target: target, selection: selected, title: label)
    }

    static func markOther(_ plan: LibraryFolderStore.ClassificationPlan, in db: Database) throws -> LibraryFolderStore.ClassificationOverride? {
        // The exact manifest used to present the confirmation must still be
        // eligible in this same write transaction; neither a missing known
        // member nor a newly discovered/replaced file may expand its scope.
        guard let current = try prepare(plan.target, in: db), current.selection == plan.selection,
              current.title == plan.title else {
            throw LibraryFolderStore.ClassificationSelectionChanged()
        }
        let selected = current.selection
        let label = plan.title
        let group = UUID().uuidString

        // In local inference each file generally owns its item. If a future
        // provider match associates several file versions with an item, a
        // per-file action must not mutate the other versions. Retain the
        // existing item ID for one selected file only when all of its files
        // were selected; otherwise split the selected file into a new item.
        let byItem = Dictionary(grouping: selected.compactMap { selection in
            selection.itemID.map { ($0, selection.mediaID) }
        }, by: { $0.0 })
        var reusable: [Int64: Int64] = [:]
        for (item, members) in byItem {
            let count = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM media_file WHERE item_id = ?", arguments: [item]) ?? 0
            if count == members.count { reusable[item] = members.map(\.1).min() }
        }

        for selection in selected {
            // Use the local label, never a possibly incorrect provider title
            // or episode name. The Personal Videos parser mode deliberately
            // avoids interpreting its date/episode markers as release metadata.
            let filename = (selection.path as NSString).lastPathComponent
            let localName = MediaNameParser.parse(filename: filename, folders: ["Personal Videos"])
            let title = localName.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? (filename as NSString).deletingPathExtension : localName.title
            let itemID: Int64
            if let existing = selection.itemID, reusable[existing] == selection.mediaID {
                // The user explicitly rejected the prior movie/show identity.
                // Clear stale provider/show metadata but not the file facts or
                // resume/last-played/track preferences (all owned by media ID).
                try db.execute(sql: """
                    UPDATE item SET kind = 'other', show_id = NULL,
                        season_number = NULL, episode_number = NULL, episode_end = NULL,
                        provider = NULL, provider_id = NULL, title = ?, original_title = NULL,
                        sort_title = NULL, year = NULL, release_date = NULL, runtime = NULL,
                        overview = NULL, genres = NULL, poster_path = NULL, backdrop_path = NULL,
                        still_path = NULL, vote_avg = NULL, imdb_id = NULL, match_state = 'other',
                        match_score = NULL, locked = 1, fetched_at = NULL, lang = NULL, local_grouping = 1,
                        user_other_override = 1, user_other_override_group = ?, user_other_override_label = ?
                    WHERE id = ?
                    """, arguments: [title, group, label, existing])
                try db.execute(sql: "DELETE FROM credit WHERE owner_type = 'item' AND owner_id = ?", arguments: [existing])
                itemID = existing
            } else {
                try db.execute(sql: """
                    INSERT INTO item (kind, title, match_state, locked, local_grouping,
                                      user_other_override, user_other_override_group, user_other_override_label)
                    VALUES ('other', ?, 'other', 1, 1, 1, ?, ?)
                    """, arguments: [title, group, label])
                itemID = db.lastInsertedRowID
            }
            try db.execute(sql: "UPDATE media_file SET item_id = ? WHERE id = ?", arguments: [itemID, selection.mediaID])
        }
        // Match scanner cleanup for truly orphaned local series. Provider
        // records/manual matches belonging to unselected files remain intact.
        try db.execute(sql: """
            DELETE FROM season WHERE show_id IN (SELECT id FROM show WHERE local_group_key IS NOT NULL AND provider IS NULL)
              AND NOT EXISTS (SELECT 1 FROM item WHERE show_id = season.show_id AND season_number = season.number);
            DELETE FROM show WHERE local_group_key IS NOT NULL AND provider IS NULL
              AND user_hidden = 0 AND user_visibility_updated_at IS NULL
              AND NOT EXISTS (SELECT 1 FROM item WHERE show_id = show.id);
            """)
        try LibrarySchema.rebuildSearchIndex(in: db)
        return .init(id: group, title: label, fileCount: selected.count)
    }

    static func overrides(in db: Database) throws -> [LibraryFolderStore.ClassificationOverride] {
        try Row.fetchAll(db, sql: """
            SELECT i.user_other_override_group AS id, min(i.user_other_override_label) AS title,
                   count(DISTINCT m.id) AS count
            FROM item i JOIN media_file m ON m.item_id = i.id
            WHERE i.user_other_override = 1 AND i.user_other_override_group IS NOT NULL
            GROUP BY i.user_other_override_group ORDER BY lower(title), id
            """).map { .init(id: $0["id"], title: $0["title"], fileCount: $0["count"]) }
    }

    static func resetOther(group: String, in db: Database) throws -> Int {
        let rows = try Row.fetchAll(db, sql: """
            SELECT m.id, m.item_id, m.rel_path, f.display_name, f.content_hint, m.folder_id
            FROM item i JOIN media_file m ON m.item_id = i.id
            LEFT JOIN library_folder f ON f.id = m.folder_id
            WHERE i.user_other_override = 1 AND i.user_other_override_group = ?
            ORDER BY m.id
            """, arguments: [group])
        let year = LibraryInferenceYear.current
        var changed = 0
        for row in rows {
            let item: Int64 = row["item_id"]
            let id: Int64 = row["id"]
            // Remove only the explicit classification override's own lock.
            // Unrelated manual/provider and separate visibility choices remain.
            try db.execute(sql: """
                UPDATE item SET user_other_override = 0, user_other_override_group = NULL,
                    user_other_override_label = NULL, locked = 0, local_grouping = 1, match_state = 'unmatched'
                WHERE id = ? AND user_other_override = 1 AND user_other_override_group = ?
                """, arguments: [item, group])
            guard db.changesCount == 1 else { continue }
            try db.execute(sql: "UPDATE media_file SET local_grouping_context = NULL WHERE id = ?", arguments: [id])
            if let folderName: String = row["display_name"], let hintName: String = row["content_hint"] {
                // Same parser as a normal rescan, no physical file access.
                // Explicit reset may reclassify a separately hidden item while
                // retaining its independent visibility bit.
                try LibraryLocalGroupingStore.assign(mediaID: id, path: row["rel_path"], folderName: folderName,
                    hint: LibraryLocalGrouping.Hint(rawValue: hintName) ?? .mixed,
                    inferenceYear: year, allowHiddenReclassification: true, in: db)
            }
            changed += 1
        }
        if changed > 0 { try LibrarySchema.rebuildSearchIndex(in: db) }
        return changed
    }
}
