// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import GRDB

public actor LibraryFolderStore {
    public enum Hint: String, CaseIterable, Sendable {
        case mixed, movies, tv, other

        public var title: String {
            switch self {
            case .mixed: "Mixed"
            case .movies: "Movies"
            case .tv: "TV Shows"
            case .other: "Other Videos"
            }
        }
    }

    public struct Folder: Identifiable, Sendable {
        public let id: Int64
        public let name: String
        public let path: String
        public let hint: Hint
        public let isAvailable: Bool
    }

    public enum FolderError: LocalizedError {
        case notFolder
        case volumePathConflict
        case scanInProgress

        public var errorDescription: String? {
            switch self {
            case .notFolder: "Choose a folder Vidp can read."
            case .scanInProgress: "A Library scan is already running."
            case .volumePathConflict:
                "A folder on a different drive already uses this path. Rename this drive in Finder, then try adding the folder again."
            }
        }
    }

    private let databaseURL: URL?
    private let volumeUUID: @Sendable (URL) throws -> String?
    private let diskOperations: LibraryDiskOperations
    private var database: LibraryDatabase?
    private var scanActive = false
    private var activeTrashReceipts: [UUID: LibraryTrashReceipt] = [:]
    // An in-memory optimization only. Restart always reconciles persisted
    // rules; no cached state is ever used to authorize a physical unlink.
    private var lastAutoDeletePollSnapshot: AutoDeletePollSnapshot?
    private var unscheduledAutoDeleteRetryAt: Date?
    // In-memory per-request budget. A completed rescan or a new app launch
    // starts a new cycle without changing the durable request or its deadline.
    private struct SuspendedRetryBudget {
        let attempts: Int
        let next: Date?
    }
    private var suspendedRetryBudgets: [String: SuspendedRetryBudget] = [:]

    // Only actual successful unlinks enter this in-memory retry queue. A
    // later scan retries the exact old identity; it must never purge a newer
    // occupant just because it uses the same filename.
    private var pendingPermanentPurges: [(file: LibraryDiskPreparedFile, removedAt: Double,
                                          automatic: LibraryAutoDeleteState.Eligibility?)] = []

    public init(databaseURL: URL? = nil) {
        self.init(databaseURL: databaseURL, volumeUUID: {
            try $0.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
        })
    }

    init(databaseURL: URL?, volumeUUID: @escaping @Sendable (URL) throws -> String?,
         diskOperations: LibraryDiskOperations = .native) {
        self.databaseURL = databaseURL
        self.volumeUUID = volumeUUID
        self.diskOperations = diskOperations
    }

    private func pool() throws -> DatabasePool {
        if let database { return database.pool }
        let url = try databaseURL ?? LibraryDatabase.defaultURL()
        try LibraryDatabase.requireNoPendingRecovery(at: url)
        let opened = try LibraryDatabase(url: url, migrator: LibrarySchema.migrator)
        database = opened
        return opened.pool
    }

    private struct Grant: Sendable {
        let data: Data
        let scoped: Bool

        init(data: Data, scoped: Bool) {
            self.data = data
            self.scoped = scoped
        }

        init(url: URL) throws {
            if let data = try? url.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                                                includingResourceValuesForKeys: nil, relativeTo: nil) {
                self.init(data: data, scoped: true)
            } else {
                self.init(data: try url.bookmarkData(options: [], includingResourceValuesForKeys: nil,
                                                     relativeTo: nil), scoped: false)
            }
        }

        func resolve() throws -> (URL, Bool) {
            #if DEBUG
            let allowsOrdinaryFallback = Bundle.main.bundleIdentifier == nil
            #else
            let allowsOrdinaryFallback = false
            #endif
            return try LibraryFolderStore.resolveBookmark(scoped: scoped, allowsOrdinaryFallback: allowsOrdinaryFallback) {
                options in
                var stale = false
                let url = try URL(resolvingBookmarkData: data, options: options, relativeTo: nil,
                                  bookmarkDataIsStale: &stale)
                return (url, stale)
            }
        }
    }

    // SwiftPM launches an unbundled debug executable whose identity can change
    // on rebuild. Recover the location from the existing grant in that case;
    // an ordinary bookmark supplies no additional access, and callers still
    // verify readability, registered path, and volume before using the folder.
    static func resolveBookmark(scoped: Bool, allowsOrdinaryFallback: Bool,
                                resolver: (URL.BookmarkResolutionOptions) throws -> (URL, Bool)) throws -> (URL, Bool) {
        let ordinary: URL.BookmarkResolutionOptions = [.withoutUI, .withoutMounting]
        guard scoped else { return try resolver(ordinary) }
        do {
            return try resolver(ordinary.union(.withSecurityScope))
        } catch {
            guard allowsOrdinaryFallback,
                  (error as NSError).domain == NSCocoaErrorDomain,
                  (error as NSError).code == CocoaError.fileReadCorruptFile.rawValue else { throw error }
            return try resolver(ordinary)
        }
    }

    public func folders() throws -> [Folder] {
        let pool = try pool()
        let stored = try pool.read { db in
            try Row.fetchAll(db, sql: """
                SELECT id, display_name, last_known_path, content_hint, bookmark, is_security_scoped, volume_uuid
                FROM library_folder WHERE enabled = 1 ORDER BY added_at, id
                """)
        }
        return try stored.map { row in
            let id: Int64 = row["id"]
            let path: String = row["last_known_path"]
            let name: String = row["display_name"]
            let hint = Hint(rawValue: row["content_hint"]) ?? .mixed
            let grant = Grant(data: row["bookmark"], scoped: row["is_security_scoped"])
            guard let (url, stale) = try? grant.resolve() else {
                return Folder(id: id, name: name, path: path, hint: hint, isAvailable: false)
            }
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            let storedVolume: String? = row["volume_uuid"]
            guard (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true,
                  let currentVolume = try? Self.ResolvedVolume(uuid: volumeUUID(url)),
                  storedVolume == nil || currentVolume.uuid == storedVolume else {
                return Folder(id: id, name: name, path: path, hint: hint, isAvailable: false)
            }

            let current = url.standardizedFileURL.resolvingSymlinksInPath().path
            if current != path {
                let collision = try pool.read { db in
                    try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM library_folder WHERE last_known_path = ? AND id != ?)",
                                      arguments: [current, id]) ?? false
                }
                if collision { return Folder(id: id, name: name, path: path, hint: hint, isAvailable: false) }
            }
            let currentName = url.lastPathComponent.isEmpty ? name : url.lastPathComponent
            if stale || current != path {
                let candidate = stale ? try? Grant(url: url) : nil
                let renewal = candidate.flatMap { grant.scoped && !$0.scoped ? nil : $0 }
                try pool.write { db in
                    try db.execute(sql: """
                        UPDATE library_folder SET last_known_path = ?, display_name = ?, volume_uuid = ?,
                            bookmark = ?, is_security_scoped = ? WHERE id = ?
                        """, arguments: [current, currentName, currentVolume.uuid,
                                          renewal?.data ?? grant.data, renewal?.scoped ?? grant.scoped, id])
                }
            }
            return Folder(id: id, name: currentName, path: current, hint: hint, isAvailable: true)
        }
    }

    private struct ResolvedVolume {
        let uuid: String?
    }

    public func add(_ selection: URL) throws {
        guard selection.isFileURL else { throw FolderError.notFolder }
        let accessing = selection.startAccessingSecurityScopedResource()
        defer { if accessing { selection.stopAccessingSecurityScopedResource() } }
        let url = selection.standardizedFileURL.resolvingSymlinksInPath()
        let values = try url.resourceValues(forKeys: [.isDirectoryKey])
        let selectedVolume = try volumeUUID(url)
        guard values.isDirectory == true, FileManager.default.isReadableFile(atPath: url.path) else {
            throw FolderError.notFolder
        }
        // Resolve previous grants first so re-adding a renamed folder does not duplicate it.
        _ = try folders()
        let grant = try Grant(url: selection)
        let name = url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent
        try pool().write { db in
            if let existing = try Row.fetchOne(db, sql: """
                SELECT id, volume_uuid FROM library_folder WHERE last_known_path = ? ORDER BY id LIMIT 1
                """, arguments: [url.path]) {
                let storedVolume: String? = existing["volume_uuid"]
                guard storedVolume == selectedVolume else { throw FolderError.volumePathConflict }
                let id: Int64 = existing["id"]
                try db.execute(sql: """
                    UPDATE library_folder SET bookmark = ?, is_security_scoped = ?, display_name = ?,
                        volume_uuid = ?, enabled = 1 WHERE id = ?
                    """, arguments: [grant.data, grant.scoped, name, selectedVolume, id])
            } else {
                try db.execute(sql: """
                    INSERT INTO library_folder (bookmark, is_security_scoped, last_known_path, display_name,
                        volume_uuid, added_at) VALUES (?, ?, ?, ?, ?, ?)
                    """, arguments: [grant.data, grant.scoped, url.path, name, selectedVolume,
                                    Date().timeIntervalSince1970])
            }
        }
    }

    public struct TrackMetadata: Sendable, Equatable {
        public let audio: [String]
        public let subtitles: [String]
        public let duration: Double?
        public let width: Int?
        public let height: Int?
        public let videoCodec: String?
        public let hdr: String?
        public init(audio: [String], subtitles: [String], duration: Double? = nil,
                    width: Int? = nil, height: Int? = nil, videoCodec: String? = nil, hdr: String? = nil) {
            self.audio = audio
            self.subtitles = subtitles
            self.duration = duration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
            self.width = width.flatMap { $0 > 0 ? $0 : nil }
            self.height = height.flatMap { $0 > 0 ? $0 : nil }
            self.videoCodec = videoCodec.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
            self.hdr = hdr.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        }
    }

    /// Playback summary of all eligible registered files belonging to a
    /// show; ordinary browse still omits missing files and never adds cards.
    public enum ShowPlaybackStatus: String, Sendable {
        case new, watched, mixed
    }

    /// Identity of one indexed file version, unchanged by playback or
    /// metadata updates and by temporary unavailability.
    public struct IndexedFileVersion: Hashable, Sendable {
        public let id: Int64
        public let folderID: Int64
        public let relativePath: String
        public let addedAt: Date
        public let size: Int64?
        public let modifiedAt: Double?
        public let fingerprint: Data?
        public let resourceID: Data?
    }

    public struct IndexedVideo: Identifiable, Sendable {
        public let id: Int64
        public let folderID: Int64
        public let relativePath: String
        public let title: String
        public let kind: String?
        /// Registered, non-excluded media identities sharing the exact item.
        /// Includes retained offline/missing versions, never filename guesses.
        public let linkedVersionCount: Int
        public let itemID: Int64?
        public let showTitle: String?
        public let showID: Int64?
        public let seasonNumber: Int?
        public let episodeNumber: Int?
        public let year: Int?
        public let showYear: Int?
        public var displayYear: Int? { kind == "episode" ? showYear ?? year : year }
        public let addedAt: Date
        public let finderAddedAt: Date?
        public var recentAddedAt: Date { finderAddedAt ?? addedAt }
        public let genres: [String]
        public let showGenres: [String]
        public var displayGenres: [String] { kind == "episode" && !showGenres.isEmpty ? showGenres : genres }
        public let mediaDuration: Double?
        public let fileSize: Int64?
        public let fileModifiedAt: Double?
        public let fileFingerprint: Data?
        public let fileResourceID: Data?
        public var fileVersion: IndexedFileVersion {
            .init(id: id, folderID: folderID, relativePath: relativePath, addedAt: addedAt,
                  size: fileSize, modifiedAt: fileModifiedAt, fingerprint: fileFingerprint, resourceID: fileResourceID)
        }
        public let trackMetadata: TrackMetadata?
        public let resumePosition: Double?
        public let playbackDuration: Double?
        public let lastPlayedAt: Date?
        public let isWatched: Bool
        public let showPlaybackStatus: ShowPlaybackStatus?
        public let isContinueWatchingDismissed: Bool
        public let needsReview: Bool
        public let isOnline: Bool
        public let isMissing: Bool
    }

    public enum DetailScope: Sendable {
        case video(Int64)
        case show(Int64)
    }

    /// Group actions require an explicit show target. Episode and hero
    /// actions instead identify the exact media file being displayed.
    public enum ItemActionTarget: Sendable, Equatable {
        case video(Int64)
        case show(Int64)
    }

    /// Persist an explicit local Other Videos classification, protecting it
    /// from automatic inference and any future provider matching.
    public struct ClassificationOverride: Identifiable, Sendable, Equatable {
        public let id: String
        public let title: String
        public let fileCount: Int
    }

    /// The complete eligible registered selection, captured before consent.
    /// A later write must match this exact manifest, not merely its count.
    public struct ClassificationPlan: Sendable {
        let target: ItemActionTarget
        let selection: [LibraryManualClassificationStore.Selection]
        public let title: String
        public var fileCount: Int { selection.count }
        public var unavailableCount: Int { selection.filter { $0.state != "present" }.count }
    }

    public struct ClassificationSelectionChanged: LocalizedError, Sendable {
        public init() {}
        public var errorDescription: String? { "The selected files changed. Reopen Not a Movie or Show to confirm the updated selection." }
    }

    public func prepareClassification(_ target: ItemActionTarget, expected: [IndexedVideo] = []) async throws -> ClassificationPlan? {
        try await pool().read { db in
            let plan = try LibraryManualClassificationStore.prepare(target, in: db)
            // Verify the visible card identities are still represented before
            // an alert is shown; additional known unavailable members can be
            // counted explicitly in the complete show manifest.
            if !expected.isEmpty {
                let byID = Dictionary(uniqueKeysWithValues: (plan?.selection ?? []).map { ($0.mediaID, $0) })
                guard expected.allSatisfy({ byID[$0.id]?.matches($0) == true }) else {
                    throw ClassificationSelectionChanged()
                }
            }
            return plan
        }
    }

    @discardableResult
    public func markNotMovieOrShow(_ plan: ClassificationPlan) async throws -> ClassificationOverride? {
        try await pool().write { try Self.applyOtherClassification(plan, in: $0) }
    }

    /// Immediate exact-file classification for noninteractive callers only.
    /// A grouped action must carry a previously prepared confirmation plan.
    @discardableResult
    public func markNotMovieOrShow(_ target: ItemActionTarget) async throws -> ClassificationOverride? {
        guard case .video = target else { throw ClassificationSelectionChanged() }
        return try await pool().write { db in
            guard let plan = try LibraryManualClassificationStore.prepare(target, in: db) else { return nil }
            return try Self.applyOtherClassification(plan, in: db)
        }
    }

    private static func applyOtherClassification(_ plan: ClassificationPlan, in db: Database) throws -> ClassificationOverride? {
        let result = try LibraryManualClassificationStore.markOther(plan, in: db)
        if let result {
            // The validated plan still contains the previous show memberships:
            // classification clears those relationships in the database.
            // A former episode may have been a retention prerequisite for
            // another pending file, even if it had no pending action itself.
            try invalidateAutoDeleteAfterStructuralLoss(ids: Set(plan.selection.map(\.mediaID)),
                showIDs: Set(plan.selection.compactMap(\.showID)), classificationSelection: plan.selection, classificationGroup: result.id, in: db)
        }
        return result
    }

    public func classificationOverrides() async throws -> [ClassificationOverride] {
        try await pool().read { try LibraryManualClassificationStore.overrides(in: $0) }
    }

    @discardableResult
    public func resetOtherClassification(_ id: String) async throws -> Int {
        try await pool().write { db in
            // Old builds could retain a pending request on an Other video.
            // Withdraw structurally ineligible requests while those rows
            // still have their override, before reset can regain eligibility.
            if try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM item i JOIN media_file m ON m.item_id = i.id
                    WHERE i.user_other_override = 1 AND i.user_other_override_group = ?)
                """, arguments: [id]) == true {
                try Self.invalidateAutoDeleteAfterIndexMutation(in: db)
            }
            let changed = try LibraryManualClassificationStore.resetOther(group: id, in: db)
            if changed > 0 {
                try Self.pruneAutoDeleteEpisodeReceipts(in: db)
                try Self.pruneRestoredClassificationBlocks(in: db)
                // Restoring an episode can introduce a duplicate or an
                // ambiguous range without changing its season start or any
                // deletion receipt. Recheck the resulting index before a
                // second mutation can make it eligible again.
                try Self.invalidateAutoDeleteAfterIndexMutation(in: db)
            }
            return changed
        }
    }

    /// Ordinary browse excludes missing and removed files. A known detail
    /// may retain its missing rows during scanner grace. The Library shell
    /// also requests complete show members in this same index snapshot for
    /// whole-show metadata and consent, never for additional browse cards.
    /// Global search returns exact registered media IDs, never raw FTS row IDs.
    /// The current browse projection independently decides which cards can render.
    public func searchMediaIDs(matching query: String) async throws -> Set<Int64> {
        try await pool().read { db in
            try LibrarySearchStore.mediaIDs(matching: query, in: db)
        }
    }

    public func indexedVideos(includingMissingFor scope: DetailScope? = nil,
                              includingMissingShowMembers: Bool = false,
                              retainingInfoVideoID: Int64? = nil) async throws -> [IndexedVideo] {
        let videoID: Int64?
        let showID: Int64?
        switch scope {
        case .video(let id): videoID = id; showID = nil
        case .show(let id): videoID = nil; showID = id
        case nil: videoID = nil; showID = nil
        }
        return try await pool().read { db in
            let rows = try Row.fetchAll(db, sql: """
                WITH linked_versions AS (
                    SELECT v.item_id, count(*) AS version_count
                    FROM media_file v JOIN library_folder vf ON vf.id = v.folder_id
                    WHERE v.item_id IS NOT NULL AND vf.enabled = 1 AND v.user_ignored = 0
                      AND v.state IN ('present', 'offline', 'missing')
                    GROUP BY v.item_id
                    HAVING count(*) > 1
                ), show_playback AS (
                    SELECT i.show_id, CASE
                        WHEN min(coalesce(p.watched, 0)) = 1 THEN 'watched'
                        WHEN max(coalesce(p.watched, 0)) = 0
                          AND max(CASE WHEN p.last_played_at IS NOT NULL OR coalesce(p.position, 0) != 0
                            OR coalesce(p.continue_watching_dismissed_at >= coalesce(p.last_played_at, 0), 0) THEN 1 ELSE 0 END) = 0
                          THEN 'new' ELSE 'mixed' END AS status
                    FROM media_file m JOIN library_folder f ON f.id = m.folder_id
                    JOIN item i ON i.id = m.item_id JOIN show s ON s.id = i.show_id
                    LEFT JOIN playback_state p ON p.media_file_id = m.id
                    WHERE \(LibraryManualClassificationStore.eligibleMembership) AND i.kind = 'episode'
                    GROUP BY i.show_id
                )
                SELECT m.id, m.item_id, m.folder_id, m.rel_path, m.added_at, m.finder_added_at, m.state, i.title, i.kind,
                       coalesce(lv.version_count, 1) AS linked_version_count,
                       i.year, i.genres, i.match_state, i.show_id, i.season_number, i.episode_number, s.title AS show_title,
                       s.year AS show_year, s.genres AS show_genres, m.duration AS media_duration,
                       m.size, m.mtime, m.fingerprint, m.file_resource_id, m.audio_langs, m.sub_langs, m.width, m.height, m.video_codec, m.hdr,
                       p.position, p.duration, p.last_played_at, p.watched, sp.status AS show_playback_status,
                       p.continue_watching_dismissed_at >= coalesce(p.last_played_at, 0) AS continue_watching_dismissed
                FROM media_file m JOIN library_folder f ON f.id = m.folder_id
                LEFT JOIN item i ON i.id = m.item_id LEFT JOIN show s ON s.id = i.show_id
                LEFT JOIN playback_state p ON p.media_file_id = m.id
                LEFT JOIN linked_versions lv ON lv.item_id = m.item_id
                LEFT JOIN show_playback sp ON sp.show_id = i.show_id
                WHERE \(LibraryManualClassificationStore.eligibleMembership)
                  AND (m.state IN ('present', 'offline') OR (m.state = 'missing'
                    AND (m.id = ? OR m.id = ? OR (i.kind = 'episode' AND (i.show_id = ? OR (? AND i.show_id IS NOT NULL))))))
                ORDER BY m.added_at DESC, m.id DESC
                """, arguments: [videoID, retainingInfoVideoID, showID, includingMissingShowMembers])
            return rows.map { row in
                let path: String = row["rel_path"]
                let genres: String? = row["genres"]
                return IndexedVideo(id: row["id"], folderID: row["folder_id"], relativePath: path,
                    title: (row["title"] as String?) ?? ((path as NSString).lastPathComponent as NSString).deletingPathExtension,
                    kind: row["kind"], linkedVersionCount: row["linked_version_count"], itemID: row["item_id"], showTitle: row["show_title"], showID: row["show_id"],
                    seasonNumber: row["season_number"], episodeNumber: row["episode_number"], year: row["year"], showYear: row["show_year"],
                    addedAt: Date(timeIntervalSince1970: row["added_at"]),
                    finderAddedAt: (row["finder_added_at"] as Double?).map(Date.init(timeIntervalSince1970:)),
                    genres: genres.flatMap { try? JSONDecoder().decode([String].self, from: Data($0.utf8)) } ?? [],
                    showGenres: (row["show_genres"] as String?).flatMap { try? JSONDecoder().decode([String].self, from: Data($0.utf8)) } ?? [],
                    mediaDuration: row["media_duration"], fileSize: row["size"], fileModifiedAt: row["mtime"],
                    fileFingerprint: row["fingerprint"], fileResourceID: row["file_resource_id"], trackMetadata: Self.decodeTracks(row),
                    resumePosition: row["position"], playbackDuration: row["duration"],
                    lastPlayedAt: (row["last_played_at"] as Double?).map(Date.init(timeIntervalSince1970:)),
                    isWatched: (row["watched"] as Bool?) ?? false,
                    showPlaybackStatus: (row["show_playback_status"] as String?).flatMap(ShowPlaybackStatus.init(rawValue:)),
                    isContinueWatchingDismissed: (row["continue_watching_dismissed"] as Bool?) ?? false,
                    needsReview: (row["match_state"] as String?) == "needs_review",
                    isOnline: (row["state"] as String) == "present",
                    isMissing: (row["state"] as String) == "missing")
            }
        }
    }

    private static func decodeTracks(_ row: Row) -> TrackMetadata? {
        guard let audio: String = row["audio_langs"], let subtitles: String = row["sub_langs"],
              let audioNames = try? JSONDecoder().decode([String].self, from: Data(audio.utf8)),
              let subtitleNames = try? JSONDecoder().decode([String].self, from: Data(subtitles.utf8)) else { return nil }
        return TrackMetadata(audio: audioNames, subtitles: subtitleNames, duration: row["media_duration"],
                             width: row["width"], height: row["height"], videoCodec: row["video_codec"], hdr: row["hdr"])
    }

    public func cachedTrackMetadata(for video: IndexedVideo) async throws -> TrackMetadata? {
        try await pool().read { db in
            guard let row = try Row.fetchOne(db, sql: """
                SELECT m.audio_langs, m.sub_langs, m.duration AS media_duration, m.width, m.height, m.video_codec, m.hdr FROM media_file m JOIN library_folder f ON f.id = m.folder_id
                LEFT JOIN item i ON i.id = m.item_id LEFT JOIN show s ON s.id = i.show_id
                WHERE m.id = ? AND m.folder_id = ? AND m.rel_path = ? AND m.size IS ? AND m.mtime IS ? AND m.fingerprint IS ? AND m.file_resource_id IS ? AND m.added_at = ? AND f.enabled = 1
                AND m.user_ignored = 0 AND coalesce(i.user_hidden, 0) = 0 AND coalesce(s.user_hidden, 0) = 0
                AND m.state IN ('present','offline')
                """, arguments: [video.id, video.folderID, video.relativePath, video.fileSize, video.fileModifiedAt, video.fileFingerprint, video.fileResourceID, video.addedAt.timeIntervalSince1970]) else { return nil }
            return Self.decodeTracks(row)
        }
    }

    /// A successful probe can only update the exact indexed file version it read.
    public func saveTrackMetadata(_ tracks: TrackMetadata, for video: IndexedVideo) async throws -> Bool {
        let audio = String(decoding: try JSONEncoder().encode(tracks.audio), as: UTF8.self)
        let subtitles = String(decoding: try JSONEncoder().encode(tracks.subtitles), as: UTF8.self)
        return try await pool().write { db in
            try db.execute(sql: """
                UPDATE media_file SET audio_langs = ?, sub_langs = ?, duration = coalesce(?, duration),
                    width = coalesce(?, width), height = coalesce(?, height), video_codec = coalesce(?, video_codec),
                    hdr = coalesce(?, hdr), probed_at = ?
                WHERE id = ? AND folder_id = ? AND rel_path = ? AND size IS ? AND mtime IS ? AND fingerprint IS ?
                  AND file_resource_id IS ? AND added_at = ? AND user_ignored = 0 AND state = 'present'
                  AND NOT EXISTS (SELECT 1 FROM item i LEFT JOIN show s ON s.id = i.show_id
                    WHERE i.id = media_file.item_id AND (i.user_hidden = 1 OR s.user_hidden = 1))
                  AND EXISTS(SELECT 1 FROM library_folder WHERE id = media_file.folder_id AND enabled = 1)
                """, arguments: [audio, subtitles, tracks.duration, tracks.width, tracks.height, tracks.videoCodec, tracks.hdr,
                                    Date().timeIntervalSince1970, video.id, video.folderID,
                                    video.relativePath, video.fileSize, video.fileModifiedAt, video.fileFingerprint,
                                    video.fileResourceID, video.addedAt.timeIntervalSince1970])
            return db.changesCount == 1
        }
    }

    /// Inspect one registered online file while its read-only bookmark remains active.
    public func inspectVideo<T: Sendable>(_ video: IndexedVideo,
                                         inspect: @escaping @Sendable (URL) -> T?) async throws -> T? {
        let saved = try await pool().read { db -> (Grant, String?, String)? in
            guard let row = try Row.fetchOne(db, sql: """
                SELECT f.bookmark, f.is_security_scoped, f.volume_uuid, m.rel_path
                FROM media_file m JOIN library_folder f ON f.id = m.folder_id
                LEFT JOIN item i ON i.id = m.item_id LEFT JOIN show s ON s.id = i.show_id
                WHERE m.id = ? AND m.folder_id = ? AND m.size IS ? AND m.mtime IS ? AND m.fingerprint IS ? AND m.file_resource_id IS ? AND m.added_at = ?
                  AND f.enabled = 1 AND m.user_ignored = 0 AND m.state = 'present'
                  AND coalesce(i.user_hidden, 0) = 0 AND coalesce(s.user_hidden, 0) = 0
                """, arguments: [video.id, video.folderID, video.fileSize, video.fileModifiedAt, video.fileFingerprint,
                                video.fileResourceID, video.addedAt.timeIntervalSince1970]),
                (row["rel_path"] as String) == video.relativePath else { return nil }
            return (Grant(data: row["bookmark"], scoped: row["is_security_scoped"]), row["volume_uuid"], row["rel_path"])
        }
        guard let (grant, volume, relative) = saved else { return nil }
        let identify = volumeUUID
        let task = Task.detached(priority: .utility) {
            let parts = relative.split(separator: "/", omittingEmptySubsequences: false)
            guard !Task.isCancelled, !parts.isEmpty,
                  parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return nil as T? }
            let (root, _) = try grant.resolve()
            let accessing = root.startAccessingSecurityScopedResource()
            defer { if accessing { root.stopAccessingSecurityScopedResource() } }
            if let volume, try identify(root) != volume { return nil }
            let base = root.resolvingSymlinksInPath().standardizedFileURL
            let file = base.appendingPathComponent(relative).resolvingSymlinksInPath().standardizedFileURL
            func matchesVersion() -> Bool {
                guard let values = try? URL(fileURLWithPath: file.path).resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey, .fileResourceIdentifierKey]),
                      values.isRegularFile == true else { return false }
                guard values.fileSize.map(Int64.init) == video.fileSize,
                      (values.contentModificationDate?.timeIntervalSince1970 ?? 0) == video.fileModifiedAt else { return false }
                if let resourceID = video.fileResourceID {
                    let observed: Data?
                    if let number = values.fileResourceIdentifier as? NSNumber { observed = Data(number.stringValue.utf8) }
                    else { observed = values.fileResourceIdentifier as? Data }
                    guard observed == resourceID else { return false }
                }
                if let fingerprint = video.fileFingerprint {
                    return LibraryScanWalk.playbackFingerprint(at: file.path) == fingerprint
                }
                return true
            }
            guard file.path.hasPrefix(base.path == "/" ? "/" : base.path + "/"), matchesVersion() else { return nil }
            guard let result = inspect(file), !Task.isCancelled, matchesVersion() else { return nil }
            return result
        }
        guard let result = try await withTaskCancellationHandler(operation: {
            try await task.value
        }, onCancel: { task.cancel() }) else { return nil }
        // A visibility change while an already-running read was completing
        // must not publish its old result after the item is ignored.
        let stillVisible = try await pool().read { db in
            try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM media_file m JOIN library_folder f ON f.id = m.folder_id
                LEFT JOIN item i ON i.id = m.item_id LEFT JOIN show s ON s.id = i.show_id
                WHERE m.id = ? AND m.folder_id = ? AND m.rel_path = ? AND m.size IS ? AND m.mtime IS ?
                  AND m.fingerprint IS ? AND m.file_resource_id IS ? AND m.added_at = ?
                  AND f.enabled = 1 AND m.user_ignored = 0 AND m.state = 'present'
                  AND coalesce(i.user_hidden, 0) = 0 AND coalesce(s.user_hidden, 0) = 0)
                """, arguments: [video.id, video.folderID, video.relativePath, video.fileSize, video.fileModifiedAt, video.fileFingerprint,
                                video.fileResourceID, video.addedAt.timeIntervalSince1970]) == true
        }
        return stillVisible ? result : nil
    }

    public enum ContinueWatchingAction: Sendable { case remove, markWatched }

    /// Remove only the shelf entry, or mark it watched and clear its resume point.
    /// Neither action changes the media file, track preferences or last-played date.
    // MARK: - Explicit disk removal (separate from reversible Library visibility)

    /// The selected exact file or whole show is frozen before confirmation. A
    /// missing/offline member (even one omitted from the normal browse grid)
    /// aborts the entire preflight, without silently narrowing the show scope.
    public func prepareDiskRemoval(_ target: ItemActionTarget, expected: [IndexedVideo],
                                   folderPaths: [Int64: String]) throws -> LibraryDiskRemovalPlan {
        guard !scanActive else { throw FolderError.scanInProgress }
        let manifest = try diskManifest(target)
        guard !manifest.isEmpty, manifest.allSatisfy({ $0.state == "present" }) else { throw LibraryDiskActionError.unavailable }
        guard Set(manifest.map(\.id)) == Set(expected.map(\.id)), manifest.count == expected.count else { throw LibraryDiskActionError.changed }
        for row in manifest {
            guard let video = expected.first(where: { $0.id == row.id }), video.isOnline, !video.isMissing,
                  row.folderID == video.folderID, row.relativePath == video.relativePath,
                  row.size == video.fileSize, row.mtime == video.fileModifiedAt, row.fingerprint == video.fileFingerprint,
                  folderPaths[row.folderID] == row.folderPath else { throw LibraryDiskActionError.changed }
        }
        return .init(target: target, manifest: manifest, files: try prepareDiskFiles(manifest))
    }

    /// After confirmation, revalidate the complete immutable membership and
    /// every physical file before the first mutation. A later runtime failure
    /// is reported per file; no claim of an atomic batch is made.
    public func removeDiskFiles(_ plan: LibraryDiskRemovalPlan,
                                action: LibraryDiskRemovalAction) throws -> LibraryDiskRemovalResult {
        try removeDiskFiles(plan, action: action, automatic: nil)
    }

    private func removeDiskFiles(_ plan: LibraryDiskRemovalPlan, action: LibraryDiskRemovalAction,
                                 automatic: LibraryAutoDeleteState.Eligibility?) throws -> LibraryDiskRemovalResult {
        guard !scanActive else { throw FolderError.scanInProgress }
        let current = try diskManifest(plan.target)
        guard current == plan.manifest, try prepareDiskFiles(current) == plan.files else { throw LibraryDiskActionError.changed }
        var succeeded = 0
        var receipts: [LibraryTrashReceipt] = []
        var failures: [String] = []
        var cleanupFailures: [String] = []
        var permanentPaths: [String] = []
        var needsRescan = false
        for file in plan.files {
            do {
                // Multiple registered roots may index the same physical path;
                // validate every selected record but mutate that path just once.
                guard let row = file.rows.first else { throw LibraryDiskActionError.unsafePath }
                let receipt: LibraryTrashReceipt? = try withDiskRoot(row) { root in
                    try LibraryDiskPath.coordinatedRemoval(file.url, action: action) { item in
                        let (url, parent) = try LibraryDiskPath.parentAndFile(base: root, relative: row.relativePath)
                        guard item.standardizedFileURL.path == file.url.path, url.path == file.url.path,
                              parent == file.parentIdentity,
                              try LibraryDiskPath.matchesIndex(url, row: row) == file.identity else {
                            throw LibraryDiskActionError.changed
                        }
                        switch action {
                        case .trash:
                            let returned = try diskOperations.trash(url)
                            // A successful Trash may lack a usable receipt on a
                            // particular volume. Never guess a path from its name.
                            guard (try? LibraryDiskPath.fileIdentity(url)) != file.identity else { throw LibraryDiskActionError.noResult }
                            guard let returned else { return nil }
                            guard returned.path != url.path else { throw LibraryDiskActionError.noResult }
                            let actual = try LibraryDiskPath.fileIdentity(returned)
                            guard actual == file.identity else {
                                // A conflicting writer may have replaced the
                                // path during the move. Put the unexpected file
                                // back only if its original slot is still free.
                                if try LibraryDiskPath.isAbsent(url) { try diskOperations.restore(returned, url) }
                                throw LibraryDiskActionError.changed
                            }
                            let exact = returned.standardizedFileURL.resolvingSymlinksInPath()
                            return .init(file: file, trashedURL: exact)
                        case .permanent:
                            try deleteExactDiskFile(url, identity: file.identity)
                            return nil
                        }
                    }
                }
                succeeded += 1
                if let receipt { receipts.append(receipt); activeTrashReceipts[receipt.id] = receipt }
                // Never misreport an already successful filesystem operation
                // because indexing failed afterward. Trash retains history;
                // explicit permanent removal purges only the exact file.
                if action == .permanent {
                    permanentPaths.append(file.url.path)
                    let removedAt = Date().timeIntervalSince1970
                    var purged = false
                    do { try purgePermanentDiskFile(file, removedAt: removedAt, automatic: automatic); purged = true }
                    catch {
                        // Retrying a transient SQLite failure is safe: version
                        // checks prevent purging any new path occupant.
                        do { try purgePermanentDiskFile(file, removedAt: removedAt, automatic: automatic); purged = true }
                        catch {
                            pendingPermanentPurges.append((file, removedAt, automatic))
                            cleanupFailures.append("\(file.url.lastPathComponent): file deleted, but Library history cleanup failed (\(error.localizedDescription)). Rescan while Vidp is open to retry; do not assume history was removed.")
                        }
                    }
                    if purged, automatic != nil {
                        do { try cleanupEmptyAutoDeleteFolder(file) }
                        catch { cleanupFailures.append("\(file.url.lastPathComponent): video deleted; empty-folder cleanup failed (\(error.localizedDescription)).") }
                    }
                } else {
                    if (try? updateDiskIndex(file, missing: true)) != true { needsRescan = true }
                    if receipt == nil {
                        do { _ = try purgeExpiredTrashRows() }
                        catch { cleanupFailures.append("\(file.url.lastPathComponent): moved to Trash, but history cleanup is pending.") }
                    }
                }
            } catch {
                failures.append("\(file.url.lastPathComponent): \(error.localizedDescription)")
            }
        }
        return .init(requestedCount: plan.fileCount, succeededCount: succeeded, trashReceipts: receipts,
                     failures: failures, cleanupFailures: cleanupFailures, permanentlyDeletedPaths: permanentPaths,
                     needsRescan: needsRescan)
    }

    /// Optional physical cleanup follows the durable exact-file purge. It
    /// resolves registered bookmarks read-only so a relocated root cannot be
    /// accidentally removed or rewrite the paths used by the history purge.
    private func cleanupEmptyAutoDeleteFolder(_ file: LibraryDiskPreparedFile) throws {
        guard let row = file.rows.first else { return }
        let parent = file.url.deletingLastPathComponent()
        guard parent.path != row.folderPath,
              (try? FileManager.default.contentsOfDirectory(atPath: parent.path).isEmpty) == true else { return }
        try withDiskRoot(row) { root in
            let registrations = try pool().read { db in
                try Row.fetchAll(db, sql: "SELECT last_known_path, bookmark, is_security_scoped, volume_uuid FROM library_folder")
            }
            var protectedPaths: [String] = []
            for registration in registrations {
                protectedPaths.append(registration["last_known_path"])
                let registeredVolume: String? = registration["volume_uuid"]
                // A known different volume cannot be this immediate folder.
                if let registeredVolume, let selectedVolume = row.volume, registeredVolume != selectedVolume { continue }
                let grant = Grant(data: registration["bookmark"], scoped: registration["is_security_scoped"])
                guard let (url, _) = try? grant.resolve() else { return }
                let accessing = url.startAccessingSecurityScopedResource()
                defer { if accessing { url.stopAccessingSecurityScopedResource() } }
                guard (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true,
                      let actual = try? Self.ResolvedVolume(uuid: volumeUUID(url)),
                      registeredVolume == nil || actual.uuid == registeredVolume else { return }
                protectedPaths.append(url.standardizedFileURL.resolvingSymlinksInPath().path)
            }
            try LibraryDiskPath.removeEmptyAutoDeleteParent(base: root, relative: row.relativePath,
                expectedParent: file.parentIdentity, registeredRoots: protectedPaths)
        }
    }

    /// Stage the directory entry by an exclusive same-directory rename before
    /// unlinking. This avoids deleting a different inode if another writer
    /// substitutes the original name between the final check and unlink.
    /// Unexpected entries are put back exclusively or explicitly reported;
    /// never recursively delete, overwrite, or fall back to another path.
    private func deleteExactDiskFile(_ source: URL, identity: LibraryDiskFileIdentity) throws {
        let staged = source.deletingLastPathComponent().appendingPathComponent(".vidp-delete-\(UUID().uuidString)")
        try diskOperations.restore(source, staged)
        do {
            guard try LibraryDiskPath.fileIdentity(staged) == identity else { throw LibraryDiskActionError.changed }
            try diskOperations.delete(staged)
            guard try LibraryDiskPath.isAbsent(staged) else { throw LibraryDiskActionError.noResult }
        } catch {
            // If unlink did not happen, safely restore the precise staged
            // entry. A newly occupied source slot is never overwritten.
            if (try? LibraryDiskPath.isAbsent(staged)) == false {
                guard (try? LibraryDiskPath.isAbsent(source)) == true else {
                    throw LibraryDiskActionError.recoveryRequired(staged.path)
                }
                do { try diskOperations.restore(staged, source) }
                catch { throw LibraryDiskActionError.recoveryRequired(staged.path) }
            }
            throw error
        }
    }

    /// Undo only successfully trashed exact-file receipts. A collision, moved
    /// or replaced Trash entry, unavailable grant or changed parent fails
    /// visibly; the outstanding receipt remains available to retry.
    public func restoreTrashedFiles(_ receipts: [LibraryTrashReceipt]) throws -> LibraryTrashRestoreResult {
        guard !scanActive else { throw FolderError.scanInProgress }
        var restored = 0
        var remaining: [LibraryTrashReceipt] = []
        var failures: [String] = []
        var needsRescan = false
        for receipt in receipts {
            let file = receipt.file
            do {
                guard activeTrashReceipts[receipt.id] != nil,
                      let original = file.rows.first else { throw LibraryDiskActionError.unavailableDestination }
                let row = try currentRestoreGrant(original)
                try withDiskRoot(row) { root in
                    try LibraryDiskPath.coordinatedRestore(receipt.trashedURL, file.url) { from, to in
                        let (url, parent) = try LibraryDiskPath.parentAndFile(base: root, relative: row.relativePath)
                        guard to.standardizedFileURL.path == file.url.path, url.path == file.url.path,
                              parent == file.parentIdentity,
                              from.standardizedFileURL.resolvingSymlinksInPath().path == receipt.trashedURL.path,
                              from.standardizedFileURL.path == receipt.trashedURL.path else { throw LibraryDiskActionError.unavailableDestination }
                        guard try LibraryDiskPath.isAbsent(url) else { throw LibraryDiskActionError.collision }
                        guard try LibraryDiskPath.fileIdentity(from) == file.identity else { throw LibraryDiskActionError.changed }
                        if let fingerprint = original.fingerprint {
                            guard LibraryScanWalk.playbackFingerprint(at: from.path) == fingerprint else { throw LibraryDiskActionError.changed }
                        }
                        // Persist the recovery intent before touching the filesystem.
                        // If the later index update fails or the app exits, expired
                        // Trash cleanup must not purge a successfully restored file.
                        try setTrashUndoPending(file, pending: true)
                        do {
                            try diskOperations.restore(from, url)
                        } catch {
                            // Only withdraw the intent when the restore provably
                            // did not happen. Otherwise let the scanner reconcile.
                            if (try? LibraryDiskPath.isAbsent(url)) == true,
                               (try? LibraryDiskPath.fileIdentity(from)) == file.identity {
                                try? setTrashUndoPending(file, pending: false)
                            }
                            throw error
                        }
                    }
                }
                restored += 1
                activeTrashReceipts.removeValue(forKey: receipt.id)
                if (try? updateDiskIndex(file, missing: false)) != true { needsRescan = true }
            } catch {
                remaining.append(receipt)
                failures.append("\(file.url.lastPathComponent): \(error.localizedDescription)")
            }
        }
        return .init(restoredCount: restored, remaining: remaining, failures: failures, needsRescan: needsRescan)
    }

    /// Expire only the application's Undo receipts and their indexed data.
    /// Never touch the actual file in Trash. A restart has no active receipts,
    /// so the next scan also clears any persisted, expired Trash markers.
    @discardableResult
    public func expireTrashUndo(_ receipts: [LibraryTrashReceipt]) throws -> [String] {
        for receipt in receipts {
            guard let active = activeTrashReceipts.removeValue(forKey: receipt.id),
                  let original = active.file.rows.first else { continue }
            // If the initial Trash index write failed, a recovery scan may
            // have marked the row missing without its Trash flag. Retry the
            // exact-file marker on expiry only while the file is still
            // verified in Trash and its original path is absent.
            try? withDiskRoot(currentRestoreGrant(original)) { root in
                let (url, parent) = try LibraryDiskPath.parentAndFile(base: root, relative: original.relativePath)
                guard url.path == active.file.url.path, parent == active.file.parentIdentity,
                      try LibraryDiskPath.isAbsent(url),
                      try LibraryDiskPath.fileIdentity(active.trashedURL) == active.file.identity else { return }
                _ = try updateDiskIndex(active.file, missing: true)
            }
        }
        return try purgeExpiredTrashRows()
    }

    private func purgeExpiredTrashRows() throws -> [String] {
        let active = Array(activeTrashReceipts.values)
        return try pool().write { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT m.id, m.item_id, m.fingerprint, m.rel_path,
                    CASE WHEN m.folder_id IS NULL THEN m.rel_path
                         ELSE (CASE WHEN f.last_known_path = '/' THEN '/' ELSE f.last_known_path || '/' END) || m.rel_path END AS path
                FROM media_file m LEFT JOIN library_folder f ON f.id = m.folder_id
                WHERE m.app_trashed = 1 AND m.app_undo_pending = 0
                """)
            let expired: [(id: Int64, path: String?, fingerprint: Data?, item: Int64?)] = rows.compactMap { row in
                let path: String? = row["path"], fingerprint: Data? = row["fingerprint"]
                let id: Int64 = row["id"]
                guard !active.contains(where: { receipt in
                    receipt.file.rows.contains { $0.id == id } ||
                    (receipt.file.url.path == path && receipt.file.rows.first?.fingerprint == fingerprint)
                }) else { return nil }
                return (id, path, fingerprint, row["item_id"])
            }
            try LibraryScanIndex.purgeMediaRows(expired, in: db)
            return Array(Set(expired.compactMap { $0.path }))
        }
    }

    // MARK: - Opt-in automatic permanent deletion

    public func autoDeleteConfiguration() throws -> LibraryAutoDeleteConfiguration {
        try pool().read { try LibraryAutoDeleteState.load($0).configuration }
    }

    public func setAutoDeleteMasterEnabled(_ enabled: Bool) throws {
        try pool().write { db in
            var state = try LibraryAutoDeleteState.load(db)
            state.setMasterEnabled(enabled)
            try state.save(db)
        }
    }

    public func setAutoDeleteDefaults(delayHours: Int, retainedEpisodes: Int, now: Date = Date()) throws {
        guard (1...720).contains(delayHours), (1...20).contains(retainedEpisodes) else { throw LibraryDiskActionError.changed }
        try pool().write { db in
            var state = try LibraryAutoDeleteState.load(db)
            let previousGap = state.configuration.retainedEpisodes
            state.setDefaults(delayHours: delayHours, retainedEpisodes: retainedEpisodes)
            // A stricter retention setting can revoke eligibility before a
            // deferred scan/physical refresh observes it. Atomically remove
            // those requests using the new gap, preserving eligible deadlines.
            if state.configuration.enabled, retainedEpisodes > previousGap {
                let seriesRules = state.rules.filter { $0.scope.isSeries }
                try Self.withdrawIneligibleAutoDeleteRequests(&state, affected: seriesRules, in: db)
            }
            try state.save(db)
        }
        _ = try? recomputeAutoDelete(now: now)
    }

    public func autoDeleteCandidate(path: String) throws -> LibraryAutoDeleteCandidate? {
        guard !scanActive else { return nil }
        let state = try pool().read { try LibraryAutoDeleteState.load($0) }
        return try autoDeleteCandidate(path: path, state: state)
    }

    private func autoDeleteCandidate(path: String, state: LibraryAutoDeleteState) throws -> LibraryAutoDeleteCandidate? {
        guard !scanActive, state.configuration.enabled else { return nil }
        let canonical = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
        let rows = try pool().read { db in
            try Row.fetchAll(db, sql: """
                SELECT m.id, i.kind, i.title, i.show_id, i.season_number, i.episode_number, i.episode_end,
                       s.title AS show_title, s.local_group_key, s.provider, s.provider_id
                FROM media_file m JOIN library_folder f ON f.id = m.folder_id
                JOIN item i ON i.id = m.item_id LEFT JOIN show s ON s.id = i.show_id
                WHERE (CASE WHEN f.last_known_path = '/' THEN '/' ELSE f.last_known_path || '/' END) || m.rel_path = ?
                  AND f.enabled = 1 AND m.state = 'present' AND m.user_ignored = 0
                  AND i.user_hidden = 0 AND coalesce(s.user_hidden, 0) = 0 AND i.kind IN ('movie','episode')
                """, arguments: [canonical])
        }
        // Overlapping registrations or unresolved grouped episodes cannot
        // establish a single exact eligible target; do not offer opt-in.
        guard rows.count == 1, let row = rows.first else { return nil }
        let id: Int64 = row["id"], title: String = row["title"]
        let kind: String = row["kind"]
        let scope: LibraryAutoDeleteScope
        let season: Int? = row["season_number"], episode: Int? = row["episode_number"]
        if kind == "episode" {
            let end: Int? = row["episode_end"]
            guard let showID: Int64 = row["show_id"], let showTitle: String = row["show_title"],
                  let season, season > 0, let episode, episode > 0, end == nil || end == episode,
                  (row["local_group_key"] as String?) != nil || (row["provider_id"] as String?) != nil else { return nil }
            scope = .init(movieID: nil, showID: showID, title: showTitle, localKey: row["local_group_key"], provider: row["provider"], providerID: row["provider_id"])
        } else { scope = .init(movieID: id, showID: nil, title: title, localKey: nil, provider: nil, providerID: nil) }
        let manifest = try diskManifest(.video(id))
        guard manifest.count == 1, let index = manifest.first, index.state == "present", index.fingerprint != nil,
              let file = try? prepareDiskFiles(manifest).first, file.url.path == canonical else { return nil }
        let proof = LibraryAutoDeleteProof(file, index)
        let rule = state.rules.first { $0.scope == scope && (scope.isSeries || $0.movieProof == proof) }
        return .init(scope: scope, proof: proof, season: season, episode: episode,
                     title: kind == "episode" ? "\(scope.title) · S\(season ?? 0) E\(episode ?? 0)" : title,
                     ruleID: rule?.id, configurationGeneration: state.configurationGeneration,
                     scopeGeneration: state.scopeGeneration(scope), delayHours: state.configuration.delayHours, retainedEpisodes: state.configuration.retainedEpisodes)
    }

    /// Detail hero must authorize the displayed indexed version, not merely
    /// whichever file currently occupies the same path.
    public func autoDeleteCandidate(for expected: IndexedVideo, folderPath: String) throws -> LibraryAutoDeleteCandidate? {
        guard expected.isOnline, !expected.isMissing, expected.fileFingerprint != nil,
              folderPath.hasPrefix("/"), !expected.relativePath.isEmpty,
              expected.relativePath.split(separator: "/", omittingEmptySubsequences: false)
                .allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return nil }
        let path = URL(fileURLWithPath: folderPath, isDirectory: true).appendingPathComponent(expected.relativePath).path
        guard let candidate = try autoDeleteCandidate(path: path),
              candidate.proof.mediaID == expected.id, candidate.proof.folderID == expected.folderID,
              candidate.proof.relativePath == expected.relativePath, candidate.proof.fingerprint == expected.fileFingerprint,
              candidate.proof.size == expected.fileSize, candidate.proof.mtime == expected.fileModifiedAt else { return nil }
        if expected.kind == "movie", candidate.scope.movieID == expected.id { return candidate }
        if expected.kind == "episode", let showID = expected.showID, candidate.scope.showID == showID,
           candidate.season == expected.seasonNumber, candidate.episode == expected.episodeNumber { return candidate }
        return nil
    }

    public func enableAutoDelete(_ candidate: LibraryAutoDeleteCandidate, now: Date = Date()) throws {
        guard !candidate.enabled, let current = try autoDeleteCandidate(path: candidate.proof.path),
              current == candidate else { throw LibraryDiskActionError.changed }
        try pool().write { db in
            var state = try LibraryAutoDeleteState.load(db)
            guard state.configuration.enabled, state.configurationGeneration == candidate.configurationGeneration,
                  state.scopeGeneration(candidate.scope) == candidate.scopeGeneration else { throw LibraryDiskActionError.changed }
            if let movieID = candidate.scope.movieID {
                // Explicit opt-in to the currently revalidated exact file may
                // replace stale rules for this indexed movie. Never migrate
                // the old request or deadline, nor silently replace another
                // distinct media ID on a same-title movie.
                let stale = state.rules.filter { $0.scope.movieID == movieID }
                guard stale.allSatisfy({ $0.movieProof != current.proof }) else { throw LibraryDiskActionError.changed }
                for rule in stale { state.disable(rule.id) }
            } else {
                guard !state.rules.contains(where: { $0.scope == candidate.scope }) else { throw LibraryDiskActionError.changed }
            }
            state.advanceScopeGeneration(candidate.scope)
            state.rules.append(.init(id: UUID().uuidString, scope: current.scope, movieProof: current.isSeries ? nil : current.proof,
                                     delayHours: state.configuration.delayHours, gap: state.configuration.retainedEpisodes))
            try state.save(db)
        }
        _ = try? recomputeAutoDelete(now: now)
    }

    public func disableAutoDelete(_ candidate: LibraryAutoDeleteCandidate) throws {
        guard candidate.enabled, let current = try autoDeleteCandidate(path: candidate.proof.path), current == candidate,
              let ruleID = candidate.ruleID else { throw LibraryDiskActionError.changed }
        try pool().write { db in
            var state = try LibraryAutoDeleteState.load(db)
            guard state.configuration.enabled, state.configurationGeneration == candidate.configurationGeneration,
                  state.scopeGeneration(candidate.scope) == candidate.scopeGeneration, state.rules.contains(where: { $0.id == ruleID && $0.scope == candidate.scope }) else { throw LibraryDiskActionError.changed }
            state.disable(ruleID)
            try state.save(db)
        }
    }

    public func autoDeleteEntries() throws -> [LibraryAutoDeleteEntry] {
        try pool().read { try LibraryAutoDeleteState.load($0).entries() }
    }

    private struct AutoDeleteIndexedState: Equatable {
        let id: Int64
        let path: String?
        let season: Int?
        let episode: Int?
        let end: Int?
        let watched: Bool
        let available: Bool
        let registeredVisible: Bool
        // Detect changed indexed eligibility without reading physical files.
        let folderID: Int64?
        let size: Int64?
        let mtime: Double?
        let fingerprint: Data?
        let resourceID: Data?
        let volume: String?
        let kind: String?
        let title: String?
        let showTitle: String?
        let localKey: String?
        let provider: String?
        let providerID: String?
    }

    private struct AutoDeletePollSnapshot: Equatable {
        let state: LibraryAutoDeleteState
        let rows: [[AutoDeleteIndexedState]]
        let releasableSuppression: Bool
    }

    private func autoDeletePollSnapshot() throws -> AutoDeletePollSnapshot {
        try pool().read { db in
            let state = try LibraryAutoDeleteState.load(db)
            guard state.configuration.enabled, !state.rules.isEmpty else {
                return .init(state: state, rows: [], releasableSuppression: false)
            }
            let rows = try state.rules.map { try Self.autoDeleteIndexedState($0.scope, in: db) }
            let released = try state.suppressions.contains { suppression in
                guard let row = try Row.fetchOne(db, sql: "SELECT watched, position_updated_at FROM playback_state WHERE media_file_id = ?",
                                                 arguments: [suppression.proof.mediaID]) else { return true }
                let watched: Bool = row["watched"], clock: Double? = row["position_updated_at"]
                return !watched || (clock.map { $0 > (suppression.positionClock ?? -.infinity) } ?? false)
            }
            return .init(state: state, rows: rows, releasableSuppression: released)
        }
    }

    /// Include registered missing, offline, hidden, ignored and duplicate
    /// episodes as blockers. Standalone history (even after direct playback)
    /// is not an indexed episode. Only the registered local sequence
    /// determines which prerequisites apply.
    private func autoDeleteIndexedState(_ scope: LibraryAutoDeleteScope) throws -> [AutoDeleteIndexedState] {
        try pool().read { db in try Self.autoDeleteIndexedState(scope, in: db) }
    }

    private static func autoDeleteIndexedState(_ scope: LibraryAutoDeleteScope, in db: Database) throws -> [AutoDeleteIndexedState] {
        let predicate = scope.isSeries ? "i.kind = 'episode' AND i.show_id = ? AND s.local_group_key IS ? AND s.provider IS ? AND s.provider_id IS ? AND m.folder_id IS NOT NULL" : "m.id = ?"
        guard let id = scope.showID ?? scope.movieID else { return [] }
        let arguments: StatementArguments = scope.isSeries ? [id, scope.localKey, scope.provider, scope.providerID] : [id]
        return try Row.fetchAll(db, sql: """
            SELECT m.id, m.rel_path, f.last_known_path, i.season_number, i.episode_number, i.episode_end,
                coalesce(p.watched, 0) AS watched,
                m.folder_id, m.size, m.mtime, m.fingerprint, m.file_resource_id, f.volume_uuid,
                i.kind, i.title, s.title AS show_title, s.local_group_key, s.provider, s.provider_id,
                (coalesce(f.enabled, 0) = 1 AND m.state = 'present' AND m.user_ignored = 0
                  AND i.user_hidden = 0 AND coalesce(s.user_hidden, 0) = 0 AND m.fingerprint IS NOT NULL) AS available,
                (coalesce(f.enabled, 0) = 1 AND m.state IN ('present','offline','missing') AND m.user_ignored = 0
                  AND i.user_hidden = 0 AND coalesce(s.user_hidden, 0) = 0) AS registered_visible
            FROM media_file m LEFT JOIN item i ON i.id = m.item_id LEFT JOIN show s ON s.id = i.show_id
            LEFT JOIN library_folder f ON f.id = m.folder_id LEFT JOIN playback_state p ON p.media_file_id = m.id
            WHERE \(predicate) ORDER BY m.id
            """, arguments: arguments).map { row in
                let root: String? = row["last_known_path"], relative: String = row["rel_path"]
                return AutoDeleteIndexedState(id: row["id"], path: root.map { ($0 == "/" ? "/" : $0 + "/") + relative },
                    season: row["season_number"], episode: row["episode_number"], end: row["episode_end"], watched: row["watched"],
                    available: row["available"], registeredVisible: row["registered_visible"],
                    folderID: row["folder_id"], size: row["size"], mtime: row["mtime"], fingerprint: row["fingerprint"],
                    resourceID: row["file_resource_id"], volume: row["volume_uuid"], kind: row["kind"], title: row["title"],
                    showTitle: row["show_title"], localKey: row["local_group_key"], provider: row["provider"], providerID: row["provider_id"])
            }
    }

    private func autoDeletePositionClock(_ id: Int64, in db: Database) throws -> Double? {
        try Double.fetchOne(db, sql: "SELECT position_updated_at FROM playback_state WHERE media_file_id = ?", arguments: [id])
    }

    private func autoDeleteEligible(_ rule: LibraryAutoDeleteState.Rule, state: LibraryAutoDeleteState, now: Date) throws -> [LibraryAutoDeleteState.Eligibility] {
        let rows = try autoDeleteIndexedState(rule.scope)
        func proof(_ row: AutoDeleteIndexedState) throws -> LibraryAutoDeleteState.Eligibility? {
            guard row.watched, row.available, let path = row.path,
                  let current = try autoDeleteCandidate(path: path, state: state), current.proof.mediaID == row.id,
                  current.scope == rule.scope, current.ruleID == rule.id,
                  rule.scope.isSeries || current.proof == rule.movieProof else { return nil }
            return .init(ruleID: rule.id, proof: current.proof, season: current.season, episode: current.episode,
                         title: current.title, eligibleAt: now)
        }
        if !rule.scope.isSeries {
            guard rows.count == 1, let row = rows.first, let entry = try proof(row) else { return [] }
            return [entry]
        }
        let completions = Dictionary(grouping: state.pending.filter { $0.eligibility.ruleID == rule.id && $0.eligibility.completionEnds != nil }, by: { $0.eligibility.proof.mediaID })
        let result = try Self.autoDeleteSeriesRun(rows, gap: rule.gap,
            priorCompletion: { entry in
                completions[entry.proof.mediaID]?.first { $0.eligibility.proof == entry.proof }?.eligibility.completionEnds
            }, entry: proof)
        return result.map { value, completion in
            var value = value
            value.completionEnds = completion
            return value
        }.sorted { ($0.season ?? 0, $0.episode ?? 0, $0.proof.mediaID) < ($1.season ?? 0, $1.episode ?? 0, $1.proof.mediaID) }
    }

    private struct AutoDeleteSlot: Hashable, Comparable {
        let season: Int
        let episode: Int
        static func < (lhs: Self, rhs: Self) -> Bool {
            (lhs.season, lhs.episode) < (rhs.season, rhs.episode)
        }
    }

    /// Each currently registered episode owns its own eligibility. A watched
    /// episode qualifies after its next `gap` local episodes are watched, or
    /// when the watched suffix reaches the last registered episode. Unrelated
    /// preceding episodes and historical, no-longer-indexed seasons are not
    /// prerequisites. Unavailable, ambiguous or unwatched next slots still
    /// block their own local chain; no unwatched file can be authorized.
    private static func autoDeleteSeriesRun<Entry>(_ rows: [AutoDeleteIndexedState], gap: Int,
                                                    priorCompletion: (Entry) -> [Int: Int]?,
                                                    entry: (AutoDeleteIndexedState) throws -> Entry?) rethrows -> [(Entry, [Int: Int]?)] {
        // Without usable numbering we cannot prove which file is last.
        guard rows.allSatisfy({ ($0.season ?? 0) > 0 && ($0.episode ?? 0) > 0 }) else { return [] }
        var slots: [AutoDeleteSlot: [AutoDeleteIndexedState]] = [:]
        for row in rows {
            let season = row.season!, first = row.episode!
            let last = row.end ?? first
            // Grouped/invalid ranges cannot prove a single episode version.
            // Treat their numbered slots as unavailable rather than skipping them.
            guard last >= first, last - first <= 1000 else { return [] }
            for number in first...last {
                slots[AutoDeleteSlot(season: season, episode: number), default: []].append(row)
            }
        }
        let order = slots.keys.sorted()
        let values: [Entry?] = try order.map { slot in
            guard let members = slots[slot], members.count == 1, let row = members.first,
                  row.end == nil || row.end == row.episode else { return nil }
            return try entry(row)
        }
        return order.indices.compactMap { index in
            guard let value = values[index] else { return nil }
            // A previously scheduled terminal suffix may remain authorized
            // when the next episode arrives. Recheck only the original suffix
            // from this episode forward; an earlier unrelated record is not
            // evidence for or against this exact request.
            if let prior = priorCompletion(value), let boundary = prior[order[index].season],
               boundary >= order[index].episode {
                let terminal = prior.map { AutoDeleteSlot(season: $0.key, episode: $0.value) }.max()!
                let originallyCovered = order.indices.dropFirst(index).prefix { order[$0] <= terminal }
                if originallyCovered.allSatisfy({ values[$0] != nil }) {
                    return (value, prior)
                }
            }
            let following = order.indices.dropFirst(index + 1)
            var watched = 0
            var completion: [Int: Int] = [order[index].season: order[index].episode]
            for next in following {
                guard values[next] != nil else {
                    return watched >= gap ? (value, nil) : nil
                }
                watched += 1
                completion[order[next].season] = order[next].episode
                if watched >= gap { return (value, nil) }
            }
            // A watched last local episode (or watched short terminal suffix)
            // needs no additional episode before scheduling.
            return (value, completion)
        }
    }

    /// Structurally eligible watched identities ignoring temporary physical
    /// unavailability. This can hold an existing request, never create one.
    private static func autoDeletePotential(_ rule: LibraryAutoDeleteState.Rule, state: LibraryAutoDeleteState,
                                            in db: Database) throws -> Set<Int64> {
        let rows = try autoDeleteIndexedState(rule.scope, in: db)
        guard rule.scope.isSeries else {
            return Set(rows.filter { $0.kind == "movie" && $0.watched && $0.registeredVisible }.map(\.id))
        }
        let completions = Dictionary(grouping: state.pending.filter { $0.eligibility.ruleID == rule.id && $0.eligibility.completionEnds != nil }, by: { $0.eligibility.proof.mediaID })
        return Set(autoDeleteSeriesRun(rows, gap: rule.gap,
                                       priorCompletion: { id in completions[id]?.first?.eligibility.completionEnds }) {
            $0.watched && $0.registeredVisible ? $0.id : nil
        }.map { $0.0 })
    }

    /// Once a deleted episode slot is indexed again, it is new material:
    /// the old receipt must not qualify a later manually removed replacement.
    /// Retire occupied receipts in the same transaction as scanning/reset
    /// or before purging any indexed rows.
    private static func pruneAutoDeleteEpisodeReceipts(_ state: inout LibraryAutoDeleteState, in db: Database) throws {
        let receipts = state.deletedEpisodes ?? [:]
        let rules = state.rules.filter { $0.scope.isSeries }
        var remaining: [String: Set<LibraryAutoDeleteState.DeletedEpisode>] = [:]
        for rule in rules {
            let rows = try autoDeleteIndexedState(rule.scope, in: db)
            guard let slots = receipts[rule.id], !slots.isEmpty else { continue }
            let occupied = Set(rows.compactMap { row -> LibraryAutoDeleteState.DeletedEpisode? in
                guard let season = row.season, let episode = row.episode else { return nil }
                return .init(season: season, episode: episode)
            })
            let ranges = rows.filter { $0.episode != nil && $0.end != nil && $0.end != $0.episode }
            let valid = slots.filter { slot in
                !occupied.contains(slot) && !ranges.contains { row in
                    row.season == slot.season && (row.episode ?? Int.max) <= slot.episode && (row.end ?? Int.min) >= slot.episode
                }
            }
            if !valid.isEmpty { remaining[rule.id] = valid }
        }
        state.deletedEpisodes = remaining.isEmpty ? nil : remaining
    }

    private static func pruneAutoDeleteEpisodeReceipts(in db: Database) throws {
        guard var state = try? LibraryAutoDeleteState.load(db) else { return }
        let previous = state
        try pruneAutoDeleteEpisodeReceipts(&state, in: db)
        if state.seasonStarts != previous.seasonStarts || state.seasonEnds != previous.seasonEnds || state.deletedEpisodes != previous.deletedEpisodes {
            // Discovering an earlier unwatched episode can revoke an already
            // pending deadline before the scheduler observes the scan. Do not
            // let a quick rewatch or subsequent removal retain that deadline.
            try withdrawIneligibleAutoDeleteRequests(&state,
                affected: state.rules.filter { $0.scope.isSeries }, in: db)
        }
        if state != previous { try state.save(db) }
    }

    /// Clear a classification blocker only when the same indexed episode
    /// returns to its original enrolled series and slot, whether immediately
    /// on reset or after a later scan. A different or missing file must not
    /// silently become a deletion receipt.
    static func pruneRestoredClassificationBlocks(in db: Database) throws {
        guard var state = try? LibraryAutoDeleteState.load(db),
              let blocks = state.classificationBlocks else { return }
        var remaining: [String: Set<LibraryAutoDeleteState.ClassificationBlock>] = [:]
        var affected: Set<String> = []
        for rule in state.rules where rule.scope.isSeries {
            guard let excluded = blocks[rule.id], !excluded.isEmpty else { continue }
            let rows = try autoDeleteIndexedState(rule.scope, in: db)
            let byID = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
            let unresolved = try excluded.filter { block in
                if let row = byID[block.mediaID], row.season == block.season, row.episode == block.episode { return false }
                // Keep exact historical association while a rule still
                // exists, so a subsequently verified move can recover it.
                // Displaced history is not physical survival for expiry.
                return try block.hasSurvivingEvidence(in: db, allowDisplacedHistory: true)
            }
            if unresolved.count != excluded.count { affected.insert(rule.id) }
            if !unresolved.isEmpty { remaining[rule.id] = unresolved }
        }
        let previous = state
        state.classificationBlocks = remaining.isEmpty ? nil : remaining
        if state != previous {
            state.eligibilityInvalidation = UUID()
            try state.save(db)
            try LibraryAutoDeleteState.expireEmptySeriesRules(in: db, affectedShowIDs: [], affectedRuleIDs: affected)
            try LibraryAutoDeleteState.purgeUnenrolledOrphanLocalShows(in: db)
        }
    }

    /// A canonical watched -> unwatched transition must withdraw authorization
    /// in the same database transaction. Deferred/coalesced reconciliation
    /// (including while scanning) may otherwise miss an entire loss of
    /// eligibility followed by rewatching. SQL-only; never validate files or
    /// create requests here, and leave unrelated eligible deadlines intact.
    static func invalidateAutoDeleteAfterUnwatch(_ ids: Set<Int64>, in db: Database) throws {
        guard !ids.isEmpty else { return }
        var state: LibraryAutoDeleteState
        do { state = try LibraryAutoDeleteState.load(db) }
        catch is DecodingError { return } // Undecodable state cannot authorize deletion.
        guard state.configuration.enabled, !state.rules.isEmpty else { return }
        let affected = try autoDeleteAffectedRules(state, ids: ids, in: db)
        guard !affected.isEmpty else { return }
        state.pending.removeAll { !$0.executing && ids.contains($0.eligibility.proof.mediaID) }
        try withdrawIneligibleAutoDeleteRequests(&state, affected: affected, in: db)
        state.suppressions.removeAll { ids.contains($0.proof.mediaID) }
        // Reject a physical reconciliation snapshot begun before this
        // transition even if there was not yet a request to withdraw.
        state.eligibilityInvalidation = UUID()
        try state.save(db)
    }

    private static func autoDeleteAffectedRules(_ state: LibraryAutoDeleteState, ids: Set<Int64>,
                                                showIDs: Set<Int64> = [], in db: Database) throws -> [LibraryAutoDeleteState.Rule] {
        var shows = try Set(ids.compactMap { id in
            try Int64.fetchOne(db, sql: """
                SELECT i.show_id FROM media_file m JOIN item i ON i.id = m.item_id
                WHERE m.id = ? AND i.kind = 'episode' AND i.show_id IS NOT NULL
                """, arguments: [id])
        })
        shows.formUnion(showIDs)
        let enrolled = try shows.reduce(into: Set<String>()) { result, id in
            try result.formUnion(state.enrolledSeriesRuleIDs(forShowID: id, in: db))
        }
        return state.rules.filter { rule in
            enrolled.contains(rule.id) || rule.scope.movieID.map(ids.contains) == true
        }
    }

    /// Visibility and classification are structural eligibility, not
    /// temporary physical absence. Invalidate in the same writer transaction
    /// as the change, retaining Cancel/replay suppressions and valid deadlines.
    private static func invalidateAutoDeleteAfterStructuralLoss(ids: Set<Int64> = [], showIDs: Set<Int64> = [],
                                                               classificationSelection: [LibraryManualClassificationStore.Selection] = [],
                                                               classificationGroup: String? = nil, in db: Database) throws {
        var state: LibraryAutoDeleteState
        do { state = try LibraryAutoDeleteState.load(db) }
        catch is DecodingError { return }
        guard state.configuration.enabled, !state.rules.isEmpty else { return }
        let affected = try autoDeleteAffectedRules(state, ids: ids, showIDs: showIDs, in: db)
        guard !affected.isEmpty else { return }
        if let group = classificationGroup {
            for selection in classificationSelection where selection.kind == "episode" {
                guard let showID = selection.showID else { continue }
                let enrolled = try state.enrolledSeriesRuleIDs(forShowID: showID, in: db)
                for ruleID in enrolled {
                    if state.classificationBlocks == nil { state.classificationBlocks = [:] }
                    state.classificationBlocks?[ruleID, default: []].insert(.init(mediaID: selection.mediaID,
                        season: selection.season, episode: selection.episode, overrideGroup: group,
                        addedAt: selection.addedAt, fingerprint: selection.fingerprint, resourceID: selection.resourceID))
                }
            }
        }
        try withdrawIneligibleAutoDeleteRequests(&state, affected: affected, in: db)
        state.eligibilityInvalidation = UUID()
        try state.save(db)
    }

    /// Recheck pending requests against an index mutation's complete
    /// resulting membership, independent of boundary or receipt changes.
    /// This is SQL-only and keeps continuously eligible deadlines intact.
    private static func invalidateAutoDeleteAfterIndexMutation(in db: Database) throws {
        var state: LibraryAutoDeleteState
        do { state = try LibraryAutoDeleteState.load(db) }
        catch is DecodingError { return }
        guard state.configuration.enabled, !state.pending.isEmpty else { return }
        // Membership may have moved between shows or changed from Other
        // to episode. Check only rules with pending requests; preserve
        // structurally eligible (including temporarily unavailable) files.
        let pendingRuleIDs = Set(state.pending.map { $0.eligibility.ruleID })
        let affected = state.rules.filter { pendingRuleIDs.contains($0.id) }
        let previous = state.pending
        try withdrawIneligibleAutoDeleteRequests(&state, affected: affected, in: db)
        guard state.pending != previous else { return }
        state.eligibilityInvalidation = UUID()
        try state.save(db)
    }

    /// Withdraw only nonexecuting requests that have lost structural
    /// eligibility. Call inside the same writer transaction as a watched
    /// or retention change; temporarily unavailable files may remain held.
    private static func withdrawIneligibleAutoDeleteRequests(_ state: inout LibraryAutoDeleteState,
                                                             affected: [LibraryAutoDeleteState.Rule], in db: Database) throws {
        let potential = try Dictionary(uniqueKeysWithValues: affected.map {
            ($0.id, try autoDeletePotential($0, state: state, in: db))
        })
        try state.pending.removeAll { request in
            guard !request.executing,
                  potential[request.eligibility.ruleID]?.contains(request.eligibility.proof.mediaID) == false else { return false }
            // A temporarily absent registered file still appears in the
            // structural potential check above. Only a truly detached row
            // needs the folder-unregistration exception. Explicit Ignore,
            // Hide, classification or loss of watched state is not temporary
            // unavailability and must withdraw even a paused authorization.
            guard request.pausedForUnregisteredFolder == true,
                  let row = try Row.fetchOne(db, sql: """
                      SELECT m.folder_id, m.user_ignored, i.kind,
                          coalesce(i.user_hidden,0) AS item_hidden,
                          coalesce(s.user_hidden,0) AS show_hidden,
                          coalesce(p.watched,0) AS watched
                      FROM media_file m LEFT JOIN item i ON i.id=m.item_id
                      LEFT JOIN show s ON s.id=i.show_id
                      LEFT JOIN playback_state p ON p.media_file_id=m.id
                      WHERE m.id=?
                      """, arguments: [request.eligibility.proof.mediaID]),
                  (row["folder_id"] as Int64?) == nil,
                  !(row["user_ignored"] as Bool), !(row["item_hidden"] as Bool),
                  !(row["show_hidden"] as Bool), (row["watched"] as Bool),
                  let rule = affected.first(where: { $0.id == request.eligibility.ruleID }),
                  (row["kind"] as String?) == (rule.scope.isSeries ? "episode" : "movie")
            else { return true }
            return false
        }
    }

    private func autoDeleteIndexMatches(_ proof: LibraryAutoDeleteProof) throws -> Bool {
        let rows = try diskManifest(.video(proof.mediaID))
        guard rows.count == 1, let row = rows.first else { return false }
        return row.folderID == proof.folderID && row.relativePath == proof.relativePath && row.folderPath == proof.folderPath
            && row.volume == proof.volume && row.size == proof.size && row.mtime == proof.mtime
            && row.fingerprint == proof.fingerprint && row.resourceID == proof.resourceID
    }

    /// An explicit visibility change may have withdrawn the pending timer,
    /// while the user's exact movie opt-in remains enabled. Re-registering
    /// the same folder changes only its database ID, not that authorization.
    /// Rebind the durable rule separately; never recreate an old deadline.
    /// A recorded folder unregistration permits the same verified file to
    /// return at its new pathname. Legacy rules without that marker may
    /// only change registration ID at the original exact path. Replacements
    /// and linked copies never acquire consent through recovery.
    private func rebindMovieRulesWithoutPendingRequests(_ state: inout LibraryAutoDeleteState,
                                                        onlyRules: Set<String>?) throws {
        let pendingRuleIDs = Set(state.pending.map { $0.eligibility.ruleID })
        for index in state.rules.indices {
            let rule = state.rules[index]
            guard !rule.scope.isSeries, !pendingRuleIDs.contains(rule.id),
                  onlyRules?.contains(rule.id) ?? true,
                  let old = rule.movieProof else { continue }
            let manifest = try diskManifest(.video(old.mediaID))
            let wasUnregistered = rule.needsFolderRebind == true
            guard manifest.count == 1, let row = manifest.first, row.state == "present",
                  wasUnregistered || (row.folderID != old.folderID && row.folderPath == old.folderPath && row.relativePath == old.relativePath),
                  row.volume == old.volume, row.size == old.size, row.mtime == old.mtime,
                  old.fingerprint != nil, row.fingerprint == old.fingerprint,
                  row.resourceID == old.resourceID else { continue }
            let path = URL(fileURLWithPath: row.folderPath, isDirectory: true).appendingPathComponent(row.relativePath).path
            guard let candidate = try autoDeleteCandidate(path: path, state: state),
                  !candidate.scope.isSeries, candidate.scope.movieID == rule.scope.movieID else { continue }
            let fresh = candidate.proof
            guard fresh.mediaID == old.mediaID,
                  wasUnregistered || (fresh.path == old.path && fresh.parentIdentity == old.parentIdentity),
                  fresh.identity == old.identity, fresh.fingerprint == old.fingerprint else { continue }
            state.rules[index] = .init(id: rule.id, scope: candidate.scope, movieProof: fresh,
                                      delayHours: rule.delayHours, gap: rule.gap)
        }
    }

    /// Rebind a suspended request only to the same exact physical version
    /// after a folder is registered again. The fresh proof still undergoes
    /// the normal watched, rule, eligibility and unlink validation below.
    private func rebindSuspendedRequests(_ state: inout LibraryAutoDeleteState, now: Date,
                                         onlyRules: Set<String>?) throws {
        var replaced: Set<String> = []
        for index in state.pending.indices where state.pending[index].pausedForUnregisteredFolder == true {
            let pending = state.pending[index], old = pending.eligibility.proof
            guard !pending.executing, onlyRules?.contains(pending.eligibility.ruleID) ?? true,
                  let ruleIndex = state.rules.firstIndex(where: { $0.id == pending.eligibility.ruleID }) else { continue }
            let manifest = try diskManifest(.video(old.mediaID))
            guard manifest.count == 1, let row = manifest.first, row.state == "present" else {
                // The old version may still be detached, but a different
                // registered, physically validated occupant at its old path
                // revokes that request rather than transferring its deadline.
                if let other = try autoDeleteCandidate(path: old.path, state: state),
                   other.proof.mediaID != old.mediaID,
                   other.proof.volume == old.volume {
                    replaced.insert(pending.id)
                }
                continue
            }
            // Initial reconciliation plus three five-minute recovery
            // attempts; no background physical retries after exhaustion.
            let attempts: Int
            if let budget = suspendedRetryBudgets[pending.id] {
                guard let next = budget.next, next <= now else { continue }
                attempts = budget.attempts + 1
            } else { attempts = 0 }
            suspendedRetryBudgets[pending.id] = .init(attempts: attempts,
                next: attempts < 3 ? now.addingTimeInterval(300) : nil)
            let path = URL(fileURLWithPath: row.folderPath, isDirectory: true).appendingPathComponent(row.relativePath).path
            guard let candidate = try autoDeleteCandidate(path: path, state: state) else { continue }
            let fresh = candidate.proof
            // Consent belongs to the exact physical file, not its directory.
            // A fresh proof from the currently registered, authorized path
            // validates the new parent before the strict unlink-time check.
            let same = fresh.mediaID == old.mediaID && old.fingerprint != nil && fresh.fingerprint == old.fingerprint
                && fresh.identity == old.identity && fresh.volume == old.volume
            let rule = state.rules[ruleIndex]
            guard same, rule.scope.isSeries == candidate.scope.isSeries,
                  (rule.scope.isSeries ? rule.scope == candidate.scope : rule.scope.movieID == candidate.scope.movieID) else {
                // It is now a different or reclassified registered file.
                // Withdraw the original request, never transfer its consent.
                replaced.insert(pending.id)
                continue
            }
            if !rule.scope.isSeries {
                state.rules[ruleIndex] = .init(id: rule.id, scope: candidate.scope, movieProof: fresh,
                                              delayHours: rule.delayHours, gap: rule.gap)
            }
            state.pending[index].eligibility = .init(ruleID: rule.id, proof: fresh,
                season: candidate.season, episode: candidate.episode, title: candidate.title,
                eligibleAt: pending.eligibility.eligibleAt, completionEnds: pending.eligibility.completionEnds)
            // Eligibility below must still prove the watched version and local
            // neighbor conditions; if it cannot, the request remains held.
        }
        state.pending.removeAll { replaced.contains($0.id) }
    }

    /// Reconcile canonical persisted watched flags, never an independently
    /// inferred viewing tracker. Capture eligibility time at this point, so
    /// neither imports, manual watched changes nor new opt-in backdate a due date.
    @discardableResult
    public func recomputeAutoDelete(now: Date = Date()) throws -> Bool {
        try recomputeAutoDelete(now: now, onlyRules: nil)
    }

    private func recomputeAutoDelete(now: Date, onlyRules: Set<String>?) throws -> Bool {
        guard !scanActive else { lastAutoDeletePollSnapshot = nil; return false }
        // Only a complete, successful pass may mark a snapshot as reconciled.
        lastAutoDeletePollSnapshot = nil
        if onlyRules == nil { unscheduledAutoDeleteRetryAt = nil }
        let input = try autoDeletePollSnapshot()
        var state = input.state
        guard state.configuration.enabled, !state.rules.isEmpty else { return false }
        let previous = state
        try rebindSuspendedRequests(&state, now: now, onlyRules: onlyRules)
        try rebindMovieRulesWithoutPendingRequests(&state, onlyRules: onlyRules)
        let evaluatedRules = state.rules.filter { onlyRules?.contains($0.id) ?? true }
        let eligible = try evaluatedRules.flatMap { try autoDeleteEligible($0, state: state, now: now) }
        // Only a fresh canonical watched/position write can release an exact
        // replay/Cancel suppression. Track preferences never advance this clock.
        state.suppressions = try pool().read { db in
            try state.suppressions.filter { suppression in
                guard let row = try Row.fetchOne(db, sql: "SELECT watched, position_updated_at FROM playback_state WHERE media_file_id = ?", arguments: [suppression.proof.mediaID]) else { return false }
                let watched: Bool = row["watched"], clock: Double? = row["position_updated_at"]
                guard watched else { return false }
                return !(clock.map { $0 > (suppression.positionClock ?? -.infinity) } ?? false)
            }
        }
        func matches(_ a: LibraryAutoDeleteState.Eligibility, _ b: LibraryAutoDeleteState.Eligibility) -> Bool {
            a.ruleID == b.ruleID && a.proof == b.proof
        }
        // Existing temporary failures remain visibly held with their original
        // deadline. Missing prerequisites cannot create new requests or allow
        // execution; unwatched/ambiguous/changed identity cancels the request.
        // Interrupted unlink markers are never silently retried.
        let potential = try pool().read { db in
            try Dictionary(uniqueKeysWithValues: evaluatedRules.map { ($0.id, try Self.autoDeletePotential($0, state: state, in: db)) })
        }
        var retained: [LibraryAutoDeleteState.Pending] = []
        for var request in state.pending {
            if request.executing || !(onlyRules?.contains(request.eligibility.ruleID) ?? true) { retained.append(request); continue }
            // A previous build may have left a second request after Cancel.
            // The durable suppression wins over any still-pending duplicate.
            if state.suppressions.contains(where: { $0.ruleID == request.eligibility.ruleID
                && $0.proof.matchesSuppressedVersion(request.eligibility.proof) }) { continue }
            if let current = eligible.first(where: { matches(request.eligibility, $0) }) {
                request.eligibility.completionEnds = current.completionEnds
                if request.pausedForUnregisteredFolder == true {
                    request.pausedForUnregisteredFolder = nil
                    suspendedRetryBudgets.removeValue(forKey: request.id)
                    request.detail = nil; request.blocked = false; request.retryAfter = nil
                }
                if request.detail == "Waiting for the original file or prerequisite episodes to return." {
                    request.detail = nil; request.blocked = false
                }
                retained.append(request)
            } else if request.pausedForUnregisteredFolder == true {
                // Never execute while detached or physically unavailable. A
                // registered but no-longer-watched/eligible version must not
                // restore an old deadline after a new viewing cycle.
                let indexed = try pool().read { db in
                    try Row.fetchOne(db, sql: "SELECT m.folder_id, m.state, coalesce(p.watched,0) AS watched FROM media_file m LEFT JOIN playback_state p ON p.media_file_id=m.id WHERE m.id=?", arguments: [request.eligibility.proof.mediaID])
                }
                if let indexed, (indexed["watched"] as Bool) {
                    let registered: Int64? = indexed["folder_id"]
                    if registered == nil || (indexed["state"] as String) != "present"
                        || potential[request.eligibility.ruleID]?.contains(request.eligibility.proof.mediaID) == true {
                        request.blocked = true
                        if registered != nil, (indexed["state"] as String) == "present" {
                            request.detail = suspendedRetryBudgets[request.id]?.next == nil
                                ? "Waiting for a rescan to verify the original file."
                                : "Waiting for the original file to become readable."
                        }
                        retained.append(request)
                    }
                }
            } else if eligible.contains(where: {
                $0.ruleID == request.eligibility.ruleID && $0.proof.matchesSuppressedVersion(request.eligibility.proof)
            }) {
                // Same physical version but different strict unlink proof:
                // preserve the original held request, never authorize a new
                // one merely because its directory or mount changed.
                request.detail = "File location or identity changed; cancel this request."
                request.blocked = true
                retained.append(request)
            } else if potential[request.eligibility.ruleID]?.contains(request.eligibility.proof.mediaID) == true,
                      try autoDeleteIndexMatches(request.eligibility.proof) {
                if !request.blocked {
                    request.detail = "Waiting for the original file or prerequisite episodes to return."
                    request.blocked = true; request.retryAfter = now.addingTimeInterval(300)
                } else if request.detail == "Waiting for the original file or prerequisite episodes to return.",
                          (request.retryAfter ?? .distantPast) <= now {
                    // Keep a temporarily unavailable hold on a bounded retry
                    // cadence, not a full physical pass every idle timer tick.
                    request.retryAfter = now.addingTimeInterval(300)
                }
                retained.append(request)
            }
        }
        // Defensive recovery for databases with legacy duplicate requests.
        // Keep their IDs cancelable, but hold every nonexecuting duplicate;
        // do not choose one of them as permission to unlink.
        for index in retained.indices where !retained[index].executing {
            let request = retained[index]
            if retained.contains(where: { $0.id != request.id
                && $0.eligibility.proof.matchesSuppressedVersion(request.eligibility.proof) }) {
                retained[index].blocked = true
                retained[index].detail = "Multiple requests for this file; cancel pending deletion."
            }
        }
        state.pending = retained
        let survivingPaused = Set(retained.filter { $0.pausedForUnregisteredFolder == true }.map(\.id))
        suspendedRetryBudgets = suspendedRetryBudgets.filter { survivingPaused.contains($0.key) }
        for entry in eligible {
            guard !state.pending.contains(where: { $0.eligibility.proof.matchesSuppressedVersion(entry.proof) }),
                  !state.suppressions.contains(where: { $0.ruleID == entry.ruleID && $0.proof.matchesSuppressedVersion(entry.proof) }),
                  let rule = state.rules.first(where: { $0.id == entry.ruleID }) else { continue }
            state.pending.append(.init(id: UUID().uuidString, eligibility: entry,
                due: now.addingTimeInterval(Double(rule.delayHours) * 3600)))
        }
        let changed = state != previous
        if changed {
            let saved = try pool().write { db in
                guard try LibraryAutoDeleteState.load(db) == previous else { return false }
                try state.save(db); return true
            }
            guard saved else { return false }
        }
        let final = try autoDeletePollSnapshot()
        // An independent playback/index writer may have committed mid-pass.
        // Leave such a snapshot dirty so the next poll cannot miss it.
        if final.state == state, final.rows == input.rows, !final.releasableSuppression {
            lastAutoDeletePollSnapshot = final
            // Structurally eligible but physically unavailable files lacking a
            // request still need a bounded recovery attempt (e.g. a remount
            // without a scan). Suppressed and already queued files do not.
            let unresolved = potential.contains { ruleID, ids in
                let accounted = Set(state.pending.filter { $0.eligibility.ruleID == ruleID }.map { $0.eligibility.proof.mediaID })
                    .union(state.suppressions.filter { $0.ruleID == ruleID }.map { $0.proof.mediaID })
                return !ids.isSubset(of: accounted)
            }
            if unresolved {
                let next = now.addingTimeInterval(300)
                unscheduledAutoDeleteRetryAt = min(unscheduledAutoDeleteRetryAt ?? next, next)
            }
        }
        return changed
    }

    public func cancelAutoDelete(_ id: String) throws {
        try pool().write { db in
            var state = try LibraryAutoDeleteState.load(db)
            if let request = state.pending.first(where: { $0.id == id }),
               let rule = state.rules.first(where: { $0.id == request.eligibility.ruleID }),
               !rule.scope.isSeries {
                // A movie has one exact-file rule. Canceling its pending
                // deletion also revokes that rule and all its future work,
                // in this same persisted write. Episode cancellation instead
                // retains the show's rule and suppresses only this request.
                state.disable(rule.id)
            } else {
                let clock = try state.pending.first(where: { $0.id == id }).map { try autoDeletePositionClock($0.eligibility.proof.mediaID, in: db) } ?? nil
                state.cancel(id, positionClock: clock, suppress: true)
            }
            try state.save(db)
        }
    }

    public func autoDeletePlaybackOpened(_ witness: LibraryAutoDeleteOpenWitness) throws -> Bool {
        guard witness == LibraryAutoDeleteOpenWitness.capture(path: witness.path) else { return false }
        return try pool().write { db in
            var state = try LibraryAutoDeleteState.load(db); let previous = state
            guard state.configuration.enabled else { return false }
            for request in state.pending.filter({ !$0.executing && $0.eligibility.proof.matchesCancellationWitness(witness) }) {
                let clock = try autoDeletePositionClock(request.eligibility.proof.mediaID, in: db)
                state.suppressRequest(request, positionClock: clock)
            }
            guard state != previous else { return false }
            try state.save(db); return true
        }
    }

    public struct AutoDeletePollResult: Sendable {
        public let changed: Bool
        public let hasDue: Bool
    }

    private static func hasDueAutoDelete(_ state: LibraryAutoDeleteState, now: Date) -> Bool {
        state.configuration.enabled && state.pending.contains {
            $0.pausedForUnregisteredFolder != true && !$0.blocked && !$0.executing && $0.due <= now && ($0.retryAfter ?? .distantPast) <= now
        }
    }

    /// The idle timer reads only indexed eligibility, never all media files.
    /// A due request is a signal to enter the idle disk gate, not permission
    /// to unlink: processAutoDeleteDue always performs the complete physical
    /// reconciliation and strict deletion-time validation after playback flush.
    public func pollAutoDelete(now: Date = Date()) throws -> AutoDeletePollResult {
        guard !scanActive else { return .init(changed: false, hasDue: false) }
        let input = try autoDeletePollSnapshot()
        guard input.state.configuration.enabled, !input.state.rules.isEmpty else {
            return .init(changed: false, hasDue: false)
        }
        if Self.hasDueAutoDelete(input.state, now: now) {
            return .init(changed: false, hasDue: true)
        }
        let heldRetry = input.state.pending.contains {
            !$0.executing && $0.blocked && $0.detail == "Waiting for the original file or prerequisite episodes to return."
                && ($0.retryAfter ?? .distantPast) <= now
        }
        let pausedRetryRules = Set(input.state.pending.compactMap { request -> String? in
            guard !request.executing, request.pausedForUnregisteredFolder == true,
                  let next = suspendedRetryBudgets[request.id]?.next, next <= now else { return nil }
            return request.eligibility.ruleID
        })
        let normalRefresh = input != lastAutoDeletePollSnapshot || heldRetry
            || (unscheduledAutoDeleteRetryAt.map { $0 <= now } ?? false)
        guard normalRefresh || !pausedRetryRules.isEmpty else {
            return .init(changed: false, hasDue: false)
        }
        // A retry alone only evaluates the affected rule and its local
        // prerequisites, not unrelated enrolled movies or shows.
        let changed = try recomputeAutoDelete(now: now, onlyRules: normalRefresh ? nil : pausedRetryRules)
        let due = try hasDueAutoDelete(now: now, reconcile: false)
        return .init(changed: changed, hasDue: due)
    }

    public func hasDueAutoDelete(now: Date = Date(), reconcile: Bool = true) throws -> Bool {
        guard !scanActive else { return false }
        if reconcile { return try pollAutoDelete(now: now).hasDue }
        return try pool().read { db in
            Self.hasDueAutoDelete(try LibraryAutoDeleteState.load(db), now: now)
        }
    }

    /// Only the idle app coordinator calls this entry point under its shared
    /// disk-action gate. The actor also serializes actual disk execution with
    /// cancel/disable and its active scanner. One pending action per wake.
    public func processAutoDeleteDue(now: Date = Date()) throws -> LibraryAutoDeleteRunResult {
        guard !scanActive else { return .init(changed: false, deletedPaths: [], warnings: []) }
        let reconciled = try recomputeAutoDelete(now: now)
        var state = try pool().read { try LibraryAutoDeleteState.load($0) }
        guard state.configuration.enabled, let index = state.pending.firstIndex(where: { $0.pausedForUnregisteredFolder != true && !$0.blocked && !$0.executing && $0.due <= now && ($0.retryAfter ?? .distantPast) <= now }) else {
            return .init(changed: reconciled, deletedPaths: [], warnings: [])
        }
        let request = state.pending[index], proof = request.eligibility.proof
        var expectedState = state
        // If the process crashes after the durable marker and before a final
        // receipt, never retry that uncertain unlink on another file or launch.
        func hold(_ detail: String, blocked: Bool) throws -> LibraryAutoDeleteRunResult {
            state.pending[index].detail = detail; state.pending[index].blocked = blocked
            state.pending[index].executing = false; state.pending[index].retryAfter = now.addingTimeInterval(300)
            let saved = try pool().write { db -> Bool in
                guard try LibraryAutoDeleteState.load(db) == expectedState else { return false }
                try state.save(db); return true
            }
            return .init(changed: saved, deletedPaths: [], warnings: [])
        }
        guard let rule = state.rules.first(where: { $0.id == request.eligibility.ruleID }),
              rule.scope.isSeries || rule.movieProof == proof else { return try hold("Rule or file identity changed; cancel this request.", blocked: true) }
        let manifest = try diskManifest(.video(proof.mediaID))
        guard let row = manifest.first, manifest.count == 1 else {
            return try hold("File is not currently available in Library; waiting for its exact identity.", blocked: false)
        }
        guard row.folderID == proof.folderID, row.relativePath == proof.relativePath, row.folderPath == proof.folderPath,
              row.volume == proof.volume, row.size == proof.size, row.mtime == proof.mtime,
              row.fingerprint == proof.fingerprint, row.resourceID == proof.resourceID else {
            return try hold("File identity or location changed; cancel this request.", blocked: true)
        }
        guard row.state == "present" else { return try hold("Waiting for the original file or volume to return.", blocked: false) }
        let files: [LibraryDiskPreparedFile]
        do { files = try prepareDiskFiles(manifest) }
        catch LibraryDiskActionError.changed { return try hold("File changed; cancel this request.", blocked: true) }
        catch LibraryDiskActionError.unsafePath { return try hold("File location is no longer safe; cancel this request.", blocked: true) }
        catch { return try hold("Cannot verify or remove the original file: \(error.localizedDescription)", blocked: false) }
        guard files.count == 1, let file = files.first, LibraryAutoDeleteProof(file, row) == proof else {
            return try hold("Physical file identity changed; cancel this request.", blocked: true)
        }
        // Reconfirm the enrolled logical scope and the exact file's current
        // classification before marking the one physical deletion in-flight.
        guard let current = try autoDeleteCandidate(path: proof.path), current.scope == rule.scope,
              current.proof == proof, current.ruleID == rule.id else { return try hold("Library identity changed; cancel this request.", blocked: true) }
        // Last canonical eligibility recheck after physical proof and before
        // committing the execution marker. The app's idle/flush gate excludes
        // fresh playback writes, and the store actor serializes Library edits.
        guard try autoDeleteEligible(rule, state: state, now: now).contains(where: { $0.proof == proof }) else {
            state.pending.remove(at: index)
            let saved = try pool().write { db -> Bool in
                guard try LibraryAutoDeleteState.load(db) == expectedState else { return false }
                try state.save(db); return true
            }
            return .init(changed: saved, deletedPaths: [], warnings: [])
        }
        let plan = LibraryDiskRemovalPlan(target: .video(proof.mediaID), manifest: manifest, files: files)
        state.pending[index].executing = true
        let stillWatched = try pool().write { db -> Bool in
            guard try LibraryAutoDeleteState.load(db) == expectedState,
                  try Bool.fetchOne(db, sql: "SELECT watched FROM playback_state WHERE media_file_id = ?", arguments: [proof.mediaID]) == true else { return false }
            try state.save(db); return true
        }
        guard stillWatched else { return .init(changed: reconciled, deletedPaths: [], warnings: []) }
        expectedState = state
        let result: LibraryDiskRemovalResult
        do { result = try removeDiskFiles(plan, action: .permanent, automatic: request.eligibility) }
        catch { return try hold("Deletion not performed: \(error.localizedDescription)", blocked: true) }
        if result.succeededCount == 1 {
            // The permanent purge itself may already have removed this rule
            // and related proofs. Re-read instead of resurrecting stale state.
            try pool().write { db in
                var latest = try LibraryAutoDeleteState.load(db)
                latest.cancel(request.id)
                if !rule.scope.isSeries { latest.disable(rule.id) }
                try latest.save(db)
            }
            return .init(changed: true, deletedPaths: result.permanentlyDeletedPaths,
                         warnings: result.cleanupFailures + result.failures)
        }
        return try hold(result.failures.joined(separator: " "), blocked: true)
    }

    private func diskManifest(_ target: ItemActionTarget) throws -> [LibraryDiskIndexEntry] {
        let predicate: String
        let id: Int64
        switch target {
        case .video(let videoID): predicate = "m.id = ?"; id = videoID
        case .show(let showID): predicate = "i.kind = 'episode' AND i.show_id = ?"; id = showID
        }
        return try pool().read { db in
            try Row.fetchAll(db, sql: """
                SELECT m.id, m.folder_id, m.rel_path, m.state, m.size, m.mtime, m.fingerprint, m.file_resource_id,
                       f.last_known_path, f.bookmark, f.is_security_scoped, f.volume_uuid
                FROM media_file m JOIN library_folder f ON f.id = m.folder_id
                LEFT JOIN item i ON i.id = m.item_id LEFT JOIN show s ON s.id = i.show_id
                WHERE \(predicate) AND f.enabled = 1 AND m.user_ignored = 0
                  AND coalesce(i.user_hidden, 0) = 0 AND coalesce(s.user_hidden, 0) = 0
                  AND m.state IN ('present', 'offline', 'missing')
                ORDER BY m.id
                """, arguments: [id]).map { row in
                    .init(id: row["id"], folderID: row["folder_id"], relativePath: row["rel_path"],
                          folderPath: row["last_known_path"], bookmark: row["bookmark"], scoped: row["is_security_scoped"],
                          volume: row["volume_uuid"], state: row["state"], size: row["size"], mtime: row["mtime"],
                          fingerprint: row["fingerprint"], resourceID: row["file_resource_id"])
                }
        }
    }

    private func withDiskRoot<T>(_ row: LibraryDiskIndexEntry, perform: (URL) throws -> T) throws -> T {
        let grant = Grant(data: row.bookmark, scoped: row.scoped)
        let (root, _) = try grant.resolve()
        let accessing = root.startAccessingSecurityScopedResource()
        defer { if accessing { root.stopAccessingSecurityScopedResource() } }
        let base = root.standardizedFileURL.resolvingSymlinksInPath()
        guard base.path == row.folderPath, FileManager.default.isReadableFile(atPath: base.path) else {
            throw LibraryDiskActionError.unavailable
        }
        if let volume = row.volume, try volumeUUID(root) != volume { throw LibraryDiskActionError.unavailable }
        return try perform(base)
    }

    private func prepareDiskFiles(_ manifest: [LibraryDiskIndexEntry]) throws -> [LibraryDiskPreparedFile] {
        var files: [LibraryDiskPreparedFile] = []
        for row in manifest {
            guard row.state == "present" else { throw LibraryDiskActionError.unavailable }
            let prepared = try withDiskRoot(row) { root in
                let (url, parent) = try LibraryDiskPath.parentAndFile(base: root, relative: row.relativePath)
                guard FileManager.default.isWritableFile(atPath: url.deletingLastPathComponent().path) else {
                    throw LibraryDiskActionError.unavailable
                }
                return LibraryDiskPreparedFile(rows: [row], url: url, identity: try LibraryDiskPath.matchesIndex(url, row: row), parentIdentity: parent)
            }
            if let index = files.firstIndex(where: { $0.url.path == prepared.url.path }) {
                let previous = files[index]
                guard previous.identity == prepared.identity, previous.parentIdentity == prepared.parentIdentity else { throw LibraryDiskActionError.changed }
                files[index] = .init(rows: previous.rows + [row], url: previous.url, identity: previous.identity, parentIdentity: previous.parentIdentity)
            } else { files.append(prepared) }
        }
        return files
    }

    private func currentRestoreGrant(_ original: LibraryDiskIndexEntry) throws -> LibraryDiskIndexEntry {
        try pool().read { db in
            guard let row = try Row.fetchOne(db, sql: """
                SELECT last_known_path, bookmark, is_security_scoped, volume_uuid FROM library_folder
                WHERE id = ? AND enabled = 1
                """, arguments: [original.folderID]), (row["last_known_path"] as String) == original.folderPath,
                (row["volume_uuid"] as String?) == original.volume else { throw LibraryDiskActionError.unavailableDestination }
            return .init(id: original.id, folderID: original.folderID, relativePath: original.relativePath,
                         folderPath: original.folderPath, bookmark: row["bookmark"], scoped: row["is_security_scoped"],
                         volume: original.volume, state: original.state, size: original.size, mtime: original.mtime,
                         fingerprint: original.fingerprint, resourceID: original.resourceID)
        }
    }

    /// The physical file has already been permanently unlinked. Remove only
    /// its proven database identities (including aliases of the same path),
    /// their cascaded playback/binding rows and *safe* orphan logical records.
    private func purgePermanentDiskFile(_ file: LibraryDiskPreparedFile, removedAt: Double,
                                        automatic: LibraryAutoDeleteState.Eligibility?) throws {
        guard let row = file.rows.first else { throw LibraryDiskActionError.unsafePath }
        try pool().write { db in
            // A later manual removal cannot resurrect an old receipt for a
            // replacement occupying the same logical slot.
            try Self.pruneAutoDeleteEpisodeReceipts(in: db)
            // A concurrently rescanned same pathname with a different resource
            // identity must never be purged. Overlapping roots and a verified
            // standalone duplicate of this exact path are the only extensions
            // beyond the selected IDs; independent linked copies stay intact.
            let matches = try Row.fetchAll(db, sql: """
                SELECT m.id, m.item_id FROM media_file m LEFT JOIN library_folder f ON f.id = m.folder_id
                WHERE m.added_at <= ? AND ((m.folder_id IS NOT NULL AND
                    (CASE WHEN f.last_known_path = '/' THEN '/' ELSE f.last_known_path || '/' END) || m.rel_path = ?
                    AND m.size IS ? AND m.mtime IS ? AND m.fingerprint IS ?
                    AND (m.file_resource_id IS ? OR m.file_resource_id IS NULL OR ? IS NULL))
                  OR (m.folder_id IS NULL AND m.rel_path = ? AND m.fingerprint = ?))
                """, arguments: [removedAt, file.url.path, row.size, row.mtime, row.fingerprint, row.resourceID, row.resourceID,
                                   file.url.path, row.fingerprint])
            let ids = matches.map { $0["id"] as Int64 }
            let itemIDs = Set(matches.compactMap { $0["item_id"] as Int64? })
            let revision = try LibraryPlaybackStore.nextObservationRevision(in: db)
            try db.execute(sql: """
                INSERT INTO permanent_removal_path_epoch(path_hash, revision) VALUES (?, ?)
                ON CONFLICT(path_hash) DO UPDATE SET revision = excluded.revision
                WHERE excluded.revision > permanent_removal_path_epoch.revision
                """, arguments: [LibraryPlaybackStore.permanentRemovalPathKey(file.url.path), revision])
            // Drop the old observed content fingerprint, not a newer one from
            // another session. A future scan/open can observe a new file here.
            if let fingerprint = row.fingerprint {
                try db.execute(sql: "DELETE FROM playback_path_identity WHERE path = ? AND fingerprint = ?", arguments: [file.url.path, fingerprint])
            }
            for id in ids {
                try db.execute(sql: """
                    INSERT OR IGNORE INTO permanent_removal_revoked_binding(token)
                    SELECT token FROM media_playback_binding WHERE media_file_id = ?
                    """, arguments: [id])
                // Foreign-key cascades remove playback state and active binding
                // rows; all media cache columns live on this same media_file.
                try db.execute(sql: "DELETE FROM media_file WHERE id = ?", arguments: [id])
            }
            var affectedShows: Set<Int64> = []
            for itemID in itemIDs {
                if let item = try Row.fetchOne(db, sql: "SELECT show_id, season_number FROM item WHERE id = ?", arguments: [itemID]) {
                    let showID: Int64? = item["show_id"]
                    let season: Int? = item["season_number"]
                    if let showID { affectedShows.insert(showID) }
                    try db.execute(sql: "DELETE FROM item WHERE id = ? AND NOT EXISTS(SELECT 1 FROM media_file WHERE item_id = ?)", arguments: [itemID, itemID])
                    if db.changesCount > 0, let showID {
                        if let season {
                            try db.execute(sql: """
                                DELETE FROM season WHERE show_id = ? AND number = ?
                                  AND EXISTS(SELECT 1 FROM show WHERE id = ? AND provider IS NULL AND local_group_key IS NOT NULL)
                                  AND NOT EXISTS(SELECT 1 FROM item WHERE show_id = ? AND season_number = ?)
                                """, arguments: [showID, season, showID, showID, season])
                        }
                    }
                }
            }
            var autoDelete = try? LibraryAutoDeleteState.load(db)
            if let automatic, ids.contains(automatic.proof.mediaID) {
                autoDelete?.recordDeletedEpisode(automatic)
            }
            var affectedRules: Set<String> = []
            if var autoDelete {
                let previous = try LibraryAutoDeleteState.load(db)
                affectedRules = autoDelete.forgetDeleted(mediaIDs: Set(ids), removedRuleIDs: [])
                // This context is supplied only by the scheduler after the
                // exact physical unlink succeeded. Persist the slot with
                // history purge, including a successful in-process retry.
                if let automatic, ids.contains(automatic.proof.mediaID) {
                    autoDelete.recordDeletedEpisode(automatic)
                    try Self.pruneAutoDeleteEpisodeReceipts(&autoDelete, in: db)
                } else {
                    try Self.withdrawIneligibleAutoDeleteRequests(&autoDelete,
                        affected: autoDelete.rules.filter { $0.scope.isSeries }, in: db)
                }
                if autoDelete != previous { try autoDelete.save(db) }
            }
            try LibraryAutoDeleteState.expireEmptySeriesRules(in: db, affectedShowIDs: affectedShows, affectedRuleIDs: affectedRules)
            let remainingRules = try? LibraryAutoDeleteState.load(db)
            for showID in affectedShows {
                if try remainingRules?.preservesOrphanShow(showID, in: db) == true { continue }
                try db.execute(sql: "DELETE FROM show WHERE id = ? AND NOT EXISTS(SELECT 1 FROM item WHERE show_id = ?)", arguments: [showID, showID])
            }
            if !ids.isEmpty { try LibrarySchema.rebuildSearchIndex(in: db) }
        }
    }

    private func retryPermanentPurges() throws {
        while let pending = pendingPermanentPurges.first {
            try purgePermanentDiskFile(pending.file, removedAt: pending.removedAt, automatic: pending.automatic)
            pendingPermanentPurges.removeFirst()
            if pending.automatic != nil { try? cleanupEmptyAutoDeleteFolder(pending.file) }
        }
    }

    private func setTrashUndoPending(_ file: LibraryDiskPreparedFile, pending: Bool) throws {
        guard let row = file.rows.first else { return }
        try pool().write { db in
            // Restrict the intent to the exact trashed indexed version,
            // including overlapping registrations of the same physical file.
            try db.execute(sql: """
                UPDATE media_file SET app_undo_pending = ?
                WHERE id IN (SELECT m.id FROM media_file m JOIN library_folder f ON f.id = m.folder_id
                    WHERE (CASE WHEN f.last_known_path = '/' THEN '/' ELSE f.last_known_path || '/' END) || m.rel_path = ?
                      AND m.size IS ? AND m.mtime IS ? AND m.fingerprint IS ? AND m.app_trashed = 1
                      AND (m.file_resource_id IS ? OR m.file_resource_id IS NULL OR ? IS NULL))
                """, arguments: [pending, file.url.path, row.size, row.mtime, row.fingerprint, row.resourceID, row.resourceID])
        }
    }

    private func updateDiskIndex(_ file: LibraryDiskPreparedFile, missing: Bool) throws -> Bool {
        guard let row = file.rows.first else { return false }
        return try pool().write { db in
            // One physical path can be registered under overlapping roots.
            // Change availability only for the exact matching indexed version.
            // Leave every playback/metadata/user-decision field untouched.
            try db.execute(sql: """
                UPDATE media_file SET state = ?, missing_since = CASE WHEN ? THEN coalesce(missing_since, ?) ELSE NULL END,
                    app_trashed = ?, app_undo_pending = 0
                WHERE id IN (SELECT m.id FROM media_file m JOIN library_folder f ON f.id = m.folder_id
                    WHERE (CASE WHEN f.last_known_path = '/' THEN '/' ELSE f.last_known_path || '/' END) || m.rel_path = ?
                      AND m.size IS ? AND m.mtime IS ? AND m.fingerprint IS ? AND f.enabled = 1
                      AND (m.state = ? OR (? AND m.state = 'missing')))
                """, arguments: [missing ? "missing" : "present", missing, Date().timeIntervalSince1970, missing,
                                   file.url.path, row.size, row.mtime, row.fingerprint, missing ? "present" : "missing", missing])
            return db.changesCount > 0
        }
    }

    public func updateContinueWatching(_ id: Int64, action: ContinueWatchingAction, now: Date = Date()) async throws {
        let timestamp = now.timeIntervalSince1970
        try await pool().write { db in
            switch action {
            case .remove:
                try db.execute(sql: """
                    UPDATE playback_state SET continue_watching_dismissed_at = max(coalesce(continue_watching_dismissed_at, ?), ?)
                    WHERE media_file_id = ?
                    """, arguments: [timestamp, timestamp, id])
            case .markWatched:
                try db.execute(sql: """
                    INSERT INTO playback_state (media_file_id, position, watched, updated_at, position_updated_at)
                    SELECT id, 0, 1, ?, ? FROM media_file WHERE id = ?
                    ON CONFLICT(media_file_id) DO UPDATE SET position = 0, watched = 1,
                        updated_at = excluded.updated_at, position_updated_at = excluded.position_updated_at
                    """, arguments: [timestamp, timestamp, id])
            }
        }
        if action == .markWatched { _ = try? recomputeAutoDelete(now: now) }
    }

    /// Complete whole-show playback confirmation, including registered
    /// unavailable files. Only this immutable selection may be applied.
    public struct ShowWatchedPlan: Sendable {
        let showID: Int64
        let members: [LibraryShowWatchedStore.Member]
        public let title: String
        public var fileCount: Int { members.count }
        public var unavailableCount: Int { members.filter { $0.identity.state != "present" }.count }
        public var seasonCount: Int { Set(members.compactMap(\.season)).count }
        public var nextWatched: Bool { !members.allSatisfy(\.watched) }
    }

    public struct ShowWatchedSelectionChanged: LocalizedError, Sendable {
        public init() {}
        public var errorDescription: String? { "The show's files or watched state changed. Reopen Mark All Episodes to confirm the updated selection." }
    }

    public func prepareShowWatched(_ showID: Int64, expected: [IndexedVideo], nextWatched: Bool) async throws -> ShowWatchedPlan {
        try await pool().read { db in
            guard let plan = try LibraryShowWatchedStore.prepare(showID, in: db),
                  plan.nextWatched == nextWatched else { throw ShowWatchedSelectionChanged() }
            let byID = Dictionary(uniqueKeysWithValues: plan.members.map { ($0.identity.mediaID, $0) })
            guard !expected.isEmpty, expected.allSatisfy({ video in
                guard let member = byID[video.id] else { return false }
                return member.identity.matches(video) && member.watched == video.isWatched
            }) else { throw ShowWatchedSelectionChanged() }
            return plan
        }
    }

    public func setShowWatched(_ plan: ShowWatchedPlan, now: Date = Date()) async throws {
        try await pool().write { db in
            guard let current = try LibraryShowWatchedStore.prepare(plan.showID, in: db),
                  current.members == plan.members, current.title == plan.title,
                  current.nextWatched == plan.nextWatched else { throw ShowWatchedSelectionChanged() }
            try Self.setWatched(Set(plan.members.map { $0.identity.mediaID }), watched: plan.nextWatched, now: now, in: db)
        }
        _ = try? recomputeAutoDelete(now: now)
    }

    /// Apply an exact-file selection atomically, retaining playback
    /// history and track preferences.
    public func setWatched(_ ids: [Int64], watched: Bool, now: Date = Date()) async throws {
        let unique = Set(ids)
        guard !unique.isEmpty else { return }
        try await pool().write { db in try Self.setWatched(unique, watched: watched, now: now, in: db) }
        _ = try? recomputeAutoDelete(now: now)
    }

    private static func setWatched(_ ids: Set<Int64>, watched: Bool, now: Date, in db: Database) throws {
        let timestamp = now.timeIntervalSince1970
        var unwatched = Set<Int64>()
        for id in ids {
            if !watched, try Bool.fetchOne(db, sql: "SELECT watched FROM playback_state WHERE media_file_id = ?", arguments: [id]) == true {
                unwatched.insert(id)
            }
            try db.execute(sql: """
                INSERT INTO playback_state (media_file_id, position, watched, updated_at, position_updated_at)
                SELECT id, 0, ?, ?, ? FROM media_file WHERE id = ?
                ON CONFLICT(media_file_id) DO UPDATE SET position = 0, watched = excluded.watched,
                    updated_at = excluded.updated_at, position_updated_at = excluded.position_updated_at
                """, arguments: [watched, timestamp, timestamp, id])
        }
        try invalidateAutoDeleteAfterUnwatch(unwatched, in: db)
    }

    /// Set or clear the explicit ignore decision for one registered media
    /// row, not the current occupant at a path. False means no change
    /// (unknown/unregistered ID, or already in this state).
    @discardableResult
    public func setUserIgnored(mediaID: Int64, ignored: Bool) throws -> Bool {
        try pool().write { db in
            if !ignored, try Bool.fetchOne(db, sql: """
                SELECT m.user_ignored FROM media_file m JOIN library_folder f ON f.id = m.folder_id
                WHERE m.id = ? AND f.enabled = 1
                """, arguments: [mediaID]) == true {
                try Self.invalidateAutoDeleteAfterStructuralLoss(ids: [mediaID], in: db)
            }
            let changed = try LibraryItemVisibilityStore.setIgnored(mediaID: mediaID, ignored: ignored, in: db)
            if changed && ignored {
                try Self.invalidateAutoDeleteAfterStructuralLoss(ids: [mediaID], in: db)
            }
            return changed
        }
    }

    /// Independent visibility decisions for exact files, logical items, and
    /// complete show groups. A restore affects only the selected marker.
    public struct VisibilityEntry: Identifiable, Sendable, Equatable {
        public enum ID: Hashable, Sendable {
            case file(Int64)
            case item(Int64)
            case show(Int64)
        }

        public enum Availability: String, Sendable, Equatable {
            case online, offline, missing, unregistered
        }

        public let id: ID
        public let title: String
        public let availability: Availability
        public let filename: String?
        public let type: String?
        public let folderName: String?

        public init(id: ID, title: String, availability: Availability, filename: String? = nil,
                    type: String? = nil, folderName: String? = nil) {
            self.id = id
            self.title = title
            self.availability = availability
            self.filename = filename
            self.type = type
            self.folderName = folderName
        }
    }

    /// Hide or restore the logical item behind a registered media ID, or a
    /// complete show group. Shared items are actual metadata relationships;
    /// similar filenames are never used as proof of a shared item.
    @discardableResult
    public func setLibraryHidden(_ target: ItemActionTarget, hidden: Bool) throws -> Bool {
        try pool().write { db in
            let marker: VisibilityEntry.ID?
            switch target {
            case .video(let mediaID):
                marker = try Int64.fetchOne(db, sql: """
                    SELECT m.item_id FROM media_file m JOIN library_folder f ON f.id = m.folder_id
                    WHERE m.id = ? AND f.enabled = 1
                    """, arguments: [mediaID]).map(VisibilityEntry.ID.item)
            case .show(let showID):
                marker = .show(showID)
            }
            if !hidden, let marker { try Self.invalidateAutoDeleteForHiddenMarker(marker, in: db) }
            let changed = try LibraryItemVisibilityStore.setHidden(target, hidden: hidden, in: db)
            if changed && hidden, let marker { try Self.invalidateAutoDeleteForHiddenMarker(marker, in: db) }
            return changed
        }
    }

    /// Lists independently restorable markers, including identities
    /// temporarily off disk or detached from their registered folders.
    public func libraryVisibilityEntries() throws -> [VisibilityEntry] {
        let availableFolders = Set(try folders().filter(\.isAvailable).map(\.id))
        return try pool().read { db in
            try LibraryItemVisibilityStore.entries(availableFolders: availableFolders, in: db)
        }
    }

    @discardableResult
    public func restoreLibraryVisibility(_ entry: VisibilityEntry.ID) throws -> Bool {
        try pool().write { db in
            try Self.invalidateAutoDeleteForHiddenMarker(entry, in: db)
            return try LibraryItemVisibilityStore.restore(entry, in: db)
        }
    }

    /// Inspect the still-hidden marker before restoring it. This also safely
    /// retires a stale request persisted by a build predating invalidation.
    private static func invalidateAutoDeleteForHiddenMarker(_ entry: VisibilityEntry.ID, in db: Database) throws {
        switch entry {
        case .file(let id):
            guard try Bool.fetchOne(db, sql: "SELECT user_ignored FROM media_file WHERE id = ?", arguments: [id]) == true else { return }
            try invalidateAutoDeleteAfterStructuralLoss(ids: [id], in: db)
        case .item(let id):
            guard try Bool.fetchOne(db, sql: "SELECT user_hidden FROM item WHERE id = ?", arguments: [id]) == true else { return }
            let ids = try Int64.fetchAll(db, sql: "SELECT id FROM media_file WHERE item_id = ?", arguments: [id])
            try invalidateAutoDeleteAfterStructuralLoss(ids: Set(ids), in: db)
        case .show(let id):
            guard try Bool.fetchOne(db, sql: "SELECT user_hidden FROM show WHERE id = ?", arguments: [id]) == true else { return }
            try invalidateAutoDeleteAfterStructuralLoss(showIDs: [id], in: db)
        }
    }

    public struct VideoInventory: Equatable, Sendable {
        public let count: Int
        public let totalBytes: Int64?

        public init(sizes: [Int64?]) {
            count = sizes.count
            var total: Int64 = 0
            for size in sizes {
                guard let size, size >= 0 else { totalBytes = nil; return }
                let sum = total.addingReportingOverflow(size)
                guard !sum.overflow else { totalBytes = nil; return }
                total = sum.partialValue
            }
            totalBytes = total
        }
    }

    /// Count the same visible, indexed files shown by the Folder destination.
    /// This is one inexpensive index read, not an additional filesystem walk.
    public func folderVideoInventories() async throws -> [Int64: VideoInventory] {
        try await pool().read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT m.folder_id, m.size FROM media_file m
                JOIN library_folder f ON f.id = m.folder_id
                LEFT JOIN item i ON i.id = m.item_id LEFT JOIN show s ON s.id = i.show_id
                WHERE \(LibraryManualClassificationStore.eligibleMembership)
                  AND m.state IN ('present', 'offline')
                """)
            return Dictionary(grouping: rows, by: { $0["folder_id"] as Int64 })
                .mapValues { VideoInventory(sizes: $0.map { $0["size"] as Int64? }) }
        }
    }

    public func videoCount(for id: Int64) async throws -> Int {
        let saved = try await pool().read { db -> (Grant, String?, [String: Data])? in
            guard let row = try Row.fetchOne(db, sql: """
                SELECT bookmark, is_security_scoped, volume_uuid FROM library_folder WHERE id = ? AND enabled = 1
                """, arguments: [id]) else { return nil }
            let hidden = try Row.fetchAll(db, sql: """
                SELECT m.rel_path, m.fingerprint FROM media_file m
                LEFT JOIN item i ON i.id = m.item_id LEFT JOIN show s ON s.id = i.show_id
                WHERE m.folder_id = ? AND m.fingerprint IS NOT NULL
                  AND (m.user_ignored = 1 OR i.user_hidden = 1 OR s.user_hidden = 1)
                """, arguments: [id])
            let fingerprints: [String: Data] = Dictionary(uniqueKeysWithValues: hidden.map {
                ($0["rel_path"], $0["fingerprint"])
            })
            return (Grant(data: row["bookmark"], scoped: row["is_security_scoped"]), row["volume_uuid"], fingerprints)
        }
        guard let (grant, expectedVolume, ignoredFingerprints) = saved else { return 0 }
        let (url, _) = try grant.resolve()
        let identify = volumeUUID
        let count = Task.detached(priority: .utility) {
            try Self.countVideos(at: url, expectedVolume: expectedVolume, ignoredFingerprints: ignoredFingerprints, identify: identify)
        }
        return try await withTaskCancellationHandler { try await count.value } onCancel: { count.cancel() }
    }

    private static func countVideos(at url: URL, expectedVolume: String?, ignoredFingerprints: [String: Data],
                                    identify: (URL) throws -> String?) throws -> Int {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        if let expectedVolume, try identify(url) != expectedVolume { throw FolderError.volumePathConflict }
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
        let extensions: Set<String> = ["mp4", "m4v", "mov", "mkv", "webm", "avi"]
        guard let entries = FileManager.default.enumerator(at: url, includingPropertiesForKeys: Array(keys),
                                                           options: [.skipsHiddenFiles, .skipsPackageDescendants]) else {
            throw FolderError.notFolder
        }
        // Match the scanner's original and realpath prefixes. URL's
        // standardizedFileURL can collapse /private/var to /var while the
        // enumerator returns the original real filesystem spelling.
        let original = url.path
        let canonical = url.withUnsafeFileSystemRepresentation { path -> String in
            guard let path, let resolved = realpath(path, nil) else { return original }
            defer { free(resolved) }
            return String(cString: resolved)
        }
        let roots = [original, canonical].map { $0.hasSuffix("/") ? $0 : $0 + "/" }
        var count = 0
        for case let file as URL in entries {
            try Task.checkCancellation()
            guard extensions.contains(file.pathExtension.lowercased()),
                  let info = try? file.resourceValues(forKeys: keys),
                  info.isRegularFile == true, info.isSymbolicLink != true else { continue }
            if !ignoredFingerprints.isEmpty,
               let prefix = roots.first(where: { file.path.hasPrefix($0) }),
               let ignored = ignoredFingerprints[String(file.path.dropFirst(prefix.count))] {
                // A new file at a previously ignored path is countable when
                // its own observed fingerprint proves it is a replacement.
                // An unreadable candidate cannot prove a different occupant.
                let observed = LibraryScanWalk.playbackFingerprint(at: file.path)
                if observed == nil || observed == ignored { continue }
            }
            count += 1
        }
        return count
    }

    public struct ScanReport: Sendable {
        public let indexedFiles: Int
        public let indexedBytes: Int64?
        public let unavailableFolders: Int
    }

    public func scan(_ folderID: Int64? = nil, control: LibraryScanControl = LibraryScanControl()) async throws -> ScanReport {
        guard !scanActive else { throw FolderError.scanInProgress }
        try retryPermanentPurges()
        _ = try purgeExpiredTrashRows()
        scanActive = true
        defer { scanActive = false }
        _ = try folders()
        let pool = try pool()
        let revision = try await pool.write { try LibraryPlaybackStore.nextObservationRevision(in: $0) }
        let inputs = try await pool.read { db -> [ScanInput] in
            let rows = try Row.fetchAll(db, sql: """
                SELECT id, last_known_path, volume_uuid, bookmark, is_security_scoped
                FROM library_folder WHERE enabled = 1 AND (? IS NULL OR id = ?) ORDER BY id
                """, arguments: [folderID, folderID])
            return rows.map {
                ScanInput(id: $0["id"], path: $0["last_known_path"], volume: $0["volume_uuid"],
                          grant: Grant(data: $0["bookmark"], scoped: $0["is_security_scoped"]))
            }
        }
        let walk = Task.detached(priority: .utility) {
            try inputs.map { input -> LibraryScanIndex.Input in
                try control.checkpoint()
                let result: LibraryScanWalk.Result
                if let (url, _) = try? input.grant.resolve() {
                    let root = LibraryScanRoot(id: input.id, url: url.standardizedFileURL.resolvingSymlinksInPath(),
                                               volume: input.volume)
                    if root.url.path == input.path {
                        result = try LibraryScanWalk.walk(root, control: control)
                    } else {
                        result = LibraryScanWalk.Result(root: root, reachable: false, complete: false, files: [])
                    }
                } else {
                    let root = LibraryScanRoot(id: input.id, url: URL(fileURLWithPath: input.path), volume: input.volume)
                    result = LibraryScanWalk.Result(root: root, reachable: false, complete: false, files: [])
                }
                return LibraryScanIndex.Input(result: result, registeredPath: input.path, bookmark: input.grant.data)
            }
        }
        let discoveries = try await withTaskCancellationHandler { try await walk.value } onCancel: { walk.cancel() }
        try Task.checkCancellation()
        let activeTrash = Array(activeTrashReceipts.values)
        let report = try await pool.write { db in
            try Self.pruneAutoDeleteEpisodeReceipts(in: db)
            // An active receipt is authoritative even if the initial Trash
            // index write failed. Protect exact path aliases as well as
            // selected row IDs, before confirmed-absence cleanup.
            var protectedTrashIDs = Set(activeTrash.flatMap { $0.file.rows.map(\.id) })
            for receipt in activeTrash {
                guard let row = receipt.file.rows.first else { continue }
                let aliases = try Int64.fetchAll(db, sql: """
                    SELECT m.id FROM media_file m LEFT JOIN library_folder f ON f.id = m.folder_id
                    WHERE (CASE WHEN m.folder_id IS NULL THEN m.rel_path
                      ELSE (CASE WHEN f.last_known_path = '/' THEN '/' ELSE f.last_known_path || '/' END) || m.rel_path END) = ?
                      AND m.fingerprint IS ?
                    """, arguments: [receipt.file.url.path, row.fingerprint])
                protectedTrashIDs.formUnion(aliases)
            }
            let report = try LibraryScanIndex.apply(discoveries, observationRevision: revision,
                                                    protectedTrashIDs: protectedTrashIDs, in: db)
            try Self.pruneAutoDeleteEpisodeReceipts(in: db)
            try Self.pruneRestoredClassificationBlocks(in: db)
            // A newly indexed duplicate or range can revoke authorization
            // even if the earliest episode and all receipts are unchanged.
            try Self.invalidateAutoDeleteAfterIndexMutation(in: db)
            return report
        }
        suspendedRetryBudgets.removeAll()
        lastAutoDeletePollSnapshot = nil
        return ScanReport(indexedFiles: report.indexed, indexedBytes: report.indexedBytes, unavailableFolders: report.unreachable)
    }

    private struct ScanInput: Sendable {
        let id: Int64
        let path: String
        let volume: String?
        let grant: Grant
    }

    public func setHint(_ hint: Hint, for id: Int64) throws {
        try pool().write { db in
            try db.execute(sql: "UPDATE library_folder SET content_hint = ? WHERE id = ?",
                           arguments: [hint.rawValue, id])
        }
    }

    public func remove(_ id: Int64) throws {
        _ = try folders() // Persist any rename before converting relative history paths.
        try pool().write { db in
            guard let root = try String.fetchOne(db, sql: "SELECT last_known_path FROM library_folder WHERE id = ?",
                                                arguments: [id]) else { return }
            let detachedVolume = try String.fetchOne(db, sql: "SELECT volume_uuid FROM library_folder WHERE id=?", arguments: [id])
            try Self.pruneAutoDeleteEpisodeReceipts(in: db)
            var enrolledMovieIDs: Set<Int64> = []
            var enrolledShowIDs: Set<Int64> = []
            var enrolledClassifiedIDs: Set<Int64> = []
            if var state = try? LibraryAutoDeleteState.load(db) {
                enrolledMovieIDs = Set(state.rules.compactMap { $0.movieProof?.mediaID })
                for block in (state.classificationBlocks ?? [:]).values.flatMap({ $0 }) where try block.hasSurvivingEvidence(in: db, allowDisplacedHistory: true) {
                    enrolledClassifiedIDs.insert(block.mediaID)
                }
                let localShows = try Int64.fetchAll(db, sql: """
                    SELECT DISTINCT i.show_id FROM item i JOIN media_file m ON m.item_id = i.id
                    WHERE m.folder_id = ? AND i.show_id IS NOT NULL
                    """, arguments: [id])
                for showID in localShows where try !state.enrolledSeriesRuleIDs(forShowID: showID, in: db).isEmpty {
                    enrolledShowIDs.insert(showID)
                }
                let previous = state
                let registeredMovieIDs = Set(try Int64.fetchAll(db, sql: "SELECT id FROM media_file WHERE folder_id=?", arguments: [id]))
                for index in state.rules.indices {
                    if let movie = state.rules[index].movieProof, registeredMovieIDs.contains(movie.mediaID) {
                        state.rules[index].needsFolderRebind = true
                    }
                }
                for index in state.pending.indices where !state.pending[index].executing && state.pending[index].eligibility.proof.folderID == id {
                    state.pending[index].pausedForUnregisteredFolder = true
                    state.pending[index].blocked = true
                    state.pending[index].detail = "Folder removed from Library; waiting for the same file to be registered again."
                    state.pending[index].retryAfter = nil
                }
                if state != previous { state.eligibilityInvalidation = UUID(); try state.save(db) }
            }
            let files = try Row.fetchAll(db, sql: """
                SELECT m.id, m.rel_path, m.fingerprint, m.item_id, i.show_id, p.media_file_id AS history_id,
                    m.user_visibility_updated_at IS NOT NULL AS has_visibility_decision,
                    (i.user_visibility_updated_at IS NOT NULL OR s.user_visibility_updated_at IS NOT NULL) AS has_item_visibility_decision,
                    EXISTS(SELECT 1 FROM media_playback_binding b WHERE b.media_file_id = m.id) AS has_binding
                FROM media_file m LEFT JOIN playback_state p ON p.media_file_id = m.id
                LEFT JOIN item i ON i.id = m.item_id LEFT JOIN show s ON s.id = i.show_id
                WHERE m.folder_id = ?
                """, arguments: [id])
            let shows = try Int64.fetchAll(db, sql: """
                SELECT DISTINCT i.show_id FROM item i JOIN media_file m ON m.item_id = i.id
                WHERE m.folder_id = ? AND i.show_id IS NOT NULL
                """, arguments: [id])
            let affected = try Int64.fetchAll(db, sql: """
                SELECT DISTINCT item_id FROM media_file WHERE folder_id = ? AND item_id IS NOT NULL
                """, arguments: [id])
            for file in files {
                let fileID: Int64 = file["id"]
                let historyID: Int64? = file["history_id"]
                let itemID: Int64? = file["item_id"]
                let showID: Int64? = file["show_id"]
                let hasSeriesRule = showID.map { enrolledShowIDs.contains($0) } == true
                let hasBinding: Bool = file["has_binding"]
                let hasVisibilityDecision: Bool = file["has_visibility_decision"]
                let hasItemVisibilityDecision: Bool = file["has_item_visibility_decision"]
                guard historyID != nil || hasBinding || itemID != nil || hasVisibilityDecision || hasItemVisibilityDecision || enrolledMovieIDs.contains(fileID) else {
                    try db.execute(sql: "DELETE FROM media_file WHERE id = ?", arguments: [fileID])
                    continue
                }
                let relative: String = file["rel_path"]
                let absolute = URL(fileURLWithPath: root, isDirectory: true)
                    .appendingPathComponent(relative).standardizedFileURL.path
                let fingerprint: Data? = file["fingerprint"]
                if let fingerprint, let survivor = try Self.overlapSurvivor(
                    at: absolute, fingerprint: fingerprint, excluding: id, in: db
                ) {
                    // This is still an indexed movie in another registered
                    // folder. Keep both its playback and any live session on
                    // the indexed row so subsequent renames can track them.
                    try LibraryScanIndex.absorbSamePathAlias(from: fileID, into: survivor, in: db)
                    try db.execute(sql: "DELETE FROM media_file WHERE id = ?", arguments: [fileID])
                    continue
                }
                guard historyID != nil || hasBinding || hasVisibilityDecision || hasItemVisibilityDecision || enrolledMovieIDs.contains(fileID) || hasSeriesRule || enrolledClassifiedIDs.contains(fileID) else {
                    try db.execute(sql: "DELETE FROM media_file WHERE id = ?", arguments: [fileID])
                    continue
                }
                if let fingerprint, let standalone = try Int64.fetchOne(db, sql: """
                    SELECT id FROM media_file WHERE folder_id IS NULL AND rel_path = ? AND fingerprint = ?
                      AND (detached_volume_uuid IS NULL OR detached_volume_uuid IS ?)
                    ORDER BY playback_detached, id LIMIT 1
                    """, arguments: [absolute, fingerprint, detachedVolume]) {
                    // Exact pathname and fingerprint prove these are two
                    // records of the same file version. Keep the established
                    // indexed row and its logical association, merging any
                    // independent playback/visibility decisions into it.
                    try LibraryScanIndex.absorbSamePathAlias(from: standalone, into: fileID, in: db)
                    try db.execute(sql: "DELETE FROM media_file WHERE id = ?", arguments: [standalone])
                }
                // Unregister the folder, not the identity of a retained
                // file. Detached rows are excluded from the Library but still
                // own their original item/show, so a proven re-add reuses all
                // three row IDs rather than rebuilding a logical entry.
                try db.execute(sql: """
                    UPDATE media_file SET folder_id = NULL,
                        rel_path = ?, state = 'present', missing_since = NULL, playback_detached = 1,
                        detached_displaced = 0, detached_volume_uuid = ? WHERE id = ?
                    """, arguments: [absolute, detachedVolume, fileID])
            }
            for item in affected {
                try db.execute(sql: "DELETE FROM item WHERE id = ? AND user_hidden = 0 AND user_visibility_updated_at IS NULL AND NOT EXISTS (SELECT 1 FROM media_file WHERE item_id = ?)",
                               arguments: [item, item])
            }
            try db.execute(sql: "DELETE FROM library_folder WHERE id = ?", arguments: [id])
            if !affected.isEmpty {
                let autoDelete = try? LibraryAutoDeleteState.load(db)
                for show in shows {
                    if try autoDelete?.preservesOrphanShow(show, in: db) == true { continue }
                    try db.execute(sql: "DELETE FROM show WHERE id = ? AND user_hidden = 0 AND user_visibility_updated_at IS NULL AND NOT EXISTS (SELECT 1 FROM item WHERE show_id = ?)",
                                   arguments: [show, show])
                }
                try LibrarySchema.rebuildSearchIndex(in: db)
            }
            try Self.invalidateAutoDeleteAfterIndexMutation(in: db)
        }
    }

    private static func overlapSurvivor(
        at path: String, fingerprint: Data, excluding removed: Int64, in db: Database
    ) throws -> Int64? {
        try Int64.fetchOne(db, sql: """
            SELECT m.id
            FROM library_folder f JOIN media_file m ON m.folder_id = f.id
                AND m.rel_path = substr(?, length(rtrim(f.last_known_path, '/')) + 2)
            WHERE f.enabled = 1 AND f.id != ?
                AND substr(?, 1, length(rtrim(f.last_known_path, '/')) + 1) = rtrim(f.last_known_path, '/') || '/'
                AND m.fingerprint = ?
            ORDER BY m.state != 'present', m.id LIMIT 1
            """, arguments: [path, removed, path, fingerprint])
    }
}
