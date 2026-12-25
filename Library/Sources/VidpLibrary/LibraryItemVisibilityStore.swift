// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import GRDB

/// User visibility follows the exact media identity. It is not the scanner's
/// availability/retirement state and never mutates a physical file or playback.
enum LibraryItemVisibilityStore {
    @discardableResult
    static func setIgnored(mediaID: Int64, ignored: Bool, at date: Date = Date(), in db: Database) throws -> Bool {
        let path = try String.fetchOne(db, sql: "SELECT rel_path FROM media_file WHERE id = ?", arguments: [mediaID])
        let filename = ignored ? path.flatMap(actualFilename) : nil
        try db.execute(sql: """
            UPDATE media_file SET user_ignored = ?, user_visibility_updated_at = ?,
                user_ignore_filename = coalesce(?, user_ignore_filename)
            WHERE id = ? AND user_ignored != ? AND folder_id IN
                (SELECT id FROM library_folder WHERE enabled = 1)
            """, arguments: [ignored, date.timeIntervalSince1970, filename, mediaID, ignored])
        let changed = db.changesCount == 1
        if changed { try LibrarySchema.rebuildSearchIndex(in: db) }
        return changed
    }

    /// Called only as part of an existing proven identity consolidation. An
    /// explicit restore on a newer alias must not resurrect an older ignore.
    static func mergeDecision(from source: Int64, into target: Int64, in db: Database) throws {
        guard source != target else { return }
        try db.execute(sql: """
            UPDATE media_file AS survivor
            SET (user_ignored, user_visibility_updated_at, user_ignore_filename) =
                (SELECT user_ignored, user_visibility_updated_at, user_ignore_filename FROM media_file WHERE id = ?)
            WHERE id = ? AND EXISTS (
                SELECT 1 FROM media_file AS donor
                WHERE donor.id = ? AND donor.user_visibility_updated_at IS NOT NULL
                  AND (survivor.user_visibility_updated_at IS NULL
                    OR donor.user_visibility_updated_at > survivor.user_visibility_updated_at
                    OR (donor.user_visibility_updated_at = survivor.user_visibility_updated_at
                        AND donor.user_ignored > survivor.user_ignored))
            )
            """, arguments: [source, target, source])
        if db.changesCount > 0 { try LibrarySchema.rebuildSearchIndex(in: db) }
    }

    static func setHidden(_ target: LibraryFolderStore.ItemActionTarget, hidden: Bool, at date: Date = Date(),
                          in db: Database) throws -> Bool {
        switch target {
        case .video(let mediaID):
            guard let itemID = try Int64.fetchOne(db, sql: """
                SELECT m.item_id FROM media_file m JOIN library_folder f ON f.id = m.folder_id
                WHERE m.id = ? AND f.enabled = 1
                """, arguments: [mediaID]) else { return false }
            return try setMarker(.item(itemID), hidden: hidden, at: date, in: db)
        case .show(let showID):
            return try setMarker(.show(showID), hidden: hidden, at: date, in: db)
        }
    }

    static func restore(_ entry: LibraryFolderStore.VisibilityEntry.ID, at date: Date = Date(), in db: Database) throws -> Bool {
        try setMarker(entry, hidden: false, at: date, in: db)
    }

    private static func setMarker(_ entry: LibraryFolderStore.VisibilityEntry.ID, hidden: Bool,
                                  at date: Date, in db: Database) throws -> Bool {
        let (table, column, id): (String, String, Int64)
        switch entry {
        case .file(let value): (table, column, id) = ("media_file", "user_ignored", value)
        case .item(let value): (table, column, id) = ("item", "user_hidden", value)
        case .show(let value): (table, column, id) = ("show", "user_hidden", value)
        }
        try db.execute(sql: """
            UPDATE \(table) SET \(column) = ?, user_visibility_updated_at = ?
            WHERE id = ? AND \(column) != ?
            """, arguments: [hidden, date.timeIntervalSince1970, id, hidden])
        let changed = db.changesCount == 1
        if changed { try LibrarySchema.rebuildSearchIndex(in: db) }
        return changed
    }

    /// Consolidate only when the scanner has already established a proven
    /// alias. Item assignment still follows its existing protected-item rules.
    /// A hidden item with other versions remains independently restorable.
    static func mergeItemDecision(from source: Int64, into target: Int64, donorMediaID: Int64,
                                  in db: Database) throws {
        guard source != target else { return }
        try db.execute(sql: """
            UPDATE item AS survivor SET (user_hidden, user_visibility_updated_at) =
                (SELECT user_hidden, user_visibility_updated_at FROM item WHERE id = ?)
            WHERE id = ? AND EXISTS (
                SELECT 1 FROM item donor WHERE donor.id = ? AND donor.user_visibility_updated_at IS NOT NULL
                  AND (survivor.user_visibility_updated_at IS NULL
                    OR donor.user_visibility_updated_at > survivor.user_visibility_updated_at
                    OR (donor.user_visibility_updated_at = survivor.user_visibility_updated_at
                        AND donor.user_hidden > survivor.user_hidden))
            )
            """, arguments: [source, target, source])
        // A superseded item's marker must not create a second orphan restore
        // entry for the same proven alias, but other actual versions retain it.
        try db.execute(sql: """
            UPDATE item SET user_hidden = 0, user_visibility_updated_at = NULL
            WHERE id = ? AND NOT EXISTS(
                SELECT 1 FROM media_file m WHERE m.item_id = item.id AND m.id != ?)
            """, arguments: [source, donorMediaID])
    }

    private static func actualFilename(_ path: String) -> String? {
        guard !path.split(separator: "/").contains(".vidp-retired") else { return nil }
        return (path as NSString).lastPathComponent
    }

    private static func typeName(_ kind: String?) -> String? {
        switch kind {
        case "movie": "Movie"
        case "episode": "Episode"
        case "other": "Video"
        default: nil
        }
    }

    static func entries(availableFolders: Set<Int64>, in db: Database) throws -> [LibraryFolderStore.VisibilityEntry] {
        typealias Entry = LibraryFolderStore.VisibilityEntry
        struct Media {
            let id: Int64
            let itemID: Int64?
            let showID: Int64?
            let title: String
            let filename: String?
            let type: String?
            let folderID: Int64?
            let folderName: String?
            let ignored: Bool
            let availability: Entry.Availability
        }

        let media = try Row.fetchAll(db, sql: """
            SELECT m.id, m.rel_path, m.folder_id, m.state, m.user_ignored, m.user_ignore_filename,
                   i.id AS item_id, i.title, i.kind, i.show_id, s.title AS show_title, i.episode_number,
                   f.display_name AS folder_name
            FROM media_file m LEFT JOIN item i ON i.id = m.item_id LEFT JOIN show s ON s.id = i.show_id
            LEFT JOIN library_folder f ON f.id = m.folder_id AND f.enabled = 1
            WHERE m.user_ignored = 1 OR i.user_hidden = 1 OR s.user_hidden = 1
            """).map { row -> Media in
            let path: String = row["rel_path"]
            let filename = actualFilename(path) ?? (row["user_ignore_filename"] as String?)
            let title = (row["title"] as String?) ?? filename.map { ($0 as NSString).deletingPathExtension } ?? "Unavailable video"
            let show: String? = row["show_title"]
            let episode: Int? = row["episode_number"]
            let displayTitle = show.map { name in
                if let episode { return "\(name) · Episode \(episode) · \(title)" }
                return "\(name) · \(title)"
            } ?? title
            let folder: Int64? = row["folder_id"]
            let state: String = row["state"]
            let availability: Entry.Availability
            if let folder {
                if state == "ignored" || state == "missing" { availability = .missing }
                else if !availableFolders.contains(folder) || state == "offline" { availability = .offline }
                else { availability = .online }
            } else {
                availability = .unregistered
            }
            return Media(id: row["id"], itemID: row["item_id"], showID: row["show_id"], title: displayTitle,
                         filename: filename, type: typeName(row["kind"]), folderID: folder, folderName: row["folder_name"],
                         ignored: row["user_ignored"], availability: availability)
        }

        func availability(_ media: [Media]) -> Entry.Availability {
            if media.contains(where: { $0.availability == .online }) { return .online }
            if media.contains(where: { $0.availability == .offline }) { return .offline }
            if media.contains(where: { $0.availability == .unregistered }) { return .unregistered }
            return .missing
        }
        let byItem = Dictionary(grouping: media.compactMap { item in item.itemID.map { ($0, item) } }, by: \.0)
        let byShow = Dictionary(grouping: media.compactMap { item in item.showID.map { ($0, item) } }, by: \.0)
        func uniqueFolderName(_ members: [Media]) -> String? {
            guard let first = members.first, let id = first.folderID, let name = first.folderName,
                  members.allSatisfy({ $0.folderID == id && $0.folderName == name }) else { return nil }
            return name
        }
        var result = media.filter(\.ignored).map {
            Entry(id: .file($0.id), title: $0.title, availability: $0.availability,
                  filename: $0.filename, type: $0.type, folderName: $0.folderName)
        }
        result += try Row.fetchAll(db, sql: "SELECT id, title, kind FROM item WHERE user_hidden = 1").compactMap {
            let id: Int64 = $0["id"]
            let members = byItem[id, default: []].map(\.1)
            // Exact-file ignore is shown first. When every member is ignored,
            // don't duplicate the same effective hidden entry. Restoring the
            // file reveals the independent item/show marker to restore next.
            guard members.isEmpty || members.contains(where: { !$0.ignored }) else { return nil }
            return Entry(id: .item(id), title: $0["title"], availability: availability(members),
                         type: typeName($0["kind"]), folderName: uniqueFolderName(members))
        }
        result += try Row.fetchAll(db, sql: "SELECT id, title FROM show WHERE user_hidden = 1").compactMap {
            let id: Int64 = $0["id"]
            let members = byShow[id, default: []].map(\.1)
            guard members.isEmpty || members.contains(where: { !$0.ignored }) else { return nil }
            return Entry(id: .show(id), title: $0["title"], availability: availability(members),
                         type: "TV Show", folderName: uniqueFolderName(members))
        }
        return result.sorted {
            let order = $0.title.localizedStandardCompare($1.title)
            return order == .orderedSame ? String(describing: $0.id) < String(describing: $1.id) : order == .orderedAscending
        }
    }
}
