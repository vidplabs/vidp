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
        if hint == .other || name.isExtra || hasPostYearExtraTag(filename, year: name.year)
            || MediaNameParser.isSystemScreenRecordingFilename(filename)
            || folders.contains(where: { otherFolders.contains(folderLabel($0)) }) {
            kind = .other
        } else if hint == .movies {
            kind = .movie
        } else if name.airDate != nil || !name.episodes.isEmpty || name.season != nil {
            kind = .episode
        } else if hint == .tv || (!name.title.unicodeScalars.contains(where: CharacterSet.letters.contains)
                                  && !hasExplicitYearForNumericTitle(filename, name: name)) {
            // A TV-only folder doesn't make an unidentifiable file a numbered episode.
            kind = .other
        } else {
            kind = .movie
        }
        return Result(kind: kind, name: name)
    }

    private static func hasExplicitYearForNumericTitle(_ filename: String, name: LibraryMediaName) -> Bool {
        guard let year = name.year, !name.title.isEmpty,
              name.title.unicodeScalars.allSatisfy(CharacterSet.decimalDigits.contains) else { return false }
        let basename = (filename as NSString).deletingPathExtension
        let title = NSRegularExpression.escapedPattern(for: name.title)
        let pattern = "^" + title + #"[. _-]*\("# + String(year) + #"\)(?=$|[. _\-\[\(])"#
        return basename.range(of: pattern, options: .regularExpression) != nil
    }

    private static func hasPostYearExtraTag(_ filename: String, year: Int?) -> Bool {
        guard let year else { return false }
        let basename = (filename as NSString).deletingPathExtension
        // Inspect only the portion after the marked year; the actual title can contain "Trailer".
        let yearMarker = #"\("# + String(year) + #"\)(?=$|[. _\-\[\(])"#
        guard let yearToken = basename.range(of: yearMarker, options: .regularExpression) else { return false }
        return basename[yearToken.upperBound...].range(
            of: #"(?i)(?<![\p{L}\p{N}])(?:trailer|tv[. _-]+spot)(?![\p{L}\p{N}])"#,
            options: .regularExpression
        ) != nil
    }

    private static func folderLabel(_ value: String) -> String {
        value.lowercased().split(whereSeparator: { $0 == "." || $0 == "_" || $0 == "-" || $0.isWhitespace })
            .joined(separator: " ")
    }
}
