// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// Only departures can queue completion. A successful subsequent open applies it.
struct HUDQueueCompletion {
    private let defaults: UserDefaults
    private let pendingKey = "queue.pendingCompletion90"
    private let completedKey = "queue.completedPaths90"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var completed: Set<String> {
        Set(defaults.stringArray(forKey: completedKey) ?? [])
    }

    func recordDeparture(path: String, position: Double?, duration: Double?, reachedEnd: Bool = false) {
        let qualifies = position.flatMap { position in
            duration.map { duration in
                duration.isFinite && duration > 0 && position.isFinite && position >= duration * 0.90
            }
        } ?? false
        guard reachedEnd || qualifies else { return }
        defaults.set(HUDQueueSnapshot.pathIdentity(path), forKey: pendingKey)
    }

    func applyPendingOnOpen() {
        guard let pending = defaults.string(forKey: pendingKey) else { return }
        var paths = (defaults.stringArray(forKey: completedKey) ?? []).filter { $0 != pending }
        paths.append(pending)
        defaults.set(Array(paths.suffix(500)), forKey: completedKey)
        defaults.removeObject(forKey: pendingKey)
    }
}
