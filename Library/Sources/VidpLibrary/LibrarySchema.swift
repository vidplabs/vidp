// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import GRDB

enum LibrarySchema {
    static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("library-v1") { db in
            try db.execute(sql: """
                CREATE TABLE library_folder (
                    id INTEGER PRIMARY KEY,
                    bookmark BLOB NOT NULL,
                    is_security_scoped INTEGER NOT NULL DEFAULT 1 CHECK(is_security_scoped IN (0,1)),
                    last_known_path TEXT NOT NULL,
                    display_name TEXT NOT NULL,
                    content_hint TEXT NOT NULL DEFAULT 'mixed' CHECK(content_hint IN ('mixed','movies','tv','other')),
                    volume_uuid TEXT,
                    enabled INTEGER NOT NULL DEFAULT 1 CHECK(enabled IN (0,1)),
                    added_at REAL NOT NULL,
                    last_scan_at REAL,
                    fsevents_last_id INTEGER
                );
                CREATE TABLE show (
                    id INTEGER PRIMARY KEY,
                    provider TEXT, provider_id TEXT,
                    title TEXT NOT NULL, original_title TEXT, sort_title TEXT, year INTEGER,
                    overview TEXT, status TEXT, genres TEXT,
                    poster_path TEXT, backdrop_path TEXT, logo_path TEXT,
                    vote_avg REAL, fetched_at REAL, lang TEXT,
                    UNIQUE(provider, provider_id)
                );
                CREATE TABLE season (
                    id INTEGER PRIMARY KEY,
                    show_id INTEGER NOT NULL REFERENCES show(id) ON DELETE CASCADE,
                    number INTEGER NOT NULL, name TEXT, overview TEXT, poster_path TEXT,
                    episode_count INTEGER, fetched_at REAL,
                    UNIQUE(show_id, number)
                );
                CREATE TABLE item (
                    id INTEGER PRIMARY KEY,
                    kind TEXT NOT NULL CHECK(kind IN ('movie','episode','other')),
                    show_id INTEGER REFERENCES show(id) ON DELETE SET NULL,
                    season_number INTEGER, episode_number INTEGER, episode_end INTEGER,
                    provider TEXT, provider_id TEXT,
                    title TEXT NOT NULL, original_title TEXT, sort_title TEXT,
                    year INTEGER, release_date TEXT, runtime REAL, overview TEXT, genres TEXT,
                    poster_path TEXT, backdrop_path TEXT, still_path TEXT,
                    vote_avg REAL, imdb_id TEXT,
                    match_state TEXT NOT NULL DEFAULT 'unmatched'
                        CHECK(match_state IN ('exact','auto','manual','needs_review','unmatched','other')),
                    match_score REAL, locked INTEGER NOT NULL DEFAULT 0 CHECK(locked IN (0,1)),
                    fetched_at REAL, lang TEXT,
                    UNIQUE(kind, provider, provider_id)
                );
                CREATE TABLE media_file (
                    id INTEGER PRIMARY KEY,
                    folder_id INTEGER REFERENCES library_folder(id) ON DELETE SET NULL,
                    rel_path TEXT NOT NULL, file_resource_id BLOB, size INTEGER, mtime REAL, fingerprint BLOB,
                    state TEXT NOT NULL DEFAULT 'present'
                        CHECK(state IN ('present','offline','missing','ignored')),
                    missing_since REAL, added_at REAL NOT NULL,
                    duration REAL, width INTEGER, height INTEGER, video_codec TEXT, hdr TEXT,
                    audio_langs TEXT, sub_langs TEXT, probed_at REAL, parsed TEXT,
                    item_id INTEGER REFERENCES item(id) ON DELETE SET NULL,
                    UNIQUE(folder_id, rel_path)
                );
                CREATE INDEX media_standalone_path ON media_file(rel_path) WHERE folder_id IS NULL;
                CREATE INDEX media_file_item ON media_file(item_id);
                CREATE INDEX media_file_fingerprint ON media_file(fingerprint);
                CREATE INDEX item_show_episode ON item(show_id, season_number, episode_number);
                CREATE TABLE credit (
                    owner_type TEXT NOT NULL CHECK(owner_type IN ('item','show')),
                    owner_id INTEGER NOT NULL,
                    person_provider_id TEXT, name TEXT NOT NULL,
                    role TEXT NOT NULL CHECK(role IN ('cast','director','writer','creator')),
                    character TEXT, ord INTEGER, profile_path TEXT
                );
                CREATE INDEX credit_owner ON credit(owner_type, owner_id, role, ord);
                CREATE TRIGGER delete_item_credits AFTER DELETE ON item BEGIN
                    DELETE FROM credit WHERE owner_type = 'item' AND owner_id = old.id;
                END;
                CREATE TRIGGER delete_show_credits AFTER DELETE ON show BEGIN
                    DELETE FROM credit WHERE owner_type = 'show' AND owner_id = old.id;
                END;
                CREATE TABLE playback_state (
                    media_file_id INTEGER PRIMARY KEY REFERENCES media_file(id) ON DELETE CASCADE,
                    position REAL NOT NULL DEFAULT 0, duration REAL,
                    watched INTEGER NOT NULL DEFAULT 0 CHECK(watched IN (0,1)),
                    play_count INTEGER NOT NULL DEFAULT 0, last_played_at REAL,
                    aid INTEGER, sid INTEGER, speed REAL, updated_at REAL NOT NULL
                );
                CREATE INDEX playback_state_last_played ON playback_state(last_played_at);
                CREATE TABLE artwork (
                    url TEXT PRIMARY KEY NOT NULL, kind TEXT NOT NULL, local_path TEXT NOT NULL,
                    bytes INTEGER NOT NULL, fetched_at REAL NOT NULL, last_access_at REAL NOT NULL
                );
                CREATE INDEX artwork_last_access ON artwork(last_access_at);
                CREATE TABLE settings_kv (key TEXT PRIMARY KEY NOT NULL, value TEXT NOT NULL);

                CREATE VIEW search_item_content AS
                    SELECT i.id AS id, i.title, i.original_title, s.title AS show_title,
                        (SELECT group_concat(c.name, ' ') FROM credit c
                         WHERE c.role = 'cast' AND ((c.owner_type = 'item' AND c.owner_id = i.id)
                           OR (c.owner_type = 'show' AND c.owner_id = i.show_id))) AS cast_names,
                        (SELECT group_concat(m.rel_path, ' ') FROM media_file m
                         WHERE m.item_id = i.id AND m.folder_id IS NOT NULL) AS filename
                    FROM item i LEFT JOIN show s ON s.id = i.show_id;
                CREATE VIRTUAL TABLE search_fts USING fts5(
                    title, original_title, show_title, cast_names, filename,
                    content='search_item_content', content_rowid='id', tokenize='unicode61 remove_diacritics 2'
                );
                """)
        }
        migrator.registerMigration("library-v2-scan-identity") { db in
            try db.execute(sql: """
                ALTER TABLE media_file ADD COLUMN scan_provisional INTEGER NOT NULL DEFAULT 0
                    CHECK(scan_provisional IN (0,1))
                """)
        }
        migrator.registerMigration("library-v3-playback-field-clocks") { db in
            try db.execute(sql: """
                ALTER TABLE playback_state ADD COLUMN position_updated_at REAL;
                ALTER TABLE playback_state ADD COLUMN aid_updated_at REAL;
                ALTER TABLE playback_state ADD COLUMN sid_updated_at REAL;
                UPDATE playback_state SET
                    position_updated_at = coalesce(last_played_at,
                        CASE WHEN position != 0 OR duration IS NOT NULL OR watched != 0 OR play_count != 0 THEN updated_at END),
                    aid_updated_at = CASE WHEN aid IS NOT NULL THEN updated_at END,
                    sid_updated_at = CASE WHEN sid IS NOT NULL THEN updated_at END;
                """)
        }
        migrator.registerMigration("library-v4-detached-playback") { db in
            try db.execute(sql: """
                ALTER TABLE media_file ADD COLUMN playback_detached INTEGER NOT NULL DEFAULT 0
                    CHECK(playback_detached IN (0,1))
                """)
        }
        migrator.registerMigration("library-v5-observed-playback-paths") { db in
            try db.execute(sql: """
                CREATE TABLE playback_path_identity (
                    path TEXT PRIMARY KEY NOT NULL,
                    fingerprint BLOB NOT NULL
                ) WITHOUT ROWID
                """)
        }
        migrator.registerMigration("library-v6-observation-revision") { db in
            try db.execute(sql: """
                ALTER TABLE playback_path_identity ADD COLUMN revision INTEGER NOT NULL DEFAULT 0;
                CREATE TABLE playback_observation_clock (
                    singleton INTEGER PRIMARY KEY CHECK(singleton = 1),
                    revision INTEGER NOT NULL
                );
                INSERT INTO playback_observation_clock (singleton, revision) VALUES (1, 0);
                """)
        }
        migrator.registerMigration("library-v7-playback-bindings") { db in
            try db.execute(sql: """
                CREATE TABLE media_playback_binding (
                    token TEXT PRIMARY KEY NOT NULL,
                    media_file_id INTEGER NOT NULL REFERENCES media_file(id) ON DELETE CASCADE
                ) WITHOUT ROWID;
                CREATE INDEX media_playback_binding_media_id ON media_playback_binding(media_file_id);
                """)
        }
        migrator.registerMigration("library-v8-local-grouping") { db in
            try db.execute(sql: """
                ALTER TABLE show ADD COLUMN local_group_key TEXT;
                CREATE UNIQUE INDEX show_local_group_key ON show(local_group_key) WHERE local_group_key IS NOT NULL;
                ALTER TABLE item ADD COLUMN local_grouping INTEGER NOT NULL DEFAULT 0 CHECK(local_grouping IN (0,1));
                ALTER TABLE media_file ADD COLUMN local_grouping_context TEXT;
                """)
        }
        migrator.registerMigration("library-v9-finder-date-added") { db in
            try db.execute(sql: "ALTER TABLE media_file ADD COLUMN finder_added_at REAL")
        }
        migrator.registerMigration("library-v10-continue-watching-dismissal") { db in
            try db.execute(sql: "ALTER TABLE playback_state ADD COLUMN continue_watching_dismissed_at REAL")
        }
        migrator.registerMigration("library-v11-user-ignored") { db in
            // The scanner's existing 'ignored' state is for retired identity
            // records. User visibility is a separate durable decision.
            try db.execute(sql: """
                ALTER TABLE media_file ADD COLUMN user_ignored INTEGER NOT NULL DEFAULT 0
                    CHECK(user_ignored IN (0,1));
                ALTER TABLE media_file ADD COLUMN user_visibility_updated_at REAL;
                ALTER TABLE media_file ADD COLUMN user_ignore_filename TEXT;
                ALTER TABLE item ADD COLUMN user_hidden INTEGER NOT NULL DEFAULT 0 CHECK(user_hidden IN (0,1));
                ALTER TABLE item ADD COLUMN user_visibility_updated_at REAL;
                ALTER TABLE item ADD COLUMN user_other_override INTEGER NOT NULL DEFAULT 0 CHECK(user_other_override IN (0,1));
                ALTER TABLE item ADD COLUMN user_other_override_group TEXT;
                ALTER TABLE item ADD COLUMN user_other_override_label TEXT;
                ALTER TABLE show ADD COLUMN user_hidden INTEGER NOT NULL DEFAULT 0 CHECK(user_hidden IN (0,1));
                ALTER TABLE show ADD COLUMN user_visibility_updated_at REAL;
                CREATE INDEX media_file_user_ignored ON media_file(folder_id, rel_path)
                    WHERE user_ignored = 1;

                DROP VIEW search_item_content;
                CREATE VIEW search_item_content AS
                    SELECT i.id AS id, i.title, i.original_title, s.title AS show_title,
                        (SELECT group_concat(c.name, ' ') FROM credit c
                         WHERE c.role = 'cast' AND ((c.owner_type = 'item' AND c.owner_id = i.id)
                           OR (c.owner_type = 'show' AND c.owner_id = i.show_id))) AS cast_names,
                        (SELECT group_concat(m.rel_path, ' ') FROM media_file m
                         WHERE m.item_id = i.id AND m.folder_id IS NOT NULL AND m.user_ignored = 0) AS filename
                    FROM item i LEFT JOIN show s ON s.id = i.show_id
                    WHERE i.user_hidden = 0 AND coalesce(s.user_hidden, 0) = 0
                      AND (NOT EXISTS (SELECT 1 FROM media_file m WHERE m.item_id = i.id AND m.user_ignored = 1)
                        OR EXISTS (SELECT 1 FROM media_file m WHERE m.item_id = i.id AND m.user_ignored = 0));
                """)
            try rebuildSearchIndex(in: db)
        }
        migrator.registerMigration("library-v12-permanent-removal-barriers") { db in
            // Minimal race barriers only: no file content, media IDs, playback
            // values or cached metadata. A path hash/revision rejects work
            // started before an explicit deletion, without blocking new files.
            try db.execute(sql: """
                CREATE TABLE permanent_removal_path_epoch (
                    path_hash BLOB PRIMARY KEY NOT NULL, revision INTEGER NOT NULL
                ) WITHOUT ROWID;
                CREATE TABLE permanent_removal_revoked_binding (
                    token TEXT PRIMARY KEY NOT NULL
                ) WITHOUT ROWID;
                """)
        }
        migrator.registerMigration("library-v13-repair-auto-delete-series-bindings") { db in
            try LibraryAutoDeleteState.repairSeriesBindings(in: db)
        }
        migrator.registerMigration("library-v14-local-auto-delete-and-scan-cleanup") { db in
            // Older numeric show IDs could teach an unrelated season or
            // classification boundary. These ordering caches no longer drive
            // eligibility; keep the actual classification, watched state,
            // rules, suppressions and exact valid pending deadlines.
            try LibraryAutoDeleteState.repairSeriesBindings(in: db)
            if var state = try? LibraryAutoDeleteState.load(db) {
                state.seasonStarts = nil
                state.seasonEnds = nil
                state.classificationBlocks = nil
                state.eligibilityInvalidation = UUID()
                try state.save(db)
            }
            // Explicit app Move to Trash still has a recoverable receipt;
            // ordinary external disappearance does not.
            try db.execute(sql: "ALTER TABLE media_file ADD COLUMN app_trashed INTEGER NOT NULL DEFAULT 0 CHECK(app_trashed IN (0,1))")
        }
        migrator.registerMigration("library-v15-detached-file-volume-identity") { db in
            try db.execute(sql: "ALTER TABLE media_file ADD COLUMN detached_volume_uuid TEXT")
            // Existing detached requests may already contain exact original
            // volume evidence. Do not infer a volume from a newly mounted path.
            if let state = try? LibraryAutoDeleteState.load(db) {
                let proofs = state.rules.compactMap(\.movieProof) + state.pending.map { $0.eligibility.proof }
                for proof in proofs {
                    guard let volume = proof.volume, let fingerprint = proof.fingerprint, let resource = proof.resourceID else { continue }
                    try db.execute(sql: """
                        UPDATE media_file SET detached_volume_uuid=?
                        WHERE id=? AND folder_id IS NULL AND playback_detached=1
                          AND rel_path=? AND fingerprint=? AND file_resource_id=?
                          AND detached_volume_uuid IS NULL
                        """, arguments: [volume, proof.mediaID, proof.path, fingerprint, resource])
                }
            }
        }
        migrator.registerMigration("library-v16-playback-observation-volume") { db in
            // Old observations have no trustworthy volume provenance. Leave
            // it unknown until the path is actually observed again.
            try db.execute(sql: "ALTER TABLE playback_path_identity ADD COLUMN volume_uuid TEXT")
        }
        migrator.registerMigration("library-v17-trash-undo-recovery") { db in
            // Record app-initiated Undo before the filesystem rename.
            // A recovery scan can distinguish it from expired Finder Trash.
            try db.execute(sql: "ALTER TABLE media_file ADD COLUMN app_undo_pending INTEGER NOT NULL DEFAULT 0 CHECK(app_undo_pending IN (0,1))")
        }
        migrator.registerMigration("library-v18-expire-empty-series-rules") { db in
            // Preserve displaced detached history and its original pathname
            // for later verified move recovery, but not as physical survival.
            if try !db.columns(in: "media_file").contains(where: { $0.name == "detached_displaced" }) {
                try db.execute(sql: "ALTER TABLE media_file ADD COLUMN detached_displaced INTEGER NOT NULL DEFAULT 0 CHECK(detached_displaced IN (0,1))")
            }
            // Old versions retained fully deleted series indefinitely. No
            // surviving indexed episode means there is no current enrollment
            // scope; requiring fresh consent is safer than inheriting it.
            try LibraryAutoDeleteState.recoverLegacyClassificationAssociations(in: db)
            try LibraryAutoDeleteState.expireEmptySeriesRules(in: db)
            try LibraryAutoDeleteState.purgeUnenrolledOrphanLocalShows(in: db)
        }
        return migrator
    }

    /// A one-row-per-item external-content projection keeps joined search fields
    /// out of the item table. Future index writers can update an affected item
    /// in the same transaction; whole-index rebuild is available for recovery.
    static func rebuildSearchIndex(in db: Database) throws {
        try db.execute(sql: "INSERT INTO search_fts(search_fts) VALUES ('rebuild')")
    }
}
