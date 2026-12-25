// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import VidpLibrary

/// Binding for a utility presentation. Whole shows follow current membership;
/// exact files never follow a replacement occupying the same row or path.
@MainActor
final class LibraryOpenItemInfo {
    let selection: LibraryItemSelection
    let fileVersion: LibraryFolderStore.IndexedFileVersion?
    let presentationGeneration: UUID
    private var refreshGeneration = UUID()

    init(context: LibraryItemActionContext, panel: LibraryItemInfoWindow) {
        selection = context.selection
        fileVersion = context.exactVideo?.fileVersion
        presentationGeneration = panel.model.presentationGeneration
    }

    var retainedVideoID: Int64? { fileVersion?.id }

    func isActive(in panel: LibraryItemInfoWindow) -> Bool {
        panel.model.snapshot != nil && panel.model.presentationGeneration == presentationGeneration
    }

    func context(in rows: LibraryItemRows, folders: [LibraryFolderStore.Folder],
                 canPlay: (LibraryFolderStore.IndexedVideo) -> Bool) -> LibraryItemActionContext? {
        let selected: [LibraryFolderStore.IndexedVideo]
        if let fileVersion {
            selected = rows.members.filter { $0.fileVersion == fileVersion }
            guard !selected.isEmpty else { return nil }
        } else {
            selected = rows.action(for: selection, detail: nil)
        }
        return LibraryItemActionContext(selection: selection, rows: selected, folders: folders, canPlay: canPlay)
    }

    @discardableResult
    func refresh(panel: LibraryItemInfoWindow, rows: LibraryItemRows, folders: [LibraryFolderStore.Folder],
                 canPlay: (LibraryFolderStore.IndexedVideo) -> Bool) -> LibraryItemActionContext? {
        guard isActive(in: panel) else { return nil }
        refreshGeneration = UUID()
        guard let latest = context(in: rows, folders: folders, canPlay: canPlay) else {
            panel.invalidateAndClose()
            return nil
        }
        panel.update(snapshot: latest.snapshot())
        return latest
    }

    struct Probe: Equatable {
        let generation: UUID
        let version: LibraryFolderStore.IndexedFileVersion
    }

    func probe(for context: LibraryItemActionContext, panel: LibraryItemInfoWindow) -> Probe? {
        guard isActive(in: panel), let video = context.exactVideo, let fileVersion,
              video.fileVersion == fileVersion, context.playbackAvailable else { return nil }
        return .init(generation: refreshGeneration, version: fileVersion)
    }

    /// Read fresh playback/availability facts rather than replacing them with
    /// the snapshot captured before a probe. A refresh, replacement, close
    /// or presentation switch makes a previously issued ticket unusable.
    @discardableResult
    func apply(_ tracks: LibraryTrackDetails?, probe: Probe, panel: LibraryItemInfoWindow,
               rows: LibraryItemRows, folders: [LibraryFolderStore.Folder],
               canPlay: (LibraryFolderStore.IndexedVideo) -> Bool) -> Bool {
        guard isActive(in: panel), probe.generation == refreshGeneration, probe.version == fileVersion,
              let latest = context(in: rows, folders: folders, canPlay: canPlay), latest.playbackAvailable,
              latest.exactVideo?.fileVersion == probe.version else { return false }
        panel.update(snapshot: latest.snapshot(tracks: tracks))
        return true
    }
}
