// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import GRDB

/// Resolve a complete group before consent, using the same eligibility and
/// file identity manifest as classification while keeping the writes separate.
enum LibraryShowWatchedStore {
    struct Member: Sendable, Equatable {
        let identity: LibraryManualClassificationStore.Selection
        let season: Int?
        let episode: Int?
        let watched: Bool

        init(_ row: Row) {
            identity = .init(row)
            season = row["season_number"]
            episode = row["episode_number"]
            watched = row["watched"]
        }
    }

    static func prepare(_ showID: Int64, in db: Database) throws -> LibraryFolderStore.ShowWatchedPlan? {
        let rows = try LibraryManualClassificationStore.eligibleRows(.show(showID), in: db)
        guard let first = rows.first else { return nil }
        return .init(showID: showID, members: rows.map(Member.init), title: (first["show_title"] as String?) ?? "TV Show")
    }
}
