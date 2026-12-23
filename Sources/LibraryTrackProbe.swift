// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import CMPV
import Foundation
import VidpLibrary

typealias LibraryTrackDetails = LibraryFolderStore.TrackMetadata

extension LibraryTrackDetails {
    static func label(language: String?) -> String? {
        let tag = language?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        guard !tag.isEmpty, !["und", "unknown", "zxx", "mul", "mis", "n/a"].contains(tag),
              let name = Locale(identifier: "en").localizedString(forLanguageCode: tag),
              !name.isEmpty, name.lowercased() != tag else { return nil }
        return name
    }

    static func unique(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { seen.insert($0.lowercased()).inserted }
    }
}

/// Bound concurrent local probes across hero and visible episode cards.
actor LibraryTrackProbeGate {
    static let shared = LibraryTrackProbeGate()
    private var active = 0

    func run(_ operation: @Sendable () async -> LibraryTrackDetails?) async -> LibraryTrackDetails? {
        while active >= 2 {
            guard !Task.isCancelled else { return nil }
            do { try await Task.sleep(for: .milliseconds(50)) } catch { return nil }
        }
        guard !Task.isCancelled else { return nil }
        active += 1
        defer { active -= 1 }
        return await operation()
    }
}

/// Separate, paused libmpv instance. No window, audio output, user configuration,
/// external subtitle auto-loading or interaction with the actual player.
enum LibraryTrackProbe {
    static func inspect(_ url: URL) -> LibraryTrackDetails? {
        guard !Task.isCancelled, let handle = mpv_create() else { return nil }
        defer { mpv_terminate_destroy(handle) }
        for (key, value) in [("config", "no"), ("load-scripts", "no"), ("vo", "null"),
                             ("ao", "null"), ("pause", "yes"), ("idle", "yes"), ("sub-auto", "no"), ("audio-file-auto", "no")] {
            guard mpv_set_option_string(handle, key, value) >= 0 else { return nil }
        }
        guard mpv_initialize(handle) >= 0 else { return nil }
        let result = "loadfile".withCString { loadfile in
            url.path.withCString { filename in
                var command: [UnsafePointer<CChar>?] = [loadfile, filename, nil]
                return mpv_command(handle, &command)
            }
        }
        guard result >= 0 else { return nil }
        let deadline = ProcessInfo.processInfo.systemUptime + 2
        while !Task.isCancelled && ProcessInfo.processInfo.systemUptime < deadline {
            guard let event = mpv_wait_event(handle, 0.05)?.pointee else { return nil }
            if event.event_id == MPV_EVENT_FILE_LOADED {
                var count: Int64 = 0
                guard mpv_get_property(handle, "track-list/count", MPV_FORMAT_INT64, &count) >= 0,
                      count >= 0, count <= 10000 else { return nil }
                func string(_ name: String) -> String? {
                    guard let value = mpv_get_property_string(handle, name) else { return nil }
                    defer { mpv_free(value) }
                    return String(cString: value)
                }
                var audio: [String] = [], subtitles: [String] = []
                for index in 0..<count {
                    let prefix = "track-list/\(index)/"
                    guard let type = string(prefix + "type"), type == "audio" || type == "sub" else { continue }
                    guard let label = LibraryTrackDetails.label(language: string(prefix + "lang")) else { continue }
                    if type == "audio" { audio.append(label) } else { subtitles.append(label) }
                }
                var duration: Double = 0
                let hasDuration = mpv_get_property(handle, "duration", MPV_FORMAT_DOUBLE, &duration) >= 0
                return LibraryTrackDetails(audio: LibraryTrackDetails.unique(audio), subtitles: LibraryTrackDetails.unique(subtitles),
                                           duration: hasDuration ? duration : nil)
            }
            if event.event_id == MPV_EVENT_END_FILE || event.event_id == MPV_EVENT_SHUTDOWN { return nil }
        }
        return nil
    }
}
