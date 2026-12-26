// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import MediaPlayer
import XCTest
@testable import VidpLibrary
@testable import Vidp

final class PlayerNowPlayingInfoTests: XCTestCase {
    func testLibraryMovieUsesSavedTitleAndKeepsProgressAndPlaybackRate() {
        let film = ParsedMedia(title: "Saved Film", year: 2021, season: nil, episode: nil)
        let info = PlayerNowPlayingInfo.make(path: "/tmp/Filename (2024).mkv", library: film,
                                             isPaused: false, elapsed: 42, duration: 600)
        XCTAssertEqual(info[MPMediaItemPropertyTitle] as? String, "Saved Film (2021)")
        XCTAssertEqual(info[MPNowPlayingInfoPropertyPlaybackRate] as? Double, 1)
        XCTAssertEqual(info[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double, 42)
        XCTAssertEqual(info[MPMediaItemPropertyPlaybackDuration] as? Double, 600)
        XCTAssertNil(info[MPMediaItemPropertyAlbumTitle])
        XCTAssertNil(info[MPMediaItemPropertyArtwork])
        XCTAssertNil(info[MPMediaItemPropertyArtist])
    }

    func testEpisodeUsesSavedShowSeasonEpisodeAndNamedEpisodeWithoutArtwork() {
        let show = ParsedMedia(title: "Saved Show", year: 2022, season: 2, episode: 3, episodeTitle: "The Return")
        let info = PlayerNowPlayingInfo.make(path: "/tmp/Old.Show.S01E01.mkv", library: show,
                                             isPaused: true, elapsed: 120, duration: 1000)
        XCTAssertEqual(info[MPMediaItemPropertyTitle] as? String, "Saved Show (2022) S02E03 · The Return")
        XCTAssertEqual(info[MPMediaItemPropertyAlbumTitle] as? String, "Saved Show")
        XCTAssertEqual(info[MPNowPlayingInfoPropertyPlaybackRate] as? Double, 0)
        XCTAssertEqual(info[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double, 120)
        XCTAssertEqual(info[MPMediaItemPropertyPlaybackDuration] as? Double, 1000)
        XCTAssertNil(info[MPMediaItemPropertyArtwork])
        XCTAssertNil(info[MPMediaItemPropertyArtist])
        let unnamed = ParsedMedia(title: "Saved Show", year: nil, season: 2, episode: 4)
        let next = PlayerNowPlayingInfo.make(path: "/tmp/Old.Show.S01E02.mkv", library: unnamed,
                                             isPaused: false, elapsed: nil, duration: nil)
        XCTAssertEqual(next[MPMediaItemPropertyTitle] as? String, "Saved Show S02E04")
        XCTAssertNil(next[MPNowPlayingInfoPropertyElapsedPlaybackTime])
        XCTAssertNil(next[MPMediaItemPropertyPlaybackDuration])
    }

    func testUnmatchedFilePreservesFilenameFormatAndDoesNotCarryLibraryFields() {
        let path = "/tmp/Unmatched.Movie.2024.mkv"
        let expected = MediaNameParser.parse(filename: "Unmatched.Movie.2024.mkv").prettyTitle()
        let info = PlayerNowPlayingInfo.make(path: path, library: nil, isPaused: false, elapsed: 10, duration: 500)
        XCTAssertEqual(info[MPMediaItemPropertyTitle] as? String, expected)
        XCTAssertNil(info[MPMediaItemPropertyAlbumTitle])
        XCTAssertNil(info[MPMediaItemPropertyArtwork])
        XCTAssertEqual(info[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double, 10)
        XCTAssertEqual(info[MPMediaItemPropertyPlaybackDuration] as? Double, 500)
    }
}
