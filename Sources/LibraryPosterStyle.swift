// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI
import VidpLibrary

/// Local poster art uses a stable, versioned palette instead of random colors
/// on each render. A show keeps its art when its featured episode changes.
struct LibraryPosterStyle: Equatable {
    private struct Palette {
        let dark: UInt32
        let mid: UInt32
        let accent: UInt32
    }

    private static let palettes: [Palette] = [
        .init(dark: 0x101C2B, mid: 0x294F78, accent: 0x6DA9CD), // midnight blue
        .init(dark: 0x20162D, mid: 0x593C80, accent: 0xBD8DCB), // violet
        .init(dark: 0x142C2B, mid: 0x245B54, accent: 0x70AE98), // jade
        .init(dark: 0x301A1B, mid: 0x7B3934, accent: 0xDE8D64), // ember
        .init(dark: 0x25231A, mid: 0x6B5832, accent: 0xD9BB70), // ochre
        .init(dark: 0x2C1828, mid: 0x713D5E, accent: 0xD58B9F), // rosewood
        .init(dark: 0x17282F, mid: 0x2B6170, accent: 0x95CBCA), // harbor
        .init(dark: 0x1B1D30, mid: 0x414F8C, accent: 0x899BCD), // indigo
        .init(dark: 0x242B20, mid: 0x536A36, accent: 0xB0BD72), // olive
        .init(dark: 0x2C2018, mid: 0x80563C, accent: 0xE4A36C), // copper
        .init(dark: 0x1B2633, mid: 0x4E6378, accent: 0xB2C5D7), // slate
        .init(dark: 0x2C192A, mid: 0x5E376A, accent: 0xC28DB8), // plum
    ]

    static let backgroundCount = palettes.count * 9
    let backgroundIndex: Int
    let fontIndex: Int

    init(mediaID: Int64, showID: Int64? = nil) {
        let identity = UInt64(bitPattern: showID ?? mediaID)
        // Mix the IDs instead of Swift's process-randomized Hasher; namespaces
        // keep a movie and a show with the same numeric ID distinct.
        var seed = identity &+ (showID == nil ? 0x9E3779B97F4A7C15 : 0xD1B54A32D192ED03)
        seed = (seed ^ (seed >> 30)) &* 0xBF58476D1CE4E5B9
        seed = (seed ^ (seed >> 27)) &* 0x94D049BB133111EB
        seed ^= seed >> 31
        backgroundIndex = Int(seed % UInt64(Self.backgroundCount))
        fontIndex = Int((seed >> 32) % 4)
    }

    init(video: LibraryFolderStore.IndexedVideo) {
        self.init(mediaID: video.id, showID: video.kind == "episode" ? video.showID : nil)
    }

    func titleFont(size: CGFloat) -> Font {
        let design: Font.Design = [.default, .serif, .rounded, .monospaced][fontIndex]
        return .system(size: size, weight: .bold, design: design)
    }

    private static func color(_ rgb: UInt32) -> Color {
        Color(red: Double((rgb >> 16) & 255) / 255,
              green: Double((rgb >> 8) & 255) / 255,
              blue: Double(rgb & 255) / 255)
    }

    var background: some View { artwork(glowRadius: 180) }

    var heroBackground: some View {
        GeometryReader { geometry in
            artwork(glowRadius: max(180, max(geometry.size.width, geometry.size.height) * 0.8))
        }
    }

    private func artwork(glowRadius: CGFloat) -> some View {
        let palette = Self.palettes[backgroundIndex / 9]
        let layout = backgroundIndex % 9
        let start: UnitPoint = [.topLeading, .top, .topTrailing][layout / 3]
        let end: UnitPoint = [.bottomTrailing, .bottom, .bottomLeading][layout / 3]
        let glow: UnitPoint = [.topLeading, .trailing, .bottomTrailing][layout % 3]
        let dark = Self.color(palette.dark)
        let mid = Self.color(palette.mid)
        let accent = Self.color(palette.accent)
        return ZStack {
            LinearGradient(colors: [mid, dark], startPoint: start, endPoint: end)
            RadialGradient(colors: [accent.opacity(0.48), .clear], center: glow,
                           startRadius: 0, endRadius: glowRadius)
            LinearGradient(colors: [.clear, .black.opacity(0.3)], startPoint: .top, endPoint: .bottom)
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}
