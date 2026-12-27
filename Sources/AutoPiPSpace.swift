// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

/// Uses only settled Space observations. Changing playback state while already
/// away isn't a new departure, and a manual PiP is never automatically closed.
struct AutoPiPSpace {
    enum Action: Equatable { case open, close, none }

    var wasOnSpace = false
    private(set) var awaitingDeparture = false
    private var triedWhileOccluded = false

    init(wasOnSpace: Bool = false) {
        self.wasOnSpace = wasOnSpace
    }

    mutating func observeVisibility(isVisible: Bool, canPrepare: Bool) -> Bool {
        if isVisible {
            triedWhileOccluded = false
            return false
        }
        guard canPrepare, wasOnSpace, !triedWhileOccluded else { return false }
        triedWhileOccluded = true
        awaitingDeparture = true
        return true
    }

    mutating func endDeparturePreparation() {
        awaitingDeparture = false
    }

    /// Retain the existing player and PiP window across adjacent playlist
    /// items. Explicit file opens and returning to fullscreen use the player.
    static func keepsPiPOpenForVideoChange(
        advancingPlaylist: Bool, automaticPiPIsOpen: Bool, isOnFullscreenSpace: Bool
    ) -> Bool {
        advancingPlaylist && automaticPiPIsOpen && !isOnFullscreenSpace
    }

    mutating func update(isOnSpace: Bool, isVisible: Bool = false,
                         automaticPiPIsOpen: Bool, canOpen: Bool) -> Action {
        let left = wasOnSpace && !isOnSpace
        wasOnSpace = isOnSpace
        if !isOnSpace || isVisible { endDeparturePreparation() }
        if automaticPiPIsOpen && awaitingDeparture { return .none }
        if automaticPiPIsOpen && isOnSpace { return .close }
        if !automaticPiPIsOpen && canOpen && left { return .open }
        return .none
    }
}

/// The system and displays can sleep and wake in either order. Do not
/// interpret either interval as a desktop departure.
struct PlaybackPowerState {
    private(set) var systemSleeping = false
    private(set) var displaysSleeping = false
    private(set) var sleepGeneration: UInt64 = 0
    var suppressAutomaticPiP: Bool { systemSleeping || displaysSleeping }

    mutating func systemWillSleep() {
        systemSleeping = true
        sleepGeneration &+= 1
    }

    /// A modal opened before sleep must not resume playback after wake.
    func permitsModalResume(capturedGeneration: UInt64) -> Bool {
        !systemSleeping && capturedGeneration == sleepGeneration
    }
    mutating func systemDidWake() { systemSleeping = false }
    mutating func displaysDidSleep() { displaysSleeping = true }
    mutating func displaysDidWake() { displaysSleeping = false }
}
