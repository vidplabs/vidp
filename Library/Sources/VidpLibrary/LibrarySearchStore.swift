// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import GRDB

/// Return exact, currently visible media identities, never unverified FTS rows.
/// Item-level filename hits are not proof that every linked version matched.
enum LibrarySearchStore {
    static func mediaIDs(matching input: String, in db: Database) throws -> Set<Int64> {
        let query = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return [] }
        let titleOnly = query.count == 1
        var results: Set<Int64> = []
        var checked: Set<Int64> = []
        var folderMatches: [String: Bool] = [:]

        func matchesLocal(_ row: Row) -> Bool {
            let path: String = row["rel_path"]
            let title = (row["title"] as String?) ?? ((path as NSString).lastPathComponent as NSString).deletingPathExtension
            let showTitle = (row["show_title"] as String?) ?? ""
            if title.localizedStandardContains(query) || showTitle.localizedStandardContains(query) { return true }
            guard !titleOnly else { return false }
            if path.localizedStandardContains(query) { return true }
            let folder: String = row["display_name"]
            if let cached = folderMatches[folder] { return cached }
            let matched = folder.localizedStandardContains(query)
            folderMatches[folder] = matched
            return matched
        }

        // Bind a quoted phrase instead of interpreting user input as FTS syntax.
        // Short queries remain title-only, including codec/folder exclusions.
        let escaped = query.replacingOccurrences(of: "\"", with: "\"\"")
        let columns = titleOnly ? "{title show_title}: " : ""
        let expression = columns + "\"\(escaped)\"*"
        let indexed = try Row.fetchCursor(db, sql: """
            SELECT m.id, m.rel_path, i.title, s.title AS show_title, f.display_name,
                i.original_title,
                (SELECT group_concat(c.name, ' ') FROM credit c
                 WHERE c.role = 'cast' AND ((c.owner_type = 'item' AND c.owner_id = i.id)
                   OR (c.owner_type = 'show' AND c.owner_id = i.show_id))) AS cast_names
            FROM search_fts
            JOIN item i ON i.id = search_fts.rowid
            JOIN media_file m ON m.item_id = i.id JOIN library_folder f ON f.id = m.folder_id
            LEFT JOIN show s ON s.id = i.show_id
            WHERE search_fts MATCH ? AND \(LibraryManualClassificationStore.eligibleMembership)
                AND m.state IN ('present', 'offline')
            """, arguments: [expression])
        while let row = try indexed.next() {
            let mediaID: Int64 = row["id"]
            checked.insert(mediaID)
            // Verify the live fields even for an indexed hit: stale postings
            // must not surface nonexistent titles or another version's filename.
            if matchesLocal(row) || (!titleOnly &&
                [row["original_title"] as String?, row["cast_names"] as String?].compactMap { $0 }
                    .contains { $0.localizedStandardContains(query) }) {
                results.insert(mediaID)
            }
        }

        // FTS tokenization cannot reproduce mid-word substring, punctuation,
        // folder-name or unclassified-file matches. Preserve those existing
        // behaviors with a lightweight authoritative DB fallback, not UI rows.
        let rows = try Row.fetchCursor(db, sql: """
            SELECT m.id, m.rel_path, i.title, s.title AS show_title, f.display_name
            FROM media_file m JOIN library_folder f ON f.id = m.folder_id
            LEFT JOIN item i ON i.id = m.item_id LEFT JOIN show s ON s.id = i.show_id
            WHERE \(LibraryManualClassificationStore.eligibleMembership) AND m.state IN ('present', 'offline')
            """)
        while let row = try rows.next() {
            let mediaID: Int64 = row["id"]
            if !checked.contains(mediaID) && matchesLocal(row) { results.insert(mediaID) }
        }
        return results
    }
}
