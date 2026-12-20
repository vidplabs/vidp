// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

public struct LibraryMediaName: Sendable {
    public let title: String
    public let year: Int?
    public let season: Int?
    public let episodes: [Int]
    public let airDate: DateComponents?
    public let episodeTitle: String?
    public let tmdbID: Int?
    public let imdbID: String?
    public let edition: String?
    /// Language names in English, as tagged in the filename; never inferred from the media.
    public let languages: [String]
    public let dualAudio: Bool
}

extension MediaNameParser {
    private static let identifierPattern = libraryRegex(#"(?i)\{(?:tmdb-([1-9][0-9]*)|imdb-(tt[0-9]{7,12}))\}"#)
    private static let sequencePattern = libraryRegex(#"(?i)^(.+?)[. _-]+s([0-9]{1,2})e([0-9]{1,3})((?:(?:[-+]e?|[.]?e)[0-9]{1,3})+)(?![0-9A-Za-z])"#)
    private static let endEpisodePattern = libraryRegex(#"(?i)(?:([-+])e?|[.]?e)([0-9]{1,3})"#)
    private static let datePattern = libraryRegex(#"^(.+?)[. _-]+((?:19|20)[0-9]{2})[. _-](0[1-9]|1[0-2])[. _-](0[1-9]|[12][0-9]|3[01])(?:$|[. _-])"#)
    private static let seasonDirectoryPattern = libraryRegex(#"(?i)^(?:season[ ._-]*|s)([0-9]{1,2})$"#)
    private static let folderEpisodePattern = libraryRegex(#"(?i)^(?:episode[ ._-]*|ep[ ._-]*|e)?([0-9]{1,3})(?:$|[. _-])"#)
    private static let spacedEpisodePattern = libraryRegex(
        #"(?i)(?<![\p{L}\p{N}])s(?:eason[. _-]*)?([0-9]{1,2})(?:[. _-]+|x)e(?:pisode[. _-]*)?([0-9]{1,3})(?![0-9A-Za-z])"#
    )
    private static let bracketedEpisodePattern = libraryRegex(#"(?i)\[(s[0-9]{1,2}e[0-9]{1,3}|[0-9]{1,2}x[0-9]{1,3})\]"#)
    private static let leadingReleaseGroup = libraryRegex(#"^\[[^\[\]]+\][. _-]+(?=\p{L}|\p{N})"#)
    private static let parenthesizedRegion = libraryRegex(#"(?i)\s+\((?:US|UK|AU|CA|NZ)\)\s*$"#)
    private static let technicalBoundary = libraryRegex(
        #"(?i)[. _-]+(?:2160p|1080p|720p|480p|x264|x265|hdtv|web[.-]?dl|webrip|bluray|bdrip|dvdrip)(?:$|[. _-])"#
    )
    private static let folderYearPattern = libraryRegex(#"(?:^|[ ._-])(?:\((?:19|20)[0-9]{2}\)|\[(?:19|20)[0-9]{2}\])$"#)
    private static let metadataPattern = libraryRegex(#"(?i)(?<![\p{L}\p{N}])((?:director['’]?s|final)[. _-]+cut|extended(?:[. _-]+edition)?|theatrical(?:[. _-]+cut)?|dual[. _-]+audio|hindi|bengali|bangla|english|japanese|korean|tamil|telugu|malayalam|kannada|marathi|punjabi|mandarin|cantonese|french|spanish|german)(?![\p{L}\p{N}])"#)

    /// Parses a filename with caller-provided folders ordered from outermost to nearest.
    /// Folder context is used only when it supplies a recognizable movie or season name.
    public static func parse(filename: String, folders: [String]) -> LibraryMediaName {
        let components = folders + [filename]
        let identifiers = components.reversed().flatMap { matches(identifierPattern, in: $0) }
        let tmdbID = identifiers.lazy.compactMap { $0[1].flatMap(Int.init) }.first
        let imdbID = identifiers.lazy.compactMap { $0[2]?.lowercased() }.first
        let cleanedFilename = replacing(leadingReleaseGroup, in: removeIdentifiers(filename))
        let spaced = spacedEpisodePattern.stringByReplacingMatches(
            in: cleanedFilename, range: NSRange(cleanedFilename.startIndex..., in: cleanedFilename),
            withTemplate: "S$1E$2"
        )
        let untaggedFilename = bracketedEpisodePattern.stringByReplacingMatches(
            in: spaced, range: NSRange(spaced.startIndex..., in: spaced), withTemplate: "$1"
        )
        let basename = (untaggedFilename as NSString).deletingPathExtension
        let legacy = parse(filename: untaggedFilename)
        let date = episodeDate(basename)
        let sequence = matches(sequencePattern, in: basename).first
        let nearby = folders.last.map(removeIdentifiers)
        let seasonFolder = nearby.flatMap { name -> Int? in
            if name.caseInsensitiveCompare("Specials") == .orderedSame { return 0 }
            return matches(seasonDirectoryPattern, in: name).first?[1].flatMap(Int.init)
        }
        let contextualEpisode = seasonFolder.flatMap { _ in matches(folderEpisodePattern, in: basename).first?[1].flatMap(Int.init) }
        let meaningfulShowFolder = seasonFolder != nil && folders.count >= 2
            ? folders.dropLast().last.map(removeIdentifiers) : nil

        var title = legacy.title
        var year = legacy.year
        var season = legacy.season
        var episodes = legacy.episode.map { [$0] } ?? []
        var episodeTitle = legacy.episodeTitle
        if let date {
            let show = parseDirectory(name: date.title)
            title = show.title
            year = show.year
            season = nil
            episodes = []
        } else if let sequence, let show = sequence[1], let seasonString = sequence[2],
                  let first = sequence[3].flatMap(Int.init), let rest = sequence[4] {
            let showName = parseDirectory(name: show)
            title = showName.title
            year = showName.year
            season = Int(seasonString)
            episodes = [first]
            var previous = first
            for token in matches(endEpisodePattern, in: rest) {
                guard let number = token[2].flatMap(Int.init) else { continue }
                if token[1] == "-", number > previous {
                    episodes += ((previous + 1)...number).filter { !episodes.contains($0) }
                } else if !episodes.contains(number) {
                    episodes.append(number)
                }
                previous = number
            }
            if let firstMatch = sequencePattern.firstMatch(in: basename, range: NSRange(basename.startIndex..., in: basename)) {
                episodeTitle = explicitLibraryEpisodeTitle(after: (basename as NSString).substring(from: NSMaxRange(firstMatch.range)))
            }
        } else if let contextualEpisode, let seasonFolder, let meaningfulShowFolder {
            let showName = parseDirectory(name: meaningfulShowFolder)
            title = showName.title
            year = showName.year
            season = seasonFolder
            episodes = [contextualEpisode]
        } else if legacy.season == nil, let nearby, !matches(folderYearPattern, in: nearby).isEmpty {
            let movie = parseDirectory(name: nearby)
            title = movie.title
            year = movie.year ?? legacy.year
        }

        if let nearby, year == nil, season == nil, date == nil,
           technicalBoundary.firstMatch(in: nearby, range: NSRange(nearby.startIndex..., in: nearby)) != nil {
            // A release directory can carry the year and title when its
            // nested media file is an obfuscated or shortened filename.
            let release = parseDirectory(name: nearby)
            if let releaseYear = release.year, !release.title.isEmpty {
                title = release.title
                year = releaseYear
            }
        }
        if season != nil {
            title = replacing(parenthesizedRegion, in: title)
            if year == nil, let showFolder = meaningfulShowFolder {
                let show = parseDirectory(name: showFolder)
                if show.title.compare(title, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame {
                    year = show.year
                }
            }
        }

        // Without a year or episode marker, a known technical suffix still
        // separates the movie title from release-group and codec labels.
        if year == nil, season == nil, date == nil,
           let technical = technicalBoundary.firstMatch(in: basename, range: NSRange(basename.startIndex..., in: basename)),
           let range = Range(technical.range, in: basename) {
            let prefix = String(basename[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            let candidate = parseDirectory(name: prefix).title.trimmingCharacters(in: CharacterSet(charactersIn: " [({"))
            if !candidate.isEmpty && candidate.unicodeScalars.contains(where: { CharacterSet.letters.contains($0) }) {
                title = candidate
            }
        }

        // A year or episode marker makes following tags unambiguous. Otherwise
        // accept only bracketed annotations so "The English Patient" stays a title.
        let marker = libraryRegex(#"(?i)(?:^|[. _(-])(?:19|20)[0-9]{2}(?![0-9])|(?:^|[. _-])(?:s[0-9]{1,2}e[0-9]{1,3}|[0-9]{1,2}x[0-9]{1,3})(?![0-9])"#)
        let cut = marker.firstMatch(in: basename, range: NSRange(basename.startIndex..., in: basename))
        let suffix = cut.map { (basename as NSString).substring(from: NSMaxRange($0.range)) } ?? ""
        let brackets = libraryRegex(#"\[([^\]]+)\]|\(([^)]+)\)"#)
        let metadata = matches(metadataPattern, in: suffix)
            + matches(brackets, in: basename).flatMap { group in
                matches(metadataPattern, in: group[1] ?? group[2] ?? "")
            }
        var languages: [String] = []
        var edition: String?
        var dualAudio = false
        for tag in metadata.compactMap({ $0[1] }) {
            let value = tag.replacingOccurrences(of: #"[. _-]+"#, with: " ", options: .regularExpression).lowercased()
            if value == "dual audio" { dualAudio = true }
            else if value.contains("cut") || value.hasPrefix("extended") { edition = edition ?? (value.hasPrefix("director") ? "Director’s Cut" : value.capitalized) }
            else {
                let language = value == "bangla" ? "Bengali" : value.capitalized
                if !languages.contains(language) { languages.append(language) }
            }
        }
        if let edition {
            let compact = NSRegularExpression.escapedPattern(for: edition)
                .replacingOccurrences(of: "’", with: #"['’]?"#)
                .replacingOccurrences(of: " ", with: #"[. _-]+"#)
            let tags = #"(?i)\s*[\[(]\s*"# + compact + #"\s*[\])]\s*$"#
            title = title.replacingOccurrences(of: tags, with: "", options: .regularExpression)
        }
        return LibraryMediaName(title: title, year: year, season: season, episodes: episodes, airDate: date?.components,
                                episodeTitle: episodeTitle, tmdbID: tmdbID, imdbID: imdbID,
                                edition: edition, languages: languages, dualAudio: dualAudio)
    }

    private static func explicitLibraryEpisodeTitle(after marker: String) -> String? {
        guard marker.hasPrefix(" - ") else { return nil }
        let firstPart = String(marker.dropFirst(3)).components(separatedBy: " - ")[0]
        let title = parseDirectory(name: firstPart).title
        return title.isEmpty ? nil : title
    }

    private static func episodeDate(_ basename: String) -> (title: String, components: DateComponents)? {
        guard let match = matches(datePattern, in: basename).first, let title = match[1],
              let year = match[2].flatMap(Int.init), let month = match[3].flatMap(Int.init),
              let day = match[4].flatMap(Int.init) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let components = DateComponents(year: year, month: month, day: day)
        guard components.isValidDate(in: calendar) else { return nil }
        return (title, components)
    }

    private static func parseDirectory(name: String) -> ParsedMedia { parse(filename: name + ".mkv") }

    private static func removeIdentifiers(_ value: String) -> String {
        replacing(identifierPattern, in: value).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func replacing(_ regex: NSRegularExpression, in value: String) -> String {
        regex.stringByReplacingMatches(in: value, range: NSRange(value.startIndex..., in: value), withTemplate: "")
    }

    private static func libraryRegex(_ pattern: String) -> NSRegularExpression {
        try! NSRegularExpression(pattern: pattern)
    }

    private static func matches(_ regex: NSRegularExpression, in value: String) -> [[String?]] {
        regex.matches(in: value, range: NSRange(value.startIndex..., in: value)).map { match in
            (0..<match.numberOfRanges).map { index in
                guard let range = Range(match.range(at: index), in: value) else { return nil }
                return String(value[range])
            }
        }
    }
}
