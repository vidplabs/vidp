// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

enum HUDPlaylistOrdering {
    private struct Series: Hashable {
        let title: String
        let year: Int?
    }

    private struct Episode {
        let filename: String
        let season: Int
        let number: Int
        let originalOrder: Int
    }

    /// Keep regular files in Finder-style order. Replace each recognized series
    /// at its first position with that series's episodes in playback order.
    static func folderOrder(_ filenames: [String]) -> [String] {
        let natural = filenames.sorted { lhs, rhs in
            let order = lhs.localizedStandardCompare(rhs)
            return order == .orderedSame ? lhs < rhs : order == .orderedAscending
        }
        var groups: [Series: [Episode]] = [:]
        var seriesForFilename: [String: Series] = [:]
        for (position, name) in natural.enumerated() {
            let media = MediaNameParser.parse(filename: name)
            guard let season = media.season, let number = media.episode, !media.title.isEmpty else { continue }
            let title = media.title.folding(options: [.caseInsensitive, .diacriticInsensitive],
                                            locale: Locale(identifier: "en_US_POSIX"))
            let series = Series(title: title, year: media.year)
            seriesForFilename[name] = series
            groups[series, default: []].append(Episode(filename: name, season: season, number: number,
                                                       originalOrder: position))
        }
        var seen = Set<Series>()
        var result: [String] = []
        for name in natural {
            guard let series = seriesForFilename[name], let group = groups[series] else {
                result.append(name)
                continue
            }
            if seen.insert(series).inserted {
                result.append(contentsOf: group.sorted {
                    ($0.season, $0.number, $0.originalOrder) < ($1.season, $1.number, $1.originalOrder)
                }.map(\.filename))
            }
        }
        return result
    }
}


/// Keep the source selection, rather than a stale flattening of its directories.
enum HUDPlaylistSource {
    case file(String)
    case folder(String)

    init?(path: String) {
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &directory) else { return nil }
        self = directory.boolValue ? .folder(path) : .file(path)
    }

    static func resolveSelection(_ requestedPaths: [String]) -> (sources: [Self], explicit: [Self]?) {
        let sources = requestedPaths.compactMap { Self(path: $0) }
        // Missing items must not turn an explicit multi-file request into folder playback.
        if requestedPaths.count == 1, sources.count == 1, case .file = sources[0] {
            return (sources, nil)
        }
        return (sources, sources)
    }

    static func isFile(_ path: String) -> Bool {
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &directory) && !directory.boolValue
    }

    /// A Library series already validated each entry off the main actor.
    /// Preserve this session's order without re-statting the entire series
    /// on HUD layout/queue refresh. Actual playback still validates its target.
    static func prevalidatedFilePaths(from sources: [Self]) -> [String] {
        var seen = Set<String>()
        return sources.compactMap { source in
            guard case .file(let path) = source, seen.insert(HUDQueueSnapshot.pathIdentity(path)).inserted else { return nil }
            return path
        }
    }

    static func paths(from sources: [Self], extensions: Set<String>, retaining current: String? = nil) -> [String] {
        let currentKey = current.map(HUDQueueSnapshot.pathIdentity)
        var seen = Set<String>()
        return sources.flatMap { source -> [String] in
            switch source {
            case .file(let path):
                return isFile(path) || HUDQueueSnapshot.pathIdentity(path) == currentKey ? [path] : []
            case .folder(let directory):
                let parent = directory as NSString
                var files = ((try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? [])
                    .filter { extensions.contains(($0 as NSString).pathExtension.lowercased()) }
                    .filter { isFile(parent.appendingPathComponent($0)) }
                // An already-loaded file can keep playing after it is moved.
                // Keep that row as the navigation anchor, not as a playable candidate.
                if let currentKey,
                   (currentKey as NSString).deletingLastPathComponent == HUDQueueSnapshot.pathIdentity(directory) {
                    let name = (currentKey as NSString).lastPathComponent
                    if !files.contains(name) { files.append(name) }
                }
                return HUDPlaylistOrdering.folderOrder(files).map { parent.appendingPathComponent($0) }
            }
        }.filter { seen.insert(HUDQueueSnapshot.pathIdentity($0)).inserted }
    }
}
