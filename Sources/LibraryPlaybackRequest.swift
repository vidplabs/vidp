// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import VidpLibrary

/// Library playback is deliberately distinct from opening files or folders
/// directly. A single movie must never accidentally inherit its parent folder.
struct LibraryPlaybackRequest: Sendable {
    enum Mode: Equatable, Sendable {
        case single, series, folder
    }

    static let folderPlaylistDefaultsKey = "libraryAutomaticFolderPlaylists"
    let path: String
    let mode: Mode
    let orderedPaths: [String]
    let startOver: Bool

    var sources: [HUDPlaylistSource]? {
        mode == .folder ? nil : orderedPaths.map(HUDPlaylistSource.file)
    }

    static func make(selectedID: Int64, rows: [LibraryFolderStore.IndexedVideo],
                     folders: [LibraryFolderStore.Folder], startOver: Bool = false,
                     automaticFolderPlaylists: Bool = false,
                     isRegularFile: @escaping @Sendable (URL) -> Bool = {
                         (try? $0.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
                     }) async -> Self? {
        let worker = Task.detached(priority: .userInitiated) {
            build(selectedID: selectedID, rows: rows, folders: folders, startOver: startOver,
                  automaticFolderPlaylists: automaticFolderPlaylists, isRegularFile: isRegularFile)
        }
        return await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
    }

    private static func build(selectedID: Int64, rows: [LibraryFolderStore.IndexedVideo],
                              folders: [LibraryFolderStore.Folder], startOver: Bool,
                              automaticFolderPlaylists: Bool, isRegularFile: @Sendable (URL) -> Bool) -> Self? {
        let available = Dictionary(uniqueKeysWithValues: folders.filter(\.isAvailable).map { ($0.id, $0) })
        func playablePath(_ video: LibraryFolderStore.IndexedVideo) -> String? {
            let components = video.relativePath.split(separator: "/", omittingEmptySubsequences: false)
            guard !Task.isCancelled, video.isOnline, !video.isMissing, let folder = available[video.folderID],
                  !components.isEmpty,
                  components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return nil }
            let base = URL(fileURLWithPath: folder.path, isDirectory: true).resolvingSymlinksInPath()
            let file = base.appendingPathComponent(video.relativePath).resolvingSymlinksInPath()
            guard file.path.hasPrefix(base.path == "/" ? "/" : base.path + "/"),
                  isRegularFile(file) else { return nil }
            return file.path
        }
        guard let selected = rows.first(where: { $0.id == selectedID }),
              let path = playablePath(selected) else { return nil }
        guard selected.kind == "episode", let showID = selected.showID else {
            return Self(path: path, mode: automaticFolderPlaylists ? .folder : .single,
                        orderedPaths: [path], startOver: startOver)
        }

        // Use the same logical episode order as the Library series page,
        // including across folders. Do not queue multiple encodings of one
        // episode; retain the exact copy the viewer chose as their anchor.
        struct EpisodeKey: Hashable {
            let season: Int?
            let episode: Int?
            let fallbackID: Int64?
        }
        func key(_ video: LibraryFolderStore.IndexedVideo) -> EpisodeKey {
            .init(season: video.seasonNumber, episode: video.episodeNumber,
                  fallbackID: video.episodeNumber == nil ? (video.itemID ?? video.id) : nil)
        }
        let selectedKey = key(selected)
        let episodes = LibrarySeriesProgress(rows.filter {
            $0.kind == "episode" && $0.showID == showID
        }).episodes
        var seen = Set<EpisodeKey>()
        var ordered: [String] = []
        for episode in episodes {
            guard !Task.isCancelled else { return nil }
            let episodeKey = key(episode)
            guard !seen.contains(episodeKey) else { continue }
            if episodeKey == selectedKey {
                ordered.append(path)
                seen.insert(episodeKey)
            } else if let candidate = playablePath(episode) {
                ordered.append(candidate)
                seen.insert(episodeKey)
            }
        }
        guard !Task.isCancelled else { return nil }
        return Self(path: path, mode: .series, orderedPaths: ordered, startOver: startOver)
    }
}
