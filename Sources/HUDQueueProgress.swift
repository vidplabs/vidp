// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// Playlist progress stays separate from resume position, which resets at EOF.
struct HUDQueueProgress {
    private let defaults: UserDefaults
    private let key = "queue.playbackProgress"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var fractions: [String: Double] { defaults.dictionary(forKey: key) as? [String: Double] ?? [:] }

    static func fraction(position: Double?, duration: Double?) -> Double? {
        guard let position, position.isFinite, position >= 0,
              let duration, duration.isFinite, duration > 0 else { return nil }
        return min(1, position / duration)
    }

    func recordDeparture(path: String, position: Double?, duration: Double?, reachedEnd: Bool = false) {
        guard let progress = reachedEnd ? 1 : Self.fraction(position: position, duration: duration) else { return }
        var values = fractions
        values[HUDQueueSnapshot.pathIdentity(path)] = progress
        defaults.set(values, forKey: key)
    }
}
