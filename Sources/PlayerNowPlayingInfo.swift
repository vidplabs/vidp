// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import MediaPlayer
import VidpLibrary

/// Compose system metadata from the same local snapshot as the HUD, without
/// changing playback commands, supplying invented artwork or seeking through
/// the system progress indicator.
enum PlayerNowPlayingInfo {
    static func make(path: String, library: ParsedMedia?, isPaused: Bool,
                     elapsed: Double?, duration: Double?) -> [String: Any] {
        let title: String
        if let library {
            let base = library.prettyTitle()
            if let episode = library.episodeTitle, !episode.isEmpty {
                title = "\(base) · \(episode)"
            } else {
                title = base
            }
        } else {
            title = MediaNameParser.parse(filename: URL(fileURLWithPath: path).lastPathComponent).prettyTitle()
        }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPNowPlayingInfoPropertyPlaybackRate: isPaused ? 0.0 : 1.0,
        ]
        // The MediaPlayer dictionary has no dedicated show/episode-title
        // fields. Keep the actual named episode and S/E values visible in
        // the title and use its supported grouping field for the show.
        if let library, library.season != nil || library.episode != nil || library.episodeTitle != nil {
            info[MPMediaItemPropertyAlbumTitle] = library.title
        }
        if let elapsed { info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsed }
        if let duration { info[MPMediaItemPropertyPlaybackDuration] = duration }
        return info
    }
}
