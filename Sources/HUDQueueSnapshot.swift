// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import VidpLibrary

struct HUDQueueSnapshot: Equatable {
    enum Status: String {
        case playing = "Playing now"
        case earlier = "Earlier"
        case upcoming = "Upcoming"
    }

    struct Item: Equatable {
        let path: String
        let status: Status
        let progress: Double?
        let savedPosition: Double?
        let indexedMedia: ParsedMedia?
        var isPlaying: Bool { status == .playing }

        private var name: String { URL(fileURLWithPath: path).lastPathComponent }
        private var media: ParsedMedia { indexedMedia ?? MediaNameParser.parse(filename: name) }

        var title: String {
            let title = media.title
            return title.isEmpty ? (name as NSString).deletingPathExtension : title
        }

        var metadata: String? {
            let parsed = media
            let values = [parsed.metaLine, parsed.episodeTitle].compactMap { $0 }
            return values.isEmpty ? nil : values.joined(separator: " · ")
        }
    }

    let items: [Item]

    init(paths: [String], currentPath: String, progress: [String: Double] = [:],
         savedPositions: [String: Double] = [:], indexedMetadata: [String: ParsedMedia] = [:]) {
        let key = Self.pathIdentity(currentPath)
        if let index = paths.firstIndex(where: { Self.pathIdentity($0) == key }) {
            items = paths.enumerated().map { position, path in
                let status: Status = position == index ? .playing
                    : position < index ? .earlier : .upcoming
                return Item(path: path, status: status, progress: progress[Self.pathIdentity(path)],
                            savedPosition: savedPositions[path], indexedMedia: indexedMetadata[Self.pathIdentity(path)])
            }
        } else {
            items = [Item(path: currentPath, status: .playing, progress: progress[key],
                          savedPosition: savedPositions[currentPath], indexedMedia: indexedMetadata[key])]
        }
    }

    static func pathIdentity(_ path: String) -> String { (path as NSString).standardizingPath }

    var upcomingCount: Int { items.filter { $0.status == .upcoming }.count }
}

/// Verified labels belong to one presentation of the sidebar, not to a
/// persistent path. A closed/reopened queue starts with filename fallback.
final class HUDQueueMetadataPresentation {
    private(set) var values: [String: ParsedMedia] = [:]
    private var generation = UUID()
    private var request: LibraryPlaybackSession.MetadataRequest?

    @discardableResult
    func begin() -> UUID {
        invalidate()
        return generation
    }

    func invalidate() {
        request?.cancel()
        request = nil
        generation = UUID()
        values.removeAll()
    }

    func track(_ request: LibraryPlaybackSession.MetadataRequest, generation: UUID) {
        guard self.generation == generation else { request.cancel(); return }
        self.request = request
    }

    @discardableResult
    func resolve(_ metadata: [String: ParsedMedia], generation: UUID) -> Bool {
        guard self.generation == generation else { return false }
        request = nil
        values.removeAll()
        for (path, media) in metadata { values[HUDQueueSnapshot.pathIdentity(path)] = media }
        return true
    }
}
