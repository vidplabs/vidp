// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI
import VidpLibrary

/// Shared exact V2 appearance tokens. Native controls continue to use AppKit.
enum LibraryV2Theme {
    static func rgb(_ hex: UInt32) -> Color {
        Color(red: Double((hex >> 16) & 255) / 255,
              green: Double((hex >> 8) & 255) / 255,
              blue: Double(hex & 255) / 255)
    }

    static func canvas(_ scheme: ColorScheme) -> Color { rgb(scheme == .dark ? 0x161618 : 0xF5F5F7) }
    static func surface(_ scheme: ColorScheme) -> Color { rgb(scheme == .dark ? 0x1C1C1E : 0xFFFFFF) }
    static func elevated(_ scheme: ColorScheme) -> Color { rgb(scheme == .dark ? 0x2C2C2E : 0xE8E8ED) }
    static func hover(_ scheme: ColorScheme) -> Color { rgb(scheme == .dark ? 0x363639 : 0xDFDFE6) }
    static func primary(_ scheme: ColorScheme) -> Color { scheme == .dark ? .white : rgb(0x1D1D1F) }
    static func secondary(_ scheme: ColorScheme) -> Color { (scheme == .dark ? Color.white : .black).opacity(0.60) }
    static func hairline(_ scheme: ColorScheme) -> Color { (scheme == .dark ? Color.white : .black).opacity(0.08) }
    static func focus(_ scheme: ColorScheme) -> Color { (scheme == .dark ? Color.white.opacity(0.85) : .black.opacity(0.75)) }
}

/// Library hierarchy: compact tab chrome and consistent content sections.
enum LibraryHeadingTypography {
    static let tabSize: CGFloat = 16
    static let sectionSize: CGFloat = 18
    static var tabFont: Font { .system(size: tabSize, weight: .semibold) }
    static var sectionFont: Font { .system(size: sectionSize, weight: .semibold) }
    static var tabTracking: CGFloat { -tabSize * 0.01 }
    static var sectionTracking: CGFloat { -sectionSize * 0.01 }
    static var color: Color { .primary }
}

/// Text-only artwork has a deterministic, title-based five-tone palette.
/// There is no remote artwork provider and the fallback is not a fake poster.
struct LibraryPosterStyle: Equatable {
    static let darkPalette: [UInt32] = [0x242933, 0x242B26, 0x2C2522, 0x232431, 0x292826]
    static let lightPalette: [UInt32] = [0xE4E7EE, 0xE3EAE5, 0xEDE6E3, 0xE4E5F0, 0xEAE9E6]
    static let backgroundCount = darkPalette.count
    let backgroundIndex: Int

    init(displayTitle: String) {
        let key = displayTitle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        // Exact 32-bit FNV-1a over normalized UTF-8, stable across launches.
        var hash: UInt32 = 0x811C9DC5
        for byte in key.utf8 {
            hash ^= UInt32(byte)
            hash = hash &* 0x01000193
        }
        backgroundIndex = Int(hash % UInt32(Self.backgroundCount))
    }

    init(video: LibraryFolderStore.IndexedVideo) {
        self.init(displayTitle: video.showTitle ?? video.title)
    }

    func titleFont(size: CGFloat) -> Font { .system(size: size, weight: .semibold) }

    private struct Artwork: View {
        let index: Int
        @Environment(\.colorScheme) private var scheme

        var body: some View {
            ZStack {
                LibraryV2Theme.rgb((scheme == .dark ? LibraryPosterStyle.darkPalette : LibraryPosterStyle.lightPalette)[index])
                LinearGradient(colors: [.white.opacity(0.05), .black.opacity(0.18)],
                               startPoint: .top, endPoint: .bottom)
            }
            .accessibilityHidden(true)
            .allowsHitTesting(false)
        }
    }

    var background: some View { Artwork(index: backgroundIndex) }
    var heroBackground: some View { Artwork(index: backgroundIndex) }
}
