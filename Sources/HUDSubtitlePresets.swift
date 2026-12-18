// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit

enum HUDSubtitlePresets {
    static let fonts = ["Helvetica Neue", "Georgia", "Menlo"]
    static let colors = ["1.0/1.0/1.0/1.0", "0.965/0.867/0.604/1.0", "0.55/0.75/1.0/1.0", "1.0/0.54/0.46/1.0"]
    static let sizes: [Double] = [24, 30, 38, 46]
    static let borderColors = ["0.0/0.0/0.0/1.0", "0.2/0.25/0.33/1.0", "0.0/0.0/0.0/0.0"]
    static let borderWidths: [Double] = [1, 2, 3]
    static let shadowWidths: [Double] = [1, 2, 4]

    enum Shadow: String, CaseIterable {
        case none = "None", soft = "Soft", drop = "Drop"

        var mpvColor: String {
            switch self {
            case .none: "0.0/0.0/0.0/0.0"
            case .soft: "0.0/0.0/0.0/0.45"
            case .drop: "0.0/0.0/0.0/0.85"
            }
        }

        func effectiveOffset(_ width: Double) -> Double { self == .none ? 0 : width }
    }

    static func numberLabel(_ number: Double) -> String { "\(Int(number)) px" }

    static func colorIndex(_ value: String, in choices: [String]) -> Int? {
        guard let target = AppSettings.color(fromMPV: value)?.usingColorSpace(.deviceRGB) else { return nil }
        return choices.firstIndex { choice in
            guard let candidate = AppSettings.color(fromMPV: choice)?.usingColorSpace(.deviceRGB) else { return false }
            return abs(candidate.redComponent - target.redComponent) < 0.005
                && abs(candidate.greenComponent - target.greenComponent) < 0.005
                && abs(candidate.blueComponent - target.blueComponent) < 0.005
                && abs(candidate.alphaComponent - target.alphaComponent) < 0.005
        }
    }
}
