// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import Darwin
import GRDB

enum LibraryScanIndex {
    struct Input: Sendable {
        let result: LibraryScanWalk.Result
        let registeredPath: String
        let bookmark: Data
    }

    struct Report: Sendable {
        var indexed = 0
        var indexedBytes: Int64? = 0
        var unreachable = 0
    }

    private struct Path: Hashable {
        let folder: Int64
        let relative: String
    }

    private struct Identity: Hashable {
        let volume: String
        let resource: Data
    }

    private struct Fingerprint: Hashable {
        let bytes: Data
        let size: Int64
        let mtime: Double
    }

    private struct Entry {
        let id: Int64
        let path: Path
        let volume: String?
        let resource: Data?
        let fingerprint: Data?
        let size: Int64?
        let mtime: Double?
        let state: String
        let provisional: Bool
        let absolutePath: String
        let hasPlayback: Bool

        var identity: Identity? {
            guard let volume, let resource else { return nil }
            return Identity(volume: volume, resource: resource)
        }

        var fallback: Fingerprint? {
            guard let fingerprint, let size, let mtime else { return nil }
            return Fingerprint(bytes: fingerprint, size: size, mtime: mtime)
        }
    }

    private struct Discovery {
        let root: LibraryScanRoot
        let file: LibraryScanWalk.File

        var path: Path { Path(folder: root.id, relative: file.path) }
        var absolutePath: String { root.url.appendingPathComponent(file.path).standardizedFileURL.path }
        var identity: Identity? {
            guard let volume = root.volume, let resource = file.resourceID else { return nil }
            return Identity(volume: volume, resource: resource)
        }
        var fallback: Fingerprint? {
            file.fingerprint.map { Fingerprint(bytes: $0, size: file.size, mtime: file.mtime) }
        }
    }

    static func apply(_ inputs: [Input], at now: Date = Date(),
                      observationRevision: Int64? = nil, protectedTrashIDs: Set<Int64> = [],
                      in db: Database) throws -> Report {
        let revision = try observationRevision ?? LibraryPlaybackStore.nextObservationRevision(in: db)
        let timestamp = now.timeIntervalSince1970
        let inferenceYear = LibraryInferenceYear.year(at: now)
        let existingShowIDs = Set(try Int64.fetchAll(db, sql: "SELECT id FROM show"))
        let priorShowsByMediaID = Dictionary(uniqueKeysWithValues: try Row.fetchAll(db, sql: """
            SELECT m.id AS media_id, i.show_id FROM media_file m JOIN item i ON i.id = m.item_id
            WHERE i.show_id IS NOT NULL
            """).map { ($0["media_id"] as Int64, $0["show_id"] as Int64) })
        let removalGuards = Set(try Data.fetchAll(db, sql: "SELECT path_hash FROM permanent_removal_path_epoch WHERE revision > ?", arguments: [revision]))
        var report = Report()
        var available: [Input] = []
        var scanned: Set<Int64> = []
        var hints: [Int64: LibraryLocalGrouping.Hint] = [:]
        for input in inputs {
            let result = input.result
            let id = result.root.id
            // The picker can remove or reauthorize a folder while I/O runs.
            guard let hint = try String.fetchOne(db, sql: """
                SELECT content_hint FROM library_folder
                WHERE id = ? AND enabled = 1 AND last_known_path = ? AND bookmark = ?
                """, arguments: [id, input.registeredPath, input.bookmark]) else { continue }
            hints[id] = LibraryLocalGrouping.Hint(rawValue: hint) ?? .mixed

            if result.reachable {
                available.append(input)
                if result.complete { scanned.insert(id) }
            } else {
                report.unreachable += 1
                // A walk started before permanent removal may have older
                // availability information for a newly re-acquired path.
                // Defer offline writes until a fresh scan in that rare case.
                guard removalGuards.isEmpty else { continue }
                try db.execute(sql: """
                    UPDATE media_file SET state = 'offline'
                    WHERE folder_id = ? AND state = 'present'
                      AND NOT EXISTS (SELECT 1 FROM playback_path_identity
                        WHERE path = rtrim(?, '/') || '/' || media_file.rel_path AND revision > ?)
                    """, arguments: [id, input.registeredPath, revision])
            }
        }

        let roots = Dictionary(uniqueKeysWithValues: available.map { ($0.result.root.id, $0.registeredPath) })
        let newer = try Row.fetchAll(db, sql: """
            SELECT path, fingerprint FROM playback_path_identity WHERE revision > ?
            """, arguments: [revision])
        let newerByPath: [String: Data] = Dictionary(uniqueKeysWithValues: newer.map { ($0["path"], $0["fingerprint"]) })
        let listed = available.flatMap { input in
            input.result.files.map { Discovery(root: input.result.root, file: $0) }
        }
        let listedPaths = Set(listed.map(\.path))
        let verifiedDiscoveries = listed.filter { entry in
            // An unreadable file is still present in the directory listing,
            // but it cannot replace verified identity or prove a move.
            guard let fingerprint = entry.file.fingerprint,
                  !removalGuards.contains(LibraryPlaybackStore.permanentRemovalPathKey(entry.absolutePath)) else { return false }
            guard let later = newerByPath[entry.absolutePath] else { return true }
            return fingerprint == later
        }
        func hasNewerObservation(_ path: Path) -> Bool {
            guard let root = roots[path.folder] else { return false }
            let absolute = URL(fileURLWithPath: root, isDirectory: true)
                .appendingPathComponent(path.relative).standardizedFileURL.path
            return newerByPath[absolute] != nil || removalGuards.contains(LibraryPlaybackStore.permanentRemovalPathKey(absolute))
        }
        // Overlapping roots can observe one physical path more than once.
        // If they disagree about its contents mid-walk, defer that path.
        let snapshots = Dictionary(grouping: verifiedDiscoveries, by: \.absolutePath)
        let uncertainPaths = Set(snapshots.filter { Set($0.value.compactMap { $0.file.fingerprint }).count > 1 }.keys)
        let discoveries = verifiedDiscoveries.filter { !uncertainPaths.contains($0.absolutePath) }
        let previouslyObserved = Set(try String.fetchAll(db, sql: "SELECT path FROM playback_path_identity"))
        for entry in discoveries where !previouslyObserved.isEmpty && previouslyObserved.contains(entry.absolutePath) {
            if let fingerprint = entry.file.fingerprint {
                try db.execute(sql: """
                    UPDATE playback_path_identity SET fingerprint = ?, revision = ?, volume_uuid = ? WHERE path = ? AND revision <= ?
                    """, arguments: [fingerprint, revision, entry.root.volume, entry.absolutePath, revision])
            }
        }
        let previous = try Row.fetchAll(db, sql: """
            SELECT m.id, m.folder_id, m.rel_path, m.file_resource_id, m.fingerprint,
                   m.size, m.mtime, m.state, m.scan_provisional, f.volume_uuid, f.last_known_path,
                   EXISTS (SELECT 1 FROM playback_state p WHERE p.media_file_id = m.id) AS has_playback
            FROM media_file m JOIN library_folder f ON f.id = m.folder_id
            WHERE f.enabled = 1
            """).map { row in
            let relative: String = row["rel_path"]
            let root: String = row["last_known_path"]
            return Entry(id: row["id"], path: Path(folder: row["folder_id"], relative: relative),
                  volume: row["volume_uuid"], resource: row["file_resource_id"], fingerprint: row["fingerprint"],
                  size: row["size"], mtime: row["mtime"], state: row["state"], provisional: row["scan_provisional"],
                  absolutePath: URL(fileURLWithPath: root, isDirectory: true)
                    .appendingPathComponent(relative).standardizedFileURL.path, hasPlayback: row["has_playback"])
        }
        let exact = Dictionary(uniqueKeysWithValues: previous.map { ($0.path, $0) })
        let provisionalIDs = Set(previous.lazy.filter(\.provisional).map(\.id))
        let previousByAbsolute = Dictionary(grouping: previous, by: \.absolutePath)
        let listedAbsolutePaths = Set(listed.map(\.absolutePath))
        let currentByAbsolute = Dictionary(grouping: discoveries, by: \.absolutePath)
        // A listed but unverified destination with the same stable volume
        // and resource identity is evidence of a possible move. Do not
        // erase its source merely because the old pathname is now absent.
        // Recompute on each walk, so a subsequently verified move or absence
        // resolves the hold without any persistent stale-data exemption.
        let verifiedPaths = Set(discoveries.map(\.absolutePath))
        let unverifiedMoveIdentities = Set(listed.filter {
            $0.file.fingerprint == nil || !verifiedPaths.contains($0.absolutePath)
        }.compactMap(\.identity))

        let foundIDs = Dictionary(grouping: discoveries.compactMap { entry in
            entry.identity.map { ($0, entry.absolutePath) }
        }, by: { $0.0 }).mapValues { Set($0.map { $0.1 }) }
        let previousByIdentity = Dictionary(grouping: previous.compactMap { entry in
            entry.identity.map { ($0, entry) }
        }, by: { $0.0 })
        func knownIncomingSources(_ current: Discovery) -> [Entry] {
            guard let incoming = current.identity, foundIDs[incoming]?.count == 1,
                  let known = previousByIdentity[incoming] else { return [] }
            let sources = known.map(\.1).filter { $0.absolutePath != current.absolutePath }
            guard Set(sources.map(\.absolutePath)).count == 1
                    || preferredMoveSource(sources, fingerprint: current.file.fingerprint) != nil
            else { return [] }
            return sources.filter { $0.fingerprint == current.file.fingerprint }
        }

        func hasVacated(_ source: Entry) -> Bool {
            guard !hasNewerObservation(source.path) else { return false }
            if let observed = currentByAbsolute[source.absolutePath] {
                return observed.allSatisfy {
                    $0.file.fingerprint != source.fingerprint || conflictingFileIdentity(source, $0)
                }
            }
            guard !listedAbsolutePaths.contains(source.absolutePath) else { return false }
            return scanned.contains(source.path.folder) || source.state == "missing" || source.state == "ignored"
        }

        func occupiesPreviousPath(_ old: Entry, _ current: Discovery) -> Bool {
            guard sameOccupant(old, current) else { return false }
            guard conflictingFileIdentity(old, current) else { return true }

            // A verified different occupant proves the incoming file left
            // its old name just as an observed vacancy does.
            let incomingSources = knownIncomingSources(current)
            if !incomingSources.isEmpty, incomingSources.allSatisfy(hasVacated) { return false }

            // A byte-identical replacement is ordinarily a valid restore.
            // But if the original inode is uniquely observed at another
            // path with the same contents, its history belongs there.
            if let identity = old.identity, let paths = foundIDs[identity], paths.count == 1,
               let movedPath = paths.first, movedPath != old.absolutePath,
               let digest = old.fingerprint,
               currentByAbsolute[movedPath]?.contains(where: {
                   $0.identity == identity && $0.file.fingerprint == digest
               }) == true {
                return false
            }
            return true
        }
        // An unreadable or unscanned source is not proof of a vacancy.
        // Keep both identities until the incoming file's move can be resolved.
        let deferredPaths = Set(discoveries.compactMap { current -> String? in
            guard let old = exact[current.path], conflictingFileIdentity(old, current),
                  occupiesPreviousPath(old, current),
                  knownIncomingSources(current).contains(where: { !hasVacated($0) })
            else { return nil }
            return current.absolutePath
        })
        let reconcilable = discoveries.filter { !deferredPaths.contains($0.absolutePath) }
        let byPath = Dictionary(uniqueKeysWithValues: reconcilable.map { ($0.path, $0) })
        let candidates = previous.filter { old in
            guard !deferredPaths.contains(old.absolutePath) else { return false }
            if let current = currentByAbsolute[old.absolutePath]?.first {
                // A replacement can occupy the old name while the original
                // file has moved elsewhere in this same scan.
                return !occupiesPreviousPath(old, current)
            }
            guard !listedAbsolutePaths.contains(old.absolutePath), !hasNewerObservation(old.path) else { return false }
            return scanned.contains(old.path.folder) || old.state == "missing" || old.state == "ignored"
        }
        let byIdentity = Dictionary(grouping: candidates.compactMap { row in row.identity.map { ($0, row) } }, by: { $0.0 })
        let byFingerprint = Dictionary(grouping: candidates.compactMap { row in row.fallback.map { ($0, row) } }, by: { $0.0 })
        let previousByFingerprint = Dictionary(grouping: previous.compactMap { row in
            row.fallback.map { ($0, row) }
        }, by: { $0.0 })
        let foundFingerprints = Dictionary(grouping: discoveries.compactMap { entry in
            entry.fallback.map { ($0, entry.absolutePath) }
        }, by: { $0.0 }).mapValues { Set($0.map { $0.1 }) }
        let enabledCount = try Int.fetchOne(db, sql: "SELECT count(*) FROM library_folder WHERE enabled = 1") ?? 0
        let fullyObserved = scanned.count == enabledCount
        // A detached row can be identified by the same volume, resource
        // identity and content even when its original pathname is vacant.
        // Do not guess from equal fingerprints (copies) or incomplete walks.
        var verifiedDetachedByPath: [String: Int64] = [:]
        let detachedEvidence = try Row.fetchAll(db, sql: """
            SELECT id,rel_path,detached_volume_uuid,file_resource_id,fingerprint,size,mtime
            FROM media_file WHERE folder_id IS NULL AND playback_detached=1 AND (app_trashed=0 OR app_undo_pending=1)
              AND detached_volume_uuid IS NOT NULL AND file_resource_id IS NOT NULL AND fingerprint IS NOT NULL
            """)
        let listedByResource = Dictionary(grouping: listed.compactMap { entry in
            entry.file.resourceID.map { ($0, entry) }
        }, by: { $0.0 }).mapValues { $0.map(\.1) }
        let allPathsByIdentity = Dictionary(grouping: listed.compactMap { entry in
            entry.identity.map { ($0, entry.absolutePath) }
        }, by: { $0.0 }).mapValues { Set($0.map { $0.1 }) }
        if fullyObserved {
            var matches: [String: Set<Int64>] = [:]
            for row in detachedEvidence {
                let oldPath: String = row["rel_path"]
                let volume: String = row["detached_volume_uuid"], resource: Data = row["file_resource_id"]
                let identity = Identity(volume: volume, resource: resource)
                guard let destinations = allPathsByIdentity[identity], destinations.count == 1,
                      let newPath = destinations.first, newPath != oldPath,
                      !listedAbsolutePaths.contains(oldPath), !deferredPaths.contains(newPath),
                      newerByPath[oldPath] == nil,
                      !removalGuards.contains(LibraryPlaybackStore.permanentRemovalPathKey(oldPath)),
                      let origin = available.first(where: { input in
                          scanned.contains(input.result.root.id) && input.result.root.volume == volume &&
                          oldPath.hasPrefix(input.registeredPath == "/" ? "/" : input.registeredPath + "/")
                      }),
                      confirmedAbsent(oldPath, root: origin.registeredPath, expectedVolume: volume),
                      let incoming = currentByAbsolute[newPath]?.first(where: { $0.identity == identity }),
                      let digest: Data = row["fingerprint"], incoming.file.fingerprint == digest,
                      let size: Int64 = row["size"], incoming.file.size == size,
                      let mtime: Double = row["mtime"], incoming.file.mtime == mtime else { continue }
                matches[newPath, default: []].insert(row["id"])
            }
            verifiedDetachedByPath = matches.compactMapValues { $0.count == 1 ? $0.first : nil }
        }
        // Snapshot standalone evidence before any discovery can be attached
        // to the newly re-added folder. Either file may be enumerated first.
        var detachedByPath: [String: Int64] = [:]
        let retained = Set(try Data.fetchAll(db, sql: """
            SELECT DISTINCT fingerprint FROM media_file
            WHERE folder_id IS NULL AND playback_detached = 1 AND fingerprint IS NOT NULL
            """))
        if !retained.isEmpty {
            var observed: [String: Data] = [:]
            var observedVolumes: [String: String] = [:]
            for entry in discoveries {
                if let digest = entry.file.fingerprint {
                    observed[entry.absolutePath] = digest
                    observedVolumes[entry.absolutePath] = entry.root.volume
                }
            }
            let byDigest = Dictionary(grouping: observed, by: { $0.value })
            for (path, digest) in observed where retained.contains(digest) && byDigest[digest]?.count == 1 {
                if let id = try LibraryPlaybackStore.detachedHistoryID(at: path, fingerprint: digest, observed: observed, observedVolumes: observedVolumes, in: db),
                   let source = try Row.fetchOne(db, sql: "SELECT rel_path,detached_volume_uuid FROM media_file WHERE id=?", arguments: [id]) {
                    let oldPath: String = source["rel_path"]
                    let volume: String? = source["detached_volume_uuid"]
                    let covering = available.filter { input in
                        oldPath.hasPrefix(input.registeredPath == "/" ? "/" : input.registeredPath + "/")
                    }
                    // A replacement observed at the same mount path on
                    // another volume is not evidence that the old file moved.
                    if volume == nil || covering.isEmpty || covering.contains(where: { $0.result.root.volume == volume }) {
                        detachedByPath[path] = id
                    }
                }
            }
        }

        var assigned: [Path: Int64] = [:]
        var classificationMoveEvidence: [Path: [String: Set<LibraryAutoDeleteState.ClassificationBlock>]] = [:]
        var reused: Set<Int64> = []

        for entry in reconcilable {
            try Task.checkCancellation()
            let occupant = exact[entry.path].flatMap { occupiesPreviousPath($0, entry) ? $0 : nil }
            if let occupant, !occupant.provisional {
                assigned[entry.path] = occupant.id
                reused.insert(occupant.id)
                continue
            }

            var sourceAliases: [Entry] = []
            var preferredSource: String?
            var ambiguousIdentity = false
            if let identity = entry.identity, foundIDs[identity]?.count == 1,
               let matches = byIdentity[identity] {
                let verified = matches.map(\.1).filter { contentAgrees($0, entry) }
                let sourcePaths = Set(verified.map(\.absolutePath))
                if sourcePaths.count == 1 {
                    sourceAliases = verified
                } else if sourcePaths.count > 1 {
                    if verified.allSatisfy(hasVacated),
                       let source = preferredMoveSource(verified, fingerprint: entry.file.fingerprint) {
                        preferredSource = source
                        sourceAliases = verified
                    } else {
                        ambiguousIdentity = true
                    }
                }
            }
            // A same-volume rename can identify a provisional destination
            // of an earlier cross-volume move, but not its original inode.
            // Look past that provisional chain only when a single older
            // cross-volume source with the same content is proven vacated.
            if let identity = entry.identity,
               let fingerprint = entry.fallback, foundFingerprints[fingerprint]?.count == 1,
               let earliest = sourceAliases.map(\.id).min(),
               sourceAliases.allSatisfy({
                   $0.provisional && $0.identity == identity && $0.fallback == fingerprint && hasVacated($0)
               }) {
                let originals = previousByFingerprint[fingerprint, default: []].map(\.1).filter {
                    if let volume = $0.volume { return volume != identity.volume && $0.id < earliest }
                    return false
                }
                let paths = Set(originals.map(\.absolutePath))
                if paths.count == 1, originals.allSatisfy(hasVacated) {
                    preferredSource = paths.first
                    sourceAliases += originals
                }
            }
            if sourceAliases.isEmpty, !ambiguousIdentity,
               let fingerprint = entry.fallback, foundFingerprints[fingerprint]?.count == 1,
               let matches = byFingerprint[fingerprint] {
                // Identical bytes and timestamps cannot override two
                // verified, distinct file IDs on the same volume.
                let verified = matches.map(\.1).filter { !conflictingFileIdentity($0, entry) }
                if Set(verified.map(\.absolutePath)).count == 1 { sourceAliases = verified }
            }
            if !sourceAliases.isEmpty, let digest = entry.file.fingerprint {
                // Another registered root can hold a row for the same
                // physical path even when not selected for this rescan.
                let paths = Set(sourceAliases.map(\.absolutePath))
                let siblings = paths.flatMap { previousByAbsolute[$0, default: []] }
                    .filter { $0.fingerprint == digest && !conflictingFileIdentity($0, entry) }
                let knownIDs = Set(sourceAliases.map(\.id))
                sourceAliases += siblings.filter { !knownIDs.contains($0.id) }
            }
            let verifiedMove = sourceAliases.min { left, right in
                if let preferredSource {
                    let leftIsOriginal = left.absolutePath == preferredSource
                    let rightIsOriginal = right.absolutePath == preferredSource
                    if leftIsOriginal != rightIsOriginal { return leftIsOriginal }
                    if leftIsOriginal && left.provisional != right.provisional { return !left.provisional }
                }
                if left.hasPlayback != right.hasPlayback { return left.hasPlayback }
                return left.id < right.id
            }
            if let move = verifiedMove, !reused.contains(move.id) {
                assigned[entry.path] = move.id
                // The scanner has already selected a verified move, using
                // inode identity or a unique fingerprint match. Preserve
                // classification evidence from its vacated, exact-content
                // sources even if either filesystem supplies no resource ID
                // or volume UUID. Never treat an occupied source or an
                // unverified same-path replacement as a move.
                if let fingerprint = entry.fallback {
                    let verified = Set(sourceAliases.filter {
                        !reused.contains($0.id) && $0.fallback == fingerprint && hasVacated($0)
                            && ($0.id != move.id || $0.resource != entry.file.resourceID)
                    }.map(\.id))
                    let evidence = try LibraryAutoDeleteState.classificationEvidenceForVerifiedMove(mediaIDs: verified, in: db)
                    if !evidence.isEmpty { classificationMoveEvidence[entry.path] = evidence }
                }
                reused.insert(move.id)
                for alias in sourceAliases where alias.id != move.id && !reused.contains(alias.id) {
                    try absorbPlayback(from: alias.id, into: move.id, in: db)
                    try db.execute(sql: "DELETE FROM media_file WHERE id = ?", arguments: [alias.id])
                    reused.insert(alias.id)
                }
                if let occupant {
                    // A destination-only scan may have indexed this file before
                    // absence at the source could be verified. If the viewer
                    // played it there in the meantime, retain the fresher state.
                    if let identity = entry.identity, occupant.identity == identity,
                       let fingerprint = entry.fallback, occupant.fallback == fingerprint {
                        let evidence = try LibraryAutoDeleteState.classificationEvidenceForVerifiedMove(mediaIDs: [occupant.id], in: db)
                        for (ruleID, blocks) in evidence {
                            classificationMoveEvidence[entry.path, default: [:]][ruleID, default: []].formUnion(blocks)
                        }
                    }
                    try absorbPlayback(from: occupant.id, into: move.id, in: db)
                    try db.execute(sql: "DELETE FROM media_file WHERE id = ?", arguments: [occupant.id])
                }
            } else if let occupant {
                assigned[entry.path] = occupant.id
                reused.insert(occupant.id)
            }
        }

        // Free conflicting paths before writing new locations. This also makes
        // swaps independent of filesystem enumeration order. Unmatched replaced
        // files keep a hidden row so their history can follow a later proven move.
        for old in previous where byPath[old.path] != nil && assigned[old.path] != old.id {
            let internalPath = ".vidp-retired/" + UUID().uuidString
            try db.execute(sql: """
                UPDATE media_file SET rel_path = ?, state = 'ignored',
                    missing_since = coalesce(missing_since, ?) WHERE id = ?
                """, arguments: [internalPath, timestamp, old.id])
        }

        for entry in reconcilable {
            try Task.checkCancellation()
            let file = entry.file
            var moveEvidence = classificationMoveEvidence[entry.path] ?? [:]
            // Preserve a proven association across every verified alias
            // reconciliation, including when the survivor row changes.
            func captureClassificationEvidence(_ ids: Set<Int64>) throws {
                let captured = try LibraryAutoDeleteState.classificationEvidenceForVerifiedMove(mediaIDs: ids, in: db)
                for (ruleID, blocks) in captured { moveEvidence[ruleID, default: []].formUnion(blocks) }
            }
            var matchID = assigned[entry.path]
            let old = exact[entry.path]
            let isVerifiedMove = matchID != nil && matchID != old?.id
            let isConfirmedReturn = old.map {
                $0.id == matchID && $0.state != "present" && positivelyMatches($0, entry)
            } ?? false
            if isVerifiedMove || isConfirmedReturn || matchID == nil {
                let absolute = entry.absolutePath
                if let standalone = try Row.fetchOne(db, sql: """
                    SELECT id, fingerprint FROM media_file
                    WHERE folder_id IS NULL AND rel_path = ?
                      AND (fingerprint = ? OR (fingerprint IS NULL AND playback_detached = 0))
                      AND (detached_volume_uuid IS NULL OR detached_volume_uuid IS ?)
                    ORDER BY fingerprint IS NULL, playback_detached, id LIMIT 1
                    """, arguments: [absolute, file.fingerprint, entry.root.volume]) {
                    let id: Int64 = standalone["id"]
                    let storedFingerprint: Data? = standalone["fingerprint"]
                    let sameStandalone = storedFingerprint.map { $0 == file.fingerprint } ?? false
                    if let verified = matchID {
                        // A legacy path alone does not identify the movie
                        // that produced standalone playback history.
                        if sameStandalone {
                            try absorbPlayback(from: id, into: verified, in: db)
                            try db.execute(sql: "DELETE FROM media_file WHERE id = ?", arguments: [id])
                        }
                    } else if sameStandalone || (old == nil && storedFingerprint == nil) {
                        matchID = id
                    }
                }
            }

            let strongDetached = verifiedDetachedByPath[entry.absolutePath].flatMap { reused.contains($0) ? nil : $0 }
            var strongConflict = false
            if let strongDetached, let target = matchID, target != strongDetached {
                // A prior scoped scan or direct playback may have already
                // created a destination row. Keep the original durable ID
                // and merge only verified state from the same current file.
                let targetRow = previous.first { $0.id == target }
                let sameIndexed = targetRow?.identity == entry.identity && targetRow?.fingerprint == entry.file.fingerprint
                let sameStandalone = try Bool.fetchOne(db, sql: """
                    SELECT EXISTS(SELECT 1 FROM media_file WHERE id=? AND folder_id IS NULL
                      AND playback_detached=0 AND rel_path=? AND fingerprint=?
                      AND (detached_volume_uuid IS NULL OR detached_volume_uuid IS ?))
                    """, arguments: [target, entry.absolutePath, entry.file.fingerprint, entry.root.volume]) == true
                if sameIndexed || sameStandalone {
                    // The destination alias is positively identified as this
                    // file, independently of the detached source's history.
                    try captureClassificationEvidence([target])
                    try absorbPlayback(from: target, into: strongDetached, in: db)
                    try db.execute(sql: "DELETE FROM media_file WHERE id = ?", arguments: [target])
                    reused.insert(target)
                    matchID = strongDetached
                } else if targetRow == nil, try Bool.fetchOne(db, sql: """
                    SELECT EXISTS(SELECT 1 FROM media_file WHERE id=? AND folder_id IS NULL AND fingerprint IS NULL)
                    """, arguments: [target]) == true {
                    // An unproven legacy placeholder cannot displace a
                    // current exact physical match, and must not be merged.
                    matchID = strongDetached
                } else {
                    // Keep the source held without skipping the destination
                    // index update; ambiguous history is never transferred.
                    strongConflict = true
                }
            }
            let detached = strongConflict ? nil : (strongDetached ?? detachedByPath[entry.absolutePath]).flatMap { reused.contains($0) ? nil : $0 }
            if let detached {
                // Both detached recovery maps establish a unique moved file,
                // rather than merely finding matching bytes at the old path.
                // Capture the original proof before its row is merged or its
                // resource ID is replaced by the destination observation.
                if try Bool.fetchOne(db, sql: """
                    SELECT EXISTS(SELECT 1 FROM media_file WHERE id=? AND folder_id IS NULL AND playback_detached=1
                      AND rel_path != ? AND fingerprint=? AND size=?)
                    """, arguments: [detached, entry.absolutePath, file.fingerprint, file.size]) == true {
                    try captureClassificationEvidence([detached])
                }
                if let target = matchID, target != detached {
                    try absorbPlayback(from: detached, into: target, in: db)
                    try db.execute(sql: "DELETE FROM media_file WHERE id = ?", arguments: [detached])
                } else {
                    matchID = detached
                }
                reused.insert(detached)
            }

            if let id = matchID {
                // A move can prove where a provisional record went without
                // proving what happened at the original, unscanned source.
                let provisional = !fullyObserved
                    && (assigned[entry.path].map { provisionalIDs.contains($0) } ?? (detached == nil))
                // Technical metadata belongs to this file version, not its path or show.
                try db.execute(sql: """
                    UPDATE media_file SET audio_langs = NULL, sub_langs = NULL, duration = NULL,
                        width = NULL, height = NULL, video_codec = NULL, hdr = NULL, probed_at = NULL
                    WHERE id = ? AND (size IS NOT ? OR mtime IS NOT ? OR fingerprint IS NOT ?)
                    """, arguments: [id, file.size, file.mtime, file.fingerprint])
                try db.execute(sql: """
                    UPDATE media_file SET folder_id = ?, rel_path = ?, size = ?, mtime = ?,
                      file_resource_id = ?, fingerprint = ?, state = 'present', missing_since = NULL, app_trashed = 0, app_undo_pending = 0,
                      scan_provisional = ?, playback_detached = 0, detached_displaced = 0, detached_volume_uuid = NULL,
                      finder_added_at = coalesce(?, finder_added_at)
                    WHERE id = ?
                    """, arguments: [entry.root.id, file.path, file.size, file.mtime,
                                      file.resourceID, file.fingerprint, provisional, file.finderAddedAt, id])
                reused.insert(id)
            } else {
                try db.execute(sql: """
                    INSERT INTO media_file (folder_id, rel_path, size, mtime, file_resource_id,
                                           fingerprint, state, added_at, scan_provisional, finder_added_at)
                    VALUES (?, ?, ?, ?, ?, ?, 'present', ?, ?, ?)
                    """, arguments: [entry.root.id, file.path, file.size, file.mtime, file.resourceID,
                                      file.fingerprint, timestamp, !fullyObserved, file.finderAddedAt])
            }
            let mediaID = matchID ?? db.lastInsertedRowID
            try LibraryLocalGroupingStore.assign(mediaID: mediaID, path: file.path,
                folderName: entry.root.url.lastPathComponent, hint: hints[entry.root.id] ?? .mixed,
                inferenceYear: inferenceYear, in: db)
            if !moveEvidence.isEmpty {
                try LibraryAutoDeleteState.refreshClassificationAfterVerifiedMove(moveEvidence, mediaID: mediaID, in: db)
            }
        }
        // Keep walking ignored identities so renames and replacements still
        // reconcile normally, but don't report ignored files as indexed
        // library items. Count one physical path across overlapping roots.
        let hiddenRows = try Row.fetchAll(db, sql: """
            SELECT m.folder_id, m.rel_path, m.fingerprint FROM media_file m
            LEFT JOIN item i ON i.id = m.item_id LEFT JOIN show s ON s.id = i.show_id
            WHERE m.folder_id IS NOT NULL AND m.fingerprint IS NOT NULL
              AND (m.user_ignored = 1 OR i.user_hidden = 1 OR s.user_hidden = 1)
            """)
        let hiddenByPath: [Path: Data] = Dictionary(uniqueKeysWithValues: hiddenRows.map {
            (Path(folder: $0["folder_id"], relative: $0["rel_path"]), $0["fingerprint"])
        })
        let checkedSizes: [Int64?] = currentByAbsolute.values.compactMap { observations in
            let visible = observations.filter { hiddenByPath[$0.path] != $0.file.fingerprint }
            guard let first = visible.first else { return nil }
            // Overlapping roots count once; conflicting observations cannot
            // produce a misleading byte total.
            return .some(visible.allSatisfy { $0.file.size == first.file.size } ? first.file.size : nil)
        }
        let checkedInventory = LibraryFolderStore.VideoInventory(sizes: checkedSizes)
        report.indexed = checkedInventory.count
        report.indexedBytes = checkedInventory.totalBytes

        for old in previous where scanned.contains(old.path.folder)
            && !listedPaths.contains(old.path) && !reused.contains(old.id) && old.state != "ignored"
            && !hasNewerObservation(old.path) {
            try db.execute(sql: """
                UPDATE media_file SET state = 'missing', missing_since = coalesce(missing_since, ?)
                WHERE id = ?
                """, arguments: [timestamp, old.id])
        }
        // Cleanup happens only after all enabled roots have been completely
        // observed and move reconciliation has finished. A scoped/partial scan
        // or unreachable root cannot distinguish a cross-folder move from
        // genuine absence. Listed but unreadable files also remain indexed.
        var confirmedPurged = (shows: Set<Int64>(), rules: Set<String>())
        if fullyObserved && !scanned.isEmpty {
            // Recheck the root and the exact old path immediately before the
            // DB purge. A root disappearing after its walk, an unreadable
            // path, or a file returning after enumeration is not absence.
            var purge: [(id: Int64, path: String?, fingerprint: Data?, item: Int64?)] = []
            for old in previous where !reused.contains(old.id) && scanned.contains(old.path.folder)
                && !hasNewerObservation(old.path) && !deferredPaths.contains(old.absolutePath) {
                guard let current = try Row.fetchOne(db, sql: """
                    SELECT id, item_id, rel_path, state, missing_since, app_trashed, app_undo_pending, fingerprint FROM media_file WHERE id = ?
                    """, arguments: [old.id]),
                    !protectedTrashIDs.contains(old.id),
                    !(current["app_trashed"] as Bool) || (current["app_undo_pending"] as Bool) else { continue }
                let relative: String = current["rel_path"], state: String = current["state"]
                // A synthetic retired path represents a displaced identity,
                // not a real path whose absence was observed. Keep it for a
                // later proven move; never erase it just because the fake
                // internal pathname wasn't listed by the scanner.
                guard !relative.hasPrefix(".vidp-retired/") else { continue }
                let absent = !listedPaths.contains(old.path) && !listedAbsolutePaths.contains(old.absolutePath)
                guard absent, old.identity.map({ !unverifiedMoveIdentities.contains($0) }) ?? true,
                      let root = roots[old.path.folder],
                      confirmedAbsent(old.absolutePath, root: root, expectedVolume: old.volume),
                      (state == "missing" || (state == "ignored" && (current["missing_since"] as Double?) != nil)) else { continue }
                purge.append((old.id, old.absolutePath, current["fingerprint"], current["item_id"]))
            }
            // A file previously detached by an explicit folder removal is
            // kept while unregistered. Once its original path is covered by
            // a complete scan, verified absent and no move was matched, that
            // stale detached row can be cleaned too. Standalone playback
            // outside the registered roots is not in scope.
            let detached = try Row.fetchAll(db, sql: """
                SELECT id, rel_path, fingerprint, item_id, file_resource_id, detached_volume_uuid, detached_displaced, playback_detached
                FROM media_file WHERE folder_id IS NULL AND (playback_detached = 1 OR item_id IS NOT NULL)
                  AND (app_trashed = 0 OR app_undo_pending = 1)
                """)
            var displacedIDs: Set<Int64> = []
            let reconciledPaths = Set(reconcilable.map(\.absolutePath))
            for row in detached {
                let id: Int64 = row["id"]
                guard !protectedTrashIDs.contains(id) else { continue }
                let path: String = row["rel_path"]
                // A mount path can be reused by a completely different
                // drive. The old volume, not just the pathname, must have
                // been observed. Legacy detached rows without recorded
                // volume identity lack sufficient evidence for this purge.
                guard let oldVolume: String = row["detached_volume_uuid"],
                      let covering = available.first(where: { input in
                          let root = input.registeredPath
                          return input.result.root.volume == oldVolume
                              && scanned.contains(input.result.root.id)
                              && path.hasPrefix(root == "/" ? "/" : root + "/")
                      }), newerByPath[path] == nil, !deferredPaths.contains(path),
                      !removalGuards.contains(LibraryPlaybackStore.permanentRemovalPathKey(path)) else { continue }
                let digest: Data? = row["fingerprint"]
                let possibleSameResource = (row["file_resource_id"] as Data?).map { resource in
                    listedByResource[resource, default: []].filter { entry in
                        entry.root.volume == oldVolume
                            && (entry.file.fingerprint == nil || entry.file.fingerprint == digest)
                    }
                } ?? []
                // A conclusively vacated pathname is no longer a
                // surviving episode, regardless of ambiguous equal bytes
                // elsewhere. Verified, reconciled destinations already have
                // their own media rows and count independently. Preserve
                // detached history for later proven recovery rather than
                // counting it as another physical file. If a matching
                // resource could not be verified/indexed, retain uncertainty.
                let replaced = digest.map { oldDigest in
                    currentByAbsolute[path]?.contains(where: {
                        $0.root.volume == oldVolume && scanned.contains($0.root.id)
                            && $0.file.fingerprint != nil && $0.file.fingerprint != oldDigest
                    }) == true
                    && (try? URL(fileURLWithPath: covering.registeredPath).resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString) == oldVolume
                } == true
                let absent = !listedAbsolutePaths.contains(path)
                    && confirmedAbsent(path, root: covering.registeredPath, expectedVolume: oldVolume)
                let detachedByUnregistration: Bool = row["playback_detached"]
                // Direct playback can turn a detached Library item into
                // standalone history. Its logical item still counts toward
                // enrollment, even though it is no longer flagged detached.
                // Preserve that history but exclude it once the complete
                // same-volume scan confirms that its physical path is gone.
                let absentHistory = absent && (!detachedByUnregistration || !possibleSameResource.isEmpty)
                if (replaced || absentHistory),
                   !possibleSameResource.contains(where: {
                       $0.file.fingerprint == nil || !reconciledPaths.contains($0.absolutePath)
                   }) {
                    if !(row["detached_displaced"] as Bool) {
                        try db.execute(sql: "UPDATE media_file SET detached_displaced=1 WHERE id=?", arguments: [id])
                        displacedIDs.insert(id)
                    }
                    continue
                }
                // If there was no positive replacement, a matching resource
                // remains evidence against purging a possibly moved file.
                guard possibleSameResource.isEmpty else { continue }
                // Only a genuine, conclusively absent unregistered Library
                // file is purged. Displaced and standalone playback history
                // remain available without representing surviving episodes.
                guard detachedByUnregistration, !(row["detached_displaced"] as Bool), absent else { continue }
                purge.append((row["id"], path, row["fingerprint"], row["item_id"]))
            }
            confirmedPurged = try purgeMediaRows(purge, in: db, deferSeriesExpiry: true)
            if !displacedIDs.isEmpty, let state = try? LibraryAutoDeleteState.load(db) {
                for (ruleID, blocks) in state.classificationBlocks ?? [:]
                    where blocks.contains(where: { displacedIDs.contains($0.mediaID) }) {
                    confirmedPurged.rules.insert(ruleID)
                }
            }
        }
        var regroupedSiblings = false
        if fullyObserved && !scanned.isEmpty {
            let verified = Set(reconcilable.map {
                LibraryLocalGroupingStore.SiblingObservation(folderID: $0.root.id, relativePath: $0.file.path)
            })
            let unverified = Set(listed.map {
                LibraryLocalGroupingStore.SiblingObservation(folderID: $0.root.id, relativePath: $0.file.path)
            }).subtracting(verified)
            regroupedSiblings = try LibraryLocalGroupingStore.reconcileSiblingYears(
                observed: verified, unverified: unverified, existingShowIDs: existingShowIDs,
                priorShowsByMediaID: priorShowsByMediaID, in: db)
        }
        for id in scanned {
            try db.execute(sql: "UPDATE library_folder SET last_scan_at = ? WHERE id = ?", arguments: [timestamp, id])
        }
        try db.execute(sql: """
            DELETE FROM item WHERE local_grouping = 1 AND locked = 0 AND provider IS NULL AND match_state != 'manual'
              AND user_hidden = 0 AND user_visibility_updated_at IS NULL
              AND NOT EXISTS (SELECT 1 FROM media_file WHERE item_id = item.id);
            DELETE FROM season WHERE show_id IN (SELECT id FROM show WHERE local_group_key IS NOT NULL AND provider IS NULL)
              AND NOT EXISTS (SELECT 1 FROM item WHERE show_id = season.show_id AND season_number = season.number);
            """)
        if fullyObserved && !scanned.isEmpty {
            // A replacement can leave only synthetic history without a
            // normal missing-file purge. After a complete reconciliation,
            // that history cannot by itself sustain a deletion enrollment.
            let retiredShows = try Int64.fetchAll(db, sql: """
                SELECT DISTINCT i.show_id FROM item i JOIN media_file m ON m.item_id = i.id
                WHERE i.show_id IS NOT NULL AND
                  (m.detached_displaced = 1 OR instr('/' || m.rel_path || '/', '/.vidp-retired/') != 0)
                """)
            confirmedPurged.shows.formUnion(retiredShows)
        }
        try LibraryAutoDeleteState.expireEmptySeriesRules(in: db, affectedShowIDs: confirmedPurged.shows, affectedRuleIDs: confirmedPurged.rules)
        try LibraryAutoDeleteState.purgeUnenrolledOrphanLocalShows(in: db)
        let hasVisibilityDecision = try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM media_file WHERE user_visibility_updated_at IS NOT NULL)
                OR EXISTS(SELECT 1 FROM item WHERE user_visibility_updated_at IS NOT NULL)
                OR EXISTS(SELECT 1 FROM show WHERE user_visibility_updated_at IS NOT NULL)
            """) == true
        if hasVisibilityDecision || regroupedSiblings {
            try LibrarySchema.rebuildSearchIndex(in: db)
        }
        return report
    }

    /// Database-only cleanup shared by conclusive external absence and
    /// explicitly trashed files whose Undo opportunity has ended.
    @discardableResult
    static func purgeMediaRows(_ purge: [(id: Int64, path: String?, fingerprint: Data?, item: Int64?)],
                               in db: Database, deferSeriesExpiry: Bool = false) throws -> (shows: Set<Int64>, rules: Set<String>) {
        guard !purge.isEmpty else { return ([], []) }
        let epoch = try LibraryPlaybackStore.nextObservationRevision(in: db)
        let ids = Set(purge.map { $0.id })
        let items = Set(purge.compactMap { $0.item })
        // Block stale in-flight playback observations from recreating
        // the just-purged file, without ever unlinking anything here.
        for row in purge {
            if let path = row.path {
                try db.execute(sql: """
                    INSERT INTO permanent_removal_path_epoch(path_hash, revision) VALUES (?, ?)
                    ON CONFLICT(path_hash) DO UPDATE SET revision = excluded.revision
                    WHERE excluded.revision > permanent_removal_path_epoch.revision
                    """, arguments: [LibraryPlaybackStore.permanentRemovalPathKey(path), epoch])
                if let fingerprint = row.fingerprint {
                    try db.execute(sql: "DELETE FROM playback_path_identity WHERE path = ? AND fingerprint = ?", arguments: [path, fingerprint])
                }
            }
            try db.execute(sql: """
                INSERT OR IGNORE INTO permanent_removal_revoked_binding(token)
                SELECT token FROM media_playback_binding WHERE media_file_id = ?
                """, arguments: [row.id])
            try db.execute(sql: "DELETE FROM media_file WHERE id = ?", arguments: [row.id])
        }
        var affectedRules: Set<String> = []
        if var state = try? LibraryAutoDeleteState.load(db) {
            affectedRules = state.forgetDeleted(mediaIDs: ids, removedRuleIDs: [])
            state.eligibilityInvalidation = UUID()
            try state.save(db)
        }
        var affectedShows: Set<Int64> = []
        for item in items {
            let row = try Row.fetchOne(db, sql: "SELECT show_id FROM item WHERE id = ?", arguments: [item])
            let showID: Int64? = row?["show_id"]
            if let showID { affectedShows.insert(showID) }
            // Linked file versions share logical metadata. Delete only
            // an item whose last physical file entry was purged.
            try db.execute(sql: """
                DELETE FROM item WHERE id = ? AND NOT EXISTS (SELECT 1 FROM media_file WHERE item_id = ?)
                """, arguments: [item, item])
            if db.changesCount > 0 {
                try db.execute(sql: "DELETE FROM credit WHERE owner_type = 'item' AND owner_id = ?", arguments: [item])
            }
        }
        try db.execute(sql: """
            DELETE FROM season WHERE show_id IN (SELECT id FROM show WHERE local_group_key IS NOT NULL AND provider IS NULL)
              AND NOT EXISTS (SELECT 1 FROM item WHERE show_id = season.show_id AND season_number = season.number)
            """)
        if !deferSeriesExpiry { try LibraryAutoDeleteState.expireEmptySeriesRules(in: db, affectedShowIDs: affectedShows, affectedRuleIDs: affectedRules) }
        try LibraryAutoDeleteState.purgeUnenrolledOrphanLocalShows(in: db)
        // The external-content FTS projection includes linked filenames and
        // item/show metadata. Synchronize it in the same purge transaction.
        try LibrarySchema.rebuildSearchIndex(in: db)
        return (affectedShows, affectedRules)
    }

    private static func confirmedAbsent(_ path: String, root: String, expectedVolume: String?) -> Bool {
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root, isDirectory: &directory), directory.boolValue,
              FileManager.default.isReadableFile(atPath: root) else { return false }
        if let expectedVolume {
            guard (try? URL(fileURLWithPath: root).resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString) == expectedVolume else { return false }
        }
        var node = stat()
        guard lstat(path, &node) != 0 else { return false }
        return errno == ENOENT || errno == ENOTDIR
    }

    // Multiple vacated paths can describe the same verified inode after
    // partial scans. Prefer an established path, or the earliest record
    // when an incomplete scan left every observation provisional.
    private static func preferredMoveSource(_ sources: [Entry], fingerprint: Data?) -> String? {
        guard let fingerprint, sources.allSatisfy({ $0.fingerprint == fingerprint }) else { return nil }
        let established = Set(sources.lazy.filter { !$0.provisional }.map(\.absolutePath))
        if established.isEmpty { return sources.min { $0.id < $1.id }?.absolutePath }
        return established.count == 1 ? established.first : nil
    }

    private static func conflictingFileIdentity(_ old: Entry, _ current: Discovery) -> Bool {
        guard let original = old.identity, let observed = current.identity else { return false }
        return original.volume == observed.volume && original.resource != observed.resource
    }

    private static func contentAgrees(_ old: Entry, _ current: Discovery) -> Bool {
        if let a = old.fingerprint, let b = current.file.fingerprint { return a == b }
        return old.size == nil || old.size == current.file.size
    }

    private static func positivelyMatches(_ old: Entry, _ current: Discovery) -> Bool {
        if let a = old.fingerprint, let b = current.file.fingerprint { return a == b }
        guard let a = old.identity, let b = current.identity else { return false }
        return a == b && contentAgrees(old, current)
    }

    private static func sameOccupant(_ old: Entry, _ current: Discovery) -> Bool {
        guard contentAgrees(old, current) else { return false }
        if let a = old.identity, let b = current.identity {
            // Same bytes may be restored through a replacement or a copy.
            return a == b || (old.fingerprint != nil && old.fingerprint == current.file.fingerprint)
        }
        return true
    }

    static func absorbSamePathAlias(from source: Int64, into target: Int64, in db: Database) throws {
        let evidence = try LibraryAutoDeleteState.classificationEvidenceForSamePathAlias(from: source, into: target, in: db)
        try absorbPlayback(from: source, into: target, in: db)
        try LibraryAutoDeleteState.refreshClassificationAfterVerifiedMove(evidence, mediaID: target, in: db)
    }

    static func absorbPlayback(from provisional: Int64, into original: Int64, in db: Database) throws {
        // The file identity and metadata choice are independent. Preserve the
        // original media ID and established protected assignments. A hidden
        // logical group also wins over an unrelated automatic assignment,
        // but never over an explicitly protected metadata assignment.
        let donorItem = try Int64.fetchOne(db, sql: "SELECT item_id FROM media_file WHERE id = ?", arguments: [provisional])
        let originalItem = try Int64.fetchOne(db, sql: "SELECT item_id FROM media_file WHERE id = ?", arguments: [original])
        try db.execute(sql: """
            WITH donor AS (
                SELECT i.id, m.parsed, m.local_grouping_context,
                       (i.local_grouping = 0 OR i.locked = 1
                              OR i.provider IS NOT NULL OR i.match_state = 'manual') AS protected,
                       (i.user_hidden = 1 OR coalesce(s.user_hidden, 0) = 1) AS hidden
                FROM media_file m JOIN item i ON i.id = m.item_id
                LEFT JOIN show s ON s.id = i.show_id WHERE m.id = ?
            )
            UPDATE media_file AS survivor
            SET (item_id, parsed, local_grouping_context) =
                (SELECT id, parsed, local_grouping_context FROM donor)
            WHERE id = ? AND EXISTS (
                SELECT 1 FROM donor
                WHERE survivor.item_id IS NULL OR (
                    NOT EXISTS (SELECT 1 FROM item i WHERE i.id = survivor.item_id
                      AND (i.local_grouping = 0 OR i.locked = 1 OR i.provider IS NOT NULL OR i.match_state = 'manual'))
                    AND (donor.protected OR (donor.hidden AND NOT EXISTS (
                        SELECT 1 FROM item i LEFT JOIN show s ON s.id = i.show_id
                        WHERE i.id = survivor.item_id AND (i.user_hidden = 1 OR s.user_hidden = 1)
                    )))
                )
            )
            """, arguments: [provisional, original])
        if let survivingItem = try Int64.fetchOne(db, sql: "SELECT item_id FROM media_file WHERE id = ?", arguments: [original]) {
            for (candidate, mediaID) in [(donorItem, provisional), (originalItem, original)] {
                if let candidate, candidate != survivingItem {
                    try LibraryItemVisibilityStore.mergeItemDecision(from: candidate, into: survivingItem, donorMediaID: mediaID, in: db)
                }
            }
        }
        try LibraryPlaybackStore.mergePlayback(from: provisional, into: original, in: db)
    }
}
