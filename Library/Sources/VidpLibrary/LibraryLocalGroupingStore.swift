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
            SELECT m.item_id, m.local_grouping_context, m.parsed,
                   i.local_grouping, i.locked, i.provider, i.match_state, i.kind, i.show_id,
                   i.year AS item_year, i.season_number, i.episode_number,
                   i.user_hidden, s.user_hidden AS show_hidden, s.title AS show_title,
                   s.year AS show_year, s.local_group_key AS show_key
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

        let showID: Int64?
        if grouping.kind != .episode {
            showID = nil
        } else if !allowHiddenReclassification,
                  (row["kind"] as String?) == "episode",
                  let previous: Int64 = row["show_id"],
                  let _: String = row["show_key"],
                  let oldShowTitle: String = row["show_title"],
                  normalizedTitle(oldShowTitle) == normalizedTitle(title),
                  let json: String = row["parsed"],
                  let old = try? JSONDecoder().decode(StoredEpisodeIdentity.self, from: Data(json.utf8)),
                  normalizedTitle(old.title) == normalizedTitle(title),
                  old.year == name.year, old.season == name.season, old.episodes == name.episodes,
                  (row["item_year"] as Int?) == old.year,
                  (row["season_number"] as Int?) == old.season,
                  (row["episode_number"] as Int?) == old.episodes.first,
                  name.year == nil || (row["show_year"] as Int?) == name.year {
            // A context change (including calendar rollover or parser version)
            // does not change membership when the same verified item's series
            // evidence is unchanged. Preserve a reconciled historical key and
            // enrollment instead of reassigning to a canonical key anew.
            showID = previous
        } else {
            showID = try show(title: title, year: name.year, season: name.season,
                              episodes: Set(name.episodes), replacingItemID: itemID, in: db)
        }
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

    private struct StoredEpisodeIdentity: Decodable {
        let title: String
        let year: Int?
        let season: Int?
        let episodes: [Int]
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

        // Matching year buckets, including two yearless alternate encodes,
        // retain the ordinary same-show version behavior. Mixed-year overlap
        // remains ambiguous and is rejected independently of adjacency.
        func conflicts(_ other: Self) -> Bool {
            overlaps(other) && year != other.year
        }

        func supports(_ other: Self) -> Bool {
            // Equal year buckets retain the original title/year grouping
            // semantics across gaps and seasons, even for yearless members.
            // Scope, unique year evidence and conflict checks still apply;
            // adjacency only bridges groups with different year buckets.
            year == other.year || adjoins(other)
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
                                      existingShowIDs: Set<Int64>,
                                      priorShowsByMediaID: [Int64: Int64],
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
                     AS has_no_external_metadata,
                   s.year IS NOT NULL AND NOT EXISTS (
                     SELECT 1 FROM item i WHERE i.show_id = s.id AND i.year = s.year
                   ) AS unsupported_year
            FROM show s WHERE s.local_group_key IS NOT NULL
            """)
        let byTitle = Dictionary(grouping: shows) {
            normalizedTitle($0["title"] as String)
        }
        let autoDelete = try LibraryAutoDeleteState.load(db)
        let priorMediaByShow = Dictionary(grouping: priorShowsByMediaID, by: { $0.value })
            .mapValues { Set($0.map(\.key)) }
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
        for (title, candidates) in byTitle {
            let unknownKey = title + "\\u{0}"
            // Single shows only need inspection when their displayed year no
            // longer has supporting items. Never infer absence from a partial scan.
            if candidates.count == 1 && !(candidates[0]["unsupported_year"] as Bool) { continue }
            let members = try candidates.map { candidate in
                (show: candidate, rows: try rowsForShow(candidate["id"]))
            }
            let directories = Set(members.flatMap { $0.rows.compactMap(scope) })
            for directory in directories where !blockedDirectories.contains(directory) {
                let colocated = members.filter { member in
                    member.rows.contains { scope($0) == directory }
                }
                guard !colocated.isEmpty else { continue }
                var verified: [(show: Row, episodes: [SiblingEpisode])] = []
                for member in colocated {
                    guard (member.show["safe"] as Bool),
                          let episodes = witnesses(member.rows, expectedScope: directory) else { break }
                    verified.append((member.show, episodes))
                }
                guard verified.count == colocated.count else { continue }
                // A simultaneous filename correction can temporarily empty
                // the original show. Recover it only when every pre-scan
                // member is present in this verified directory, and no
                // member belonged to a different pre-existing identity.
                let currentMedia = Set(verified.flatMap { $0.episodes.map(\.mediaID) })
                let returning = members.filter { member in
                    let id: Int64 = member.show["id"]
                    guard existingShowIDs.contains(id), member.rows.isEmpty,
                          (member.show["safe"] as Bool),
                          let prior = priorMediaByShow[id], !prior.isEmpty,
                          prior.isSubset(of: currentMedia) else { return false }
                    return currentMedia.allSatisfy { mediaID in
                        priorShowsByMediaID[mediaID].map { $0 == id } ?? true
                    }
                }
                guard returning.count <= 1 else { continue }
                let original = returning.first?.show
                if verified.count == 1 && original == nil {
                    let group = verified[0]
                    guard (group.show["has_no_external_metadata"] as Bool) else { continue }
                    let years = Set(group.episodes.compactMap(\.year))
                    let old: Int? = group.show["year"]
                    guard years.count <= 1, old != years.first else { continue }
                    try db.execute(sql: "UPDATE show SET year = ? WHERE id = ?",
                                   arguments: [years.first, group.show["id"] as Int64])
                    changed = true
                    continue
                }

                let years = Set(verified.flatMap { $0.episodes.compactMap(\.year) })
                // Evaluate the entire directory before changing any identity.
                // A stale durable key can create more than two groups when
                // dated and yearless episodes arrive in the same scan.
                // Without explicit year evidence retain the narrower prior
                // permission (one canonical yearless group and one peer).
                guard years.count <= 1,
                      !years.isEmpty || original != nil || (verified.count == 2 && verified.contains {
                          ($0.show["local_group_key"] as String) == unknownKey
                      }) else { continue }
                let year = years.first
                var conflicted = false
                var neighbors: [Int: Set<Int>] = [:]
                for i in verified.indices {
                    for j in verified.indices where j > i {
                        let a = verified[i].episodes, b = verified[j].episodes
                        if a.contains(where: { old in b.contains(where: old.conflicts) }) {
                            conflicted = true
                        }
                        if a.contains(where: { old in b.contains(where: old.supports) }) {
                            neighbors[i, default: []].insert(j)
                            neighbors[j, default: []].insert(i)
                        }
                    }
                }
                guard !conflicted else { continue }
                // All candidate groups need a connected evidence chain.
                // Never greedily merge a valid pair while ignoring an
                // incompatible or independently protected third group.
                var reachable: Set<Int> = [0]
                var frontier = [0]
                while let group = frontier.popLast() {
                    for peer in neighbors[group, default: []] where reachable.insert(peer).inserted {
                        frontier.append(peer)
                    }
                }
                let metadataCandidates = verified.map(\.show) + (original.map { [$0] } ?? [])
                guard reachable.count == verified.count,
                      metadataCandidates.allSatisfy({ show in
                          let old: Int? = show["year"]
                          return old == nil || old == year || (show["has_no_external_metadata"] as Bool)
                      }) else { continue }

                // The pre-scan series identity takes priority. Otherwise
                // choose the canonical yearless key for a fresh mixed scan.
                let ordered = verified.sorted { a, b in
                    let aID: Int64 = a.show["id"], bID: Int64 = b.show["id"]
                    let aExisted = existingShowIDs.contains(aID), bExisted = existingShowIDs.contains(bID)
                    if aExisted != bExisted { return aExisted }
                    if !aExisted {
                        let aUnknown = (a.show["local_group_key"] as String) == unknownKey
                        let bUnknown = (b.show["local_group_key"] as String) == unknownKey
                        if aUnknown != bUnknown { return aUnknown }
                    }
                    return aID < bID
                }
                let survivor = original ?? ordered[0].show
                let donors = original == nil ? Array(ordered.dropFirst()) : ordered
                let survivorID: Int64 = survivor["id"]
                let survivorKey: String = survivor["local_group_key"]
                let survivorRules = Set(autoDelete.rules.filter {
                    $0.scope.showID == survivorID && $0.scope.localKey == survivorKey
                        && $0.scope.provider == nil && $0.scope.providerID == nil
                }.map(\.id))

                // Check every donor's metadata and durable consent before
                // mutating anything. Same-media renames may keep the original
                // rule proof/deadline only when their prior show was the survivor.
                guard donors.allSatisfy({ donor in
                    let donorID: Int64 = donor.show["id"]
                    let donorKey: String = donor.show["local_group_key"]
                    let mediaIDs = Set(donor.episodes.map(\.mediaID))
                    func returnsToOriginalShow(mediaID: Int64, ruleID: String) -> Bool {
                        !existingShowIDs.contains(donorID) && priorShowsByMediaID[mediaID] == survivorID
                            && survivorRules.contains(ruleID)
                    }
                    return (donor.show["has_no_external_metadata"] as Bool)
                        && !autoDelete.rules.contains(where: { $0.scope.showID == donorID || $0.scope.localKey == donorKey })
                        && !autoDelete.pending.contains(where: { request in
                            let eligibility = request.eligibility
                            guard mediaIDs.contains(eligibility.proof.mediaID) else { return false }
                            return !returnsToOriginalShow(mediaID: eligibility.proof.mediaID, ruleID: eligibility.ruleID)
                                || !donor.episodes.contains { episode in
                                    episode.mediaID == eligibility.proof.mediaID && episode.season == eligibility.season
                                        && eligibility.episode.map { episode.episodes.contains($0) } == true
                                }
                        })
                        && !autoDelete.suppressions.contains(where: { suppression in
                            mediaIDs.contains(suppression.proof.mediaID)
                                && !returnsToOriginalShow(mediaID: suppression.proof.mediaID, ruleID: suppression.ruleID)
                        })
                }) else { continue }
                for donor in donors {
                    let donorID: Int64 = donor.show["id"]
                    for episode in donor.episodes {
                        try db.execute(sql: """
                            INSERT INTO season (show_id, number) VALUES (?, ?)
                            ON CONFLICT(show_id, number) DO NOTHING
                            """, arguments: [survivorID, episode.season])
                        try db.execute(sql: "UPDATE item SET show_id = ? WHERE id = ? AND show_id = ?",
                                       arguments: [survivorID, episode.itemID, donorID])
                    }
                }
                try db.execute(sql: "UPDATE show SET year = ? WHERE id = ?",
                               arguments: [year, survivorID])
                changed = true
            }
        }
        return changed
    }

    private static func normalizedTitle(_ title: String) -> String {
        title.precomposedStringWithCanonicalMapping.lowercased()
            .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// The pre-override writer kept its original parse and inference context.
    /// Recover only a single numbered episode with the same saved parser
    /// evidence, not a title guess from a currently classified Other file.
    static func legacyEpisodeIdentity(parsed: String, context: String) -> (key: String, titlePrefix: String, year: Int?, season: Int, episode: Int)? {
        guard let stored = try? JSONDecoder().decode(StoredEpisodeIdentity.self, from: Data(parsed.utf8)),
              let season = stored.season, season > 0, stored.episodes.count == 1,
              let episode = stored.episodes.first, episode > 0 else { return nil }
        let fields = context.components(separatedBy: "\\u{0}")
        guard fields.count == 5, let inferenceYear = Int(fields[1]),
              let hint = LibraryLocalGrouping.Hint(rawValue: fields[2]), hint == .mixed || hint == .tv else { return nil }
        let components = fields[4].split(separator: "/").map(String.init)
        guard let filename = components.last else { return nil }
        let inferred = LibraryInferenceYear.$snapshot.withValue(inferenceYear) {
            LibraryLocalGrouping.classify(filename: filename, folders: [fields[3]] + components.dropLast(), hint: hint)
        }
        let title = normalizedTitle(stored.title)
        guard !title.isEmpty, inferred.kind == .episode, normalizedTitle(inferred.name.title) == title,
              inferred.name.year == stored.year, inferred.name.season == season,
              inferred.name.episodes == [episode] else { return nil }
        let prefix = title + "\\u{0}"
        return (prefix + (stored.year.map(String.init) ?? ""), prefix, stored.year, season, episode)
    }

    // A repaired show keeps its key for durable rule identity. A later
    // assignment through that key must not bypass cross-year overlap checks.
    // Same-year alternate encodes retain the existing grouping behavior.
    private static func hasMixedYearOverlap(showID: Int64, year: Int?, season: Int?,
                                            episodes: Set<Int>, replacingItemID: Int64?,
                                            in db: Database) throws -> Bool {
        guard let season, !episodes.isEmpty else { return false }
        let rows = try Row.fetchAll(db, sql: """
            SELECT i.episode_number, i.episode_end, m.parsed
            FROM item i LEFT JOIN media_file m ON m.item_id = i.id
            WHERE i.show_id = ? AND i.kind = 'episode' AND i.season_number = ?
              AND (? IS NULL OR i.id != ?)
              AND ((? IS NULL AND i.year IS NOT NULL) OR (? IS NOT NULL AND i.year IS NULL))
            """, arguments: [showID, season, replacingItemID, replacingItemID, year, year])
        for row in rows {
            // Fail closed for an opposite-year member without a complete
            // parse, so noncontiguous episodes never disappear from evidence.
            guard let json: String = row["parsed"],
                  let parsed = try? JSONDecoder().decode(SiblingParsedEpisodes.self, from: Data(json.utf8)),
                  parsed.season == season, !parsed.episodes.isEmpty,
                  parsed.episodes.first == (row["episode_number"] as Int?),
                  parsed.episodes.allSatisfy({ $0 > 0 }) else { return true }
            if !episodes.isDisjoint(with: parsed.episodes) { return true }
        }
        return false
    }

    private static func show(title: String, year: Int?, season: Int?, episodes: Set<Int>,
                             replacingItemID: Int64?, in db: Database) throws -> Int64 {
        let normalized = normalizedTitle(title)
        let canonical = normalized + "\\u{0}" + (year.map(String.init) ?? "")
        var key = canonical
        var suffix = 0
        while let row = try Row.fetchOne(db, sql: "SELECT id, year FROM show WHERE local_group_key = ?", arguments: [key]) {
            // Durable keys may outlive their original year bucket. New
            // arrivals cannot directly join a repurposed key, including an
            // inferred dated show that retains a yearless key. Defer them
            // to a separate bucket until the complete directory evidence
            // can establish membership before any deletion eligibility.
            let id: Int64 = row["id"]
            if (row["year"] as Int?) == year {
                if try !hasMixedYearOverlap(showID: id, year: year, season: season,
                                           episodes: episodes, replacingItemID: replacingItemID, in: db) {
                    return id
                }
            }
            suffix += 1
            key = canonical + "\\u{0}" + String(suffix)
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
