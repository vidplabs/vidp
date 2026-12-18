// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

struct HUDQueueSnapshot: Equatable {
    enum Status: String {
        case watched = "Done"
        case playing = "Playing now"
        case earlier = "Earlier"
        case upcoming = "Upcoming"
    }

    struct Item: Equatable {
        let path: String
        let status: Status
        var isPlaying: Bool { status == .playing }

        private var name: String { URL(fileURLWithPath: path).lastPathComponent }
        private var media: ParsedMedia { MediaNameParser.parse(filename: name) }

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

    init(paths: [String], currentPath: String, completed: Set<String> = []) {
        let key = Self.pathIdentity(currentPath)
        if let index = paths.firstIndex(where: { Self.pathIdentity($0) == key }) {
            items = paths.enumerated().map { position, path in
                let status: Status = position == index ? .playing
                    : completed.contains(Self.pathIdentity(path)) ? .watched
                    : position < index ? .earlier : .upcoming
                return Item(path: path, status: status)
            }
        } else {
            items = [Item(path: currentPath, status: .playing)]
        }
    }

    static func pathIdentity(_ path: String) -> String { (path as NSString).standardizingPath }

    var upcomingCount: Int { items.filter { $0.status == .upcoming }.count }
}
