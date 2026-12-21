// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI

/// Standard macOS sidebar selection and keyboard behavior. The parent owns
/// navigation and folder actions; the sidebar never opens a file or changes grants.
struct LibrarySidebar: View {
    struct Folder: Identifiable {
        let id: Int64
        let name: String
        let isAvailable: Bool
    }

    @Binding var selected: LibraryDestination?
    let folders: [Folder]
    let needsReviewCount: Int
    let addFolder: () -> Void

    var body: some View {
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
                }
                .buttonStyle(.borderless)
            }
        }
        .listStyle(.sidebar)
        .accessibilityLabel("Library sidebar")
    }

    @ViewBuilder
    private func row(_ destination: LibraryDestination) -> some View {
        if let label = destination.sidebarLabel {
            if destination == .needsReview {
                Label(label.title, systemImage: label.symbol)
                    .badge(needsReviewCount)
                    .tag(destination)
            } else {
                Label(label.title, systemImage: label.symbol)
                    .tag(destination)
            }
        }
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
