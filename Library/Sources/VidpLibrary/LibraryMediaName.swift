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
    public let isExtra: Bool
    /// Explicit disc marker only; this parser does not combine media files.
    public let discNumber: Int?
    public let discCount: Int?
    /// Titles separated by an explicit AKA label; ordinary dashes are preserved.
    public let alternativeTitles: [String]

    /// Absolute numbering does not identify a season. A matcher must verify
    /// the ordering rather than silently assigning these values to season 1.
    public var requiresEpisodeReview: Bool { season == nil && !episodes.isEmpty }
}

extension MediaNameParser {
    private static let identifierPattern = libraryRegex(#"(?i)\{(?:tmdb-([1-9][0-9]*)|imdb-(tt[0-9]{7,12}))\}"#)
    private static let sequencePattern = libraryRegex(#"(?i)^(?:(.+?)[. _-]+)??s([0-9]{1,2})e([0-9]{1,3})((?:(?:[-+]e?|[.]?e)[0-9]{1,3})+)(?![0-9A-Za-z])"#)
    private static let endEpisodePattern = libraryRegex(#"(?i)(?:([-+])e?|[.]?e)([0-9]{1,3})"#)
    // Dates can be adjacent to quality tags; the same validated token
    // determines both the episode prefix and the stored air date.
    private static let airDatePrefix = #"^(.+?)(?:[. _-]+[\[(]?|[\[(])"#
    private static let airDateEnd = #"(?=$|[. _\-\[\]()])"#
    private static let datePattern = libraryRegex(
        airDatePrefix + #"((?:19|20)[0-9]{2})[. _-](0[1-9]|1[0-2])[. _-](0[1-9]|[12][0-9]|3[01])"# + airDateEnd
    )
    // macOS's built-in screen recorder uses an exact, timestamped basename.
    // A dated show without the complete capture signature is still an episode.
    private static let systemScreenRecordingPattern = libraryRegex(
        #"(?i)^Screen\s+Recording\s+(?:19|20)[0-9]{2}-(?:0[1-9]|1[0-2])-(?:0[1-9]|[12][0-9]|3[01])\s+at\s+(?:(?:0?[1-9]|1[0-2])[.:][0-5][0-9][.:][0-5][0-9]\s+[AP]M|(?:[01]?[0-9]|2[0-3])[.:][0-5][0-9][.:][0-5][0-9])$"#
    )

    static func isSystemScreenRecordingFilename(_ filename: String) -> Bool {
        let basename = (filename as NSString).deletingPathExtension
        return !matches(systemScreenRecordingPattern, in: basename).isEmpty && episodeDate(basename) != nil
    }
    private static let xEpisodeListPattern = libraryRegex(
        #"(?i)^(?:(.+?)[. _-]+)??([0-9]{1,2})x([0-9]{1,3})((?:x[0-9]{1,3})+)(?![0-9A-Za-z])"#
    )
    private static let singleSeasonEpisode = libraryRegex(
        #"(?i)^(?:(.+?)[. _-]+)??(?:s([0-9]{1,2})e([0-9]{1,3})|([0-9]{1,2})x([0-9]{1,3}))(?![0-9A-Za-z])"#
    )
    private static let seasonPackPatternV2 = libraryRegex(
        #"(?i)^(.+?)[. _-]+(?:season|saison)[. _-]*([0-9]{1,2})(?![0-9A-Za-z]|[. _-]*[+&][. _-]*[0-9]|-[0-9])"#
    )
    private static let namedDatePattern = libraryRegex(
        "(?i)" + airDatePrefix + #"(January|February|March|April|May|June|July|August|September|October|November|December)[. _-]+([0-9]{1,2})[, ._-]+((?:19|20)[0-9]{2})"# + airDateEnd
    )
    private static let yearLedCatalogTitle = libraryRegex(
        #"^((?:19|20)[0-9]{2})\.[ \t]+([\p{L}\p{M}].*)$"#
    )
    private static let languageAndYearLabel = libraryRegex(
        #"(?i)^(.+?)[. _]+\((?:hindi|bengali|bangla|tamil|telugu|malayalam|english|french|german|spanish|japanese|korean|russian|chinese|mandarin)[. _-]+(?:movie|film)[,. _-]+((?:19|20)[0-9]{2})\)$"#
    )
    private static let bengaliFilmLabel = libraryRegex(
        #"^(.+?)[. _]+-[. _]+বাংলা[. _]+চলচ্চিত্র[. _]*\(([0-9০-৯]{4})\)$"#
    )
    private static let titleSeasonReleaseFolder = libraryRegex(
        #"(?i)^(.+?)[. _-]+(?:season|saison|staffel|temporada|stagione)[. _-]+[0-9]{1,2}(?=$|[. _-])"#
    )
    private static let invertedTitleArticle = libraryRegex(#"(?i)^(.+?),\s+(the|a|an)$"#)
    private static let regionToken = libraryRegex(#"(?i)[. _-]+(?:US|UK|AU|CA|NZ)$"#)
    private static let pairedReleaseGroup = libraryRegex(#"(?i)-(?:([a-z][a-z0-9]{1,19}))$"#)
    private static let numberedHyphenatedShow = libraryRegex(#"^[\p{L}\p{M}]+-[0-9]{1,3}$"#)
    private static let releaseYear = libraryRegex(#"(?:[. _-]?)\(((?:19|20)[0-9]{2})\)(?=$|[. _-])"#)
    private static let singleDigitOrdinal = libraryRegex(
        #"^(0[1-9])[. _-]+(?=[\p{L}\p{N}])"#
    )
    private static let confirmedEpisodeOrdinal = libraryRegex(
        #"(?i)^(0[1-9])[. _-]+.+?[. _-]+s[0-9]{1,2}e\1(?![0-9A-Za-z])"#
    )
    private static let trailerSuffix = libraryRegex(
        #"(?i)[. _-]+(?:(?:(?:official|officiel|theatrical|original)[. _-]+)?trailer|tv[. _-]+spot)$"#
    )
    private static let websitePrefix = libraryRegex(#"(?i)^www\.[a-z0-9-]+(?:\.[a-z0-9-]+)+[. _]+-[. _]+"#)
    private static let leadingCodecPair = libraryRegex(
        #"(?i)^(?:[hx]26[45])[. _]+-[. _]+(?:hevc|avc)[. _-]+(?=[\p{L}\p{N}])"#
    )
    private static let trailingAudioTechnical = libraryRegex(
        #"(?i)(?:[. _-]+(?:aac|ac3|eac3|dts|flac|truehd)(?:[. _-]+(?:[257][. _][01]|[1-8]ch))?)+$"#
    )
    private static let technicalBracket = libraryRegex(
        #"(?i)[\[(][^\]\)]*(?:\b(?:[0-9]{3,4}p|[0-9]{3,4}x[0-9]{3,4}|[xh]26[45]|hevc|bdrip|dvdrip|web[.-]?dl|flac)\b)[^\]\)]*[\])]"#
    )
    private static let movieTechnicalTrailer = libraryRegex(
        #"(?i)(?:[. _-]+(?:unrated|remastered|repack|limited|hfr|(?:[0-9]{2,3})fps|multi|dual[. _-]+audio|dl|hindi|bengali|bangla|english|japanese|korean|tamil|telugu|malayalam|french|spanish|german|eng|ita|rus|jpn|ger|fre|spa|ben|hin|french[. _-]+ld|mp4|mpg2|dvd|bd|vostfr|vff|vf|directors?[. _-]+cut|director['’]s[. _-]+cut|extended(?:[. _-]+edition)?|theatrical[. _-]+cut|collector[. _-]+edition|edition[. _-]+collector))+$"#
    )
    private static let formatSuffix = libraryRegex(
        #"(?i)[. _-]+(?:3d|vr[. _-]*180(?:[. _-]+(?:sbs|lr|ou))?|sbs)[. _-]*$"#
    )
    private static let animeExtra = libraryRegex(
        #"(?i)^(.+?)[. _-]+(?:creditless[. _-]+)?(?:nc)?(?:op|ed)(?:[0-9]{1,2}[a-z]?(?:v[0-9]+)?)?(?![0-9A-Za-z])"#
    )
    private static let discMarker = libraryRegex(
        #"(?i)(?<![\p{L}\p{N}])(?:[\[(][. _-]*)?(?:cd|disc|disk)[. _-]*([1-9][0-9]?)(?:[. _-]*of[. _-]*([1-9][0-9]?))?(?:[. _-]*[\])])?(?![\p{L}\p{N}])"#
    )
    private static let alternateTitleMarker = libraryRegex(#"(?i)[. _-]+a[. _]*k[. _]*a[. _-]+"#)
    private static let seasonDirectoryPattern = libraryRegex(#"(?i)^(?:(?:season|saison|stagione|temporada|staffel)[ ._-]*|s)([0-9]{1,2})(?:[ ._-]+(?:français|french|english|hindi|bengali))?$"#)
    private static let titleNumberSeparator = libraryRegex(
        #"(?i)[. _-]+(?:(episode|ep|e)[. _-]*)?([0-9]{1,3})(?![0-9A-Za-z])"#
    )
    private static let titledEpisodeSeparator = libraryRegex(#"[. _]+-[. _]+"#)
    private static let showFolderLanguage = libraryRegex(
        #"(?i)[. _]+\((?:catalan|english|french|spanish|italian|german|hindi|bengali|japanese|korean)\)$"#
    )
    private static let folderEpisodePattern = libraryRegex(#"(?i)^(?:episode[ ._-]*|ep[ ._-]*|e)?(?:\(([0-9]{1,3})\)|([0-9]{1,3}))(?:$|[. _-])"#)
    private static let verboseSeasonEpisode = libraryRegex(
        #"(?i)(?<![\p{L}\p{N}])(?:\([. _-]*)?(?:season|saison|stagione|temporada|staffel|s)[. _-]*([0-9]{1,2})(?![0-9A-Za-z])[. _-]*(?:\(((?:19|20)[0-9]{2})\)[. _-]*)?(?:(?:[0-9]{3,4}p)[. _-]+)?(?:\([. _-]*)?(?:episode|episodio|épisode|folge|ep)[. _-]*([0-9]{1,3})(?![0-9A-Za-z])\)?"#
    )
    private static let completeSeriesFolderTag = libraryRegex(
        #"(?i)[. _-]+\((?:the[. _-]+)?complete[. _-]+series\)(?=[. _-]+\[(?:19|20)[0-9]{2}[. _-]+(?:19|20)[0-9]{2}\][. _-]*$)"#
    )
    private static let paddedSeasonEpisode = libraryRegex(
        #"(?i)(?<![\p{L}\p{N}])s(?=[0-9]{3,}e)0+([0-9]{1,2})e([0-9]{1,3})(?![0-9A-Za-z])"#
    )
    private static let spacedEpisodePattern = libraryRegex(
        #"(?i)(?<![\p{L}\p{N}])s(?:eason[. _-]*)?([0-9]{1,2})(?:[. _-]+|x)e(?:p(?:isode)?[. _-]*)?([0-9]{1,3})(?![0-9A-Za-z])"#
    )
    private static let bracketedEpisodePattern = libraryRegex(
        #"(?i)[\[(](s[0-9]{1,2}e[0-9]{1,3}(?:(?:[-+]e?|[.]?e)[0-9]{1,3})*|[0-9]{1,2}x[0-9]{1,3}(?:x[0-9]{1,3})*)[\])]"#
    )
    private static let joinedSeasonEpisode = libraryRegex(
        #"(?i)(?<![\p{L}\p{N}])(s[0-9]{1,2})e([0-9]{1,3})[. _-]+(?:and|&)[. _-]+\1e([0-9]{1,3})(?![\p{L}\p{N}])"#
    )
    private static let opaqueEpisodeFile = libraryRegex(#"(?i)^(?:[0-9a-f]{16,}|[0-9]{6}_[0-9]{2})$"#)
    private static let opaqueMixedCaseFile = libraryRegex(
        #"^(?=[A-Za-z0-9]*[A-Z])(?=[A-Za-z0-9]*[a-z])(?=[A-Za-z0-9]*[0-9][A-Za-z]+[0-9])[A-Za-z0-9]{18,}$"#
    )
    private static let compactReleaseEpisode = libraryRegex(
        #"(?i)^(.+?)[. _-]+(0[0-9]|[1-9][0-9])([0-9]{2})(?=$|[. _-])"#
    )
    private static let seasonExtras = libraryRegex(
        #"(?i)^(.+?)[. _-]+s([0-9]{1,2})[. _-]*extras?(?=$|[. _-])"#
    )
    private static let bracketedCreditlessEpisode = libraryRegex(
        #"(?i)^(.+?)[. _-]*\[(?:ncop|nced)[. _-]+(?:ep|e)([0-9]{1,3})\]"#
    )
    private static let compactFolderEpisode = libraryRegex(#"(?i)^[. _-]*\[([0-9]{1,2})([0-9]{2})\](?:$|[. _-])"#)
    private static let styledXEpisode = libraryRegex(#"(?i)(?<![\p{L}\p{N}])([0-9]{1,2})(?:[ \t]*×[ \t]*|[ \t]+x[ \t]+|x[ \t]+)([0-9]{1,3})(?![\p{L}\p{N}])"#)
    private static let animeDatedAbsolute = libraryRegex(
        #"(?i)^(.+?)[. _]+-[. _]+([0-9]{1,4})(?:v[0-9]+)?(?=$|[. _]+(?:[xhv]26[45]|(?:[0-9]{3,4}[px]|BD|VOSTFR|OAD|OAV|OVA)|-|[\[(])|[\[(])"#
    )
    private static let groupedSeasonEpisode = libraryRegex(
        #"(?i)^(.+?)[. _-]+(?:s|season[. _-]+)([0-9]{1,2})[. _]+-[. _]+([0-9]{1,3})(?:v[0-9]+)?(?=$|[. _\[(])"#
    )
    private static let titleSeasonFolder = libraryRegex(
        #"(?i)^(.+?)[. _-]+(?:s|season[. _-]+|saison[. _-]+)([0-9]{1,2})$"#
    )
    private static let dayFirstEpisodeDate = libraryRegex(
        airDatePrefix + #"(1[3-9]|2[0-9]|3[01])[. _-](0?[1-9]|1[0-2])[. _-]((?:19|20)[0-9]{2})"# + airDateEnd
    )
    private static let cjkSeason = libraryRegex(
        #"(?:第([0-9一二两兩三四五六七八九十百零〇]+)[季期]|シーズン[. _]*([0-9]{1,3})|([0-9]{1,3})期)"#
    )
    private static let cjkEpisode = libraryRegex(#"第([0-9一二两兩三四五六七八九十百零〇]+)[話话集]"#)
    private static let ambiguousShortShowYear = libraryRegex(
        #"(?i)^([\p{L}\p{M}]+[ \t]+((?:19|20)[0-9]{2}))[ \t]+s[0-9]{1,2}e[0-9]{1,3}(?![0-9A-Za-z])"#
    )
    private static let calendarSeasonEpisode = libraryRegex(
        #"(?i)^(.+?)[. _-]+s((?:19|20)[0-9]{2})e([0-9]{1,3})(?![0-9A-Za-z])"#
    )
    private static let folderAbsoluteStart = libraryRegex(#"(?i)^(?:episode[. _-]*|ep[. _-]*|e)([0-9]{1,4})(?:v[0-9]+)?(?=$|[. _-])"#)
    private static let explicitEditionSuffix = libraryRegex(
        #"(?i)[. _-]+(edition[. _-]+collector|collector['’]?s?[. _-]+edition|version[. _-]+longue|director(?:['’]?s)?[. _-]+cut)$"#
    )
    private static let bracketedTitleAlternative = libraryRegex(
        #"(?i)^(.+?)[. _-]+\(([\p{L}][\p{L}\p{M}.'’ -]+)\)(?=[. _-]+(?:x26[45]|[0-9]{3,4}p|dvd[.-]?rip|bd[.-]?rip|web[.-]?dl|bluray)(?:$|[. _-]))"#
    )
    private static let leadingReleaseGroup = libraryRegex(#"^(?:\[[^\[\]]+\][. _-]*)+(?=[\p{L}\p{N}])"#)
    private static let namedAbsoluteEpisode = libraryRegex(
        #"(?i)^(.+?)[. _-]+(?:episode[. _-]*|ep[. _-]*|e)([0-9]{1,3})(?:v[0-9]{1,2})?(?![0-9A-Za-z])"#
    )
    private static let animeSuffixEpisode = libraryRegex(
        #"(?i)^(.+?)[. _-]+([0-9]{1,3})(?:v[0-9]{1,2})?(?=(?:[. _~-]*[\[(])|[. _]*$)"#
    )
    private static let markedFansubEpisode = libraryRegex(
        #"(?i)^(.+?)[. _-]+([0-9]{2,3})(?:v[0-9]{1,2})?(?=[. _]+(?:vostfr|vosten|fansub)(?![\p{L}\p{N}])|[. _]+-[. _]+[^\[(]+[. _]*\[[0-9a-f]{8}\])"#
    )
    private static let animePrefixEpisode = libraryRegex(
        #"(?i)^([0-9]{1,3})(?:v[0-9]{1,2})?[. _-]+([\p{L}][^\[(]+)"#
    )
    private static let animeEvidence = libraryRegex(
        #"(?i)[\[(][^\]\)]*(?:[0-9]{3,4}p|[0-9]{3,4}x[0-9]{3,4}|x26[45]|flac|dvd|[0-9a-f]{8})[^\]\)]*[\])]"#
    )
    private static let parenthesizedRegion = libraryRegex(#"(?i)\s+\((?:US|UK|AU|CA|NZ)\)\s*$"#)
    private static let technicalBoundary = libraryRegex(
        #"(?i)[. _-]+(?:2160p|1080p|1080i|720p|480p|[xh]26[45]|hdtv|web[.-]?dl|webrip|blu[.-]?ray|brrip|bdrip|dvdrip|xvid|hevc|vp9|hddvd|[0-9]{3,4}x[0-9]{3,4})(?:$|[. _-])"#
    )
    private static let folderYearPattern = libraryRegex(#"(?:^|[ ._-])(?:\((?:19|20)[0-9]{2}\)|\[(?:19|20)[0-9]{2}\])$"#)
    private static let metadataPattern = libraryRegex(#"(?i)(?<![\p{L}\p{N}])((?:director(?:['’]?s)?|final)[. _-]+cut|extended(?:[. _-]+edition)?|theatrical(?:[. _-]+cut)?|collector[. _-]+edition|edition[. _-]+collector|dual[. _-]+audio|hindi|bengali|bangla|english|japanese|korean|tamil|telugu|malayalam|kannada|marathi|punjabi|mandarin|cantonese|french|spanish|german)(?![\p{L}\p{N}])"#)

    /// Parses a filename with caller-provided folders ordered from outermost to nearest.
    /// Folder context is used only when it supplies a recognizable movie or season name.
    public static func parse(filename: String, folders: [String]) -> LibraryMediaName {
        let components = folders + [filename]
        let identifiers = components.reversed().flatMap { matches(identifierPattern, in: $0) }
        let tmdbID = identifiers.lazy.compactMap { $0[1].flatMap(Int.init) }.first
        let imdbID = identifiers.lazy.compactMap { $0[2]?.lowercased() }.first
        let trailerFolder = folders.last.map(removeIdentifiers).map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "trailers"
        } ?? false
        let prepared = prepareLibraryFilename(filename, folder: folders.last, trailerFolder: trailerFolder)
        let numberedFilename = prepared.filename
        let hasReleaseGroup = prepared.hasReleaseGroup
        let rawBasename = (numberedFilename as NSString).deletingPathExtension
        let disc = explicitDisc(in: rawBasename)
        let untaggedFilename = disc.map { marker in
            (rawBasename as NSString).replacingCharacters(in: marker.range, with: " ")
                + "." + (numberedFilename as NSString).pathExtension
        } ?? numberedFilename
        let basename = (untaggedFilename as NSString).deletingPathExtension
        let legacy = parse(filename: untaggedFilename, libraryYearInference: true)
        let captureFolders: Set<String> = ["home video", "home videos", "personal videos", "camera roll"]
        let personalRecording = isSystemScreenRecordingFilename(filename) || folders.contains {
            let plain = removeIdentifiers($0).replacingOccurrences(of: #"[._-]+"#, with: " ", options: .regularExpression)
            return captureFolders.contains(plain.trimmingCharacters(in: .whitespaces).lowercased())
        }
        let fileDate = episodeDate(basename)
        let date = personalRecording ? nil : fileDate
        // Folder-inferred numbers can't be part of the validated date.
        let episodeStem = date?.title ?? basename
        let localized = localizedEpisode(in: basename)
        let calendarSeason = matches(calendarSeasonEpisode, in: basename).first
        let nearby = folders.last.map(removeIdentifiers)
        let localizedSeasonFolder = nearby.flatMap(localizedEpisode).flatMap {
            $0.season == nil || $0.number != nil ? nil : $0
        }
        let seasonName = nearby.flatMap { matches(titleSeasonFolder, in: $0).first }
        let seasonFolder = localizedSeasonFolder?.season ?? seasonName?[2].flatMap(Int.init) ?? nearby.flatMap { name -> Int? in
            if name.caseInsensitiveCompare("Specials") == .orderedSame { return 0 }
            return matches(seasonDirectoryPattern, in: name).first?[1].flatMap(Int.init)
        }
        let meaningfulShowFolder = localizedSeasonFolder?.title ?? seasonName?[1] ?? (seasonFolder != nil && folders.count >= 2
            ? folders.dropLast().last.map { replacing(completeSeriesFolderTag, in: removeIdentifiers($0)) } : nil)
        let compactNumber = seasonFolder.flatMap { number in
            meaningfulShowFolder.flatMap { compactEpisode(in: episodeStem, show: $0, season: number) }
        }
        let showHint = (meaningfulShowFolder ?? (seasonFolder == nil ? nearby : nil)).flatMap { name in
            let generic = ["tv", "series", "tv shows", "shows", "movies", "videos", "downloads", "desktop", "library"]
            return generic.contains(name.lowercased()) || name.isEmpty ? nil : name
        }

        // Validated air dates can contain hyphenated digits that look like
        // episode ranges. Prefer the complete marker before the date.
        let episodeMarker = date.flatMap { seasonEpisode(in: $0.title, showHint: showHint) }
            ?? seasonEpisode(in: basename, showHint: showHint)
        let namedEpisode = explicitNamedEpisode(in: basename)

        let dateFollowsShowTitle = date != nil && showHint.map {
            normalizedName($0) == normalizedName(episodeStem)
        } == true
        let leadingFolderEpisode = seasonFolder.flatMap { _ in
            dateFollowsShowTitle ? nil : episodeFromSeasonFolder(in: episodeStem)
        }
        let contextualEpisode = leadingFolderEpisode?.number ?? compactNumber
            ?? compactShowEpisode(in: episodeStem, show: meaningfulShowFolder)
        let titledFolder = meaningfulShowFolder
            ?? (folders.dropLast().contains { ["series", "tv", "tv shows", "shows"].contains($0.lowercased()) }
                ? showHint : nil)
        let titled = legacy.season == nil ? titledFolder.flatMap {
            titledEpisode(in: episodeStem, showFolder: $0, seasonFolder: seasonFolder)
        } : nil
        let absoluteInShowFolder = seasonFolder == nil && showHint != nil ? absoluteFolderEpisode(in: basename) : nil
        // Explicit numbers and season-backed inference identify an episode;
        // an accompanying date describes it, rather than replacing that identity.
        let numberedInFolder = absoluteInShowFolder != nil
            || titled?.explicitlyNumbered == true
            || (seasonFolder != nil && showHint != nil && (contextualEpisode != nil || titled?.episode != nil))

        var title = legacy.title
        let currentYear = LibraryInferenceYear.current
        var year = legacy.year
        var season = legacy.season
        var episodes = legacy.episode.map { [$0] } ?? []
        var episodeTitle = legacy.episodeTitle
        var isExtra = false
        if personalRecording {
            // An event year inside a home-video label is not a movie's
            // release year. Preserve the label instead of truncating it.
            title = fileDate.map { parseDirectory(name: $0.title).title } ??
                basename.replacingOccurrences(of: "_", with: " ")
            year = nil
            season = nil
            episodes = []
            episodeTitle = nil
        } else if let date, legacy.episode == nil, episodeMarker == nil, localized == nil,
                  calendarSeason == nil, namedEpisode == nil, !numberedInFolder {
            let show = parseDirectory(name: date.title)
            title = show.title
            year = show.year
            season = nil
            episodes = []
        } else if let localized {
            let show = parseDirectory(name: localized.title)
            title = show.title
            year = show.year
            season = localized.season ?? seasonFolder
            episodes = localized.number.map { [$0] } ?? []
        } else if let calendarSeason, let name = calendarSeason[1], let number = calendarSeason[3].flatMap(Int.init) {
            let show = parseDirectory(name: name)
            title = show.title
            year = show.year
            season = calendarSeason[2].flatMap(Int.init)
            episodes = [number]
        } else if let marker = episodeMarker {
            if legacy.season != marker.season || episodes != marker.episodes {
                title = marker.show.title
                year = marker.show.year
                season = marker.season
                episodes = marker.episodes
                episodeTitle = marker.subtitle
            } else {
                episodeTitle = marker.subtitle ?? episodeTitle
            }
        } else if let showHint, let absolute = absoluteInShowFolder {
            let show = parseDirectory(name: showHint)
            title = show.title
            year = show.year
            season = nil
            episodes = [absolute.number]
            episodeTitle = absolute.subtitle
        } else if hasReleaseGroup,
                  let grouped = matches(groupedSeasonEpisode, in: basename).first, let name = grouped[1],
                  let number = grouped[3].flatMap(Int.init) {
            let show = parseDirectory(name: name)
            title = show.title
            year = show.year
            season = grouped[2].flatMap(Int.init)
            episodes = [number]
        } else if !personalRecording, legacy.season == nil, let nearby,
                  let compact = corroboratedCompactEpisode(in: basename, folder: nearby) {
            title = compact.show.title
            year = compact.show.year
            season = compact.show.season
            episodes = [compact.episode]
        } else if !personalRecording, legacy.season == nil,
                  let extra = matches(seasonExtras, in: basename).first, let name = extra[1] {
            let show = parseDirectory(name: name)
            title = show.title
            year = show.year
            season = extra[2].flatMap(Int.init)
            episodes = []
            isExtra = true
        } else if !personalRecording, legacy.season == nil,
                  let extra = matches(bracketedCreditlessEpisode, in: basename).first, let name = extra[1],
                  let number = extra[2].flatMap(Int.init) {
            let show = parseDirectory(name: name)
            title = show.title
            year = show.year
            season = seasonFolder
            episodes = [number]
            isExtra = true
        } else if let titled, let number = titled.episode, titled.explicitlyNumbered || seasonFolder != nil {
            // A corroborated show prefix outranks an isolated leading number:
            // both "24 - E03" and "24 - 03" in a season folder mean episode 3.
            title = titled.show.title
            year = titled.show.year
            season = seasonFolder
            episodes = [number]
            episodeTitle = titled.subtitle
        } else if legacy.episode == nil, let contextualEpisode,
                  let seasonFolder, let meaningfulShowFolder {
            let showName = parseDirectory(name: meaningfulShowFolder)
            title = showName.title
            year = showName.year
            season = seasonFolder
            episodes = [contextualEpisode]
            episodeTitle = leadingFolderEpisode?.subtitle
        } else if !personalRecording, let contextual = titled {
            title = contextual.show.title
            year = contextual.show.year
            season = seasonFolder
            episodes = contextual.episode.map { [$0] } ?? []
            episodeTitle = contextual.subtitle
        } else if legacy.season == nil, (hasReleaseGroup || !matches(animeEvidence, in: basename).isEmpty),
                  let extra = matches(animeExtra, in: basename).first?[1] {
            let explicit = absoluteEpisode(in: extra, hasReleaseGroup: hasReleaseGroup)
            title = parseDirectory(name: explicit?.title ?? extra).title
            episodes = explicit.map { [$0.number] } ?? []
            isExtra = true
        } else if legacy.season == nil, let namedEpisode {
            let show = parseDirectory(name: namedEpisode.title)
            title = show.title
            year = show.year
            season = seasonFolder
            episodes = [namedEpisode.number]
            episodeTitle = namedEpisode.subtitle
        } else if legacy.season == nil,
                  let absolute = absoluteEpisode(in: basename, hasReleaseGroup: hasReleaseGroup) {
            let show = parseDirectory(name: absolute.title)
            title = show.title
            year = show.year
            season = seasonFolder
            episodes = [absolute.number]
        } else if legacy.season == nil, let pack = matches(seasonPackPatternV2, in: basename).first,
                  let name = pack[1], let packSeason = pack[2].flatMap(Int.init) {
            let show = parseDirectory(name: name)
            title = show.title
            year = show.year
            season = packSeason
        } else if legacy.season == nil, let nearby, !matches(folderYearPattern, in: nearby).isEmpty {
            let movie = parseDirectory(name: nearby)
            title = movie.title
            year = movie.year ?? legacy.year
        }

        if !personalRecording, let nearby, year == nil, season == nil, date == nil,
           technicalBoundary.firstMatch(in: nearby, range: NSRange(nearby.startIndex..., in: nearby)) != nil {
            // A release directory can carry the year and title when its
            // nested media file is an obfuscated or shortened filename.
            let release = parseDirectory(name: nearby)
            if let releaseYear = release.year, !release.title.isEmpty {
                title = release.title
                year = releaseYear
            }
        }
        // A bare four-digit suffix may be part of a short show title
        // (for example Space: 1999). Keep the readable title unless an
        // independently labeled folder or a release separator supplies a year.
        if !personalRecording, season != nil, !episodes.isEmpty,
           let numeric = matches(ambiguousShortShowYear, in: basename).first,
           let fullTitle = numeric[1], let candidateYear = numeric[2].flatMap(Int.init),
           year == candidateYear {
            let context = (meaningfulShowFolder ?? nearby).map(parseDirectory)
            let contextConfirmsYear = context.map {
                $0.year == candidateYear && normalizedName($0.title) == normalizedName(title)
            } ?? false
            if !contextConfirmsYear {
                title = fullTitle
                year = nil
            }
        }
        if season != nil {
            title = replacing(parenthesizedRegion, in: title)
            if let match = matches(invertedTitleArticle, in: title).first,
               let noun = match[1], let article = match[2] {
                title = article + " " + noun
            }
            let releaseShow = nearby.flatMap { matches(titleSeasonReleaseFolder, in: $0).first?[1] }
            if let showFolder = meaningfulShowFolder ?? releaseShow {
                let show = parseDirectory(name: showFolder)
                let withoutRegion = replacing(regionToken, in: title)
                let normalized = normalizedName(show.title)
                if !normalized.isEmpty,
                   normalized == normalizedName(title) || normalized == normalizedName(withoutRegion) {
                    year = year ?? show.year
                    // Preserve conventional numeric hyphens only when the
                    // exact raw folder name confirms the identification.
                    let label = explicitSeasonFolderTitle(showFolder, year: show.year)
                    if !matches(numberedHyphenatedShow, in: label).isEmpty {
                        title = label
                    } else if normalizedName(title) != normalized {
                        title = show.title
                    }
                }
            }
        }

        // A release directory can supply its episode when the media
        // basename is opaque. Never override a meaningful file or explicit
        // episode number with the surrounding release's metadata.
        var folderAirDate: DateComponents?
        if !personalRecording, episodes.isEmpty, season == nil, date == nil,
           let nearby, looksLikeOpaqueEpisodeFile(basename, releaseFolder: nearby) {
            // Parse an isolated label using the same episode rules as a
            // filename. An empty context cannot enter folder recovery again.
            let release = parse(filename: nearby + ".mkv", folders: [])
            if !release.isExtra, !release.title.isEmpty,
               !release.episodes.isEmpty || release.airDate != nil {
                title = release.title
                year = release.year
                season = release.season
                episodes = release.episodes
                episodeTitle = release.episodeTitle
                folderAirDate = release.airDate
            }
        }
        // In regional archive names this explicit Bengali phrase describes
        // the medium, not the movie. Decode only the marked year's digits
        // so the movie's original-script title remains unchanged.
        if !personalRecording, season == nil, episodes.isEmpty, date == nil,
           let film = matches(bengaliFilmLabel, in: basename).first,
           let label = film[1], let digits = film[2],
           let filmYear = Int(digits.compactMap { $0.wholeNumberValue }.map(String.init).joined()),
           (1900...currentYear).contains(filmYear) {
            title = label.replacingOccurrences(of: "_", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            year = filmYear
        }
        if !personalRecording, !isExtra, season == nil, episodes.isEmpty, date == nil {
            if let labeled = matches(languageAndYearLabel, in: basename).first, let name = labeled[1],
               let labeledYear = labeled[2].flatMap(Int.init), labeledYear <= currentYear {
                title = parseDirectory(name: name).title
                year = labeledYear
            } else if year == nil, let catalog = matches(yearLedCatalogTitle, in: basename).first,
                      let catalogYear = catalog[1].flatMap(Int.init), catalogYear <= currentYear, let name = catalog[2] {
                // A year followed by an actual period and space is an
                // explicit catalog prefix. Do not treat a bare leading
                // number like the one in "1917 The True Story" this way.
                title = parseDirectory(name: name).title
                year = catalogYear
            }
        }
        let hasExplicitMovieFolder = nearby.map { !matches(folderYearPattern, in: $0).isEmpty } ?? false
        if !personalRecording, !hasExplicitMovieFolder, !isExtra, season == nil, episodes.isEmpty, date == nil,
           matches(bengaliFilmLabel, in: basename).isEmpty,
           let yearMatch = releaseYear.matches(in: basename, range: NSRange(basename.startIndex..., in: basename)).first(where: { match in
               guard let range = Range(match.range(at: 1), in: basename), let year = Int(basename[range]) else { return false }
               return year <= currentYear
           }),
           let yearRange = Range(yearMatch.range(at: 1), in: basename),
           let start = Range(yearMatch.range, in: basename)?.lowerBound,
           let explicitYear = Int(basename[yearRange]) {
            let titlePart = parseDirectory(name: String(basename[..<start]))
            // Read the marked release year, not an earlier number in the
            // title; preserve that number even if it looks like a year.
            let rawTitle = String(basename[..<start])
            let formatted = rawTitle.replacingOccurrences(of: ".", with: " ")
                .replacingOccurrences(of: "_", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            if !formatted.isEmpty {
                title = titlePart.year == nil ? titlePart.title : formatted
                year = explicitYear
            }
        }

        // Without a year or episode marker, a known technical suffix still
        // separates the movie title from release-group and codec labels.
        var trailingMetadata = ""
        let fullRange = NSRange(basename.startIndex..., in: basename)
        let technical = [technicalBracket, technicalBoundary].compactMap {
            $0.firstMatch(in: basename, range: fullRange)
        }.min { $0.range.location < $1.range.location }
        if !personalRecording, !isExtra, year == nil, season == nil, episodes.isEmpty, date == nil,
           let technical, let range = Range(technical.range, in: basename) {
            let rawPrefix = String(basename[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            let prefix = replacing(trailingAudioTechnical, in: rawPrefix)
            let trailer = movieTechnicalTrailer.firstMatch(in: prefix, range: NSRange(prefix.startIndex..., in: prefix))
            let split = trailer.flatMap { Range($0.range, in: prefix) }
            let name = split.map { String(prefix[..<$0.lowerBound]) } ?? prefix
            let candidate = parseDirectory(name: name).title.trimmingCharacters(in: CharacterSet(charactersIn: " [({"))
            if !candidate.isEmpty && candidate.unicodeScalars.contains(where: { CharacterSet.letters.contains($0) }) {
                title = candidate
                if let split { trailingMetadata = String(prefix[split]) }
            }
        }

        // A year or episode marker makes following tags unambiguous. Otherwise
        // accept only bracketed annotations so "The English Patient" stays a title.
        let marker = libraryRegex(#"(?i)(?:^|[. _(-])(?:19|20)[0-9]{2}(?![0-9])|(?:^|[. _-])(?:s[0-9]{1,2}e[0-9]{1,3}|[0-9]{1,2}x[0-9]{1,3})(?![0-9])"#)
        let cut = marker.firstMatch(in: basename, range: NSRange(basename.startIndex..., in: basename))
        let suffix = cut.map { (basename as NSString).substring(from: NSMaxRange($0.range)) } ?? ""
        let brackets = libraryRegex(#"\[([^\]]+)\]|\(([^)]+)\)"#)
        let metadata = matches(metadataPattern, in: suffix + trailingMetadata)
            + matches(brackets, in: basename).flatMap { group in
                matches(metadataPattern, in: group[1] ?? group[2] ?? "")
            }
        var languages: [String] = []
        var edition: String?
        var dualAudio = false
        for tag in metadata.compactMap({ $0[1] }) {
            let value = tag.replacingOccurrences(of: #"[. _-]+"#, with: " ", options: .regularExpression).lowercased()
            if value == "dual audio" { dualAudio = true }
            else if value == "theatrical" || value.contains("cut") || value.hasPrefix("extended") || value.contains("collector") {
                let label = value.hasPrefix("director") ? "Director’s Cut" : value.capitalized
                edition = edition ?? label
            }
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
        if !personalRecording, year != nil || technical != nil {
            let cleanedTitle = replacing(formatSuffix, in: title)
            if !cleanedTitle.isEmpty { title = cleanedTitle }
        }
        if !personalRecording, season == nil, episodes.isEmpty, !isExtra,
           let suffix = explicitEditionSuffix.firstMatch(in: title, range: NSRange(title.startIndex..., in: title)),
           let matchRange = Range(suffix.range, in: title), let editionRange = Range(suffix.range(at: 1), in: title) {
            let editionText = title[editionRange].replacingOccurrences(of: #"[. _-]+"#, with: " ", options: .regularExpression)
            let plain = title[..<matchRange.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
            if !plain.isEmpty {
                if edition == nil {
                    let normalized = editionText.lowercased()
                    edition = normalized.hasPrefix("director") ? "Director’s Cut" : editionText.capitalized
                }
                title = plain
            }
        }
        if trailerFolder {
            let withoutTrailerTag = replacing(trailerSuffix, in: title)
            if !withoutTrailerTag.isEmpty { title = withoutTrailerTag }
            isExtra = true
        }
        var alternativeTitles: [String] = []
        if let marker = alternateTitleMarker.firstMatch(in: title, range: NSRange(title.startIndex..., in: title)),
           let range = Range(marker.range, in: title) {
            let primary = title[..<range.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
            let alternate = title[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            if !primary.isEmpty, !alternate.isEmpty,
               primary.caseInsensitiveCompare(alternate) != .orderedSame {
                title = primary
                alternativeTitles = [alternate]
            }
        }
        // A parenthesized release title before technical tags can be a
        // translation or a real part of the title. Record a search hint only;
        // keep the displayed title unless an explicit AKA label was present.
        if alternativeTitles.isEmpty, !personalRecording, season == nil, episodes.isEmpty,
           let hints = matches(bracketedTitleAlternative, in: basename).first,
           let alternate = hints[2], matches(metadataPattern, in: alternate).isEmpty,
           alternate.unicodeScalars.contains(where: { CharacterSet.letters.contains($0) }) {
            alternativeTitles = [parseDirectory(name: alternate).title].filter { !$0.isEmpty }
        }
        let airDate = date?.components ?? folderAirDate
        if let airDate, let subtitle = episodeTitle,
           episodeDate("Episode " + subtitle)?.components == airDate {
            episodeTitle = nil
        }
        return LibraryMediaName(title: title, year: year.flatMap { $0 <= currentYear ? $0 : nil }, season: season, episodes: episodes,
                                airDate: airDate,
                                episodeTitle: episodeTitle, tmdbID: tmdbID, imdbID: imdbID,
                                edition: edition, languages: languages, dualAudio: dualAudio, isExtra: isExtra,
                                discNumber: disc?.number, discCount: disc?.total, alternativeTitles: alternativeTitles)
    }

    private static let episodeNormalizations: [(NSRegularExpression, String)] = [
        (paddedSeasonEpisode, "S$1E$2"),
        (spacedEpisodePattern, "S$1E$2"),
        (styledXEpisode, "S$1E$2")
    ]

    private static func prepareLibraryFilename(_ filename: String, folder: String?, trailerFolder: Bool) ->
        (filename: String, hasReleaseGroup: Bool) {
        let unmarked = removeIdentifiers(filename)
        let withoutOrdinal = trailerFolder || !matches(confirmedEpisodeOrdinal, in: unmarked).isEmpty
            ? replacing(singleDigitOrdinal, in: unmarked) : unmarked
        let withGroupVerified = removeConfirmedReleasePrefix(withoutOrdinal, folder: folder)
        let withoutWebsite = replacing(websitePrefix, in: withGroupVerified)
        let withoutCodecPair = replacing(leadingCodecPair, in: withoutWebsite)
        let release = matches(technicalBoundary, in: withoutCodecPair).isEmpty ? withoutWebsite : withoutCodecPair
        let verbose = replacingEpisodeTokens(verboseSeasonEpisode, in: release) { match, _ in
            verboseSeasonEpisode.replacementString(for: match, in: release, offset: 0, template: "$2 S$1E$3")
                .trimmingCharacters(in: .whitespaces)
        }
        let prepared = episodeNormalizations.reduce(verbose) { value, entry in
            entry.0.stringByReplacingMatches(in: value, range: NSRange(value.startIndex..., in: value),
                                             withTemplate: entry.1)
        }
        // Unwrap before detecting release groups: a bracketed episode at the
        // start is file metadata, not a release-group name.
        let marked = unwrapBracketedEpisodes(in: prepared)
        let cleaned = replacing(leadingReleaseGroup, in: marked)
        let normalized = joinedSeasonEpisode.stringByReplacingMatches(
            in: cleaned, range: NSRange(cleaned.startIndex..., in: cleaned), withTemplate: "$1E$2E$3")
        return (normalized, marked != cleaned)
    }

    private static func unwrapBracketedEpisodes(in value: String) -> String {
        replacingEpisodeTokens(bracketedEpisodePattern, in: value) { match, wrapped in
            guard let inner = Range(match.range(at: 1), in: value),
                  (value[wrapped.lowerBound] == "[") == (value[value.index(before: wrapped.upperBound)] == "]")
            else { return nil }
            return String(value[inner])
        }
    }

    // Both normalizers replace a whole episode token, preserving existing
    // separators so beginning-of-file and subtitle matching see the same boundaries.
    private static func replacingEpisodeTokens(_ pattern: NSRegularExpression, in value: String,
                                               replacement: (NSTextCheckingResult, Range<String.Index>) -> String?) -> String {
        let range = NSRange(value.startIndex..., in: value)
        let matches = pattern.matches(in: value, range: range)
        guard !matches.isEmpty else { return value }
        let result = NSMutableString(string: value)
        func separator(_ character: Character) -> Bool { character.isWhitespace || "._-".contains(character) }
        for match in matches.reversed() {
            guard let found = Range(match.range, in: value), let token = replacement(match, found) else { continue }
            let before = found.lowerBound != value.startIndex
                && !separator(value[value.index(before: found.lowerBound)])
            let after = found.upperBound != value.endIndex && !separator(value[found.upperBound])
            result.replaceCharacters(in: match.range, with: (before ? " " : "") + token + (after ? " " : ""))
        }
        return result as String
    }

    private static func corroboratedCompactEpisode(in basename: String, folder: String) ->
        (show: ParsedMedia, episode: Int)? {
        guard !matches(technicalBoundary, in: folder).isEmpty,
              !matches(technicalBoundary, in: basename).isEmpty,
              let compact = matches(compactReleaseEpisode, in: basename).first, let title = compact[1],
              let season = compact[2].flatMap(Int.init), let episode = compact[3].flatMap(Int.init),
              let combined = compact[2].flatMap({ prefix in compact[3].flatMap { Int(prefix + $0) } }),
              !(1900...2099).contains(combined) else { return nil }
        let release = parseDirectory(name: folder)
        guard release.episode == nil, release.season == season, !release.title.isEmpty,
              normalizedName(release.title) == normalizedName(parseDirectory(name: title).title) else { return nil }
        return (release, episode)
    }

    private static func episodeFromSeasonFolder(in basename: String) -> (number: Int, subtitle: String?)? {
        let range = NSRange(basename.startIndex..., in: basename)
        guard let match = folderEpisodePattern.firstMatch(in: basename, range: range) else { return nil }
        let parenthesized = match.range(at: 1).location != NSNotFound
        guard let numberRange = Range(match.range(at: parenthesized ? 1 : 2), in: basename),
              let number = Int(basename[numberRange]) else { return nil }
        let offset = parenthesized ? basename.index(after: numberRange.upperBound) : numberRange.upperBound
        return (number, explicitLibraryEpisodeTitle(after: String(basename[offset...])))
    }

    private static func absoluteFolderEpisode(in basename: String) -> (number: Int, subtitle: String?)? {
        let range = NSRange(basename.startIndex..., in: basename)
        guard let match = folderAbsoluteStart.firstMatch(in: basename, range: range),
              let markerRange = Range(match.range, in: basename),
              let numberRange = Range(match.range(at: 1), in: basename),
              let number = Int(basename[numberRange]) else { return nil }
        return (number, explicitLibraryEpisodeTitle(after: String(basename[markerRange.upperBound...])))
    }

    private static func titledEpisode(in basename: String, showFolder: String, seasonFolder: Int?) ->
        (show: ParsedMedia, episode: Int?, subtitle: String?, explicitlyNumbered: Bool)? {
        let folderTitle = replacing(showFolderLanguage, in: showFolder)
        let show = parseDirectory(name: folderTitle)
        let name = normalizedName(show.title)
        guard !name.isEmpty else { return nil }
        let fullRange = NSRange(basename.startIndex..., in: basename)
        for match in titleNumberSeparator.matches(in: basename, range: fullRange) {
            guard let start = Range(match.range, in: basename)?.lowerBound,
                  let numberRange = Range(match.range(at: 2), in: basename), let episode = Int(basename[numberRange]),
                  normalizedName(String(basename[..<start])) == name else { continue }
            let subtitle = explicitLibraryEpisodeTitle(after: String(basename[numberRange.upperBound...]))
            return (show, episode, subtitle, match.range(at: 1).location != NSNotFound)
        }
        // A matching show prefix and named season folder identify a titled
        // episode, but do not tell us its episode number.
        if seasonFolder != nil, let separator = titledEpisodeSeparator.firstMatch(in: basename, range: fullRange),
           let range = Range(separator.range, in: basename),
           normalizedName(String(basename[..<range.lowerBound])) == name {
            let subtitle = parseDirectory(name: String(basename[range.upperBound...])).title
            if !subtitle.isEmpty { return (show, nil, subtitle, false) }
        }
        return nil
    }

    private static func looksLikeOpaqueEpisodeFile(_ basename: String, releaseFolder: String) -> Bool {
        if !matches(opaqueEpisodeFile, in: basename).isEmpty { return true }
        // Mixed-case opaque stems are less clear than hexadecimal names.
        // Require an independently tagged release folder before using it.
        return !matches(opaqueMixedCaseFile, in: basename).isEmpty
            && !matches(technicalBoundary, in: releaseFolder).isEmpty
    }

    private static func seasonEpisode(in basename: String, showHint: String?)
        -> (show: ParsedMedia, season: Int, episodes: [Int], subtitle: String?)? {
        if let sequence = episodeSequence(in: basename, showHint: showHint) { return sequence }
        let range = NSRange(basename.startIndex..., in: basename)
        guard let fields = matches(singleSeasonEpisode, in: basename).first,
              let title = fields[1] ?? showHint,
              let season = (fields[2] ?? fields[4]).flatMap(Int.init),
              let episode = (fields[3] ?? fields[5]).flatMap(Int.init) else { return nil }
        let subtitle = singleSeasonEpisode.firstMatch(in: basename, range: range).flatMap {
            explicitLibraryEpisodeTitle(after: (basename as NSString).substring(from: NSMaxRange($0.range)))
        }
        return (parseDirectory(name: title), season, [episode], subtitle)
    }

    private static func episodeSequence(in basename: String, showHint: String?)
        -> (show: ParsedMedia, season: Int, episodes: [Int], subtitle: String?)? {
        let range = NSRange(basename.startIndex..., in: basename)
        if let fields = matches(sequencePattern, in: basename).first,
           let title = fields[1] ?? showHint, let season = fields[2].flatMap(Int.init),
           let first = fields[3].flatMap(Int.init), let rest = fields[4] {
            var episodes = [first]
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
            let subtitle = sequencePattern.firstMatch(in: basename, range: range).flatMap {
                explicitLibraryEpisodeTitle(after: (basename as NSString).substring(from: NSMaxRange($0.range)))
            }
            return (parseDirectory(name: title), season, episodes, subtitle)
        }
        if let fields = matches(xEpisodeListPattern, in: basename).first,
           let title = fields[1] ?? showHint, let season = fields[2].flatMap(Int.init),
           let first = fields[3].flatMap(Int.init), let rest = fields[4] {
            var episodes = [first]
            for value in rest.lowercased().split(separator: "x").compactMap({ Int($0) }) where !episodes.contains(value) {
                episodes.append(value)
            }
            let subtitle = xEpisodeListPattern.firstMatch(in: basename, range: range).flatMap {
                explicitLibraryEpisodeTitle(after: (basename as NSString).substring(from: NSMaxRange($0.range)))
            }
            return (parseDirectory(name: title), season, episodes, subtitle)
        }
        return nil
    }

    private static func explicitLibraryEpisodeTitle(after marker: String) -> String? {
        guard marker.hasPrefix(" - ") else { return nil }
        let firstPart = String(marker.dropFirst(3)).components(separatedBy: " - ")[0]
        guard episodeDate("Episode " + firstPart) == nil else { return nil }
        let title = parseDirectory(name: firstPart).title
        return title.isEmpty ? nil : title
    }

    private static func normalizedName(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(String.init).joined()
    }

    private static func explicitSeasonFolderTitle(_ text: String, year: Int?) -> String {
        guard let year, let range = text.range(of: #"(?i)[. _(-]+"# + String(year) + #"[)]?$"#, options: .regularExpression)
        else { return text }
        return String(text[..<range.lowerBound])
    }

    private static func removeConfirmedReleasePrefix(_ filename: String, folder: String?) -> String {
        guard let folder, !matches(technicalBoundary, in: folder).isEmpty,
              let group = matches(pairedReleaseGroup, in: folder).first?[1],
              filename.count > group.count + 1,
              String(filename.prefix(group.count)).caseInsensitiveCompare(group) == .orderedSame,
              filename.dropFirst(group.count).first == "-" else { return filename }
        let candidate = String(filename.dropFirst(group.count + 1))
        let parsedFolder = parseDirectory(name: String(folder.dropLast(group.count + 1)))
        let parsedCandidate = parse(filename: candidate, libraryYearInference: true)
        guard let year = parsedFolder.year, year == parsedCandidate.year,
              !parsedFolder.title.isEmpty,
              normalizedName(parsedFolder.title) == normalizedName(parsedCandidate.title) else { return filename }
        return candidate
    }

    private static func explicitDisc(in value: String) -> (range: NSRange, number: Int, total: Int?)? {
        let ns = value as NSString
        for match in discMarker.matches(in: value, range: NSRange(location: 0, length: ns.length)) {
            guard let number = Int(ns.substring(with: match.range(at: 1))) else { continue }
            let totalRange = match.range(at: 2)
            let total = totalRange.location == NSNotFound ? nil : Int(ns.substring(with: totalRange))
            if let total, number > total { continue }
            let tail = ns.substring(from: NSMaxRange(match.range))
            let suffix = tail.trimmingCharacters(in: CharacterSet(charactersIn: " ._-"))
            let marked = ns.substring(with: match.range).contains("(") || ns.substring(with: match.range).contains("[")
            // Without brackets or an explicit total, only treat a terminal
            // token as a disc marker. Do not eat words in an ordinary title.
            guard marked || total != nil || suffix.isEmpty else { continue }
            return (match.range, number, total)
        }
        return nil
    }

    private static func localizedEpisode(in value: String) -> (title: String, season: Int?, number: Int?)? {
        let range = NSRange(value.startIndex..., in: value)
        let seasonMatch = cjkSeason.firstMatch(in: value, range: range)
        let episodeMatch = cjkEpisode.firstMatch(in: value, range: range)
        let positions = [seasonMatch, episodeMatch].compactMap { $0?.range.location }
        guard let start = positions.min(), start > 0 else { return nil }
        let title = (value as NSString).substring(to: start)
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "._-")))
        guard !title.isEmpty else { return nil }
        let season = matches(cjkSeason, in: value).first
            .flatMap { ($0[1] ?? $0[2] ?? $0[3]).flatMap(localizedNumber) }
        let episode = matches(cjkEpisode, in: value).first?[1].flatMap(localizedNumber)
        guard season != nil || episode != nil else { return nil }
        return (title, season, episode)
    }

    private static func localizedNumber(_ text: String) -> Int? {
        if let integer = Int(text) { return integer }
        let digits: [Character: Int] = [
            "零": 0, "〇": 0, "一": 1, "二": 2, "两": 2, "兩": 2, "三": 3, "四": 4,
            "五": 5, "六": 6, "七": 7, "八": 8, "九": 9
        ]
        var total = 0
        var pending: Int?
        var lastUnit = 1000
        for character in text {
            if let digit = digits[character] {
                guard pending == nil || pending == 0 else { return nil }
                pending = digit
            } else {
                let unit = character == "百" ? 100 : character == "十" ? 10 : 0
                guard unit > 0, unit < lastUnit, pending != 0 else { return nil }
                total += (pending ?? 1) * unit
                pending = nil
                lastUnit = unit
            }
        }
        return total + (pending ?? 0)
    }

    private static func compactShowEpisode(in file: String, show: String?) -> Int? {
        guard let show else { return nil }
        let words = parseDirectory(name: show).title.split(whereSeparator: { $0.isWhitespace || $0 == "." || $0 == "_" })
        guard !words.isEmpty else { return nil }
        let prefix = words.map { NSRegularExpression.escapedPattern(for: String($0)) }.joined(separator: "[. _-]+")
        let pattern = libraryRegex("(?i)^" + prefix + #"[. _]+-[. _]+([0-9]{1,3})(?:$|[. _-])"#)
        return matches(pattern, in: file).first?[1].flatMap(Int.init)
    }

    private static func compactEpisode(in file: String, show: String, season: Int) -> Int? {
        let title = parseDirectory(name: show).title
        let parts = title.split(whereSeparator: { $0.isWhitespace || $0 == "." || $0 == "_" })
        guard !parts.isEmpty else { return nil }
        let pattern = "(?i)^" + parts.map { NSRegularExpression.escapedPattern(for: String($0)) }.joined(separator: "[. _-]+")
        let prefix = libraryRegex(pattern)
        guard let match = prefix.firstMatch(in: file, range: NSRange(file.startIndex..., in: file)) else { return nil }
        let suffix = (file as NSString).substring(from: NSMaxRange(match.range))
        guard let compact = matches(compactFolderEpisode, in: suffix).first,
              compact[1].flatMap(Int.init) == season else { return nil }
        return compact[2].flatMap(Int.init)
    }

    private static func explicitNamedEpisode(in basename: String) -> (title: String, number: Int, subtitle: String?)? {
        let range = NSRange(basename.startIndex..., in: basename)
        guard let match = namedAbsoluteEpisode.firstMatch(in: basename, range: range),
              let titleRange = Range(match.range(at: 1), in: basename),
              let numberRange = Range(match.range(at: 2), in: basename),
              let markerRange = Range(match.range, in: basename),
              let number = Int(basename[numberRange]) else { return nil }
        return (String(basename[titleRange]), number,
                explicitLibraryEpisodeTitle(after: String(basename[markerRange.upperBound...])))
    }

    private static func absoluteEpisode(in basename: String, hasReleaseGroup: Bool) -> (title: String, number: Int)? {
        if let named = explicitNamedEpisode(in: basename) {
            return (named.title, named.number)
        }
        // Bare ending numbers are ambiguous in movie titles. Require both a
        // release-group prefix and a bracketed release tag before treating
        // them as absolute episode numbers.
        let evidence = !matches(animeEvidence, in: basename).isEmpty
        if hasReleaseGroup || (evidence && !matches(technicalBoundary, in: basename).isEmpty),
           let match = matches(animeDatedAbsolute, in: basename).first,
           let title = match[1], let number = match[2].flatMap(Int.init),
           (number < 1000 || (evidence && !(1900...2099).contains(number))) {
            return (title, number)
        }
        guard hasReleaseGroup, evidence else { return nil }
        if let match = matches(markedFansubEpisode, in: basename).first,
           let title = match[1], let number = match[2].flatMap(Int.init) {
            return (title, number)
        }
        if let match = matches(animeSuffixEpisode, in: basename).first,
           let title = match[1], let number = match[2].flatMap(Int.init) {
            return (title, number)
        }
        if let match = matches(animePrefixEpisode, in: basename).first,
           let title = match[2], let number = match[1].flatMap(Int.init) {
            return (title, number)
        }
        return nil
    }

    private static func episodeDate(_ basename: String) -> (title: String, components: DateComponents)? {
        if let match = matches(datePattern, in: basename).first, let title = match[1],
           let year = match[2].flatMap(Int.init), let month = match[3].flatMap(Int.init),
           let day = match[4].flatMap(Int.init), let date = validDate(year: year, month: month, day: day) {
            return (title, date)
        }
        // A leading day above 12 makes day-month-year unambiguous.
        if let match = matches(dayFirstEpisodeDate, in: basename).first, let title = match[1],
           let day = match[2].flatMap(Int.init), let month = match[3].flatMap(Int.init),
           let year = match[4].flatMap(Int.init), let date = validDate(year: year, month: month, day: day) {
            return (title, date)
        }
        let monthNames = ["january", "february", "march", "april", "may", "june", "july", "august",
                          "september", "october", "november", "december"]
        if let match = matches(namedDatePattern, in: basename).first, let title = match[1],
           let monthName = match[2]?.lowercased(), let month = monthNames.firstIndex(of: monthName),
           let day = match[3].flatMap(Int.init), let year = match[4].flatMap(Int.init),
           let date = validDate(year: year, month: month + 1, day: day) {
            return (title, date)
        }
        return nil
    }

    private static func validDate(year: Int, month: Int, day: Int) -> DateComponents? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let components = DateComponents(year: year, month: month, day: day)
        guard components.isValidDate(in: calendar) else { return nil }
        return components
    }

    private static func parseDirectory(name: String) -> ParsedMedia { parse(filename: name + ".mkv", libraryYearInference: true) }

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
