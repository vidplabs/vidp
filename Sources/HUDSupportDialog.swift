// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit

enum HUDSupportDialog {
    static func configure(_ alert: NSAlert) {
        alert.alertStyle = .informational
        alert.messageText = "Support Vidp"
        alert.informativeText = "Built independently for macOS. Fuel future updates with a coffee."
        alert.addButton(withTitle: "Open Buy Me a Coffee")
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
    }
}
