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
