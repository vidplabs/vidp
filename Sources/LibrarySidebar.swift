// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import SwiftUI

/// The modern native overlay sidebar can add outer chrome to its preferred
/// column width. Calibrate once from the actual detail origin. Classic split
/// views already allocate the requested width plus their native divider, so
/// their transient detail origins must never change the column preference.
struct LibrarySidebarWidthCalibration: Equatable {
    static let target: CGFloat = 220
    private let calibratesNativeChrome: Bool
    private(set) var preferredWidth = target
    private var didCorrect = false

    init() {
        if #available(macOS 26, *) {
            self.init(calibratesNativeChrome: true)
        } else {
            self.init(calibratesNativeChrome: false)
        }
    }

    init(calibratesNativeChrome: Bool) {
        self.calibratesNativeChrome = calibratesNativeChrome
    }

    mutating func observe(detailFrame: CGRect) {
        guard calibratesNativeChrome, !didCorrect, detailFrame.width >= 400,
              detailFrame.minX.isFinite else { return }
        let discrepancy = detailFrame.minX - Self.target
        // Ignore rounding and transient/collapsed layout. A large discrepancy
        // or a smaller-than-requested inset is not added native outer chrome.
        guard discrepancy > 1, discrepancy <= Self.target / 10 else { return }
        preferredWidth = Self.target - discrepancy
        didCorrect = true
    }
}

/// System sidebar rows; the parent owns navigation and folder actions.
struct LibrarySidebar: View {
    struct Folder: Identifiable {
        let id: Int64
        let name: String
        let isAvailable: Bool
    }

    @Environment(\.colorScheme) private var scheme
    @Environment(\.displayScale) private var displayScale
    @Binding var selected: LibraryDestination?
    let folders: [Folder]
    let needsReviewCount: Int
    var canAddFolder = true
    let addFolder: () -> Void

    var body: some View {
        if #available(macOS 26, *) {
            // Replace the system title-bar inset for the list only.
            sidebarList
                .safeAreaPadding(.top, 50)
                .ignoresSafeArea(edges: .top)
        } else {
            sidebarList
        }
    }

    private var sidebarList: some View {
        List(selection: $selected) {
            row(.search)
            row(.home)
            Section("Library") {
                ForEach(LibraryDestination.librarySections(needsReviewCount: needsReviewCount), id: \.self) {
                    row($0)
                }
            }
            Section("Folders") {
                ForEach(folders) { folder in
                    Label(folder.name, systemImage: folder.isAvailable ? "folder" : "externaldrive.badge.xmark")
                        .tag(LibraryDestination.folder(folder.id))
                        .accessibilityHint(folder.isAvailable ? "" : "Folder is offline")
                }

            }
        }
        .listStyle(.sidebar)
        .accessibilityLabel("Library sidebar")
        .safeAreaInset(edge: .bottom, spacing: 0) { footer }
    }

    // Separate from the scrolling folder rows: both actions remain visible
    // at the bottom of the native sidebar, even with many folders.
    private var footer: some View {
        HStack(spacing: 8) {
            Button(action: addFolder) {
                Label("Add Folder…", systemImage: "plus")
                    .frame(height: 28)
            }
            .buttonStyle(.plain)
            .libraryActionCursor()
            .disabled(!canAddFolder)
            Spacer(minLength: 0)
            Button { selected = .settings } label: {
                Image(systemName: selected == .settings ? "gearshape.fill" : "gearshape")
                    .font(.system(size: 16))
                    .foregroundStyle(.primary)
                    .frame(width: 28, height: 28)
                    .background {
                        if selected == .settings { RoundedRectangle(cornerRadius: 8).fill(scheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.10)) }
                    }
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .libraryActionCursor()
            .accessibilityLabel("Settings")
            .accessibilityIdentifier("LibrarySettingsGear")
            .accessibilityAddTraits(selected == .settings ? .isSelected : [])
            .help("Settings")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.bar)
        .overlay(alignment: .top) { Rectangle().fill(LibraryV2Theme.hairline(scheme)).frame(height: 1 / max(1, displayScale)).allowsHitTesting(false) }
    }

    @ViewBuilder
    private func row(_ destination: LibraryDestination) -> some View {
        if let label = destination.sidebarLabel {
            Label(label.title, systemImage: label.symbol)
                .badge(destination == .needsReview ? needsReviewCount : 0)
                .tag(destination)
        }
    }
}

private struct LibraryActionCursor: ViewModifier {
    @Environment(\.isEnabled) private var isEnabled

    func body(content: Content) -> some View {
        content.pointerStyle(isEnabled ? .link : nil)
    }
}

extension View {
    /// Only enabled actions get the hand; SwiftUI restores native cursors outside the action.
    func libraryActionCursor() -> some View {
        modifier(LibraryActionCursor())
    }
}

extension LibraryDestination {
    var sidebarLabel: (title: String, symbol: String)? {
        switch self {
        case .search: ("Search", "magnifyingglass")
        case .home: ("Home", "house")
        case .recentlyAdded: ("Recently Added", "clock")
        case .movies: ("Movies", "film")
        case .tvShows: ("TV Shows", "tv")
        case .otherVideos: ("Other Videos", "play.rectangle")
        case .genres: ("Genres", "square.grid.2x2")
        case .needsReview: ("Needs Review", "exclamationmark.circle")
        case .folder, .settings: nil
        }
    }
}
