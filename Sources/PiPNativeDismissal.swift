// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

/// One native PiP presentation's dismissal intent. A close animation alone
/// also happens for Return to Player; only the × button sends Stop.
struct PiPNativeDismissal {
    private(set) var returnsToPlayer = true

    mutating func recordStop() {
        returnsToPlayer = false
    }
}
