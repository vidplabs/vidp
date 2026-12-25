// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import XCTest
@testable import VidpLibrary

final class LibraryMediaNameTests: XCTestCase {
    func testEmbeddedFilmIDsPreferTheFilenameAndPreserveAnEditionHint() {
        let result = MediaNameParser.parse(
            filename: "Blade Runner (Final Cut) 2007 {imdb-tt0083658} [English].mkv",
            folders: ["Blade Runner (2007) {tmdb-78} {imdb-tt0000000}"])
        XCTAssertEqual(result.title, "Blade Runner")
        XCTAssertEqual(result.year, 2007)
        XCTAssertEqual(result.tmdbID, 78)
        XCTAssertEqual(result.imdbID, "tt0083658")
        XCTAssertEqual(result.edition, "Final Cut")
        XCTAssertEqual(result.languages, ["English"])
    }

    func testMovieAndSeasonFoldersSupplyMissingContext() {
        let movie = MediaNameParser.parse(filename: "Disc 1.mkv", folders: ["Movies", "Pather Panchali (1955)"])
        XCTAssertEqual(movie.title, "Pather Panchali")
        XCTAssertEqual(movie.year, 1955)
        let episode = MediaNameParser.parse(filename: "03 - A New Friend.mkv", folders: ["TV", "Example Show", "Season 02"])
        XCTAssertEqual(episode.title, "Example Show")
        XCTAssertEqual(episode.season, 2)
        XCTAssertEqual(episode.episodes, [3])
        let special = MediaNameParser.parse(filename: "E01.mkv", folders: ["Example Show", "Specials"])
        XCTAssertEqual(special.season, 0)
        XCTAssertEqual(special.episodes, [1])
    }

    func testEpisodeListsAndRangesAreDifferent() {
        XCTAssertEqual(MediaNameParser.parse(filename: "Show.S01E01E03.mkv", folders: []).episodes, [1, 3])
        XCTAssertEqual(MediaNameParser.parse(filename: "Show.S01E01-E03.mkv", folders: []).episodes, [1, 2, 3])
        XCTAssertEqual(MediaNameParser.parse(filename: "Show.S01E01E03-E05.mkv", folders: []).episodes, [1, 3, 4, 5])
        XCTAssertEqual(MediaNameParser.parse(filename: "Show.S01E03.mkv", folders: ["Show", "Season 02"]).season, 1)
    }

    func testFolderTitlePreservesEpisodeRangesAndLists() {
        let folders = ["Example Show", "Season 01"]
        let range = MediaNameParser.parse(filename: "S01E01-E03 - Shared Story.mkv", folders: folders)
        XCTAssertEqual(range.title, "Example Show")
        XCTAssertEqual(range.season, 1)
        XCTAssertEqual(range.episodes, [1, 2, 3])
        XCTAssertEqual(range.episodeTitle, "Shared Story")
        XCTAssertEqual(MediaNameParser.parse(filename: "S01E01E03.mkv", folders: folders).episodes, [1, 3])
        XCTAssertEqual(MediaNameParser.parse(filename: "1x01x03.mkv", folders: folders).episodes, [1, 3])
    }

    func testFolderEpisodeKeepsItsNumberAndAirDate() {
        let result = MediaNameParser.parse(filename: "S01E03 - 2024-05-01.mkv",
                                           folders: ["Example Show", "Season 01"])
        XCTAssertEqual(result.title, "Example Show")
        XCTAssertEqual(result.season, 1)
        XCTAssertEqual(result.episodes, [3])
        XCTAssertEqual(result.airDate, DateComponents(year: 2024, month: 5, day: 1))
        let titleOnly = MediaNameParser.parse(filename: "Example Show - 2024-05-01.mkv", folders: [])
        XCTAssertEqual(titleOnly.title, "Example Show")
        XCTAssertTrue(titleOnly.episodes.isEmpty)
    }

    func testMatchingShowTitleWinsOverBareNumberGuess() {
        for (show, number, subtitle) in [("24", 3, "Pilot"), ("Example Show", 7, "The Return")] {
            let folders = [show, "Season 01"]
            for date in ["", " - 17-05-2024"] {
                let filename = String(format: "%@ - %02d - %@%@.mkv", show, number, subtitle, date)
                let result = MediaNameParser.parse(filename: filename, folders: folders)
                XCTAssertEqual(result.title, show, filename)
                XCTAssertEqual(result.season, 1, filename)
                XCTAssertEqual(result.episodes, [number], filename)
                XCTAssertEqual(result.episodeTitle, subtitle, filename)
                XCTAssertEqual(result.airDate, date.isEmpty ? nil : DateComponents(year: 2024, month: 5, day: 17))
            }
            let dated = MediaNameParser.parse(filename: show + " - 17-05-2024.mkv", folders: folders)
            XCTAssertEqual(dated.title, show)
            XCTAssertTrue(dated.episodes.isEmpty)
            XCTAssertEqual(dated.airDate, DateComponents(year: 2024, month: 5, day: 17))
        }
    }

    func testEpisodeMarkerDateAndFolderPrecedence() {
        let season = ["Example Show", "Season 01"]
        let date = DateComponents(year: 2024, month: 5, day: 1)
        let cases: [(file: String, folders: [String], season: Int?, episodes: [Int],
                     subtitle: String?, date: DateComponents?)] = [
            ("E03 - 2024-05-01.mkv", season, 1, [3], nil, date),
            ("Ep03 - 2024-05-01.mkv", season, 1, [3], nil, date),
            ("Episode 03 - 2024-05-01.mkv", season, 1, [3], nil, date),
            ("03 - 2024-05-01.mkv", season, 1, [3], nil, date),
            ("E03 - The Return - 2024-05-01.mkv", season, 1, [3], "The Return", date),
            ("Example Show - E03 - The Return.mkv", season, 1, [3], "The Return", nil),
            ("Example Show - Ep03 - The Return - 2024-05-01.mkv", season, 1, [3], "The Return", date),
            ("Example Show - The Return.mkv", season, 1, [], "The Return", nil),
            ("Example Show.S02E03 - 2024-05-01.mkv", season, 2, [3], nil, date),
            ("Example Show - 2024-05-01.mkv", season, nil, [], nil, date),
            ("Example Show - 2024-05-01.mkv", [], nil, [], nil, date)
        ]
        for entry in cases {
            let result = MediaNameParser.parse(filename: entry.file, folders: entry.folders)
            XCTAssertEqual(result.title, "Example Show", entry.file)
            XCTAssertEqual(result.season, entry.season, entry.file)
            XCTAssertEqual(result.episodes, entry.episodes, entry.file)
            XCTAssertEqual(result.episodeTitle, entry.subtitle, entry.file)
            XCTAssertEqual(result.airDate, entry.date, entry.file)
        }
    }

    func testExplicitEpisodeEvidenceWinsAcrossFolderAndDateMatrix() {
        let date = DateComponents(year: 2024, month: 5, day: 1)
        for show in ["Example Show", "24"] {
            for marker in ["E03", "Ep 03", "Episode 03"] {
                for (suffix, subtitle, airDate) in [
                    ("", nil, nil),
                    (" - The Return", "The Return" as String?, nil),
                    (" - 2024-05-01", nil, date as DateComponents?),
                    (" - The Return - 2024-05-01", "The Return", date)
                ] {
                    let file = show + " - " + marker + suffix + ".mkv"
                    let found = MediaNameParser.parse(filename: file, folders: [])
                    XCTAssertEqual(found.title, show, file)
                    XCTAssertNil(found.season, file)
                    XCTAssertEqual(found.episodes, [3], file)
                    XCTAssertEqual(found.episodeTitle, subtitle, file)
                    XCTAssertEqual(found.airDate, airDate, file)
                    XCTAssertTrue(found.requiresEpisodeReview, file)
                }
            }
            for (folder, season) in [("Season 01", 1 as Int?), ("Specials", 0), (nil, nil)] {
                let folders = ["TV", show] + (folder.map { [$0] } ?? [])
                for marker in ["E03", "Ep 03", "Episode 03"] {
                    for titlePrefix in ["", show + " - "] {
                        for (suffix, subtitle, airDate) in [
                            ("", nil, nil),
                            (" - The Return", "The Return" as String?, nil),
                            (" - 2024-05-01", nil, date as DateComponents?),
                            (" - The Return - 2024-05-01", "The Return", date)
                        ] {
                            let file = titlePrefix + marker + suffix + ".mkv"
                            let path = (folders + [file]).joined(separator: "/")
                            let found = MediaNameParser.parse(filename: file, folders: folders)
                            XCTAssertEqual(found.title, show, path)
                            XCTAssertEqual(found.season, season, path)
                            XCTAssertEqual(found.episodes, [3], path)
                            XCTAssertEqual(found.episodeTitle, subtitle, path)
                            XCTAssertEqual(found.airDate, airDate, path)
                            XCTAssertEqual(found.requiresEpisodeReview, season == nil, path)
                        }
                    }
                }
            }
        }
    }

    func testValidatedDatesDoNotBecomeEpisodeRanges() {
        let may1 = DateComponents(year: 2024, month: 5, day: 1)
        let may17 = DateComponents(year: 2024, month: 5, day: 17)
        let cases: [(String, [Int], DateComponents?)] = [
            ("Example_Show_S01E03_2024-05-01.mkv", [3], may1),
            ("Example_Show_1x03_2024-05-01.mkv", [3], may1),
            ("Example_Show_S01E03_1080p.mkv", [3], nil),
            ("Example.Show.S01E03-17-05-2024.mkv", [3], may17),
            ("Example.Show.S01E03-E05-17-05-2024.mkv", [3, 4, 5], may17),
            ("Example.Show.S01E03E05-17-05-2024.mkv", [3, 5], may17),
            ("Example.Show.S01E03-17.mkv", Array(3...17), nil)
        ]
        for (file, episodes, date) in cases {
            let result = MediaNameParser.parse(filename: file, folders: [])
            XCTAssertEqual(result.title, "Example Show", file)
            XCTAssertEqual(result.season, 1, file)
            XCTAssertEqual(result.episodes, episodes, file)
            XCTAssertEqual(result.airDate, date, file)
        }
    }

    func testEpisodeTokenBoundariesWithDatesAndQualityTags() {
        let date = DateComponents(year: 2024, month: 5, day: 17)
        for (dateText, dateSeparator) in [
            ("17-05-2024", "-"), ("2024-05-17", "_"), ("May 17, 2024", " - ")
        ] {
            for quality in ["", "[1080p]", "(1080p)", "_1080p", ".1080p", " [1080p]"] {
                for (marker, expected) in [("S01E03", [3]), ("S01E03-E05", [3, 4, 5])] {
                    let file = "Example.Show." + marker + dateSeparator + dateText + quality + ".mkv"
                    let parsed = MediaNameParser.parse(filename: file, folders: [])
                    XCTAssertEqual(parsed.title, "Example Show", file)
                    XCTAssertEqual(parsed.season, 1, file)
                    XCTAssertEqual(parsed.episodes, expected, file)
                    XCTAssertEqual(parsed.airDate, date, file)
                }
            }
        }
        for spacer in ["_", ".", " ", "-"] {
            for join in ["and", "&"] {
                let prefix = ["Example", "Show", "S01E03", join].joined(separator: spacer)
                for (marker, expected) in [("S01E05", [3, 5]), ("S02E05", [3])] {
                    let file = [prefix, marker, "1080p"].joined(separator: spacer) + ".mkv"
                    let parsed = MediaNameParser.parse(filename: file, folders: [])
                    XCTAssertEqual(parsed.season, 1, file)
                    XCTAssertEqual(parsed.episodes, expected, file)
                }
            }
        }
    }

    func testOpaqueFilePreservesAllDatedReleaseFolderEpisodeFields() {
        let date = DateComponents(year: 2024, month: 5, day: 1)
        for (marker, season, episodes) in [
            ("S01E03", 1 as Int?, [3]), ("S01E03-E05", 1, [3, 4, 5]),
            ("1x03x05", 1, [3, 5]), ("E03", nil, [3])
        ] {
            for subtitle in [nil, "The Return" as String?] {
                var release = "Example Show - " + marker
                if let subtitle { release += " - " + subtitle }
                release += " - 2024-05-01"
                let parsed = MediaNameParser.parse(filename: "d34db33fd34db33fd34db33f.mkv", folders: [release])
                XCTAssertEqual(parsed.title, "Example Show", release)
                XCTAssertEqual(parsed.season, season, release)
                XCTAssertEqual(parsed.episodes, episodes, release)
                XCTAssertEqual(parsed.airDate, date, release)
                XCTAssertEqual(parsed.episodeTitle, subtitle, release)
            }
        }
        let direct = MediaNameParser.parse(filename: "Other Show.S02E04.mkv",
            folders: ["Example Show S01E03 - 2024-05-01"])
        XCTAssertEqual(direct.title, "Other Show")
        XCTAssertEqual(direct.episodes, [4])
        XCTAssertNil(direct.airDate)
    }

    func testOpaqueFileRecoversSequencesFromReleaseFolder() {
        for (release, expected) in [
            ("Example.Show.S01E01-E03.1080p", [1, 2, 3]),
            ("Example.Show.S01E01E03.1080p", [1, 3]),
            ("Example.Show.1x01x03.1080p", [1, 3])
        ] {
            let result = MediaNameParser.parse(filename: "d34db33fd34db33fd34db33f.mkv", folders: [release])
            XCTAssertEqual(result.title, "Example Show", release)
            XCTAssertEqual(result.season, 1, release)
            XCTAssertEqual(result.episodes, expected, release)
        }
        let explicit = MediaNameParser.parse(filename: "Different.Show.S02E04.mkv",
                                             folders: ["Example.Show.S01E01-E03.1080p"])
        XCTAssertEqual(explicit.episodes, [4])
        XCTAssertEqual(explicit.season, 2)
    }

    func testNumberRangesAndBracketedEpisodeMarkers() {
        let joined = MediaNameParser.parse(filename: "Show.S03E01-04 - Shared Story.mkv", folders: [])
        XCTAssertEqual(joined.episodes, [1, 2, 3, 4])
        XCTAssertEqual(joined.episodeTitle, "Shared Story")
        XCTAssertEqual(MediaNameParser.parse(filename: "Show.S03E01+03.mkv", folders: []).episodes, [1, 3])
        let bracketed = MediaNameParser.parse(filename: "The Sopranos - [05x07] - In Camelot.mp4", folders: [])
        XCTAssertEqual(bracketed.title, "The Sopranos")
        XCTAssertEqual(bracketed.season, 5)
        XCTAssertEqual(bracketed.episodes, [7])
        XCTAssertEqual(bracketed.episodeTitle, "In Camelot")
    }

    func testVerboseEpisodeMarkersPreserveTheirContextAndSubtitles() {
        for (prefix, folders) in [
            ("Example Show - ", []),
            ("Example.Show.", []),
            ("", ["Example Show", "Season 01"])
        ] {
            for marker in ["Season 1 Episode 3", "Saison 1 Épisode 3", "Season_1_Episode_3"] {
                for (suffix, subtitle) in [(" - Pilot", "Pilot" as String?), (".1080p", nil)] {
                    let file = prefix + marker + suffix + ".mkv"
                    let result = MediaNameParser.parse(filename: file, folders: folders)
                    XCTAssertEqual(result.title, "Example Show", file)
                    XCTAssertEqual(result.season, 1, file)
                    XCTAssertEqual(result.episodes, [3], file)
                    XCTAssertEqual(result.episodeTitle, subtitle, file)
                }
            }
        }
        let datedShow = MediaNameParser.parse(filename: "Example Show Season 1 (2020) Episode 3 - Pilot.mkv", folders: [])
        XCTAssertEqual(datedShow.title, "Example Show")
        XCTAssertEqual(datedShow.year, 2020)
        XCTAssertEqual(datedShow.episodeTitle, "Pilot")
    }

    func testBracketedEpisodeMarkersKeepTheirTokenBoundaries() {
        let airDate = DateComponents(year: 2024, month: 5, day: 1)
        for (open, close) in [("[", "]"), ("(", ")")] {
            for (marker, episodes) in [("S01E03", [3]), ("1x03", [3]), ("S01E03-E05", [3, 4, 5])] {
                for (prefix, folders) in [
                    ("Example.Show", []), ("Example Show - ", []),
                    ("[ReleaseGroup]", ["Example Show", "Season 01"]),
                    ("", ["Example Show", "Season 01"])
                ] {
                    for (suffix, subtitle, date) in [
                        (".1080p", nil, nil),
                        ("1080p", nil, nil),
                        (" - The Return - 2024-05-01", "The Return" as String?, airDate as DateComponents?)
                    ] {
                        let file = prefix + open + marker + close + suffix + ".mkv"
                        let result = MediaNameParser.parse(filename: file, folders: folders)
                        XCTAssertEqual(result.title, "Example Show", file)
                        XCTAssertEqual(result.season, 1, file)
                        XCTAssertEqual(result.episodes, episodes, file)
                        XCTAssertEqual(result.episodeTitle, subtitle, file)
                        XCTAssertEqual(result.airDate, date, file)
                    }
                }
            }
        }
    }

    func testDateEpisodesValidateTheCalendar() {
        let date = MediaNameParser.parse(filename: "The Daily Show.2024.02.29.1080p.mkv", folders: [])
        XCTAssertEqual(date.title, "The Daily Show")
        XCTAssertEqual(date.airDate?.year, 2024)
        XCTAssertEqual(date.airDate?.month, 2)
        XCTAssertEqual(date.airDate?.day, 29)
        XCTAssertNil(date.year)
        XCTAssertNil(MediaNameParser.parse(filename: "Show.2023.02.29.mkv", folders: []).airDate)
    }

    func testLanguageWordsInTitlesAreNotTreatedAsTags() {
        let result = MediaNameParser.parse(filename: "The.English.Patient.1996.[Hindi.Dual.Audio].mkv", folders: [])
        XCTAssertEqual(result.title, "The English Patient")
        XCTAssertEqual(result.languages, ["Hindi"])
        XCTAssertTrue(result.dualAudio)
    }

    func testReleaseFolderSuppliesContextForAnObfuscatedFilename() {
        let result = MediaNameParser.parse(filename: "abc123.mkv",
            folders: ["Movies", "Example.Movie.2017.1080p.BluRay"])
        XCTAssertEqual(result.title, "Example Movie")
        XCTAssertEqual(result.year, 2017)
    }

    func testExplicitSeriesYearInMatchingSeasonFolder() {
        let result = MediaNameParser.parse(filename: "1923.S01E02.mkv",
            folders: ["TV", "1923 (2022)", "Season 01"])
        XCTAssertEqual(result.title, "1923")
        XCTAssertEqual(result.year, 2022)
        XCTAssertEqual(result.episodes, [2])
    }

    func testGroupedReleaseAndLocalizedSeriesNames() {
        let episode = MediaNameParser.parse(filename: "[Group] Example Show (US) S01E01.mkv", folders: [])
        XCTAssertEqual(episode.title, "Example Show")
        let film = MediaNameParser.parse(filename: "Example Movie (Director's Cut) 2022.mkv", folders: [])
        XCTAssertEqual(film.title, "Example Movie")
        XCTAssertEqual(film.edition, "Director’s Cut")
    }

    func testSpacedEpisodeMarkersAndYearlessTechnicalSuffix() {
        let episode = MediaNameParser.parse(filename: "Example.Show.Season 2 Episode 08.mkv", folders: [])
        XCTAssertEqual(episode.title, "Example Show")
        XCTAssertEqual(episode.season, 2)
        XCTAssertEqual(episode.episodes, [8])
        let movie = MediaNameParser.parse(filename: "Unknown Movie.1080p.WEB-DL.x265-Group.mkv", folders: [])
        XCTAssertEqual(movie.title, "Unknown Movie")
        XCTAssertNil(movie.year)
    }

    func testAnimeAbsoluteNumbersDoNotInventASeason() {
        let suffix = MediaNameParser.parse(filename: "[Subs] Example Anime - 04v2 [1080p][A1B2C3D4].mkv", folders: [])
        XCTAssertEqual(suffix.title, "Example Anime")
        XCTAssertEqual(suffix.episodes, [4])
        XCTAssertNil(suffix.season)
        XCTAssertTrue(suffix.requiresEpisodeReview)
        let prefix = MediaNameParser.parse(filename: "[Subs] 06 - Example Anime [1080p].mkv", folders: [])
        XCTAssertEqual(prefix.title, "Example Anime")
        XCTAssertEqual(prefix.episodes, [6])
        let explicit = MediaNameParser.parse(filename: "Example Anime Episode 366v2.mkv", folders: [])
        XCTAssertEqual(explicit.episodes, [366])
        XCTAssertTrue(explicit.requiresEpisodeReview)
        let movie = MediaNameParser.parse(filename: "Rocky 2 [1080p].mkv", folders: [])
        XCTAssertTrue(movie.episodes.isEmpty)
        XCTAssertFalse(movie.requiresEpisodeReview)
    }

    func testEpisodeOnlyFilenamesUseSpecificShowFolders() {
        let episode = MediaNameParser.parse(filename: "2x05 - The Return.mkv", folders: ["TV", "Example Show"])
        XCTAssertEqual(episode.title, "Example Show")
        XCTAssertEqual(episode.season, 2)
        XCTAssertEqual(episode.episodes, [5])
        let ambiguous = MediaNameParser.parse(filename: "2x05 - The Return.mkv", folders: ["Movies"])
        XCTAssertTrue(ambiguous.episodes.isEmpty)
    }

    func testSeasonPacksAndEpisodeDatesWithExplicitNumbers() {
        let pack = MediaNameParser.parse(filename: "Example Show Saison 2.1080p.mkv", folders: [])
        XCTAssertEqual(pack.title, "Example Show")
        XCTAssertEqual(pack.season, 2)
        XCTAssertTrue(pack.episodes.isEmpty)
        let dates = MediaNameParser.parse(filename: "Example Show.S02E02 - Episode name (14-01-2008).mkv", folders: [])
        XCTAssertEqual(dates.episodes, [2])
        XCTAssertEqual(dates.airDate?.day, 14)
        XCTAssertEqual(dates.airDate?.month, 1)
        XCTAssertEqual(dates.airDate?.year, 2008)
        let list = MediaNameParser.parse(filename: "Example Show - 5x44x45x46.mkv", folders: [])
        XCTAssertEqual(list.episodes, [44, 45, 46])
    }

    func testFilmYearsAndTechnicalLabelsDoNotBecomePartOfTheTitle() {
        let future = MediaNameParser.parse(filename: "Paris 2054, Renaissance (2005).mkv", folders: [])
        XCTAssertEqual(future.title, "Paris 2054, Renaissance")
        XCTAssertEqual(future.year, 2005)
        let yearless = MediaNameParser.parse(filename: "Redline (BD 1080p FLAC) [Group].mkv", folders: [])
        XCTAssertEqual(yearless.title, "Redline")
        let format = MediaNameParser.parse(filename: "Pacific.Rim.3D.2013.1080p.mkv", folders: [])
        XCTAssertEqual(format.title, "Pacific Rim")
    }

    func testExplicitMovieFolderStillBeatsReleaseNameVariations() {
        let movie = MediaNameParser.parse(filename: "Battle.Royale.(Batoru.Rowaiaru).(2000).mkv",
                                          folders: ["Movies", "Battle Royale (2000)"])
        XCTAssertEqual(movie.title, "Battle Royale")
        XCTAssertEqual(movie.year, 2000)
    }

    func testNamedDateEpisodesAndAnimeExtras() {
        let dated = MediaNameParser.parse(filename: "Show.Name.July.30.2021.1080p.mkv", folders: [])
        XCTAssertEqual(dated.title, "Show Name")
        XCTAssertEqual(dated.airDate?.month, 7)
        XCTAssertEqual(dated.airDate?.day, 30)
        let extra = MediaNameParser.parse(filename: "[Subs] Example Anime - NCED01 [BD 1080p].mkv", folders: [])
        XCTAssertEqual(extra.title, "Example Anime")
        XCTAssertTrue(extra.isExtra)
        XCTAssertTrue(extra.episodes.isEmpty)
    }

    func testFolderContextForOpaqueEpisodesAndCompactNumbers() {
        let opaque = MediaNameParser.parse(filename: "d34db33fd34db33fd34db33fd34db33f.mkv",
            folders: ["Example.Show.2024.S02E06.1080p"])
        XCTAssertEqual(opaque.title, "Example Show")
        XCTAssertEqual(opaque.year, 2024)
        XCTAssertEqual(opaque.season, 2)
        XCTAssertEqual(opaque.episodes, [6])
        let explicit = MediaNameParser.parse(filename: "Example.Show.S01E03.mkv",
            folders: ["Example.Show.2024.S02E06.1080p"])
        XCTAssertEqual(explicit.episodes, [3])
        let compact = MediaNameParser.parse(filename: "The.Office [401] Fun Run.mkv",
            folders: ["The Office", "Saison 4 Français"])
        XCTAssertEqual(compact.season, 4)
        XCTAssertEqual(compact.episodes, [1])
        let mismatch = MediaNameParser.parse(filename: "The.Office [401] Fun Run.mkv",
            folders: ["The Office", "Season 5"])
        XCTAssertTrue(mismatch.episodes.isEmpty)
    }

    func testRepeatedSeasonMarkersJoinOnlyWithinTheSameSeason() {
        let joined = MediaNameParser.parse(filename: "Show.S14E00.and.S14E01.mkv", folders: [])
        XCTAssertEqual(joined.episodes, [0, 1])
        let distinct = MediaNameParser.parse(filename: "Show.S14E00.and.S15E01.mkv", folders: [])
        XCTAssertEqual(distinct.season, 14)
        XCTAssertEqual(distinct.episodes, [0])
        let bracketed = MediaNameParser.parse(filename: "Coupling - (4x03) - Bed Time.mkv", folders: [])
        XCTAssertEqual(bracketed.episodes, [3])
        let spaced = MediaNameParser.parse(filename: "Series.S6.Ep5.1080p.mkv", folders: [])
        XCTAssertEqual(spaced.episodes, [5])
    }

    // Constructed filenames for real regional titles; these are unit tests,
    // not samples counted toward the independent benchmark.
    func testRegionalTitlesAndSuffixMetadataStaySeparate() {
        let bengali = MediaNameParser.parse(filename: "পথের.পাঁচালী.1955.[Bangla].mkv", folders: ["Movies"])
        XCTAssertEqual(bengali.title, "পথের পাঁচালী")
        XCTAssertEqual(bengali.languages, ["Bengali"])
        let hindi = MediaNameParser.parse(filename: "लगान.2001.[Hindi.Dual.Audio].mkv", folders: [])
        XCTAssertEqual(hindi.title, "लगान")
        XCTAssertEqual(hindi.languages, ["Hindi"])
        XCTAssertTrue(hindi.dualAudio)
        let edition = MediaNameParser.parse(filename: "Example.Movie.Director.Cut.French.1080p.mkv", folders: [])
        XCTAssertEqual(edition.title, "Example Movie")
        XCTAssertEqual(edition.edition, "Director’s Cut")
        XCTAssertEqual(edition.languages, ["French"])
        let titleWord = MediaNameParser.parse(filename: "The.English.Patient.1080p.mkv", folders: [])
        XCTAssertEqual(titleWord.title, "The English Patient")
        XCTAssertTrue(titleWord.languages.isEmpty)
    }

    func testSystemScreenRecordingTimestampIsNotAnEpisodeAirDate() {
        for filename in [
            "Screen Recording 2024-04-30 at 9.12.34 PM.mov",
            "Screen Recording 2024-04-30 at 9.12.34\u{202F}AM.mov",
            "Screen Recording 2024-04-30 at 21.12.34.mov",
            "Screen Recording 2024-02-29 at 00:12:34.mp4"
        ] {
            let grouping = LibraryLocalGrouping.classify(filename: filename, folders: ["Library"])
            XCTAssertEqual(grouping.kind, .other, filename)
            XCTAssertEqual(grouping.name.title, "Screen Recording", filename)
            XCTAssertNil(grouping.name.airDate, filename)
            XCTAssertNil(grouping.name.year, filename)
            XCTAssertNil(grouping.name.season, filename)
            XCTAssertTrue(grouping.name.episodes.isEmpty, filename)
            XCTAssertFalse(grouping.name.isExtra, filename)
        }
        // Similar titles are not sufficient evidence of a personal capture.
        let explicit = LibraryLocalGrouping.classify(filename: "Screen Recording S01E01.mkv", folders: ["TV Shows"])
        XCTAssertEqual(explicit.kind, .episode)
        XCTAssertEqual(explicit.name.episodes, [1])
        let dated = LibraryLocalGrouping.classify(filename: "Screen Recording 2024-04-30.mkv", folders: ["TV Shows"])
        XCTAssertEqual(dated.kind, .episode)
        XCTAssertEqual(dated.name.airDate, DateComponents(year: 2024, month: 4, day: 30))
        let broadcast = LibraryLocalGrouping.classify(filename: "Example Broadcast.2024.04.30.mkv", folders: ["Library"])
        XCTAssertEqual(broadcast.kind, .episode)
        XCTAssertEqual(broadcast.name.airDate, DateComponents(year: 2024, month: 4, day: 30))
        let film = LibraryLocalGrouping.classify(filename: "Screen Recording (2024).mov", folders: ["Library"])
        XCTAssertEqual(film.kind, .movie)
        XCTAssertEqual(film.name.year, 2024)
        XCTAssertFalse(MediaNameParser.isSystemScreenRecordingFilename("Screen Recording 2024-04-30 at 9.12.34 PM S01E01.mkv"))
        XCTAssertFalse(MediaNameParser.isSystemScreenRecordingFilename("Screen Recording 2023-02-29 at 9.12.34 PM.mov"))
    }

    func testHomeVideoCaptureDatesDoNotBecomeAiredEpisodeDates() {
        let filename = "Family Picnic.2024.04.30.mov"
        let personal = MediaNameParser.parse(filename: filename, folders: ["Home Videos", "Family"])
        XCTAssertEqual(personal.title, "Family Picnic")
        XCTAssertNil(personal.airDate)
        XCTAssertNil(personal.year)
        XCTAssertTrue(personal.episodes.isEmpty)
        let broadcast = MediaNameParser.parse(filename: filename, folders: ["TV"])
        XCTAssertEqual(broadcast.airDate?.day, 30)
    }

    func testLocalizedEpisodeAndSeasonLabels() {
        let japanese = MediaNameParser.parse(filename: "アニメ シーズン2 第3話.mkv", folders: [])
        XCTAssertEqual(japanese.title, "アニメ")
        XCTAssertEqual(japanese.season, 2)
        XCTAssertEqual(japanese.episodes, [3])
        let chinese = MediaNameParser.parse(filename: "庆余年第十一季 第二十三集.mkv", folders: [])
        XCTAssertEqual(chinese.title, "庆余年")
        XCTAssertEqual(chinese.season, 11)
        XCTAssertEqual(chinese.episodes, [23])
        let folder = MediaNameParser.parse(filename: "01.mp4", folders: ["Series", "庆余年第二季"])
        XCTAssertEqual(folder.title, "庆余年")
        XCTAssertEqual(folder.season, 2)
        XCTAssertEqual(folder.episodes, [1])
        let spanish = MediaNameParser.parse(filename: "La casa del dragón 2×7.mkv", folders: [])
        XCTAssertEqual(spanish.season, 2)
        XCTAssertEqual(spanish.episodes, [7])
    }

    func testCodecFollowingAudioChannelsIsNotASpacedEpisodeMarker() {
        let movie = MediaNameParser.parse(filename: "Example.Movie.2009.BluRay.DD5.1.x264.mkv", folders: [])
        XCTAssertEqual(movie.title, "Example Movie")
        XCTAssertNil(movie.season)
        XCTAssertTrue(movie.episodes.isEmpty)
        let episode = MediaNameParser.parse(filename: "Example Show 1 x 03.mkv", folders: [])
        XCTAssertEqual(episode.season, 1)
        XCTAssertEqual(episode.episodes, [3])
    }

    func testDateDoesNotDiscardExplicitEpisodeNumber() {
        let result = MediaNameParser.parse(filename: "The Soup - 11x41 - October 8, 2014.mp4", folders: [])
        XCTAssertEqual(result.title, "The Soup")
        XCTAssertEqual(result.season, 11)
        XCTAssertEqual(result.episodes, [41])
        XCTAssertEqual(result.airDate?.day, 8)
        let calendar = MediaNameParser.parse(filename: "Show.Name.S2013E14.1080p.mkv", folders: [])
        XCTAssertEqual(calendar.season, 2013)
        XCTAssertEqual(calendar.episodes, [14])
    }

    func testDiscMarkersDoNotCollapseMovieSequelNames() {
        let release = MediaNameParser.parse(filename: "Example Movie (1985) CD2of3.avi", folders: [])
        XCTAssertEqual(release.title, "Example Movie")
        XCTAssertEqual(release.year, 1985)
        XCTAssertEqual(release.discNumber, 2)
        XCTAssertEqual(release.discCount, 3)
        let sequel = MediaNameParser.parse(filename: "The Godfather Part III.mkv", folders: [])
        XCTAssertEqual(sequel.title, "The Godfather Part III")
        XCTAssertNil(sequel.discNumber)
        let notADisc = MediaNameParser.parse(filename: "Disk 2 Is Missing.mov", folders: [])
        XCTAssertEqual(notADisc.title, "Disk 2 Is Missing")
        XCTAssertNil(notADisc.discNumber)
    }

    func testOnlyExplicitAlternateLabelsSplitTitles() {
        let release = MediaNameParser.parse(filename: "Le.Prestige.a.k.a.The.Prestige.2006.mkv", folders: [])
        XCTAssertEqual(release.title, "Le Prestige")
        XCTAssertEqual(release.alternativeTitles, ["The Prestige"])
        let subtitle = MediaNameParser.parse(filename: "A Film - A Subtitle (2024).mkv", folders: [])
        XCTAssertEqual(subtitle.title, "A Film - A Subtitle")
        XCTAssertTrue(subtitle.alternativeTitles.isEmpty)
    }

    func testClearlyMarkedAnimeEpisodesAndExtrasStaySeparate() {
        let absolute = MediaNameParser.parse(filename: "[Subs] Example Anime - 1080 [1080p][x264].mkv", folders: [])
        XCTAssertEqual(absolute.episodes, [1080])
        XCTAssertTrue(absolute.requiresEpisodeReview)
        let group = MediaNameParser.parse(filename: "[Subs] Example Anime - S2 - 01 [1080p].mkv", folders: [])
        XCTAssertEqual(group.season, 2)
        XCTAssertEqual(group.episodes, [1])
        let extra = MediaNameParser.parse(filename: "[Subs] 86 - NCED01 [1080p].mkv", folders: [])
        XCTAssertEqual(extra.title, "86")
        XCTAssertTrue(extra.isExtra)
        XCTAssertTrue(extra.episodes.isEmpty)
        let ordinaryMovie = MediaNameParser.parse(filename: "Movie - 1917 [1080p].mkv", folders: [])
        XCTAssertTrue(ordinaryMovie.episodes.isEmpty)
    }

    func testDatedEpisodesAndNamedSeasonFolders() {
        let date = MediaNameParser.parse(filename: "Panorama.15-05-2018.Web-DL.mkv", folders: [])
        XCTAssertEqual(date.title, "Panorama")
        XCTAssertEqual(date.airDate?.month, 5)
        XCTAssertEqual(date.airDate?.day, 15)
        let numbered = MediaNameParser.parse(filename: "Example Show - 07 - The Return.mkv", folders: ["Example Show S03"])
        XCTAssertEqual(numbered.title, "Example Show")
        XCTAssertEqual(numbered.season, 3)
        XCTAssertEqual(numbered.episodes, [7])
        let unrelated = MediaNameParser.parse(filename: "Different Movie - 07.mkv", folders: ["Example Show S03"])
        XCTAssertTrue(unrelated.episodes.isEmpty)
    }

    func testNumericShowTitleDoesNotOverrideExplicitEpisode() {
        let explicit = MediaNameParser.parse(filename: "24.S01E03.mkv", folders: ["24", "Season 01"])
        XCTAssertEqual(explicit.title, "24")
        XCTAssertEqual(explicit.season, 1)
        XCTAssertEqual(explicit.episodes, [3])
        let contextual = MediaNameParser.parse(filename: "03.mkv", folders: ["24", "Season 01"])
        XCTAssertEqual(contextual.title, "24")
        XCTAssertEqual(contextual.season, 1)
        XCTAssertEqual(contextual.episodes, [3])
    }

    func testTheatricalEditionIsNotALanguage() {
        let tagged = MediaNameParser.parse(filename: "Example.Movie.2024.Theatrical.English.mkv", folders: [])
        XCTAssertEqual(tagged.edition, "Theatrical")
        XCTAssertEqual(tagged.languages, ["English"])
        let cut = MediaNameParser.parse(filename: "Example.Movie.2024.Theatrical.Cut.English.mkv", folders: [])
        XCTAssertEqual(cut.edition, "Theatrical Cut")
        XCTAssertEqual(cut.languages, ["English"])
    }

    func testExplicitEditionAndFolderEpisodeHintsPreserveTheDisplayTitle() {
        let edition = MediaNameParser.parse(filename: "Baraka_Edition_Collector.avi", folders: [])
        XCTAssertEqual(edition.title, "Baraka")
        XCTAssertEqual(edition.edition, "Edition Collector")
        let release = MediaNameParser.parse(filename: "Le.Prestige.(The.Prestige).DVDRip.mkv", folders: [])
        XCTAssertEqual(release.title, "Le Prestige (The Prestige)")
        XCTAssertEqual(release.alternativeTitles, ["The Prestige"])
        let episode = MediaNameParser.parse(filename: "E195.mkv", folders: ["TV", "Example Anime"])
        XCTAssertEqual(episode.title, "Example Anime")
        XCTAssertEqual(episode.episodes, [195])
        XCTAssertTrue(episode.requiresEpisodeReview)
        let ambiguous = MediaNameParser.parse(filename: "E195.mkv", folders: ["Movies"])
        XCTAssertTrue(ambiguous.episodes.isEmpty)
    }

    // Public archive filenames, not generated release names. Source pages
    // are indexed in the benchmark README; not part of the upstream score.
    func testPublicArchiveRegionalAndHomeVideoFilenames() {
        let films: [(filename: String, title: String, year: Int)] = [
            ("গরমিল - বাংলা চলচ্চিত্র (১৯৪২).webm", "গরমিল", 1942),
            ("অপুর সংসার - বাংলা চলচ্চিত্র (১৯৫৯).webm", "অপুর সংসার", 1959),
            ("দেবী - বাংলা চলচ্চিত্র (১৯৬০).webm", "দেবী", 1960),
            ("Raja Harishchandra (1913).webm", "Raja Harishchandra", 1913),
        ]
        for row in films {
            let result = MediaNameParser.parse(filename: row.filename, folders: ["Archive"])
            XCTAssertEqual(result.title, row.title, row.filename)
            XCTAssertEqual(result.year, row.year, row.filename)
            XCTAssertTrue(result.episodes.isEmpty, row.filename)
        }
        for title in ["Hoover Grandchildren Playing Outside (31-MP-613)", "Home Movie 98646 Denver"] {
            let result = MediaNameParser.parse(filename: title + ".webm", folders: ["Home Videos"])
            XCTAssertEqual(result.title, title)
            XCTAssertNil(result.year)
            XCTAssertNil(result.airDate)
            XCTAssertTrue(result.episodes.isEmpty)
        }
    }

    func testMatchingReleaseContextCanDisambiguateFilenameTitle() {
        let verified = MediaNameParser.parse(filename: "group-a.Movie.Name.2016.1080p.mkv",
            folders: ["A.Movie.Name.2016.1080p-GROUP"])
        XCTAssertEqual(verified.title, "a Movie Name")
        let unverified = MediaNameParser.parse(filename: "group-a.Movie.Name.2016.1080p.mkv",
            folders: ["Different.Title.2016.1080p-GROUP"])
        XCTAssertEqual(unverified.title, "group-a Movie Name")

        let numbered = MediaNameParser.parse(filename: "Adam-12 S01E02.mkv",
            folders: ["Adam-12 1968 Season 1 Complete x264"])
        XCTAssertEqual(numbered.title, "Adam-12")
        XCTAssertEqual(numbered.year, 1968)
        let inverted = MediaNameParser.parse(filename: "Simpsons,.The.12x08.mkv", folders: [])
        XCTAssertEqual(inverted.title, "The Simpsons")
        let region = MediaNameParser.parse(filename: "Example.Show.US.S13E01.mkv",
            folders: ["Example Show", "Season 01"])
        XCTAssertEqual(region.title, "Example Show")
        XCTAssertEqual(region.season, 13)
    }

    func testVerboseAndZeroPaddedSeasonEpisodeMarkers() {
        let localized = MediaNameParser.parse(filename: "Cooking Italy - Stagione 6 (2016) 720p Episodio 13.mkv", folders: [])
        XCTAssertEqual(localized.title, "Cooking Italy")
        XCTAssertEqual(localized.year, 2016)
        XCTAssertEqual(localized.season, 6)
        XCTAssertEqual(localized.episodes, [13])

        let verbose = MediaNameParser.parse(filename: "Example Show (Season 9_ Episode 15)_VP8_360p.webm", folders: [])
        XCTAssertEqual(verbose.title, "Example Show")
        XCTAssertEqual(verbose.season, 9)
        XCTAssertEqual(verbose.episodes, [15])

        let padded = MediaNameParser.parse(filename: "Example.Show.S013E18.720p.WEB-DL.mkv", folders: [])
        XCTAssertEqual(padded.title, "Example Show")
        XCTAssertEqual(padded.season, 13)
        XCTAssertEqual(padded.episodes, [18])
    }

    func testOpaqueMixedCaseEpisodeRequiresTaggedReleaseFolder() {
        let filename = "Ab7rMp98fZt3hLqYxK14.mkv"
        let tagged = MediaNameParser.parse(filename: filename, folders: ["Example.Show.S01E14.1080p.WEB-DL-GROUP"])
        XCTAssertEqual(tagged.title, "Example Show")
        XCTAssertEqual(tagged.season, 1)
        XCTAssertEqual(tagged.episodes, [14])

        let plain = MediaNameParser.parse(filename: filename, folders: ["Example Show S01E14"])
        XCTAssertEqual(plain.title, "Ab7rMp98fZt3hLqYxK14")
        XCTAssertTrue(plain.episodes.isEmpty)
        let readable = MediaNameParser.parse(filename: "Holiday1080FinalCut.mkv", folders: ["Example.Show.S01E14.1080p.WEB-DL"])
        XCTAssertTrue(readable.episodes.isEmpty)
    }

    func testCodecPreamblesAndTaggedAudioTailsDoNotObscureMovieTitles() {
        let edition = MediaNameParser.parse(filename: "h265 - HEVC A Movie Unrated Director Cut French 1080p DTS.mkv", folders: [])
        XCTAssertEqual(edition.title, "A Movie")
        XCTAssertEqual(edition.languages, ["French"])

        let remaster = MediaNameParser.parse(filename: "A.Movie.Extended.HFR.48fps.ITA.ENG.AC3.BDRip.1080p.mkv", folders: [])
        XCTAssertEqual(remaster.title, "A Movie")
        XCTAssertEqual(remaster.edition, "Extended")

        let readable = MediaNameParser.parse(filename: "The AAC.mkv", folders: [])
        XCTAssertEqual(readable.title, MediaNameParser.parse(filename: "The AAC.mkv").title)
    }

    func testNamedSeriesFolderCorroboratesEpisodeWithoutGuessingSeason() {
        let filename = "Example.Show.05.Down.Street.mkv"
        let numbered = MediaNameParser.parse(filename: filename, folders: ["Series", "Example Show"])
        XCTAssertEqual(numbered.title, "Example Show")
        XCTAssertEqual(numbered.episodes, [5])
        XCTAssertTrue(numbered.requiresEpisodeReview)

        let movie = MediaNameParser.parse(filename: filename, folders: ["Movies", "Example Show"])
        XCTAssertTrue(movie.episodes.isEmpty)

        let titled = MediaNameParser.parse(filename: "Example Show - The Return.mkv", folders: ["Example Show Season 3"])
        XCTAssertEqual(titled.title, "Example Show")
        XCTAssertEqual(titled.season, 3)
        XCTAssertEqual(titled.episodeTitle, "The Return")
        XCTAssertTrue(titled.episodes.isEmpty)
    }

    func testCompactEpisodeRequiresMatchingTaggedSeasonRelease() {
        let filename = "Example.Show.0106.720p-GROUP.mkv"
        let matched = MediaNameParser.parse(filename: filename, folders: ["Example.Show.S01.720p.HDTV-GROUP"])
        XCTAssertEqual(matched.title, "Example Show")
        XCTAssertEqual(matched.season, 1)
        XCTAssertEqual(matched.episodes, [6])
        let unrelated = MediaNameParser.parse(filename: filename, folders: ["Other.Show.S01.720p.HDTV-GROUP"])
        XCTAssertTrue(unrelated.episodes.isEmpty)
        let possibleYear = MediaNameParser.parse(filename: "Example.Show.2006.720p.mkv",
                                                  folders: ["Example.Show.S20.720p.HDTV-GROUP"])
        XCTAssertTrue(possibleYear.episodes.isEmpty)
        XCTAssertEqual(possibleYear.year, 2006)
    }

    func testExplicitExtrasDoNotBecomeRegularEpisodes() {
        let seasonExtra = MediaNameParser.parse(filename: "Example.Show.S01Extras.-.Bloopers.DVDRip.mkv", folders: [])
        XCTAssertEqual(seasonExtra.title, "Example Show")
        XCTAssertEqual(seasonExtra.season, 1)
        XCTAssertTrue(seasonExtra.episodes.isEmpty)
        XCTAssertTrue(seasonExtra.isExtra)
        let ending = MediaNameParser.parse(filename: "[Group] Example Show [NCED_EP12][1080p].mkv", folders: [])
        XCTAssertEqual(ending.title, "Example Show")
        XCTAssertEqual(ending.episodes, [12])
        XCTAssertTrue(ending.isExtra)
    }

    func testFansubEpisodeNeedsIndependentReleaseEvidence() {
        let fansub = MediaNameParser.parse(filename: "[Group] Example Anime 603 VOSTFR (960x544).mp4", folders: [])
        XCTAssertEqual(fansub.title, "Example Anime")
        XCTAssertEqual(fansub.episodes, [603])
        XCTAssertTrue(fansub.requiresEpisodeReview)
        let titled = MediaNameParser.parse(filename: "[Group] Example Anime 34 - The Return [781219F1].mkv", folders: [])
        XCTAssertEqual(titled.title, "Example Anime")
        XCTAssertEqual(titled.episodes, [34])
        let ambiguous = MediaNameParser.parse(filename: "[Group] Movie 34 - The Return.mkv", folders: [])
        XCTAssertTrue(ambiguous.episodes.isEmpty)
    }

    func testTrailerFolderAndDuplicateEpisodeOrdinalSupplyIndependentEvidence() {
        let trailer = MediaNameParser.parse(filename: "03 A Movie (1985) TV Spot.mp4", folders: ["A Movie", "Trailers"])
        XCTAssertEqual(trailer.title, "A Movie")
        XCTAssertEqual(trailer.year, 1985)
        XCTAssertTrue(trailer.isExtra)

        let numericTitle = MediaNameParser.parse(filename: "12 Angry Men (1957) Trailer.mp4", folders: ["Trailers"])
        XCTAssertEqual(numericTitle.title, "12 Angry Men")
        XCTAssertTrue(numericTitle.isExtra)
        let unresolved = MediaNameParser.parse(filename: "03-A Movie.mpg", folders: ["Movies"])
        XCTAssertEqual(unresolved.title, "03-A Movie")
        XCTAssertFalse(unresolved.isExtra)

        let indexed = MediaNameParser.parse(filename: "03-Example Show - S01E03 - The Return.mp4", folders: [])
        XCTAssertEqual(indexed.title, "Example Show")
        XCTAssertEqual(indexed.episodes, [3])
        let different = MediaNameParser.parse(filename: "04-Example Show - S01E03 - The Return.mp4", folders: [])
        XCTAssertEqual(different.title, "04-Example Show")
        XCTAssertEqual(different.episodes, [3])
    }

    func testEpisodeNumbersWithParenthesesAndCompleteSeriesFolders() {
        let numbered = MediaNameParser.parse(filename: "(8) The Return.mp4", folders: ["Example Show", "Season 3"])
        XCTAssertEqual(numbered.title, "Example Show")
        XCTAssertEqual(numbered.season, 3)
        XCTAssertEqual(numbered.episodes, [8])

        let plain = MediaNameParser.parse(filename: "(8) A Movie.mp4", folders: ["Movies"])
        XCTAssertEqual(plain.title, "(8) A Movie")
        XCTAssertTrue(plain.episodes.isEmpty)

        let grouped = MediaNameParser.parse(filename: "S01E01 - The Return.mp4",
                                             folders: ["Example Show (The Complete Series) [1962 - 1968]", "Season 1"])
        XCTAssertEqual(grouped.title, "Example Show")
        XCTAssertEqual(grouped.year, 1962)
        XCTAssertEqual(grouped.season, 1)
        XCTAssertEqual(grouped.episodes, [1])

        let actualTitle = MediaNameParser.parse(filename: "S01E01 - The Return.mp4",
                                                 folders: ["Example Show (The Complete Series)", "Season 1"])
        XCTAssertEqual(actualTitle.title, "Example Show (The Complete Series)")
    }

    func testTrailerModifiersAndHomeRecordingYearLabels() {
        for tag in ["Official Trailer", "Theatrical Trailer", "Officiel Trailer"] {
            let trailer = MediaNameParser.parse(filename: "Example Film " + tag + " (1953).webm", folders: ["Trailers"])
            XCTAssertEqual(trailer.title, "Example Film")
            XCTAssertEqual(trailer.year, 1953)
            XCTAssertTrue(trailer.isExtra)
        }
        let name = "Family Trip in 1939, Toronto - Home Movie (1939)"
        let recording = MediaNameParser.parse(filename: name + ".webm", folders: ["Home Videos"])
        XCTAssertEqual(recording.title, name)
        XCTAssertNil(recording.year)
        XCTAssertNil(recording.airDate)
    }

    func testExplicitCatalogYearSeparatorsAndLanguageLabels() {
        let leading = MediaNameParser.parse(filename: "1938. Название фильма.webm", folders: [])
        XCTAssertEqual(leading.title, "Название фильма")
        XCTAssertEqual(leading.year, 1938)
        let ambiguous = MediaNameParser.parse(filename: "1917 The True Story.mp4", folders: [])
        XCTAssertEqual(ambiguous.title, "1917 The True Story")
        XCTAssertNil(ambiguous.year)

        let tagged = MediaNameParser.parse(filename: "Example Film (Hindi movie, 1939).webm", folders: [])
        XCTAssertEqual(tagged.title, "Example Film")
        XCTAssertEqual(tagged.year, 1939)
        XCTAssertEqual(tagged.languages, ["Hindi"])
    }

    func testBareYearShapedShortSeriesTitleStaysIntactWithoutCorroboration() {
        let numbered = MediaNameParser.parse(filename: "Example 1999 S01E01 Breakaway.mp4", folders: [])
        XCTAssertEqual(numbered.title, "Example 1999")
        XCTAssertNil(numbered.year)
        XCTAssertEqual(numbered.episodes, [1])

        let bracketed = MediaNameParser.parse(filename: "Example (1999) S01E01 Breakaway.mp4", folders: [])
        XCTAssertEqual(bracketed.title, "Example")
        XCTAssertEqual(bracketed.year, 1999)

        let corroborated = MediaNameParser.parse(filename: "Example 1999 S01E01 Breakaway.mp4",
                                                  folders: ["Example (1999)", "Season 1"])
        XCTAssertEqual(corroborated.title, "Example")
        XCTAssertEqual(corroborated.year, 1999)
    }

    func testYearShapedSeriesTitlePreservesNumberBeforeActualReleaseYear() {
        for (filename, title, year) in [
            ("Example Show 2099 2026 S01E01.mkv", "Example Show 2099", 2026),
            ("Example.Show.2099.2026.S01E02.1080p.mkv", "Example Show 2099", 2026),
            ("Example Show 2099 (2026) S01E01.mkv", "Example Show 2099", 2026),
            ("Example Show 1999 2026 S01E01.mkv", "Example Show 1999", 2026)
        ] {
            let parsed = MediaNameParser.parse(filename: filename, folders: ["Example Show 2099"])
            XCTAssertEqual(parsed.title, title, filename)
            XCTAssertEqual(parsed.year, year, filename)
            XCTAssertEqual(parsed.season, 1, filename)
            XCTAssertFalse(parsed.episodes.isEmpty, filename)
        }
        let noYear = MediaNameParser.parse(filename: "Example Show 2099 S01E01.mkv", folders: [])
        XCTAssertEqual(noYear.title, "Example Show 2099")
        XCTAssertNil(noYear.year)
    }

    func testExplicitYearRangeKeepsFirstYearWithoutLosingNumericTitle() {
        LibraryInferenceYear.$snapshot.withValue(2026) {
            let seriesCases: [(String, [String], String, Int)] = [
                ("Breaking Bad 2008-2013 S01E01.mkv", [], "Breaking Bad", 2008),
                ("Breaking Bad 2008 - 2013 S01E01.mkv", [], "Breaking Bad", 2008),
                ("Breaking Bad 2008–2013 S01E01.mkv", [], "Breaking Bad", 2008),
                ("Breaking Bad [2008-2013] S01E01.mkv", [], "Breaking Bad", 2008),
                ("S01E01.mkv", ["Breaking Bad 2008-2013", "Season 1"], "Breaking Bad", 2008),
                ("Example Show 1999 2008-2013 S01E01.mkv", [], "Example Show 1999", 2008),
                ("Example Show 2099 2008-2013 S01E01.mkv", [], "Example Show 2099", 2008),
                ("Example 2008-2099 S01E01.mkv", [], "Example", 2008),
                ("Example 2013-2008 S01E01.mkv", [], "Example", 2013),
                ("Example Show 1999-(2026) S01E01.mkv", [], "Example Show 1999", 2026),
            ]
            for (filename, folders, title, year) in seriesCases {
                let parsed = MediaNameParser.parse(filename: filename, folders: folders)
                XCTAssertEqual(parsed.title, title, filename)
                XCTAssertEqual(parsed.year, year, filename)
                XCTAssertEqual(parsed.season, 1, filename)
                XCTAssertEqual(parsed.episodes, [1], filename)
            }
            let movieRange = MediaNameParser.parse(filename: "ABC 2015-2025.mkv", folders: [])
            XCTAssertEqual(movieRange.title, "ABC")
            XCTAssertEqual(movieRange.year, 2015)
            let numericMovie = MediaNameParser.parse(filename: "2012-2012.mkv", folders: [])
            XCTAssertEqual(numericMovie.title, "2012")
            XCTAssertEqual(numericMovie.year, 2012)
        }
    }

    func testNumericMovieTitleWithExplicitOrAdjacentReleaseYear() {
        let cases: [(String, String, Int?)] = [
            ("2012.mkv", "2012", nil),
            ("2012 (2012).mkv", "2012", 2012),
            ("2012 2012.mkv", "2012", 2012),
            ("ABC 2015 2025.mkv", "ABC 2015", 2025),
            ("ABC 2015 (2025).mkv", "ABC 2015", 2025),
            ("ABC (2099).mkv", "ABC (2099)", nil)
        ]
        for (filename, title, year) in cases {
            let parsed = MediaNameParser.parse(filename: filename, folders: [])
            XCTAssertEqual(parsed.title, title, filename)
            XCTAssertEqual(parsed.year, year, filename)
        }
    }

    func testLegacyHUDPresentationStaysUnchanged() {
        XCTAssertEqual(MediaNameParser.parse(filename: "Blade Runner (Final Cut) 2007.mkv").prettyTitle(),
                       "Blade Runner (Final Cut) (2007)")
        XCTAssertEqual(MediaNameParser.parse(filename: "Example.Show.S02E03 - The Return.mkv").episodeTitle, "The Return")
    }
}
