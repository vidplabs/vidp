// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import GRDB

/// Opt-in rules and pending actions are durable in the Library database, not
/// an OS service. Master consent, a title rule, and canonical watched state
/// are all required before creating a deletion request.
public struct LibraryAutoDeleteEntry: Identifiable, Sendable, Equatable {
    public let id: String
    public let title: String
    public let detail: String
    public let isRule: Bool
    /// Exact persisted parent rule identity, never inferred from a title.
    public let ruleID: String
    public let isSeries: Bool
    /// Present for an individual pending episode of a series only.
    public let episodeLabel: String?
    /// Recorded exact movie file path, retained even while unavailable.
    public let moviePath: String?
}

/// Master opt-in never opts an individual Library title in. Both defaults
/// apply only to future scheduling; an existing pending deadline is immutable.
public struct LibraryAutoDeleteConfiguration: Codable, Equatable, Sendable {
    public let enabled: Bool
    public let delayHours: Int
    public let retainedEpisodes: Int

    public init(enabled: Bool = false, delayHours: Int = 24, retainedEpisodes: Int = 1) {
        self.enabled = enabled
        self.delayHours = delayHours
        self.retainedEpisodes = retainedEpisodes
    }
}

struct LibraryAutoDeleteScope: Codable, Equatable, Sendable {
    let movieID: Int64?
    let showID: Int64?
    let title: String
    let localKey: String?
    let provider: String?
    let providerID: String?
    var isSeries: Bool { showID != nil }
}

/// No bookmark or access grant is duplicated. The exact physical/indexed
/// version is revalidated against the current permission at execution time.
struct LibraryAutoDeleteProof: Codable, Equatable, Sendable {
    let mediaID: Int64
    let folderID: Int64
    let path: String
    let relativePath: String
    let folderPath: String
    let volume: String?
    let size: Int64?
    let mtime: Double?
    let fingerprint: Data?
    let resourceID: Data?
    let identity: LibraryDiskFileIdentity
    let parentIdentity: LibraryDiskNodeIdentity

    init(_ file: LibraryDiskPreparedFile, _ row: LibraryDiskIndexEntry) {
        mediaID = row.id; folderID = row.folderID; path = file.url.path; relativePath = row.relativePath
        folderPath = row.folderPath; volume = row.volume; size = row.size; mtime = row.mtime
        fingerprint = row.fingerprint; resourceID = row.resourceID; identity = file.identity; parentIdentity = file.parentIdentity
    }

    /// Cancel/replay is a decision about one indexed physical version, not its
    /// pathname. A rename must not silently restore consent. This comparison
    /// is only for suppressions; deletion still requires the full proof.
    func matchesSuppressedVersion(_ other: Self) -> Bool {
        mediaID == other.mediaID && fingerprint != nil && fingerprint == other.fingerprint
            && identity.matchesCancellationVersion(other.identity, volume: volume, otherVolume: other.volume)
    }

    /// A playback-open witness may refer to a renamed, not-yet-scanned path.
    /// This withdraws authorization only; it never authorizes an unlink.
    func matchesCancellationWitness(_ witness: LibraryAutoDeleteOpenWitness) -> Bool {
        identity.matchesCancellationVersion(witness.identity, volume: volume, otherVolume: witness.volume)
    }
}

extension LibraryDiskFileIdentity {
    /// st_dev is a mount-instance identifier. On the same proven volume a
    /// reconnect can change it without changing the inode/birth/version.
    /// With no stable volume UUID, only the original exact physical identity
    /// suffices. Never use this relaxed comparison to authorize deletion.
    func matchesCancellationVersion(_ other: Self, volume: String?, otherVolume: String?) -> Bool {
        if let volume, let otherVolume, volume != otherVolume { return false }
        if self == other { return true }
        guard let volume, !volume.isEmpty, volume == otherVolume else { return false }
        return node.inode == other.node.inode
            && node.birthSeconds == other.node.birthSeconds
            && node.birthNanoseconds == other.node.birthNanoseconds
            && size == other.size
            && modifiedSeconds == other.modifiedSeconds
            && modifiedNanoseconds == other.modifiedNanoseconds
    }
}

public struct LibraryAutoDeleteOpenWitness: Sendable, Equatable {
    let path: String
    let identity: LibraryDiskFileIdentity
    let volume: String?

    /// Capture the exact pathname/version at the player's open boundary,
    /// before the asynchronous Library candidate lookup runs.
    public static func capture(path: String) -> Self? {
        let url = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
        guard let identity = try? LibraryDiskPath.fileIdentity(url) else { return nil }
        let volume = try? url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
        return .init(path: url.path, identity: identity, volume: volume)
    }
}

public struct LibraryAutoDeleteCandidate: Sendable, Equatable {
    let scope: LibraryAutoDeleteScope
    let proof: LibraryAutoDeleteProof
    let season: Int?
    let episode: Int?
    public let title: String
    let ruleID: String?
    let configurationGeneration: UUID
    let scopeGeneration: UUID
    public var enabled: Bool { ruleID != nil }
    public let delayHours: Int
    public let retainedEpisodes: Int
    public var isSeries: Bool { scope.isSeries }
    public var scopeTitle: String { scope.title }
    public func matches(_ witness: LibraryAutoDeleteOpenWitness) -> Bool {
        proof.path == witness.path && proof.identity == witness.identity
    }
}

public struct LibraryAutoDeleteRunResult: Sendable {
    public let changed: Bool
    public let deletedPaths: [String]
    public let warnings: [String]
}

struct LibraryAutoDeleteState: Codable, Equatable, Sendable {
    struct Rule: Codable, Equatable, Sendable {
        let id: String
        let scope: LibraryAutoDeleteScope
        let movieProof: LibraryAutoDeleteProof?
        let delayHours: Int
        let gap: Int
        // The durable opt-in may have no pending deadline yet. Record an
        // explicit folder unregistration separately from ordinary renames.
        var needsFolderRebind: Bool? = nil
    }
    struct Eligibility: Codable, Equatable, Sendable {
        let ruleID: String
        let proof: LibraryAutoDeleteProof
        let season: Int?
        let episode: Int?
        let title: String
        let eligibleAt: Date
        // The known completed boundaries when the terminal retention exception applied.
        var completionEnds: [Int: Int]? = nil
    }
    struct Pending: Codable, Equatable, Sendable {
        let id: String
        var eligibility: Eligibility
        let due: Date
        var detail: String?
        var blocked = false
        var executing = false
        var retryAfter: Date?
        // Explicit folder unregistration suspends, rather than cancels, this
        // exact pending request. Old JSON decodes nil.
        var pausedForUnregisteredFolder: Bool? = nil
    }
    /// A rule-confirmed completed unlink, not watch history or a file/path
    /// tombstone. The exact live rows always override these coordinates.
    struct DeletedEpisode: Codable, Hashable, Sendable {
        let season: Int
        let episode: Int
    }
    /// A previously registered episode explicitly classified as Other is
    /// still a known missing prerequisite for its enrolled rule. It is not
    /// proof of a successful automatic deletion or a new season beginning.
    struct ClassificationBlock: Codable, Hashable, Sendable {
        let mediaID: Int64
        let season: Int?
        let episode: Int?
        // Optional for decoding old records that did not prove an association.
        var overrideGroup: String? = nil
        var addedAt: Double? = nil
        var fingerprint: Data? = nil
        var resourceID: Data? = nil

        private static func isRetiredPath(_ path: String) -> Bool {
            path.split(separator: "/").contains(".vidp-retired")
        }

        func hasSurvivingEvidence(in db: Database, allowDisplacedHistory: Bool = false) throws -> Bool {
            guard let overrideGroup, let addedAt,
                  let row = try Row.fetchOne(db, sql: """
                    SELECT m.added_at, m.fingerprint, m.file_resource_id, m.folder_id, m.rel_path,
                           m.playback_detached, m.detached_displaced, i.user_other_override, i.user_other_override_group
                    FROM media_file m JOIN item i ON i.id = m.item_id WHERE m.id = ?
                    """, arguments: [mediaID]),
                  !Self.isRetiredPath(row["rel_path"]),
                  allowDisplacedHistory || !(row["detached_displaced"] as Bool),
                  (row["added_at"] as Double) == addedAt,
                  (row["fingerprint"] as Data?) == fingerprint,
                  (row["file_resource_id"] as Data?) == resourceID else { return false }
            // A reset performed outside a registered folder cannot re-infer
            // the episode yet. Direct playback may have converted a detached
            // record to standalone history, but its original classification
            // association still has the same media ID, creation time, and
            // file evidence. Retain that association until regrouping; the
            // displacement guard above distinguishes confirmed loss from
            // uncertainty, independently of the playback bookkeeping flag.
            if row["user_other_override"] as Bool {
                return (row["user_other_override_group"] as String?) == overrideGroup
            }
            return (row["folder_id"] as Int64?) == nil
                && ((row["playback_detached"] as Bool) || fingerprint != nil)
        }
    }
    struct Suppression: Codable, Equatable, Sendable {
        let ruleID: String
        let proof: LibraryAutoDeleteProof
        let positionClock: Double?
    }
    // The earlier experimental rules required natural completion; silently
    // broadening that authorization to manual watched flags is unsafe.
    private static let key = "auto-delete-after-watching-v3"
    private static let previousKeys = ["auto-delete-after-watching-v1", "auto-delete-after-watching-v2"]
    var configuration = LibraryAutoDeleteConfiguration()
    var configurationGeneration = UUID()
    var scopeGenerations: [String: UUID] = [:]
    var rules: [Rule] = []
    var suppressions: [Suppression] = []
    var pending: [Pending] = []
    // Optional for backward decoding of existing persisted scheduler records.
    var eligibilityInvalidation: UUID? = nil
    // Rule UUID -> season/episode slots successfully unlinked by that rule.
    // Nil decodes existing scheduler records conservatively (no known gaps).
    var deletedEpisodes: [String: Set<DeletedEpisode>]? = nil
    // Only withdrawal/ordering evidence, scoped to the exact enrolled rule.
    // Older records decode nil without creating any new authorization.
    var classificationBlocks: [String: Set<ClassificationBlock>]? = nil
    // The lowest indexed episode ever observed for each season of this rule.
    // It conveys no permission to cross a missing slot; only a rule-confirmed
    // deletion receipt can do that. Optional for older scheduler records.
    var seasonStarts: [String: [Int: Int]]? = nil
    // A known trailing episode cannot disappear and manufacture completion.
    var seasonEnds: [String: [Int: Int]]? = nil

    mutating func rememberSeasonStart(ruleID: String, season: Int, episode: Int) {
        guard season > 0, episode > 0 else { return }
        if seasonEnds == nil { seasonEnds = [:] }
        let last = max(episode, seasonEnds?[ruleID]?[season] ?? episode)
        seasonEnds?[ruleID, default: [:]][season] = last
        let previous = seasonStarts?[ruleID]?[season]
        guard previous.map({ episode < $0 }) ?? true else { return }
        if seasonStarts == nil { seasonStarts = [:] }
        seasonStarts?[ruleID, default: [:]][season] = episode
    }

    func deletedEpisodeNumbers(for ruleID: String) -> [Int: Set<Int>] {
        let slots = deletedEpisodes?[ruleID] ?? []
        return Dictionary(grouping: slots, by: \.season).mapValues { Set($0.map(\.episode)) }
    }

    mutating func recordDeletedEpisode(_ eligibility: Eligibility) {
        guard configuration.enabled,
              rules.contains(where: { $0.id == eligibility.ruleID && $0.scope.isSeries }),
              let season = eligibility.season, season > 0,
              let episode = eligibility.episode, episode > 0 else { return }
        if deletedEpisodes == nil { deletedEpisodes = [:] }
        deletedEpisodes?[eligibility.ruleID, default: []].insert(.init(season: season, episode: episode))
    }


    static func load(_ db: Database) throws -> Self {
        guard let encoded = try String.fetchOne(db, sql: "SELECT value FROM settings_kv WHERE key = ?", arguments: [key]) else { return .init() }
        return try JSONDecoder().decode(Self.self, from: Data(encoded.utf8))
    }
    func save(_ db: Database) throws {
        let encoded = String(decoding: try JSONEncoder().encode(self), as: UTF8.self)
        try db.execute(sql: "INSERT INTO settings_kv(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value", arguments: [Self.key, encoded])
        for key in Self.previousKeys { try db.execute(sql: "DELETE FROM settings_kv WHERE key = ?", arguments: [key]) }
    }

    mutating func setMasterEnabled(_ enabled: Bool) {
        if configuration.enabled != enabled { configurationGeneration = UUID() }
        configuration = .init(enabled: enabled, delayHours: configuration.delayHours, retainedEpisodes: configuration.retainedEpisodes)
        if !enabled {
            rules.removeAll(); suppressions.removeAll(); pending.removeAll(); scopeGenerations.removeAll()
            deletedEpisodes = nil
            classificationBlocks = nil
            seasonStarts = nil
            seasonEnds = nil
        }
    }

    mutating func setDefaults(delayHours: Int, retainedEpisodes: Int) {
        guard configuration.delayHours != delayHours || configuration.retainedEpisodes != retainedEpisodes else { return }
        configuration = .init(enabled: configuration.enabled, delayHours: delayHours, retainedEpisodes: retainedEpisodes)
        configurationGeneration = UUID()
        // Requests that remain eligible keep their original deadlines. Any
        // newly eligible request gets a full delay under the new configuration.
        rules = rules.map { .init(id: $0.id, scope: $0.scope, movieProof: $0.movieProof,
                                  delayHours: delayHours, gap: retainedEpisodes) }
    }

    private func scopeKey(_ scope: LibraryAutoDeleteScope) -> String {
        scope.showID.map { "show:\($0)" } ?? "movie:\(scope.movieID ?? -1)"
    }
    func scopeGeneration(_ scope: LibraryAutoDeleteScope) -> UUID {
        scopeGenerations[scopeKey(scope)] ?? configurationGeneration
    }
    mutating func advanceScopeGeneration(_ scope: LibraryAutoDeleteScope) {
        scopeGenerations[scopeKey(scope)] = UUID()
    }
    mutating func disable(_ ruleID: String) {
        if let rule = rules.first(where: { $0.id == ruleID }) { advanceScopeGeneration(rule.scope) }
        rules.removeAll { $0.id == ruleID }
        suppressions.removeAll { $0.ruleID == ruleID }
        pending.removeAll { $0.eligibility.ruleID == ruleID }
        deletedEpisodes?.removeValue(forKey: ruleID)
        if deletedEpisodes?.isEmpty == true { deletedEpisodes = nil }
        classificationBlocks?.removeValue(forKey: ruleID)
        if classificationBlocks?.isEmpty == true { classificationBlocks = nil }
        seasonStarts?.removeValue(forKey: ruleID)
        if seasonStarts?.isEmpty == true { seasonStarts = nil }
        seasonEnds?.removeValue(forKey: ruleID)
        if seasonEnds?.isEmpty == true { seasonEnds = nil }
    }
    mutating func cancel(_ id: String, positionClock: Double? = nil, suppress: Bool = false) {
        if let rule = rules.first(where: { $0.id == id }) { disable(rule.id); return }
        if let request = pending.first(where: { $0.id == id }) {
            if suppress { suppressRequest(request, positionClock: positionClock) }
            else { pending.removeAll { $0.id == id } }
        }
    }
    mutating func suppressRequest(_ request: Pending, positionClock: Double?) {
        // Cancel/replay withdraws every nonexecuting request targeting the
        // same physical indexed version, even if an older build queued it
        // more than once with different path or parent proofs. An uncertain
        // interrupted unlink marker remains until it is explicitly canceled.
        let matches = pending.filter {
            $0.id == request.id || (!$0.executing && $0.eligibility.proof.matchesSuppressedVersion(request.eligibility.proof))
        }
        for match in matches {
            let e = match.eligibility
            suppressions.removeAll { $0.ruleID == e.ruleID && $0.proof.matchesSuppressedVersion(e.proof) }
            suppressions.append(.init(ruleID: e.ruleID, proof: e.proof, positionClock: positionClock))
        }
        let ids = Set(matches.map(\.id))
        pending.removeAll { ids.contains($0.id) }
    }
    /// Local numeric row IDs can be recycled when an older build drops an
    /// orphaned show. Enrollment belongs to the exact stable grouping key or
    /// provider identity, never whichever show now occupies that row ID.
    private static func stableSeriesRows(_ scope: LibraryAutoDeleteScope, in db: Database) throws -> [Row] {
        guard scope.isSeries,
              scope.localKey.map({ !$0.isEmpty }) == true
                || (scope.provider.map({ !$0.isEmpty }) == true && scope.providerID.map({ !$0.isEmpty }) == true) else { return [] }
        return try Row.fetchAll(db, sql: """
            SELECT id, title, local_group_key, provider, provider_id FROM show
            WHERE local_group_key IS ? AND provider IS ? AND provider_id IS ?
            """, arguments: [scope.localKey, scope.provider, scope.providerID])
    }

    private static func stableSeriesRow(_ scope: LibraryAutoDeleteScope, in db: Database) throws -> Row? {
        let matches = try stableSeriesRows(scope, in: db)
        return matches.count == 1 ? matches.first : nil
    }

    /// Recover a persisted enrollment if the original full identity uniquely
    /// resolves to a different row. Keep historical ordering evidence and
    /// cancel/replay suppressions. Preserve the original request and deadline
    /// for episodes still belonging to that exact series. The scheduler must
    /// revalidate the full physical proof and current eligibility before unlink.
    /// Never resolve by title alone, adopt an unrelated reused ID, or merge
    /// multiple independent authorizations for a single identity.
    static func repairSeriesBindings(in db: Database) throws {
        guard var state = try? load(db), state.configuration.enabled else { return }
        let original = state
        let resolutions = try state.rules.compactMap { rule -> (Rule, LibraryAutoDeleteScope)? in
            guard let row = try stableSeriesRow(rule.scope, in: db) else { return nil }
            return (rule, .init(movieID: nil, showID: row["id"], title: row["title"],
                                localKey: row["local_group_key"], provider: row["provider"], providerID: row["provider_id"]))
        }
        let counts = Dictionary(grouping: resolutions, by: { $0.1.showID }).mapValues(\.count)
        for (rule, resolved) in resolutions where rule.scope != resolved && counts[resolved.showID] == 1 {
            guard let index = state.rules.firstIndex(where: { $0.id == rule.id }) else { continue }
            state.advanceScopeGeneration(rule.scope)
            state.advanceScopeGeneration(resolved)
            state.rules[index] = .init(id: rule.id, scope: resolved, movieProof: nil, delayHours: rule.delayHours, gap: rule.gap)
            if rule.scope.showID != resolved.showID {
                // A recycled numeric ID may also have produced requests for
                // another show. Only retain requests whose indexed episode
                // still belongs to the recovered series with the same coordinates.
                // Never rewrite the physical proof or original eligibility clock.
                let currentEpisodes = try Row.fetchAll(db, sql: """
                    SELECT m.id, i.season_number, i.episode_number
                    FROM media_file m JOIN item i ON i.id = m.item_id
                    WHERE i.kind = 'episode' AND i.show_id = ?
                    """, arguments: [resolved.showID])
                let byMediaID = Dictionary(uniqueKeysWithValues: currentEpisodes.map { ($0["id"] as Int64, $0) })
                state.pending.removeAll { request in
                    guard request.eligibility.ruleID == rule.id, !request.executing else { return false }
                    let entry = request.eligibility
                    guard let row = byMediaID[entry.proof.mediaID] else { return true }
                    return (row["season_number"] as Int?) != entry.season
                        || (row["episode_number"] as Int?) != entry.episode
                }
            }
        }
        if state != original {
            state.eligibilityInvalidation = UUID()
            try state.save(db)
        }
    }

    func enrolledSeriesRuleIDs(forShowID id: Int64, in db: Database) throws -> Set<String> {
        guard configuration.enabled else { return [] }
        return try Set(rules.compactMap { rule in
            guard let row = try Self.stableSeriesRow(rule.scope, in: db), (row["id"] as Int64) == id else { return nil }
            return rule.id
        })
    }

    func preservesOrphanShow(_ id: Int64, in db: Database) throws -> Bool {
        try !enrolledSeriesRuleIDs(forShowID: id, in: db).isEmpty
    }

    /// The v18 migration runs before a new scan can attach old consent to a
    /// download. An older explicit Other override retained its original
    /// stored parser evidence, but not the rule association. Recover only
    /// uniquely matching canonical local keys; never guess a provider ID,
    /// a repurposed/suffixed grouping key or an ambiguous yearless identity.
    static func recoverLegacyClassificationAssociations(in db: Database) throws {
        guard var state = try? load(db), state.configuration.enabled else { return }
        let previous = state
        let rules = state.rules.filter { $0.scope.isSeries && $0.scope.provider == nil && $0.scope.providerID == nil }
        guard !rules.isEmpty else { return }
        let shows = try Row.fetchAll(db, sql: "SELECT local_group_key, year FROM show WHERE local_group_key IS NOT NULL")
        let rows = try Row.fetchAll(db, sql: """
            SELECT m.id, m.added_at, m.fingerprint, m.file_resource_id, m.parsed, m.local_grouping_context,
                   i.user_other_override_group
            FROM media_file m JOIN item i ON i.id = m.item_id
            WHERE i.kind = 'other' AND i.user_other_override = 1 AND i.user_other_override_group IS NOT NULL
              AND m.parsed IS NOT NULL AND m.local_grouping_context IS NOT NULL AND m.fingerprint IS NOT NULL
              AND instr('/' || m.rel_path || '/', '/.vidp-retired/') = 0
            """)
        for row in rows {
            let mediaID: Int64 = row["id"]
            guard !(state.classificationBlocks ?? [:]).values.contains(where: { $0.contains(where: { $0.mediaID == mediaID }) }),
                  let identity = LibraryLocalGroupingStore.legacyEpisodeIdentity(parsed: row["parsed"], context: row["local_grouping_context"]) else { continue }
            let candidates = rules.filter { $0.scope.localKey == identity.key }
            guard candidates.count == 1, let rule = candidates.first else { continue }
            let competingShow = shows.contains { show in
                let key: String = show["local_group_key"], year: Int? = show["year"]
                guard key.hasPrefix(identity.titlePrefix) else { return false }
                if key == identity.key { return year != identity.year }
                return identity.year == nil || year == nil || year == identity.year || key.hasPrefix(identity.key + "\\u{0}")
            }
            let competingRule = rules.contains { other in
                guard let key = other.scope.localKey, key != identity.key, key.hasPrefix(identity.titlePrefix) else { return false }
                return identity.year == nil || key == identity.titlePrefix || key.hasPrefix(identity.titlePrefix + "\\u{0}") || key.hasPrefix(identity.key + "\\u{0}")
            }
            guard !competingShow, !competingRule else { continue }
            if state.classificationBlocks == nil { state.classificationBlocks = [:] }
            state.classificationBlocks?[rule.id, default: []].insert(.init(mediaID: mediaID,
                season: identity.season, episode: identity.episode, overrideGroup: row["user_other_override_group"],
                addedAt: row["added_at"], fingerprint: row["fingerprint"], resourceID: row["file_resource_id"]))
        }
        if state != previous { state.eligibilityInvalidation = UUID(); try state.save(db) }
    }

    // Capture the original association before verified move reconciliation
    // can absorb aliases or temporarily retire an occupied source pathname.
    static func classificationEvidenceForVerifiedMove(mediaIDs: Set<Int64>, in db: Database)
        throws -> [String: Set<ClassificationBlock>] {
        guard !mediaIDs.isEmpty, let state = try? load(db),
              let blocks = state.classificationBlocks else { return [:] }
        var evidence: [String: Set<ClassificationBlock>] = [:]
        for (ruleID, entries) in blocks {
            let verified = try entries.filter {
                guard mediaIDs.contains($0.mediaID) else { return false }
                return try $0.hasSurvivingEvidence(in: db, allowDisplacedHistory: true)
            }
            if !verified.isEmpty { evidence[ruleID] = verified }
        }
        return evidence
    }

    // Overlapping registrations and standalone imports can represent the
    // same physical pathname with separate media IDs. Transfer an existing
    // classification association only when the stored observations agree
    // and there is no conflicting volume or resource identity.
    static func classificationEvidenceForSamePathAlias(from source: Int64, into target: Int64, in db: Database)
        throws -> [String: Set<ClassificationBlock>] {
        guard source != target, try Bool.fetchOne(db, sql: """
            WITH observations AS (
                SELECT m.id, m.fingerprint, m.size, m.mtime, m.file_resource_id,
                    coalesce(f.volume_uuid, m.detached_volume_uuid) AS volume,
                    CASE WHEN m.folder_id IS NULL THEN m.rel_path
                         ELSE rtrim(f.last_known_path, '/') || '/' || m.rel_path END AS path
                FROM media_file m LEFT JOIN library_folder f ON f.id = m.folder_id
                WHERE m.id IN (?, ?)
            )
            SELECT EXISTS(SELECT 1 FROM observations a JOIN observations b ON a.id != b.id
                WHERE a.path=b.path AND a.fingerprint=b.fingerprint AND a.size=b.size AND a.mtime=b.mtime
                  AND (a.volume IS NULL OR b.volume IS NULL OR a.volume=b.volume)
                  AND (a.file_resource_id IS NULL OR b.file_resource_id IS NULL OR a.file_resource_id=b.file_resource_id))
            """, arguments: [source, target]) == true else { return [:] }
        return try classificationEvidenceForVerifiedMove(mediaIDs: [source], in: db)
    }

    // Only preserve an already-proven association after reconciliation; the
    // destination must retain that exact override group and file fingerprint.
    static func refreshClassificationAfterVerifiedMove(_ evidence: [String: Set<ClassificationBlock>],
                                                        mediaID: Int64, in db: Database) throws {
        guard !evidence.isEmpty, var state = try? load(db),
              let row = try Row.fetchOne(db, sql: """
                SELECT m.added_at, m.fingerprint, m.file_resource_id, i.user_other_override_group
                FROM media_file m JOIN item i ON i.id = m.item_id
                WHERE m.id = ? AND i.user_other_override = 1
                """, arguments: [mediaID]) else { return }
        let previous = state
        for (ruleID, verified) in evidence {
            guard var entries = state.classificationBlocks?[ruleID] else { continue }
            for block in verified where entries.contains(block) {
                guard let fingerprint = block.fingerprint, (row["fingerprint"] as Data?) == fingerprint,
                      let group = block.overrideGroup, (row["user_other_override_group"] as String?) == group else { continue }
                let moved = ClassificationBlock(mediaID: mediaID, season: block.season, episode: block.episode,
                    overrideGroup: group, addedAt: row["added_at"], fingerprint: fingerprint, resourceID: row["file_resource_id"])
                guard try moved.hasSurvivingEvidence(in: db) else { continue }
                entries.remove(block)
                entries.insert(moved)
            }
            state.classificationBlocks?[ruleID] = entries
        }
        if state != previous {
            state.eligibilityInvalidation = UUID()
            try state.save(db)
        }
    }

    /// Called after confirmed file purges (and once during upgrade for legacy
    /// empty enrollments). Retain rules while any indexed version survives,
    /// including offline, hidden, ignored and detached rows. A grouping repair
    /// or partial scan alone is not a confirmed deletion.
    static func expireEmptySeriesRules(in db: Database, affectedShowIDs: Set<Int64>? = nil,
                                       affectedRuleIDs: Set<String> = []) throws {
        if affectedShowIDs?.isEmpty == true, affectedRuleIDs.isEmpty { return }
        try repairSeriesBindings(in: db)
        guard var state = try? load(db), state.configuration.enabled else { return }
        let previous = state
        for rule in previous.rules where rule.scope.isSeries {
            let matches = try stableSeriesRows(rule.scope, in: db)
            let ids = matches.map { $0["id"] as Int64 }
            guard affectedShowIDs == nil || affectedRuleIDs.contains(rule.id)
                    || ids.contains(where: { affectedShowIDs?.contains($0) == true }) else { continue }
            // A missing stable show is not an ambiguous match. In particular
            // old orphan purges can leave no show at all; never let such an
            // authorization attach to a newly downloaded episode. If more
            // than one row matches, preserve existing physical evidence
            // without reattaching to any one of the ambiguous identities.
            var retainedEpisode = false
            for id in ids {
                if try Bool.fetchOne(db, sql: """
                    SELECT EXISTS(SELECT 1 FROM item i JOIN media_file m ON m.item_id = i.id
                                  WHERE i.show_id = ? AND m.detached_displaced = 0
                                    AND instr('/' || m.rel_path || '/', '/.vidp-retired/') = 0)
                    """, arguments: [id]) == true {
                    retainedEpisode = true
                    break
                }
            }
            guard !retainedEpisode else { continue }
            let blocks = previous.classificationBlocks?[rule.id] ?? []
            guard try !blocks.contains(where: { try $0.hasSurvivingEvidence(in: db) }) else { continue }
            state.disable(rule.id)
        }
        if state != previous {
            state.eligibilityInvalidation = UUID()
            try state.save(db)
        }
    }

    static func purgeUnenrolledOrphanLocalShows(in db: Database) throws {
        try repairSeriesBindings(in: db)
        guard let state = try? load(db) else { return }
        let ids = try Int64.fetchAll(db, sql: """
            SELECT id FROM show WHERE local_group_key IS NOT NULL AND provider IS NULL
              AND user_hidden = 0 AND user_visibility_updated_at IS NULL
              AND NOT EXISTS (SELECT 1 FROM item WHERE show_id = show.id)
            """)
        for id in ids where try !state.preservesOrphanShow(id, in: db) {
            try db.execute(sql: "DELETE FROM show WHERE id = ?", arguments: [id])
        }
    }

    @discardableResult
    mutating func forgetDeleted(mediaIDs: Set<Int64>, removedRuleIDs: Set<String>) -> Set<String> {
        for rule in rules.filter({ rule in
            rule.movieProof.map { mediaIDs.contains($0.mediaID) } == true || removedRuleIDs.contains(rule.id)
        }) { disable(rule.id) }
        suppressions.removeAll { mediaIDs.contains($0.proof.mediaID) }
        pending.removeAll { mediaIDs.contains($0.eligibility.proof.mediaID) }
        var affected: Set<String> = []
        if let blocks = classificationBlocks {
            var remaining: [String: Set<ClassificationBlock>] = [:]
            for (ruleID, entries) in blocks {
                let retained = entries.filter { !mediaIDs.contains($0.mediaID) }
                if retained.count != entries.count { affected.insert(ruleID) }
                if !retained.isEmpty { remaining[ruleID] = retained }
            }
            classificationBlocks = remaining.isEmpty ? nil : remaining
        }
        return affected
    }

    func entries() -> [LibraryAutoDeleteEntry] {
        guard configuration.enabled else { return [] }
        let pendingRuleIDs = Set(pending.map { $0.eligibility.ruleID })
        let ruleRows = rules.map { rule in
            let isScheduled = pendingRuleIDs.contains(rule.id)
            let delay = "\(rule.delayHours) \(rule.delayHours == 1 ? "hour" : "hours")"
            let detail: String
            if rule.scope.isSeries {
                let status = isScheduled ? "Future requests: " : "No episodes scheduled · "
                let buffer = "Retain \(rule.gap) completed \(rule.gap == 1 ? "episode" : "episodes")"
                detail = "\(status)\(rule.delayHours)-hour delay starts once watched and eligible · \(buffer) until the watched local sequence reaches its last episode"
            } else if isScheduled {
                // The pending row owns its actual deadline or hold reason;
                // changing global defaults must not misdescribe that deadline.
                detail = ""
            } else {
                // Unwatched, unavailable, changed identity, or replay
                // suppression all legitimately leave a rule unscheduled.
                detail = "Not scheduled · Deletes \(delay) after it is watched and eligible"
            }
            return LibraryAutoDeleteEntry(id: rule.id, title: rule.scope.title, detail: detail, isRule: true, ruleID: rule.id, isSeries: rule.scope.isSeries, episodeLabel: nil,
                                          moviePath: rule.movieProof?.path)
        }
        let pendingRows = pending.map { p in
            let status = p.executing ? "Previous deletion may have been interrupted; verify the file and cancel this request."
                : p.detail ?? "Due \(p.due.formatted(date: .abbreviated, time: .shortened)) · waits until playback and scanning are idle"
            let episodeLabel: String?
            if let season = p.eligibility.season, let episode = p.eligibility.episode {
                episodeLabel = "Season \(season) · Episode \(episode)"
            } else { episodeLabel = nil }
            return LibraryAutoDeleteEntry(id: p.id, title: p.eligibility.title, detail: status, isRule: false,
                                          ruleID: p.eligibility.ruleID, isSeries: p.eligibility.season != nil, episodeLabel: episodeLabel,
                                          moviePath: p.eligibility.season == nil ? p.eligibility.proof.path : nil)
        }
        return ruleRows + pendingRows
    }
}
