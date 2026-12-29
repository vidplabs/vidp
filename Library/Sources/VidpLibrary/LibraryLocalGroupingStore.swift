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

    struct SiblingObservation: Hashable {
        let folderID: Int64
        let relativePath: String

        var directory: String { (relativePath as NSString).deletingLastPathComponent }
    }

    private struct SiblingScope: Hashable {
        let folderID: Int64
        let directory: String
    }

    private struct SiblingParsedEpisodes: Decodable {
        let season: Int?
        let episodes: [Int]
    }

    private struct SiblingEpisode {
        let mediaID: Int64
        let itemID: Int64
        let scope: SiblingScope
        let season: Int
        let episodes: Set<Int>
        let year: Int?
        let addedAt: Double

        func overlaps(_ other: Self) -> Bool {
            season == other.season && !episodes.isDisjoint(with: other.episodes)
        }

        func adjoins(_ other: Self) -> Bool {
            guard season == other.season else { return false }
            return episodes.contains { episode in
                other.episodes.contains(episode - 1)
                    || (episode < Int.max && other.episodes.contains(episode + 1))
            }
        }
    }

    // Missing year is not a conflicting year. Resolve it only from a complete
    // set of verified sibling files in one registered physical directory.
    // Keep the earlier show's key and ID, which can be durable rule identities.
    // Never renumber episodes or replace media/item records.
    static func reconcileSiblingYears(observed: Set<SiblingObservation>,
                                      unverified: Set<SiblingObservation>,
                                      in db: Database) throws -> Bool {
        let shows = try Row.fetchAll(db, sql: """
            SELECT s.id, s.title, s.year, s.local_group_key,
                   s.provider IS NULL AND s.provider_id IS NULL AND s.user_hidden = 0
                     AND s.user_visibility_updated_at IS NULL AS safe,
                   s.original_title IS NULL AND s.sort_title IS NULL AND s.overview IS NULL
                     AND s.status IS NULL AND s.genres IS NULL AND s.poster_path IS NULL
                     AND s.backdrop_path IS NULL AND s.logo_path IS NULL
                     AND s.vote_avg IS NULL AND s.fetched_at IS NULL AND s.lang IS NULL
                     AND NOT EXISTS (SELECT 1 FROM credit c WHERE c.owner_type = 'show' AND c.owner_id = s.id)
                     AS has_no_external_metadata
            FROM show s WHERE s.local_group_key IS NOT NULL
            """)
        let byTitle = Dictionary(grouping: shows) {
            normalizedTitle($0["title"] as String)
        }
        guard byTitle.values.contains(where: { $0.count > 1 }) else { return false }
        let autoDelete = try LibraryAutoDeleteState.load(db)
        let blockedDirectories = Set(unverified.map { SiblingScope(folderID: $0.folderID, directory: $0.directory) })

        func rowsForShow(_ showID: Int64) throws -> [Row] {
            try Row.fetchAll(db, sql: """
                SELECT i.id AS item_id, i.season_number, i.episode_number, i.episode_end, i.year,
                       m.id AS media_id, m.folder_id, m.rel_path, m.added_at, m.parsed,
                       i.kind = 'episode' AND i.local_grouping = 1 AND i.locked = 0
                         AND i.provider IS NULL AND i.provider_id IS NULL AND i.match_state != 'manual'
                         AND i.user_hidden = 0 AND i.user_visibility_updated_at IS NULL
                         AND i.user_other_override = 0 AND m.state = 'present'
                         AND m.user_ignored = 0 AND m.user_visibility_updated_at IS NULL
                         AND m.scan_provisional = 0 AND m.app_trashed = 0
                         AND m.fingerprint IS NOT NULL AND f.enabled = 1 AS safe
                FROM item i LEFT JOIN media_file m ON m.item_id = i.id
                LEFT JOIN library_folder f ON f.id = m.folder_id
                WHERE i.show_id = ?
                """, arguments: [showID])
        }
        func scope(_ row: Row) -> SiblingScope? {
            guard let folder: Int64 = row["folder_id"], let path: String = row["rel_path"] else { return nil }
            return .init(folderID: folder, directory: (path as NSString).deletingLastPathComponent)
        }
        func witnesses(_ rows: [Row], expectedScope: SiblingScope) -> [SiblingEpisode]? {
            guard !rows.isEmpty else { return nil }
            var result: [SiblingEpisode] = []
            for row in rows {
                guard (row["safe"] as Bool?) == true, scope(row) == expectedScope,
                      let mediaID: Int64 = row["media_id"],
                      let path: String = row["rel_path"],
                      observed.contains(.init(folderID: expectedScope.folderID, relativePath: path)),
                      let season: Int = row["season_number"], season >= 0,
                      let first: Int = row["episode_number"], first > 0 else { return nil }
                // episode_end only describes contiguous ranges. Use the full
                // stored parse so E03E05 cannot hide a second E05 witness.
                guard let json: String = row["parsed"],
                      let parsed = try? JSONDecoder().decode(SiblingParsedEpisodes.self, from: Data(json.utf8)),
                      parsed.season == season, parsed.episodes.first == first,
                      parsed.episodes.allSatisfy({ $0 > 0 }),
                      Set(parsed.episodes).count == parsed.episodes.count else { return nil }
                let contiguous = parsed.episodes.count > 1 && zip(parsed.episodes, parsed.episodes.dropFirst())
                    .allSatisfy { $1 > $0 && $1 - $0 == 1 }
                guard (row["episode_end"] as Int?) == (contiguous ? parsed.episodes.last : nil) else { return nil }
                result.append(.init(mediaID: mediaID, itemID: row["item_id"], scope: expectedScope,
                                    season: season, episodes: Set(parsed.episodes), year: row["year"],
                                    addedAt: row["added_at"]))
            }
            return result
        }

        var changed = false
        for (title, candidates) in byTitle where candidates.count > 1 {
            let unknownKey = title + "\\u{0}"
            guard let target = candidates.first(where: { ($0["local_group_key"] as String) == unknownKey }),
                  (target["safe"] as Bool) else { continue }
            let targetID: Int64 = target["id"]
            let targetRows = try rowsForShow(targetID)
            guard let firstRow = targetRows.first, let directory = scope(firstRow),
                  !blockedDirectories.contains(directory),
                  let existing = witnesses(targetRows, expectedScope: directory) else { continue }

            // More than one distinct dated show in the same directory is
            // ambiguous even if only one of them is an adjacent episode.
            var colocated: [(Row, [Row])] = []
            for candidate in candidates where (candidate["id"] as Int64) != targetID {
                let rows = try rowsForShow(candidate["id"])
                if rows.contains(where: { scope($0) == directory }) {
                    colocated.append((candidate, rows))
                }
            }
            guard colocated.count == 1, let (source, sourceRows) = colocated.first,
                  let year: Int = source["year"], (source["safe"] as Bool),
                  (source["local_group_key"] as String) == unknownKey + String(year),
                  // A yearless key can carry a previously inferred display
                  // year. Only replace it when all current witnesses agree
                  // and the show has no protected external metadata.
                  ((target["year"] as Int?).map({ $0 == year }) ?? true)
                    || (target["has_no_external_metadata"] as Bool),
                  let incoming = witnesses(sourceRows, expectedScope: directory),
                  incoming.contains(where: { $0.year == year }),
                  incoming.allSatisfy({ $0.year == nil || $0.year == year }),
                  existing.allSatisfy({ $0.year == nil || $0.year == year }),
                  !existing.contains(where: { old in incoming.contains(where: old.overlaps) }),
                  existing.contains(where: { old in incoming.contains(where: old.adjoins) }) else { continue }
            // Existing history survives in whichever group was discovered
            // first. On a single fresh scan both times are equal; prefer the
            // yearless key deterministically rather than discovery order.
            guard let unknownStart = existing.map(\.addedAt).min(),
                  let knownStart = incoming.map(\.addedAt).min() else { continue }
            let keepUnknown = unknownStart <= knownStart
            let survivorID: Int64 = keepUnknown ? targetID : source["id"]
            let donor = keepUnknown ? source : target
            let donorID: Int64 = donor["id"]
            let donorKey: String = donor["local_group_key"]
            let moving = keepUnknown ? incoming : existing
            let mediaIDs = Set(moving.map(\.mediaID))
            // Do not collapse independently enrolled shows or silently drop
            // any deletion request/suppression owned by the other identity.
            guard (donor["has_no_external_metadata"] as Bool),
                  !autoDelete.rules.contains(where: { $0.scope.showID == donorID || $0.scope.localKey == donorKey }),
                  !autoDelete.pending.contains(where: { mediaIDs.contains($0.eligibility.proof.mediaID) }),
                  !autoDelete.suppressions.contains(where: { mediaIDs.contains($0.proof.mediaID) }) else { continue }
            for episode in moving {
                try db.execute(sql: """
                    INSERT INTO season (show_id, number) VALUES (?, ?)
                    ON CONFLICT(show_id, number) DO NOTHING
                    """, arguments: [survivorID, episode.season])
                try db.execute(sql: "UPDATE item SET show_id = ? WHERE id = ? AND show_id = ?",
                               arguments: [survivorID, episode.itemID, donorID])
            }
            // The dated survivor already has this year. For the yearless
            // survivor the current, complete evidence can supersede a stale
            // inferred year; its stable identity and rule key stay unchanged.
            try db.execute(sql: "UPDATE show SET year = ? WHERE id = ?",
                           arguments: [year, survivorID])
            changed = true
        }
        return changed
    }

    private static func normalizedTitle(_ title: String) -> String {
        title.precomposedStringWithCanonicalMapping.lowercased()
            .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    private static func show(title: String, year: Int?, in db: Database) throws -> Int64 {
        let normalized = normalizedTitle(title)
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
