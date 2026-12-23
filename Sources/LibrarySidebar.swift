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
                Button(action: addFolder) {
                    Label("Add Folder…", systemImage: "plus")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .selectionDisabled()
                .disabled(!canAddFolder)
            }
        }
        .listStyle(.sidebar)
        .accessibilityLabel("Library sidebar")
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

private extension LibraryDestination {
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
        case .folder: nil
        }
    }
}
