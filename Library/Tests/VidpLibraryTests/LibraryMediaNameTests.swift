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

    func testLegacyHUDPresentationStaysUnchanged() {
        XCTAssertEqual(MediaNameParser.parse(filename: "Blade Runner (Final Cut) 2007.mkv").prettyTitle(),
                       "Blade Runner (Final Cut) (2007)")
        XCTAssertEqual(MediaNameParser.parse(filename: "Example.Show.S02E03 - The Return.mkv").episodeTitle, "The Return")
    }
}
