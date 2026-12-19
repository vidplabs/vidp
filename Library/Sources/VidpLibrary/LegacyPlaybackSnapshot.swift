// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import CoreFoundation
import Foundation

/// A read-only migration plan. The caller must commit the database import
/// before removing the listed defaults keys; constructing a plan changes neither.
struct LegacyPlaybackSnapshot {
    struct Entry: Equatable {
        let path: String
        var position: Double?
        var audioTrackID: Int?
        var subtitleTrackID: Int?
        var sourceKeys: [String] = []
    }

    let entries: [Entry]

    init(defaults: [String: Any], fileExists: (String) -> Bool) {
        var byPath: [String: Entry] = [:]
        for key in defaults.keys.sorted() {
            let parts = key.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, parts[1].hasPrefix("/"),
                  let number = defaults[key] as? NSNumber,
                  CFGetTypeID(number) != CFBooleanGetTypeID() else { continue }
            let path = String(parts[1])
            var entry = byPath[path] ?? Entry(path: path)
            switch parts[0] {
            case "pos":
                let position = number.doubleValue
                guard position.isFinite, position >= 0 else { continue }
                entry.position = position
            case "aid":
                guard let audio = number as? Int, audio > 0 else { continue }
                entry.audioTrackID = audio
            case "sid":
                guard let subtitle = number as? Int, subtitle >= 0 else { continue }
                entry.subtitleTrackID = subtitle
            default: continue
            }
            entry.sourceKeys.append(key)
            byPath[path] = entry
        }
        entries = byPath.values.filter { fileExists($0.path) }.sorted { $0.path < $1.path }
    }
}
