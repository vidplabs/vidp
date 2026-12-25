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
    private var database: LibraryDatabase?
    private var scanActive = false

    public init(databaseURL: URL? = nil) {
        self.init(databaseURL: databaseURL, volumeUUID: {
            try $0.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
        })
    }

    init(databaseURL: URL?, volumeUUID: @escaping @Sendable (URL) throws -> String?) {
        self.databaseURL = databaseURL
        self.volumeUUID = volumeUUID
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

    public struct IndexedVideo: Identifiable, Sendable {
        public let id: Int64
        public let folderID: Int64
        public let relativePath: String
        public let title: String
        public let kind: String?
        /// Registered, non-excluded media identities sharing the exact item.
        /// Includes retained offline/missing versions, never filename guesses.
        public let linkedVersionCount: Int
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
        public let trackMetadata: TrackMetadata?
        public let resumePosition: Double?
        public let playbackDuration: Double?
        public let lastPlayedAt: Date?
        public let isWatched: Bool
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

    @discardableResult
    public func markNotMovieOrShow(_ target: ItemActionTarget) async throws -> ClassificationOverride? {
        try await pool().write { db in
            try LibraryManualClassificationStore.markOther(target, in: db)
        }
    }

    public func classificationOverrides() async throws -> [ClassificationOverride] {
        try await pool().read { try LibraryManualClassificationStore.overrides(in: $0) }
    }

    @discardableResult
    public func resetOtherClassification(_ id: String) async throws -> Int {
        try await pool().write { try LibraryManualClassificationStore.resetOther(group: id, in: $0) }
    }

    /// Ordinary browse excludes missing and removed files. Only a currently
    /// selected known detail may retain its missing rows during scanner grace.
    public func indexedVideos(includingMissingFor scope: DetailScope? = nil) async throws -> [IndexedVideo] {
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
                )
                SELECT m.id, m.folder_id, m.rel_path, m.added_at, m.finder_added_at, m.state, i.title, i.kind,
                       coalesce(lv.version_count, 1) AS linked_version_count,
                       i.year, i.genres, i.match_state, i.show_id, i.season_number, i.episode_number, s.title AS show_title,
                       s.year AS show_year, s.genres AS show_genres, m.duration AS media_duration,
                       m.size, m.mtime, m.fingerprint, m.audio_langs, m.sub_langs, m.width, m.height, m.video_codec, m.hdr,
                       p.position, p.duration, p.last_played_at, p.watched,
                       p.continue_watching_dismissed_at >= coalesce(p.last_played_at, 0) AS continue_watching_dismissed
                FROM media_file m JOIN library_folder f ON f.id = m.folder_id
                LEFT JOIN item i ON i.id = m.item_id LEFT JOIN show s ON s.id = i.show_id
                LEFT JOIN playback_state p ON p.media_file_id = m.id
                LEFT JOIN linked_versions lv ON lv.item_id = m.item_id
                WHERE f.enabled = 1 AND m.user_ignored = 0 AND coalesce(i.user_hidden, 0) = 0
                  AND coalesce(s.user_hidden, 0) = 0 AND (m.state IN ('present', 'offline')
                    OR (m.state = 'missing' AND (m.id = ? OR (i.kind = 'episode' AND i.show_id = ?))))
                ORDER BY m.added_at DESC, m.id DESC
                """, arguments: [videoID, showID])
            return rows.map { row in
                let path: String = row["rel_path"]
                let genres: String? = row["genres"]
                return IndexedVideo(id: row["id"], folderID: row["folder_id"], relativePath: path,
                    title: (row["title"] as String?) ?? ((path as NSString).lastPathComponent as NSString).deletingPathExtension,
                    kind: row["kind"], linkedVersionCount: row["linked_version_count"], showTitle: row["show_title"], showID: row["show_id"],
                    seasonNumber: row["season_number"], episodeNumber: row["episode_number"], year: row["year"], showYear: row["show_year"],
                    addedAt: Date(timeIntervalSince1970: row["added_at"]),
                    finderAddedAt: (row["finder_added_at"] as Double?).map(Date.init(timeIntervalSince1970:)),
                    genres: genres.flatMap { try? JSONDecoder().decode([String].self, from: Data($0.utf8)) } ?? [],
                    showGenres: (row["show_genres"] as String?).flatMap { try? JSONDecoder().decode([String].self, from: Data($0.utf8)) } ?? [],
                    mediaDuration: row["media_duration"], fileSize: row["size"], fileModifiedAt: row["mtime"],
                    fileFingerprint: row["fingerprint"], trackMetadata: Self.decodeTracks(row),
                    resumePosition: row["position"], playbackDuration: row["duration"],
                    lastPlayedAt: (row["last_played_at"] as Double?).map(Date.init(timeIntervalSince1970:)),
                    isWatched: (row["watched"] as Bool?) ?? false,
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
                WHERE m.id = ? AND m.folder_id = ? AND m.rel_path = ? AND m.size IS ? AND m.mtime IS ? AND m.fingerprint IS ? AND f.enabled = 1
                AND m.user_ignored = 0 AND coalesce(i.user_hidden, 0) = 0 AND coalesce(s.user_hidden, 0) = 0
                AND m.state IN ('present','offline')
                """, arguments: [video.id, video.folderID, video.relativePath, video.fileSize, video.fileModifiedAt, video.fileFingerprint]) else { return nil }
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
                  AND user_ignored = 0 AND state = 'present'
                  AND NOT EXISTS (SELECT 1 FROM item i LEFT JOIN show s ON s.id = i.show_id
                    WHERE i.id = media_file.item_id AND (i.user_hidden = 1 OR s.user_hidden = 1))
                  AND EXISTS(SELECT 1 FROM library_folder WHERE id = media_file.folder_id AND enabled = 1)
                """, arguments: [audio, subtitles, tracks.duration, tracks.width, tracks.height, tracks.videoCodec, tracks.hdr,
                                    Date().timeIntervalSince1970, video.id, video.folderID,
                                    video.relativePath, video.fileSize, video.fileModifiedAt, video.fileFingerprint])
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
                WHERE m.id = ? AND m.folder_id = ? AND m.size IS ? AND m.mtime IS ? AND m.fingerprint IS ? AND f.enabled = 1 AND m.user_ignored = 0 AND m.state = 'present'
                  AND coalesce(i.user_hidden, 0) = 0 AND coalesce(s.user_hidden, 0) = 0
                """, arguments: [video.id, video.folderID, video.fileSize, video.fileModifiedAt, video.fileFingerprint]),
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
                guard let values = try? URL(fileURLWithPath: file.path).resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
                      values.isRegularFile == true else { return false }
                guard values.fileSize.map(Int64.init) == video.fileSize,
                      (values.contentModificationDate?.timeIntervalSince1970 ?? 0) == video.fileModifiedAt else { return false }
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
                  AND m.fingerprint IS ? AND f.enabled = 1 AND m.user_ignored = 0 AND m.state = 'present'
                  AND coalesce(i.user_hidden, 0) = 0 AND coalesce(s.user_hidden, 0) = 0)
                """, arguments: [video.id, video.folderID, video.relativePath, video.fileSize, video.fileModifiedAt, video.fileFingerprint]) == true
        }
        return stillVisible ? result : nil
    }

    public enum ContinueWatchingAction: Sendable { case remove, markWatched }

    /// Remove only the shelf entry, or mark it watched and clear its resume point.
    /// Neither action changes the media file, track preferences or last-played date.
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
    }

    /// Apply a confirmed portrait selection atomically, retaining playback
    /// history and track preferences just as the existing single-item action does.
    public func setWatched(_ ids: [Int64], watched: Bool, now: Date = Date()) async throws {
        let timestamp = now.timeIntervalSince1970
        let unique = Set(ids)
        guard !unique.isEmpty else { return }
        try await pool().write { db in
            for id in unique {
                try db.execute(sql: """
                    INSERT INTO playback_state (media_file_id, position, watched, updated_at, position_updated_at)
                    SELECT id, 0, ?, ?, ? FROM media_file WHERE id = ?
                    ON CONFLICT(media_file_id) DO UPDATE SET position = 0, watched = excluded.watched,
                        updated_at = excluded.updated_at, position_updated_at = excluded.position_updated_at
                    """, arguments: [watched, timestamp, timestamp, id])
            }
        }
    }

    /// Set or clear the explicit ignore decision for one registered media
    /// row, not the current occupant at a path. False means no change
    /// (unknown/unregistered ID, or already in this state).
    @discardableResult
    public func setUserIgnored(mediaID: Int64, ignored: Bool) throws -> Bool {
        try pool().write { db in
            try LibraryItemVisibilityStore.setIgnored(mediaID: mediaID, ignored: ignored, in: db)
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
            try LibraryItemVisibilityStore.setHidden(target, hidden: hidden, in: db)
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
            try LibraryItemVisibilityStore.restore(entry, in: db)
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
        public let unavailableFolders: Int
    }

    public func scan(_ folderID: Int64? = nil, control: LibraryScanControl = LibraryScanControl()) async throws -> ScanReport {
        guard !scanActive else { throw FolderError.scanInProgress }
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
        let report = try await pool.write { try LibraryScanIndex.apply(discoveries, observationRevision: revision, in: $0) }
        return ScanReport(indexedFiles: report.indexed, unavailableFolders: report.unreachable)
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
            let files = try Row.fetchAll(db, sql: """
                SELECT m.id, m.rel_path, m.fingerprint, m.item_id, p.media_file_id AS history_id,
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
                let hasBinding: Bool = file["has_binding"]
                let hasVisibilityDecision: Bool = file["has_visibility_decision"]
                let hasItemVisibilityDecision: Bool = file["has_item_visibility_decision"]
                guard historyID != nil || hasBinding || itemID != nil || hasVisibilityDecision || hasItemVisibilityDecision else {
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
                    try LibraryScanIndex.absorbPlayback(from: fileID, into: survivor, in: db)
                    try db.execute(sql: "DELETE FROM media_file WHERE id = ?", arguments: [fileID])
                    continue
                }
                guard historyID != nil || hasBinding || hasVisibilityDecision || hasItemVisibilityDecision else {
                    try db.execute(sql: "DELETE FROM media_file WHERE id = ?", arguments: [fileID])
                    continue
                }
                if let fingerprint, let standalone = try Int64.fetchOne(db, sql: """
                    SELECT id FROM media_file WHERE folder_id IS NULL AND rel_path = ? AND fingerprint = ?
                    ORDER BY playback_detached, id LIMIT 1
                    """, arguments: [absolute, fingerprint]) {
                    if hasVisibilityDecision || hasItemVisibilityDecision {
                        try LibraryScanIndex.absorbPlayback(from: fileID, into: standalone, in: db)
                    } else {
                        try LibraryPlaybackStore.mergePlayback(from: fileID, into: standalone, in: db)
                    }
                    try db.execute(sql: "DELETE FROM media_file WHERE id = ?", arguments: [fileID])
                } else {
                    try db.execute(sql: """
                        UPDATE media_file SET folder_id = NULL,
                            item_id = CASE WHEN ? THEN item_id ELSE NULL END,
                            rel_path = ?, state = 'present', missing_since = NULL, playback_detached = 1 WHERE id = ?
                        """, arguments: [hasVisibilityDecision || hasItemVisibilityDecision, absolute, fileID])
                }
            }
            for item in affected {
                try db.execute(sql: "DELETE FROM item WHERE id = ? AND user_hidden = 0 AND user_visibility_updated_at IS NULL AND NOT EXISTS (SELECT 1 FROM media_file WHERE item_id = ?)",
                               arguments: [item, item])
            }
            try db.execute(sql: "DELETE FROM library_folder WHERE id = ?", arguments: [id])
            if !affected.isEmpty {
                for show in shows {
                    try db.execute(sql: "DELETE FROM show WHERE id = ? AND user_hidden = 0 AND user_visibility_updated_at IS NULL AND NOT EXISTS (SELECT 1 FROM item WHERE show_id = ?)",
                                   arguments: [show, show])
                }
                try LibrarySchema.rebuildSearchIndex(in: db)
            }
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
