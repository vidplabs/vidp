// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import CMPV
import Darwin
import Foundation

enum HUDQueueDurationProbe {
    // AVFoundation handles common formats. This isolated fallback has no video,
    // audio, user config, or scripts and never touches the active player.
    static func measure(_ path: String) -> Double? {
        guard let handle = mpv_create() else { return nil }
        defer { mpv_terminate_destroy(handle) }
        for (key, value) in [
            ("config", "no"), ("load-scripts", "no"), ("vo", "null"), ("ao", "null"),
            ("pause", "yes"), ("idle", "yes"), ("sub-auto", "no")
        ] {
            guard mpv_set_option_string(handle, key, value) >= 0 else { return nil }
        }
        guard mpv_initialize(handle) >= 0 else { return nil }
        let allocated = ["loadfile", path].map { strdup($0) }
        defer { for pointer in allocated { free(pointer) } }
        guard allocated.allSatisfy({ $0 != nil }) else { return nil }
        var command = allocated.map { $0.map { UnsafePointer($0) } } + [nil]
        guard command.withUnsafeMutableBufferPointer({ mpv_command(handle, $0.baseAddress) }) >= 0 else { return nil }
        let deadline = ProcessInfo.processInfo.systemUptime + 2
        while ProcessInfo.processInfo.systemUptime < deadline {
            guard let event = mpv_wait_event(handle, 0.05)?.pointee else { return nil }
            if event.event_id == MPV_EVENT_FILE_LOADED {
                var duration = 0.0
                guard mpv_get_property(handle, "duration", MPV_FORMAT_DOUBLE, &duration) >= 0,
                      duration.isFinite, duration > 0 else { return nil }
                return duration
            }
            if event.event_id == MPV_EVENT_END_FILE || event.event_id == MPV_EVENT_SHUTDOWN { return nil }
        }
        return nil
    }
}
