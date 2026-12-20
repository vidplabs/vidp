// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

/// A file may play before its saved position arrives. Never replace a possible
/// bookmark with incidental playback until we have resumed or the viewer has
/// deliberately completed a seek.
struct PlaybackResumeGate {
    private var lookupAllowsCheckpoint = false
    private var awaitingAutomaticSeek = false
    private var userSeekRequested = false
    private var userSeekCompleted = false

    var canCheckpoint: Bool { lookupAllowsCheckpoint || userSeekCompleted }

    mutating func startUserSeek() {
        userSeekRequested = true
        awaitingAutomaticSeek = false
    }

    mutating func completeSeek() {
        if userSeekRequested {
            userSeekCompleted = true
        } else if awaitingAutomaticSeek {
            awaitingAutomaticSeek = false
            lookupAllowsCheckpoint = true
        }
    }

    /// A late or failed read is not permission to overwrite an existing bookmark.
    /// Returns whether a timely, usable bookmark should be applied to the player.
    mutating func resolveLookup(succeeded: Bool, hasBookmark: Bool, beforeDeadline: Bool,
                                scrubbing: Bool) -> Bool {
        guard succeeded else { return false }
        if !hasBookmark {
            lookupAllowsCheckpoint = true
            return false
        }
        guard beforeDeadline, !userSeekRequested, !scrubbing else { return false }
        awaitingAutomaticSeek = true
        return true
    }
}
