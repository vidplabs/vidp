// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

public struct ParsedMedia: Equatable, Sendable {
    public let title: String
    public let year: Int?
    public let season: Int?
    public let episode: Int?
    public var episodeTitle: String? = nil

    public func prettyTitle() -> String {
        if let s = season, let e = episode {
            if let y = year {
                return String(format: "%@ (%d) S%02dE%02d", title, y, s, e)
            }
            return String(format: "%@ S%02dE%02d", title, s, e)
        }
        if let s = season {
            if let y = year {
                return String(format: "%@ (%d) S%02d", title, y, s)
            }
            return String(format: "%@ S%02d", title, s)
        }
        if let y = year {
            return "\(title) (\(y))"
        }
        return title
    }

    /// Small meta line for the HUD row above the title (S01E01 / year).
    public var metaLine: String? {
        if let s = season, let e = episode {
            let ep = String(format: "S%02dE%02d", s, e)
            if let y = year { return "\(y) · \(ep)" }
            return ep
        }
        if let s = season {
            let se = String(format: "S%02d", s)
            if let y = year { return "\(y) · \(se)" }
            return se
        }
        if let y = year { return "\(y)" }
        return nil
    }
}

/// Keep a library scan's inference year fixed through nested filename/folder parses.
/// Direct parses use the same Gregorian year rule without modifying the HUD path.
enum LibraryInferenceYear {
    @TaskLocal static var snapshot: Int?

    static func year(at date: Date) -> Int {
        Calendar(identifier: .gregorian).component(.year, from: date)
    }

    static var current: Int { snapshot ?? year(at: Date()) }
}

public enum MediaNameParser {
    private static let sxxexx = try! NSRegularExpression(pattern: "^(.+?)[.\\s_\\-]+[Ss](\\d{1,2})[.\\s_\\-]*[Ee](\\d{1,3})\\b")
    private static let nxm = try! NSRegularExpression(pattern: "^(.+?)[.\\s_\\-]+(\\d{1,2})[xX](\\d{1,3})\\b")
    private static let sOnly = try! NSRegularExpression(pattern: "^(.+?)[.\\s_\\-]+[Ss](\\d{1,2})\\b")
    private static let anyYear = try! NSRegularExpression(pattern: "\\b(19\\d{2}|20\\d{2})\\b")
    private static let yearPat = try! NSRegularExpression(pattern: "^(.+?)[.\\s_\\-(\\[]*(19\\d{2}|20\\d{2})\\b")
    private static let brackets = try! NSRegularExpression(pattern: "\\[[^\\]]*\\]|\\([^\\)]*\\)")
    private static let spaces = try! NSRegularExpression(pattern: "\\s{2,}")
    // Strictly technical tags — never edition words (Final Cut, Extended) or
    // real title words (Proper, Cam). Ambiguous scene tags (proper/ts/tc) strip
    // from the END only, where tags live.
    private static let codecWords = try! NSRegularExpression(
        pattern: "(?i)\\b(2160p|1080p|720p|480p|576p|4k|hdr(10)?|dolby|x265|x264|h\\.?264|h\\.?265|hevc|web-?dl|webrip|blu-?ray|brrip|bdrip|dvdrip|dvdscr|screener|hdtv|hdrip|aac|ac3|ddp|dts|atmos|truehd|10bit|8bit|amzn|nf|dsnp|hulu|yify|rarbg)\\b")
    private static let trailingCodecWords = try! NSRegularExpression(
        pattern: "(?i)[\\s.\\-_]+\\b(ts|tc|proper|rerepack|repack|multi)\\s*$")

    public static func parse(filename: String) -> ParsedMedia {
        parse(filename: filename, libraryYearInference: false)
    }

    // Library-only inference. Preserve existing HUD formatting independently.
    static func parse(filename: String, libraryYearInference: Bool) -> ParsedMedia {
        let base = (filename as NSString).deletingPathExtension

        // TV: Show.S01E02 / Show_s1e2 / Show 1x02 — check before movie year.
        if let m = match(base, sxxexx) {
            let (title, year) = splitYear(m[0], libraryYearInference: libraryYearInference)
            return ParsedMedia(title: clean(title),
                               year: year, season: Int(m[1]), episode: Int(m[2]),
                               episodeTitle: explicitEpisodeTitle(in: base, after: sxxexx))
        }
        if let m = match(base, nxm) {
            let (title, year) = splitYear(m[0], libraryYearInference: libraryYearInference)
            return ParsedMedia(title: clean(title),
                               year: year, season: Int(m[1]), episode: Int(m[2]),
                               episodeTitle: explicitEpisodeTitle(in: base, after: nxm))
        }
        // Season pack: Show.S01 / Show.S01.COMPLETE — everything from the marker
        // on is junk except a year (Show.S01.2020).
        if let m = match(base, sOnly) {
            let (title, year) = splitYear(m[0], libraryYearInference: libraryYearInference)
            return ParsedMedia(title: clean(title),
                               year: year ?? yearAfterSeason(in: base, libraryYearInference: libraryYearInference), season: Int(m[1]), episode: nil)
        }
        // Movie: Title.2024 / Title (2009) / Title [2024] / Title2024.
        // The cleaned title must be non-empty (bare "2012" is a name, not a year).
        let (movieTitle, movieYear) = splitYear(base, libraryYearInference: libraryYearInference)
        if let movieYear, !clean(movieTitle).isEmpty {
            return ParsedMedia(title: clean(movieTitle),
                               year: movieYear, season: nil, episode: nil)
        }
        return ParsedMedia(title: clean(base),
                           year: nil, season: nil, episode: nil)
    }

    /// Only a clearly separated title is reliable; don't turn release tags
    /// or an arbitrary scene-group suffix into episode metadata.
    private static func explicitEpisodeTitle(in base: String, after marker: NSRegularExpression) -> String? {
        let ns = base as NSString
        guard let match = marker.firstMatch(in: base, range: NSRange(location: 0, length: ns.length)) else { return nil }
        let suffix = ns.substring(from: NSMaxRange(match.range))
        guard suffix.hasPrefix(" - ") else { return nil }
        let title = clean(String(suffix.dropFirst(3)).components(separatedBy: " - ")[0])
        return title.isEmpty ? nil : title
    }

    /// Trailing year inside a TV title part (Show.2012.S01E02) for remake disambiguation.
    private static let yearCandidates = try! NSRegularExpression(
        pattern: #"[\. \t_\-(\[]*(19[0-9]{2}|20[0-9]{2})\b"#)
    private static let adjacentYearSeparator = try! NSRegularExpression(pattern: #"^[.\s_()\[\]-]*$"#)
    private static let yearRangeSeparator = try! NSRegularExpression(pattern: #"^[.\s_]*-[.\s_]*$"#)

    private static func splitYear(_ s: String, libraryYearInference: Bool) -> (String, Int?) {
        guard let m = match(s, yearPat), let y = Int(m[1]) else { return (s, nil) }
        guard libraryYearInference else { return (m[0], y) }
        let currentYear = LibraryInferenceYear.current
        // A future-looking number in a local release name can be part of its
        // title. A following plausible year is stronger evidence, e.g.
        // "Example 2099 2026". Preserve the whole preceding title.
        let ns = s as NSString
        let range = NSRange(location: 0, length: ns.length)
        var chosen: (title: String, year: Int, end: Int, marked: Bool)?
        for candidate in yearCandidates.matches(in: s, range: range) {
            let prefix = ns.substring(to: candidate.range.location)
            guard !clean(prefix).isEmpty,
                  let year = Int(ns.substring(with: candidate.range(at: 1))),
                  year <= currentYear else { continue }
            if let previous = chosen {
                // An explicitly marked year or bracketed series range is stronger evidence.
                if previous.marked { break }
                // A bare dash between two valid year tokens marks an explicit range.
                // Include the candidate's leading separators, which its regex consumes.
                let between = NSRange(location: previous.end, length: candidate.range(at: 1).location - previous.end)
                if between.length > 0,
                   yearRangeSeparator.firstMatch(in: ns.substring(with: between),
                       range: NSRange(location: 0, length: between.length)) != nil { break }
                let gap = NSRange(location: previous.end, length: candidate.range.location - previous.end)
                guard gap.length >= 0,
                      adjacentYearSeparator.firstMatch(in: ns.substring(with: gap),
                          range: NSRange(location: 0, length: gap.length)) != nil else { break }
            }
            let separator = ns.substring(with: NSRange(location: candidate.range.location, length: candidate.range(at: 1).location - candidate.range.location))
            chosen = (prefix, year, NSMaxRange(candidate.range), separator.contains("[") || separator.contains("("))
        }
        if let chosen { return (chosen.title, chosen.year) }
        return (s, nil)
    }

    /// Year after the season marker (Show.S01.2020) — prefix year wins.
    private static func yearAfterSeason(in base: String, libraryYearInference: Bool) -> Int? {
        guard let r = sOnly.firstMatch(in: base, range: NSRange(base.startIndex..., in: base)) else { return nil }
        let suffix = (base as NSString).substring(from: r.range.location + r.range.length)
        if let m = match(suffix, anyYear), let y = Int(m[0]),
           !libraryYearInference || y <= LibraryInferenceYear.current {
            return y
        }
        return nil
    }

    private static func match(_ s: String, _ re: NSRegularExpression) -> [String]? {
        let ns = s as NSString
        guard let r = re.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)) else { return nil }
        var out: [String] = []
        for i in 1..<r.numberOfRanges {
            let range = r.range(at: i)
            guard range.location != NSNotFound, let swiftRange = Range(range, in: s) else { return nil }
            out.append(String(s[swiftRange]))
        }
        return out
    }

    private static func clean(_ s: String) -> String {
        var t = s.replacingOccurrences(of: ".", with: " ")
            .replacingOccurrences(of: "_", with: " ")
        // Dashes are separators in Breaking-Bad-S01E01; hyphenated titles
        // (Spider-Man.No.Way.Home) already contain spaces by now.
        if !t.contains(" ") {
            t = t.replacingOccurrences(of: "-", with: " ")
        }
        t = stripTrailingCodecWords(t)
        t = stripCodecBrackets(t)
        t = codecWords.stringByReplacingMatches(in: t, range: NSRange(t.startIndex..., in: t), withTemplate: " ")
        t = spaces.stringByReplacingMatches(in: t, range: NSRange(t.startIndex..., in: t), withTemplate: " ")
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-_. "))
    }

    /// Strips ambiguous scene tags (PROPER, TS) from the END only, where tags
    /// live — mid-title words (A Proper Marriage) survive.
    private static func stripTrailingCodecWords(_ s: String) -> String {
        var t = s
        while let r = trailingCodecWords.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)) {
            t = (t as NSString).replacingCharacters(in: r.range, with: "")
        }
        return t
    }

    /// Removes bracketed segments only when they hold technical tags ([x265],
    /// (1080p)); edition info ((Final Cut)) survives.
    private static func stripCodecBrackets(_ s: String) -> String {
        let ns = s as NSString
        let matches = brackets.matches(in: s, range: NSRange(location: 0, length: ns.length))
        var out = s
        for m in matches.reversed() {
            let inner = ns.substring(with: m.range)
            let innerNS = inner as NSString
            if codecWords.firstMatch(in: inner, range: NSRange(location: 0, length: innerNS.length)) != nil {
                out = (out as NSString).replacingCharacters(in: m.range, with: " ")
            }
        }
        return out
    }
}
