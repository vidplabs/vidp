// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// Library classification based only on names from a registered folder.
enum LibraryLocalGrouping {
    enum Kind: String { case movie, episode, other }
    enum Hint: String { case mixed, movies, tv, other }

    struct Result {
        let kind: Kind
        let name: LibraryMediaName
    }

    private static let otherFolders: Set<String> = [
        "home video", "home videos", "personal videos", "camera roll",
        "other video", "other videos", "trailers", "extras", "bonus features"
    ]

    static func classify(filename: String, folders: [String], hint: Hint = .mixed) -> Result {
        let name = MediaNameParser.parse(filename: filename, folders: folders)
        let kind: Kind
        if hint == .other || name.isExtra || folders.contains(where: { otherFolders.contains(folderLabel($0)) }) {
            kind = .other
        } else if hint == .movies {
            kind = .movie
        } else if name.airDate != nil || !name.episodes.isEmpty || name.season != nil {
            kind = .episode
        } else if hint == .tv || !name.title.unicodeScalars.contains(where: CharacterSet.letters.contains) {
            // A TV-only folder doesn't make an unidentifiable file a numbered episode.
            kind = .other
        } else {
            kind = .movie
        }
        return Result(kind: kind, name: name)
    }

    private static func folderLabel(_ value: String) -> String {
        value.lowercased().split(whereSeparator: { $0 == "." || $0 == "_" || $0 == "-" || $0.isWhitespace })
            .joined(separator: " ")
    }
}
