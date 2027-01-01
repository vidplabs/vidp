// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// Serializes startup migration, reads and checkpoints off the player thread.
public final class LibraryPlaybackSession: @unchecked Sendable {
    public enum Track: Hashable, Sendable { case audio, subtitle }

    private let queue = DispatchQueue(label: "vidp.library.playback", qos: .utility)
    // A superseded verification may finish its current bounded read, but a
    // second verification never competes for the same disk concurrently.
    private let metadataQueue = DispatchQueue(label: "vidp.library.queue-metadata", qos: .utility)

    public final class MetadataRequest: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        public func cancel() { lock.withLock { cancelled = true } }
        var isCancelled: Bool { lock.withLock { cancelled } }
    }
    private let databaseURL: URL?
    private let defaults: UserDefaults
    // Accessed only on queue.
    private var store: LibraryPlaybackStore?
    private var migrated = false
    private var activePlayback: LibraryPlaybackStore.Binding?

    public init(defaults: UserDefaults = .standard, databaseURL: URL? = nil) {
        self.defaults = defaults
        self.databaseURL = databaseURL
    }

    public func prepare() {
        perform { _ in }
    }

    public func load(paths: [String], completion: @escaping ([String: LibraryPlaybackState]?) -> Void) {
        queue.async {
            let states: [String: LibraryPlaybackState]
            do { states = try self.open().positions(for: paths) }
            catch {
                NSLog("vidp: Library playback state unavailable (%@)", String(describing: type(of: error)))
                DispatchQueue.main.async { completion(nil) }
                return
            }
            DispatchQueue.main.async { completion(states) }
        }
    }

    @discardableResult
    public func loadQueueMetadata(paths: [String], completion: @escaping ([String: ParsedMedia]) -> Void) -> MetadataRequest {
        let request = MetadataRequest()
        queue.async {
            guard !request.isCancelled else { return }
            guard let opened = try? self.open() else {
                DispatchQueue.main.async { if !request.isCancelled { completion([:]) } }
                return
            }
            // Do not delay resume or checkpoint writes with file identity checks.
            self.metadataQueue.async {
                guard !request.isCancelled else { return }
                let result = (try? opened.queueMetadata(for: paths, isCancelled: { request.isCancelled })) ?? [:]
                DispatchQueue.main.async { if !request.isCancelled { completion(result) } }
            }
        }
        return request
    }

    public func beginPlayback(path: String, metadata: ((ParsedMedia?) -> Void)? = nil,
                              completion: @escaping ([String: LibraryPlaybackState]?) -> Void) {
        queue.async {
            self.activePlayback = nil
            guard path.hasPrefix("/") else {
                DispatchQueue.main.async { completion([:]); metadata?(nil) }
                return
            }
            do {
                let opened = try self.open()
                let (binding, state) = try opened.bindPlayback(for: path, captureMetadataIdentity: metadata != nil)
                self.activePlayback = binding
                // Deliver resume/track state before the separate presentation
                // lookup, so even a slow metadata read cannot delay restoration.
                DispatchQueue.main.async { completion(state.map { [path: $0] } ?? [:]) }
                if let metadata {
                    let resolved = try? opened.playerMetadata(for: binding)
                    DispatchQueue.main.async { metadata(resolved) }
                }
            } catch {
                NSLog("vidp: Library playback binding unavailable (%@)", String(describing: type(of: error)))
                DispatchQueue.main.async { completion(nil); metadata?(nil) }
            }
        }
    }

    public func savePosition(path: String, position: Double, duration: Double,
                             autoDeleteChange: (@Sendable () -> Void)? = nil) {
        guard path.hasPrefix("/") else { return }
        perform { store in
            let binding = try self.binding(for: path, in: store)
            let changed = try store.savePosition(for: path, position: position, duration: duration, binding: binding,
                                                 trackAutoDeleteChange: autoDeleteChange != nil)
            if changed { autoDeleteChange?() }
        }
    }

    public func saveTrack(path: String, track: Track, id: Int) {
        guard path.hasPrefix("/") else { return }
        perform { store in
            let binding = try self.binding(for: path, in: store)
            try store.saveTrack(for: path, track: track, id: id, binding: binding)
        }
    }

    private func binding(for path: String, in store: LibraryPlaybackStore) throws -> LibraryPlaybackStore.Binding {
        if let activePlayback, activePlayback.path == path { return activePlayback }
        let (binding, _) = try store.bindPlayback(for: path)
        activePlayback = binding
        return binding
    }

    /// Calls back on the storage queue after all previously submitted work.
    public func flush(completion: @escaping @Sendable () -> Void) {
        queue.async(execute: completion)
    }

    private func perform(_ work: @escaping (LibraryPlaybackStore) throws -> Void) {
        queue.async {
            do { try work(self.open()) }
            catch { NSLog("vidp: Library playback write unavailable (%@)", String(describing: type(of: error))) }
        }
    }

    private func open() throws -> LibraryPlaybackStore {
        let opened: LibraryPlaybackStore
        if let store {
            opened = store
        } else {
            let url = try databaseURL ?? LibraryDatabase.defaultURL()
            // Leave corrupt files intact; opening for playback never rebuilds
            // a database without the Library's saved folder grants.
            try LibraryDatabase.requireNoPendingRecovery(at: url)
            opened = try LibraryPlaybackStore(pool: LibraryDatabase(url: url, migrator: LibrarySchema.migrator).pool)
            store = opened
        }
        if !migrated {
            let values = defaults.dictionaryRepresentation()
            let outcome = try opened.importLegacy(LegacyPlaybackSnapshot(defaults: values) {
                var isDirectory: ObjCBool = false
                let files = FileManager.default
                return files.fileExists(atPath: $0, isDirectory: &isDirectory) && !isDirectory.boolValue
                    && files.isReadableFile(atPath: $0)
            })
            Self.cleanupLegacy(outcome.cleanupKeys, snapshot: values, defaults: defaults)
            if !outcome.cleanupKeys.isEmpty || !outcome.deferred.isEmpty {
                NSLog("vidp: Legacy playback reconciliation: %d imported, %d superseded by SQLite, %d permanently removed, %d deferred",
                      outcome.imported.count, outcome.superseded.count, outcome.permanentlyRemoved.count, outcome.deferred.count)
            }
            migrated = true
        }
        return opened
    }

    /// Only account for the exact numeric snapshot from this defaults suite.
    /// A later value (or non-numeric/Boolean replacement) remains untouched.
    static func cleanupLegacy(_ keys: [String], snapshot: [String: Any], defaults: UserDefaults) {
        for key in keys where LegacyPlaybackSnapshot.sameNumericValue(snapshot[key], defaults.object(forKey: key)) {
            defaults.removeObject(forKey: key)
        }
    }

}
