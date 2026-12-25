// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import GRDB

enum LibraryLocalGroupingStore {
    private struct StoredName: Encodable {
        let title: String
        let year: Int?
        let season: Int?
        let episodes: [Int]
        let airDate: DateComponents?
        let episodeTitle: String?
        let tmdbID: Int?
        let imdbID: String?
        let edition: String?
        let languages: [String]
        let dualAudio: Bool
        let isExtra: Bool
        let discNumber: Int?
        let discCount: Int?
        let alternativeTitles: [String]

        init(_ name: LibraryMediaName) {
            title = name.title
            year = name.year
            season = name.season
            episodes = name.episodes
            airDate = name.airDate
            episodeTitle = name.episodeTitle
            tmdbID = name.tmdbID
            imdbID = name.imdbID
            edition = name.edition
            languages = name.languages
            dualAudio = name.dualAudio
            isExtra = name.isExtra
            discNumber = name.discNumber
            discCount = name.discCount
            alternativeTitles = name.alternativeTitles
        }
    }

    static func assign(mediaID: Int64, path: String, folderName: String, hint: LibraryLocalGrouping.Hint,
                       inferenceYear: Int, allowHiddenReclassification: Bool = false, in db: Database) throws {
        let row = try Row.fetchOne(db, sql: """
            SELECT m.item_id, m.local_grouping_context, i.local_grouping, i.locked, i.provider, i.match_state,
                   i.user_hidden, s.user_hidden AS show_hidden
            FROM media_file m LEFT JOIN item i ON i.id = m.item_id LEFT JOIN show s ON s.id = i.show_id
            WHERE m.id = ?
            """, arguments: [mediaID])
        guard let row else { return }
        let itemID: Int64? = row["item_id"]
        if itemID != nil {
            // A hidden logical item/show retains its known group association
            // during rescans and moves. A new episode still resolves through
            // the show's stable group key. Explicit restore allows normal
            // inference again; hidden state doesn't masquerade as a lock.
            if !allowHiddenReclassification && ((row["user_hidden"] as Bool?) == true || (row["show_hidden"] as Bool?) == true) { return }
            // Never reinterpret provider data or a manually assigned item.
            guard (row["local_grouping"] as Bool?) == true, (row["locked"] as Bool?) == false,
                  (row["provider"] as String?) == nil,
                  (row["match_state"] as String?) != "manual" else { return }
        }
        // Bump the version if changed inference rules need to refresh prior rows.
        // Year-sensitive parsing must also re-run at the first scan in a new Gregorian year.
        let context = ["4", String(inferenceYear), hint.rawValue, folderName, path].joined(separator: "\\u{0}")
        if itemID != nil, (row["local_grouping_context"] as String?) == context { return }

        let components = path.split(separator: "/").map(String.init)
        guard let filename = components.last else { return }
        let grouping = LibraryInferenceYear.$snapshot.withValue(inferenceYear) {
            LibraryLocalGrouping.classify(filename: filename,
                folders: [folderName] + components.dropLast(), hint: hint)
        }
        let name = grouping.name
        let title = name.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? filename : name.title

        let showID = try grouping.kind == .episode ? show(title: title, year: name.year, in: db) : nil
        let season = grouping.kind == .episode ? name.season : nil
        if let showID, let season {
            try db.execute(sql: """
                INSERT INTO season (show_id, number) VALUES (?, ?)
                ON CONFLICT(show_id, number) DO NOTHING
                """, arguments: [showID, season])
        }

        let episodes = grouping.kind == .episode ? name.episodes : []
        let first = episodes.first
        let last = episodes.count > 1 && zip(episodes, episodes.dropFirst()).allSatisfy({ $0 + 1 == $1 })
            ? episodes.last : nil
        let date = grouping.kind == .episode ? dateLabel(name.airDate) : nil
        let itemTitle = grouping.kind == .episode ? name.episodeTitle ?? title : title
        let match = grouping.kind == .other ? "other" : "unmatched"
        let args: StatementArguments = [grouping.kind.rawValue, showID, season, first, last,
                                        itemTitle, name.year, date, name.imdbID, match]
        let assignedID: Int64
        if let itemID {
            try db.execute(sql: """
                UPDATE item SET kind = ?, show_id = ?, season_number = ?, episode_number = ?, episode_end = ?,
                                title = ?, year = ?, release_date = ?, imdb_id = ?, match_state = ?
                WHERE id = ?
                """, arguments: args + [itemID])
            assignedID = itemID
        } else {
            try db.execute(sql: """
                INSERT INTO item (kind, show_id, season_number, episode_number, episode_end,
                                  title, year, release_date, imdb_id, match_state, local_grouping)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 1)
                """, arguments: args)
            assignedID = db.lastInsertedRowID
        }
        let json = try JSONEncoder().encode(StoredName(name))
        try db.execute(sql: """
            UPDATE media_file SET item_id = ?, parsed = ?, local_grouping_context = ? WHERE id = ?
            """, arguments: [assignedID, String(decoding: json, as: UTF8.self), context, mediaID])
    }

    private static func show(title: String, year: Int?, in db: Database) throws -> Int64 {
        let normalized = title.precomposedStringWithCanonicalMapping.lowercased()
            .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        let key = normalized + "\\u{0}" + (year.map(String.init) ?? "")
        if let id = try Int64.fetchOne(db, sql: "SELECT id FROM show WHERE local_group_key = ?", arguments: [key]) {
            return id
        }
        try db.execute(sql: "INSERT INTO show (title, year, local_group_key) VALUES (?, ?, ?)",
                       arguments: [title, year, key])
        return db.lastInsertedRowID
    }

    private static func dateLabel(_ value: DateComponents?) -> String? {
        guard let year = value?.year, let month = value?.month, let day = value?.day else { return nil }
        return String(format: "%04d-%02d-%02d", year, month, day)
    }
}
