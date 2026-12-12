// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

/// Uses only settled Space observations. Changing playback state while already
/// away isn't a new departure, and a manual PiP is never automatically closed.
struct AutoPiPSpace {
    enum Action: Equatable { case open, close, none }

    var wasOnSpace = false

    mutating func update(isOnSpace: Bool, automaticPiPIsOpen: Bool, canOpen: Bool) -> Action {
        let left = wasOnSpace && !isOnSpace
        wasOnSpace = isOnSpace
        if automaticPiPIsOpen && isOnSpace { return .close }
        if !automaticPiPIsOpen && canOpen && left { return .open }
        return .none
    }
}
