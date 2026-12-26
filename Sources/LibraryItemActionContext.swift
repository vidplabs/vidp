// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import Foundation
import SwiftUI
import VidpLibrary

/// A portrait show is a group; a hero, an episode and Continue Watching
/// always identify the actual displayed file. CW retains its activity ID only
/// for the existing dismissal behavior, not for other file actions.
enum LibraryItemSelection: Hashable {
    case video(Int64, activityID: Int64? = nil)
    case show(Int64)

    init(_ entry: LibraryPosterEntry) {
        switch entry.id {
        case .video(let id): self = .video(id)
        case .show(let id): self = .show(id)
        }
    }

    init(_ entry: LibraryContinueWatchingEntry) {
        self = .video(entry.video.id, activityID: entry.activity.id)
    }

    var target: LibraryFolderStore.ItemActionTarget {
        switch self {
        case .video(let id, _): .video(id)
        case .show(let id): .show(id)
        }
    }
}

enum LibraryItemMenuAction: Int, CaseIterable, Hashable {
    case play, startOver, removeContinueWatching, toggleWatched, getInfo, copyMetadata, showInFinder
    case notMovieOrShow, removeFromLibrary, ignoreFile
    case moveToTrash, deletePermanently, autoDelete
}

struct LibraryItemMenuCommand: Identifiable, Equatable {
    let id: String
    let action: LibraryItemMenuAction?
    let title: String
    let enabled: Bool
    let checked: Bool?

    init(_ action: LibraryItemMenuAction, _ title: String, enabled: Bool = true, checked: Bool? = nil) {
        id = String(action.rawValue); self.action = action; self.title = title; self.enabled = enabled; self.checked = checked
    }

    init(divider index: Int) {
        id = "divider-\(index)"; action = nil; title = ""; enabled = false; checked = nil
    }
}

/// One consistent index read serves all Library routes. Missing members
/// remain available only for selected detail, open exact Info or complete show actions;
/// neither ordinary browse nor playback shelves receive extra rows.
struct LibraryItemRows {
    typealias Video = LibraryFolderStore.IndexedVideo
    let members: [Video]
    let browse: [Video]
    private let missing: [Video]
    private let shows: [Int64: [Video]]

    init(_ members: [Video] = []) {
        self.members = members
        browse = members.filter { !$0.isMissing }
        missing = members.filter(\.isMissing)
        shows = Dictionary(grouping: members.filter { $0.kind == "episode" && $0.showID != nil }) { $0.showID! }
    }

    func detail(for destination: LibraryDetailDestination?) -> [Video] {
        let retained = missing.filter { video in
            switch destination {
            case .series(let id): return video.kind == "episode" && video.showID == id
            case .video(let id): return video.id == id
            case nil: return false
            }
        }
        return browse + retained
    }

    func action(for selection: LibraryItemSelection, detail destination: LibraryDetailDestination?) -> [Video] {
        if case .show(let id) = selection {
            return shows[id] ?? []
        }
        return detail(for: destination)
    }


}

struct LibraryItemActionContext {
    typealias Video = LibraryFolderStore.IndexedVideo
    let selection: LibraryItemSelection
    let videos: [Video]
    let playbackVideo: Video?
    let playbackAvailable: Bool
    let title: String
    let folder: LibraryFolderStore.Folder?
    let commonFolderURL: URL?
    let availableCount: Int
    let revealWitness: Video?
    let watched: Bool
    let diskActionsEnabled: Bool

    var isShow: Bool { if case .show = selection { return true }; return false }
    var exactVideo: Video? { isShow ? nil : videos.first }
    var isInProgress: Bool { playbackVideo.map(LibraryVideoCard.isInProgress) ?? false }
    var hasLinkedVersions: Bool { (exactVideo?.linkedVersionCount ?? 0) > 1 }

    var removalTitle: String {
        if isShow { return "Remove Show from Library…" }
        if hasLinkedVersions {
            return exactVideo?.kind == "episode" ? "Remove Episode from Library…" : "Remove Title from Library…"
        }
        return "Remove from Library…"
    }

    var removalExplanation: String {
        if isShow {
            return "Hides the entire show and its episodes from Vidp Library without deleting files or watch history. Restore anytime in Library Settings."
        }
        if hasLinkedVersions {
            return "Hides this item and all \(exactVideo?.linkedVersionCount ?? 0) of its linked Library versions without deleting files or watch history. Restore anytime in Library Settings."
        }
        return "Hides this item from Vidp Library without deleting the file or watch history. Restore anytime in Library Settings."
    }
    var canReveal: Bool { isShow ? commonFolderURL != nil && folder?.isAvailable == true && revealWitness != nil : playbackAvailable }
    var type: String {
        if isShow { return "TV Show" }
        switch exactVideo?.kind {
        case "movie": return "Movie"
        case "episode": return "Episode"
        default: return "Other Video"
        }
    }

    init?(selection: LibraryItemSelection, rows: [Video], folders: [LibraryFolderStore.Folder],
          diskActionsEnabled: Bool = true, canPlay: (Video) -> Bool) {
        self.selection = selection
        self.diskActionsEnabled = diskActionsEnabled
        switch selection {
        case .video(let id, _):
            guard let video = rows.first(where: { $0.id == id }) else { return nil }
            videos = [video]
            playbackVideo = video
            if video.kind == "episode" {
                title = [video.showTitle ?? video.title, LibrarySeriesPage.episodeNumberLabel(video)].compactMap { $0 }.joined(separator: " · ")
            } else { title = video.title }
            folder = folders.first { $0.id == video.folderID }
            commonFolderURL = nil
            watched = video.isWatched
        case .show(let showID):
            let episodes = LibraryPosterEntry.episodes(rows, showID: showID)
            guard let first = episodes.first else { return nil }
            videos = episodes
            playbackVideo = LibrarySeriesPage.featuredEpisode(in: episodes, canPlay: canPlay)
            title = first.showTitle ?? first.title
            watched = first.showPlaybackStatus == .watched
            let knownFolder = folders.first { $0.id == first.folderID }
            folder = episodes.allSatisfy { $0.folderID == first.folderID } ? knownFolder : nil
            commonFolderURL = Self.commonDirectory(videos: episodes, folder: folder)
        }
        playbackAvailable = playbackVideo.map(canPlay) ?? false
        let available = videos.filter { !$0.isMissing && $0.isOnline && canPlay($0) }
        availableCount = available.count
        revealWitness = available.first
    }

    var availability: String {
        if availableCount == videos.count { return "Available" }
        if availableCount > 0 { return "Partially Available" }
        return videos.allSatisfy(\.isMissing) ? "Missing" : "Offline"
    }

    var availabilityReason: String? {
        if availableCount == videos.count { return nil }
        if let exactVideo {
            return LibraryHeroPlaybackControls.availabilityReason(for: exactVideo, folderAvailable: folder?.isAvailable == true)
        }
        return availableCount > 0 ? "Some episodes are unavailable." : "Episodes are unavailable."
    }

    var commands: [LibraryItemMenuCommand] {
        var playTitle = isInProgress ? "Resume" : "Play"
        if isInProgress, let video = playbackVideo, let remaining = LibraryVideoCard.timeLeft(video) {
            playTitle += " (\(remaining))"
        }
        var items = [LibraryItemMenuCommand(.play, playTitle, enabled: playbackAvailable)]
        if !isShow && isInProgress { items.append(.init(.startOver, "Start Over", enabled: playbackAvailable)) }
        if case .video(_, let activityID?) = selection { _ = activityID; items.append(.init(.removeContinueWatching, "Remove from Continue Watching")) }
        items.append(.init(.toggleWatched, isShow ? "Mark All Episodes as \(watched ? "Unwatched" : "Watched")…" : LibraryPortraitStatus.actionTitle(isWatched: watched)))
        items.append(.init(divider: 1))
        items.append(.init(.getInfo, "Get Info"))
        items.append(.init(.copyMetadata, "Copy Metadata"))
        items.append(.init(.showInFinder, "Show in Finder", enabled: canReveal))
        items.append(.init(divider: 2))
        if isShow || exactVideo?.kind != "other" { items.append(.init(.notMovieOrShow, isShow ? "Not a Movie or Show…" : "Not a Movie or Show")) }
        items.append(.init(.removeFromLibrary, removalTitle))
        if hasLinkedVersions { items.append(.init(.ignoreFile, "Ignore This File…")) }
        // Physical deletion is a separate group and only acts on the displayed
        // file, except for the explicitly grouped series portrait.
        let diskAvailable = diskActionsEnabled && !videos.isEmpty && availableCount == videos.count
            && videos.allSatisfy { $0.isOnline && !$0.isMissing }
        items.append(.init(divider: 3))
        items.append(.init(.moveToTrash, "Move to Trash", enabled: diskAvailable))
        items.append(.init(.deletePermanently, "Delete Permanently…", enabled: diskAvailable))
        return items
    }

    /// Restricted to the existing detail hero ellipsis. The generic menu
    /// and all card/context menus retain their exact commands.
    static func detailHeroCommands(_ commands: [LibraryItemMenuCommand], isSeries: Bool, enabled: Bool) -> [LibraryItemMenuCommand] {
        commands + [.init(divider: 4), .init(.autoDelete,
            isSeries ? "Auto-delete completed episodes of this series" : "Auto-delete after watching", checked: enabled)]
    }

    private static func components(_ path: String) -> [String]? {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        return !parts.isEmpty && parts.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." } ? parts : nil
    }

    static func commonDirectory(videos: [Video], folder: LibraryFolderStore.Folder?) -> URL? {
        guard let folder, folder.path.hasPrefix("/"),
              !videos.isEmpty, videos.allSatisfy({ $0.folderID == folder.id }) else { return nil }
        let paths = videos.compactMap { components($0.relativePath).map { Array($0.dropLast()) } }
        guard paths.count == videos.count, var common = paths.first else { return nil }
        for parts in paths.dropFirst() { common = Array(zip(common, parts).prefix { $0.0 == $0.1 }.map(\.0)) }
        // A mixed root alone is not a known dedicated show's directory.
        guard !common.isEmpty else { return nil }
        return common.reduce(URL(fileURLWithPath: folder.path, isDirectory: true)) { $0.appendingPathComponent($1, isDirectory: true) }
    }

    func snapshot(tracks: LibraryTrackDetails? = nil) -> LibraryItemInfoSnapshot {
        typealias Row = LibraryItemInfoSnapshot.Row
        var details: [Row] = [.init(label: "Title", value: title), .init(label: "Type", value: type)]
        var file: [Row] = []
        func append(_ rows: inout [Row], _ label: String, _ value: String?) {
            guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            rows.append(.init(label: label, value: value))
        }
        if let video = exactVideo {
            if video.kind == "episode" { append(&details, "Season / Episode", LibrarySeriesPage.episodeNumberLabel(video)) }
            append(&details, "Year", video.displayYear.map(String.init))
            let knownTracks = tracks ?? video.trackMetadata
            append(&details, "Runtime", LibraryDisplayMetadata.runtime(seconds: video.mediaDuration ?? knownTracks?.duration ?? video.playbackDuration))
            append(&details, "Playback", video.isWatched ? "Watched" : (isInProgress ? (LibraryVideoCard.timeLeft(video) ?? "In Progress") : "Unwatched"))
            if let parts = Self.components(video.relativePath), let name = parts.last {
                append(&file, "File Name", name)
                if let root = folder?.path, root.hasPrefix("/") {
                    let parent = parts.dropLast().reduce(URL(fileURLWithPath: root, isDirectory: true)) { $0.appendingPathComponent($1, isDirectory: true) }
                    append(&file, "Location", (parent.standardizedFileURL.path as NSString).abbreviatingWithTildeInPath)
                }
                append(&file, "Container", (name as NSString).pathExtension.uppercased())
            }
            append(&file, "File Size", video.fileSize.flatMap { $0 >= 0 ? ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) : nil })
            if let width = knownTracks?.width, let height = knownTracks?.height { append(&file, "Resolution", "\(width) × \(height)") }
            append(&file, "Video Codec", knownTracks?.videoCodec?.uppercased())
            append(&file, "HDR Transfer", knownTracks?.hdr)
            if let knownTracks {
                append(&file, "Audio", knownTracks.audio.joined(separator: ", "))
                append(&file, "Subtitles", knownTracks.subtitles.joined(separator: ", "))
            }
        } else {
            let seasons = Set(videos.compactMap(\.seasonNumber))
            if !seasons.isEmpty { append(&details, "Seasons", String(seasons.count)) }
            // Linked versions are exact records for one logical item. Count
            // the episode once while retaining every registered file in the
            // file and watched totals. Unlinked IDs are never guessed.
            enum EpisodeIdentity: Hashable { case item(Int64), file(Int64) }
            let episodes = Set(videos.map { $0.itemID.map(EpisodeIdentity.item) ?? .file($0.id) })
            append(&details, "Episodes", String(episodes.count))
            append(&details, "Year", LibraryDisplayMetadata.series(videos).first { !$0.contains("Season") })
            let unit = episodes.count == videos.count ? "" : " files"
            append(&details, "Playback", "\(videos.filter(\.isWatched).count) of \(videos.count)\(unit) watched")
            append(&file, "Files", String(videos.count))
            append(&file, "Location", commonFolderURL.map { ($0.path as NSString).abbreviatingWithTildeInPath })
        }
        append(&details, "Availability", availability)
        func copy(_ rows: [Row]) -> String { rows.map { "\($0.label): \($0.value)" }.joined(separator: "\n") }
        return LibraryItemInfoSnapshot(title: title, type: type, status: availability, detailRows: details, fileRows: file,
                                       availabilityReason: availabilityReason, canReveal: canReveal,
                                       metadataCopyText: copy(details), fileCopyText: copy(file))
    }
}

/// Shared native confirmation for destructive disk actions. Cancel is the
/// default and the only Return/Escape key equivalent; never preselect Delete.
@MainActor
struct LibraryDiskRemovalConfirmation {
    static func alert(action: LibraryDiskRemovalAction, filename: String?, title: String, count: Int, isShow: Bool) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        let subject = isShow ? (count == 1 ? "the indexed video file in ‘\(title)’" : "all \(count) indexed video files in ‘\(title)’") : "‘\(filename ?? title)’"
        let selected = count == 1 ? "The selected video file" : "The \(count) selected video files"
        if action == .trash {
            alert.messageText = "Move \(subject) to Trash?"
            alert.informativeText = "\(selected) will be moved to Trash. Folders, other files and watch history are preserved."
        } else {
            alert.messageText = "Permanently delete \(subject)?"
            alert.informativeText = "\(selected) will be deleted from disk, not moved to Trash. Vidp will remove the Library data and watch history for each successfully deleted file. This cannot be undone."
        }
        let cancel = alert.addButton(withTitle: "Cancel")
        cancel.keyEquivalent = "\r"
        let destructive = alert.addButton(withTitle: action == .trash ? "Move to Trash" : "Delete Permanently")
        destructive.keyEquivalent = ""
        destructive.hasDestructiveAction = true
        return alert
    }
}

struct LibraryItemActionRouting {
    let context: (LibraryItemSelection) -> LibraryItemActionContext?
    let perform: (LibraryItemSelection, LibraryItemMenuAction) -> Void
    let focus: (LibraryItemSelection, Bool) -> Void
    let detailAutoDeleteCandidate: (LibraryItemSelection) async -> LibraryAutoDeleteCandidate?
    let toggleDetailAutoDelete: (LibraryItemSelection, LibraryAutoDeleteCandidate) -> Void

    init(context: @escaping (LibraryItemSelection) -> LibraryItemActionContext?,
         perform: @escaping (LibraryItemSelection, LibraryItemMenuAction) -> Void,
         focus: @escaping (LibraryItemSelection, Bool) -> Void,
         detailAutoDeleteCandidate: @escaping (LibraryItemSelection) async -> LibraryAutoDeleteCandidate? = { _ in nil },
         toggleDetailAutoDelete: @escaping (LibraryItemSelection, LibraryAutoDeleteCandidate) -> Void = { _, _ in }) {
        self.context = context
        self.perform = perform
        self.focus = focus
        self.detailAutoDeleteCandidate = detailAutoDeleteCandidate
        self.toggleDetailAutoDelete = toggleDetailAutoDelete
    }
}

private struct LibraryItemActionRoutingKey: EnvironmentKey {
    static let defaultValue: LibraryItemActionRouting? = nil
}
extension EnvironmentValues {
    var libraryItemActionRouting: LibraryItemActionRouting? {
        get { self[LibraryItemActionRoutingKey.self] }
        set { self[LibraryItemActionRoutingKey.self] = newValue }
    }
}

/// Native NSMenu presenter shared by ellipsis and keyboard context menu.
@MainActor
final class LibraryNativeItemMenuPresenter: NSObject {
    weak var anchor: NSView?
    private var select: ((LibraryItemMenuAction) -> Void)?

    func open(_ commands: [LibraryItemMenuCommand], select: @escaping (LibraryItemMenuAction) -> Void) {
        guard let anchor, anchor.window != nil else { return }
        self.select = select
        defer { self.select = nil }
        let menu = NSMenu()
        menu.autoenablesItems = false
        for command in commands {
            guard let action = command.action else { menu.addItem(.separator()); continue }
            let item = NSMenuItem(title: command.title, action: #selector(chosen(_:)), keyEquivalent: action == .getInfo ? "i" : "")
            item.target = self
            item.tag = action.rawValue
            item.isEnabled = command.enabled
            if let checked = command.checked { item.state = checked ? .on : .off }
            menu.addItem(item)
        }
        let size = menu.size
        let gap: CGFloat = 4
        let top = anchor.isFlipped ? anchor.bounds.minY - gap - size.height : anchor.bounds.maxY + gap + size.height
        menu.popUp(positioning: nil, at: NSPoint(x: anchor.bounds.maxX - size.width, y: top), in: anchor)
    }

    @objc private func chosen(_ item: NSMenuItem) {
        if let action = LibraryItemMenuAction(rawValue: item.tag) { select?(action) }
    }
}

struct LibraryItemMenuAnchor: NSViewRepresentable {
    let presenter: LibraryNativeItemMenuPresenter
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        presenter.anchor = view
        return view
    }
    func updateNSView(_ view: NSView, context: Context) { presenter.anchor = view }
}

/// One shared command projection drives the secondary-click native menu.
struct LibraryItemSecondaryMenu: ViewModifier {
    let selection: LibraryItemSelection
    @Environment(\.libraryItemActionRouting) private var routing
    @State private var presenter = LibraryNativeItemMenuPresenter()

    func body(content: Content) -> some View {
        if let routing, let context = routing.context(selection) {
            content.contextMenu {
                ForEach(context.commands) { command in
                    if let action = command.action {
                        Button(command.title) { routing.perform(selection, action) }.disabled(!command.enabled)
                    } else { Divider() }
                }
            }
            .background(LibraryItemMenuAnchor(presenter: presenter).allowsHitTesting(false))
            .onKeyPress(.return, phases: .down) { key in
                guard key.modifiers == .control else { return .ignored }
                presenter.open(context.commands) { routing.perform(selection, $0) }
                return .handled
            }
        } else { content }
    }
}


/// Key equivalents apply only to the active Library window, never to a field
/// editor, utility window, sheet or the player.
struct LibraryItemShortcut: NSViewRepresentable {
    let perform: (String) -> Bool
    func makeNSView(context: Context) -> Anchor { Anchor() }
    func updateNSView(_ view: Anchor, context: Context) { view.perform = perform }
    static func dismantleNSView(_ view: Anchor, coordinator: ()) { view.stop() }
    final class Anchor: NSView {
        var perform: ((String) -> Bool)?
        private var monitor: Any?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window = self.window, event.window === window, window.isKeyWindow,
                      !self.isHiddenOrHasHiddenAncestor, window.attachedSheet == nil, NSApp.modalWindow == nil,
                      !(window.firstResponder is NSTextView), !event.isARepeat,
                      event.modifierFlags.intersection([.command, .option, .shift, .control]) == .command,
                      let key = event.charactersIgnoringModifiers?.lowercased(), ["i", "z"].contains(key),
                      self.perform?(key) == true else { return event }
                return nil
            }
        }
        func stop() { if let monitor { NSEvent.removeMonitor(monitor) }; monitor = nil }
    }
}
