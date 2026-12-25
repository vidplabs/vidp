// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import SwiftUI
import VidpLibrary

/// Stitch V2 Settings measurements are independent of the Library content grid.
enum LibrarySettingsLayout {
    static let width: CGFloat = 570
    static let minimumWidth: CGFloat = 485
    static let initialHeight: CGFloat = 520
    static let minimumHeight: CGFloat = 340
    static let maximumHeight: CGFloat = 640
    static let contentInset: CGFloat = 22
    static let sectionGap: CGFloat = 18
    static let folderRowGap: CGFloat = 10
    static let folderRowHorizontalInset: CGFloat = 14
    static let folderRowVerticalInset: CGFloat = 10
    static let folderRowMinimumHeight: CGFloat = 48
    static let folderActionSize: CGFloat = 28
    static let suggestionRowGap: CGFloat = 8

    static func fittingHeight(content: CGFloat, available: CGFloat) -> CGFloat {
        min(max(minimumHeight, ceil(content)), min(maximumHeight, max(0, available)))
    }

    static func initialContentSize(height: CGFloat, available: CGSize) -> CGSize {
        CGSize(width: min(width, max(0, available.width)),
               height: fittingHeight(content: height, available: available.height))
    }
}

@MainActor
final class LibrarySettingsWindow: NSWindowController {
    init(scanner: LibraryScanActions, suggestedPlaces: (() -> [URL])? = nil) {
        let host = NSHostingController(rootView: LibrarySettingsView(scanner: scanner, suggestionProvider: suggestedPlaces))
        let window = NSWindow(contentViewController: host)
        window.title = "Settings"
        window.styleMask = [.titled, .closable, .resizable]
        window.setContentSize(NSSize(width: LibrarySettingsLayout.width, height: LibrarySettingsLayout.initialHeight))
        window.contentMinSize = NSSize(width: LibrarySettingsLayout.minimumWidth, height: LibrarySettingsLayout.minimumHeight)
        host.rootView = LibrarySettingsView(scanner: scanner, suggestionProvider: suggestedPlaces,
                                           fitInitialHeight: { [weak window] measuredHeight in
            guard let window, let screen = window.screen ?? NSScreen.main else { return }
            let available = window.contentRect(forFrameRect: screen.visibleFrame).size
            let size = LibrarySettingsLayout.initialContentSize(height: measuredHeight, available: available)
            window.contentMinSize = NSSize(width: min(LibrarySettingsLayout.minimumWidth, available.width),
                                           height: min(LibrarySettingsLayout.minimumHeight, available.height))
            window.setContentSize(size)
            window.center()
        })
        window.isReleasedWhenClosed = false
        window.center()
        super.init(window: window)
    }

    required init?(coder: NSCoder) { nil }

    func show() {
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }
}

/// Serialize accepted edits, including callbacks that arrive after a native
/// picker or confirmation was already presented.
@MainActor
final class LibrarySettingsEdits: ObservableObject {
    @Published private(set) var isBusy = false
    private var pending: [@MainActor () async -> Void] = []

    func enqueue(_ operation: @escaping @MainActor () async -> Void) {
        pending.append(operation)
        guard !isBusy else { return }
        isBusy = true
        Task {
            while !pending.isEmpty {
                let next = pending.removeFirst()
                await next()
            }
            isBusy = false
        }
    }
}

@MainActor
final class LibraryScanActions: ObservableObject {
    let store: LibraryFolderStore

    init(store: LibraryFolderStore = LibraryFolderStore()) {
        self.store = store
    }
    @Published private(set) var isScanning = false
    /// nil denotes a complete Library scan while isScanning is true.
    @Published private(set) var scanningFolderID: Int64?
    @Published private(set) var isPaused = false
    @Published private(set) var revision = 0
    @Published private(set) var playbackRevision = 0
    @Published private(set) var summary: String?
    private var control: LibraryScanControl?
    private var queuedAll = false

    func scan(_ id: Int64? = nil) {
        if isScanning {
            if id == nil { queuedAll = true }
            return
        }
        let handle = LibraryScanControl()
        control = handle
        scanningFolderID = id
        isScanning = true
        summary = nil
        Task {
            do {
                let result = try await store.scan(id, control: handle)
                summary = "\(result.indexedFiles) videos checked"
                if result.unavailableFolders > 0 {
                    summary = "\(result.indexedFiles) videos checked · \(result.unavailableFolders) offline"
                }
            } catch {
                summary = error.localizedDescription
            }
            control = nil
            isScanning = false
            scanningFolderID = nil
            isPaused = false
            revision += 1
            if queuedAll {
                queuedAll = false
                scan()
            }
        }
    }

    /// Publish the committed folder removal to every Library/Settings view.
    func removeFolder(_ id: Int64) async throws {
        try await store.remove(id)
        revision += 1
    }

    /// Re-read folder availability immediately; a full scan may be queued or
    /// take time to settle the indexed media state on a disconnected volume.
    func volumeChanged() {
        revision += 1
        scan()
    }

    /// Refresh shelves after the final checkpoint, without rescanning any folders.
    func reloadAfterPlayback(using session: LibraryPlaybackSession) {
        session.flush { [weak self] in
            DispatchQueue.main.async { self?.playbackRevision += 1 }
        }
    }

    func togglePause() {
        guard let control else { return }
        isPaused.toggle()
        control.setPaused(isPaused)
    }
}

private struct LibrarySettingsView: View {
    @ObservedObject var scanner: LibraryScanActions
    var suggestionProvider: (() -> [URL])? = nil
    var fitInitialHeight: ((CGFloat) -> Void)? = nil
    @State private var measuredHeight: CGFloat = 0
    @State private var initialLoaded = false
    @State private var didFitInitialHeight = false
    private var store: LibraryFolderStore { scanner.store }
    @State private var folders: [LibraryFolderStore.Folder] = []
    @State private var suggestions: [URL] = []
    @State private var counts: [Int64: Int] = [:]
    @State private var counting: Set<Int64> = []
    @State private var refreshGeneration = UUID()
    @State private var countTask: Task<Void, Never>?
    @State private var errorMessage = ""
    @State private var showsError = false
    @State private var pendingRemoval: LibraryFolderStore.Folder?
    @State private var dropTarget = false
    @AppStorage(LibraryStartLocation.defaultsKey) private var startLocation = LibraryStartLocation.library
    @StateObject private var edits = LibrarySettingsEdits()
    private var busy: Bool { edits.isBusy }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: LibrarySettingsLayout.sectionGap) {
                Label("Library", systemImage: "film.stack")
                    .font(.system(size: 18, weight: .semibold))
                    .tracking(-0.18)
                    .accessibilityAddTraits(.isHeader)
                Text("Vidp only looks in folders you add. Removing a folder doesn’t delete its files or playback history.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Picker("Start in", selection: $startLocation) {
                    Text("Library Home").tag(LibraryStartLocation.library)
                    Text("Player").tag(LibraryStartLocation.player)
                }

                GroupBox("Folders") {
                    VStack(alignment: .leading, spacing: LibrarySettingsLayout.folderRowGap) {
                        if folders.isEmpty {
                            Text("No folders added").foregroundStyle(.secondary)
                        }
                        ForEach(folders) { folder in
                            HStack(alignment: .center, spacing: 8) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(folder.name)
                                        .font(.system(size: 13, weight: .medium))
                                        .lineLimit(1)
                                        .help(folder.name)
                                    Text(folder.path)
                                        .font(.system(size: 12))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1).truncationMode(.middle)
                                        .help(folder.path)
                                    if let status = status(for: folder) {
                                        Text(status)
                                            .font(.system(size: 12))
                                            .monospacedDigit()
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Spacer(minLength: 8)
                                Picker("Contains", selection: Binding(
                                    get: { folder.hint },
                                    set: { hint in update { try await store.setHint(hint, for: folder.id) } }
                                )) {
                                    ForEach(LibraryFolderStore.Hint.allCases, id: \.self) { hint in
                                        Text(hint.title).tag(hint)
                                    }
                                }
                                .disabled(busy)
                                .labelsHidden()
                                .accessibilityLabel("Content type for \(folder.name)")
                                .fixedSize()
                                Button { scanner.scan(folder.id) } label: {
                                    Image(systemName: "arrow.clockwise")
                                }
                                .frame(width: LibrarySettingsLayout.folderActionSize,
                                       height: LibrarySettingsLayout.folderActionSize)
                                .disabled(busy || scanner.isScanning || !folder.isAvailable)
                                .accessibilityLabel("Rescan \(folder.name)")
                                .help("Rescan \(folder.name)")
                                Button { pendingRemoval = folder } label: {
                                    Image(systemName: "minus.circle")
                                }
                                .frame(width: LibrarySettingsLayout.folderActionSize,
                                       height: LibrarySettingsLayout.folderActionSize)
                                .disabled(busy)
                                .accessibilityLabel("Remove \(folder.name)")
                                .help("Remove \(folder.name)")
                            }
                            .padding(.horizontal, LibrarySettingsLayout.folderRowHorizontalInset)
                            .padding(.vertical, LibrarySettingsLayout.folderRowVerticalInset)
                            .frame(minHeight: LibrarySettingsLayout.folderRowMinimumHeight)
                        }
                        Divider()
                        HStack {
                            Button("Add Folder…") { chooseFolders() }.disabled(busy)
                            Text("or drop folders here").foregroundStyle(.secondary)
                            Spacer()
                            if scanner.isScanning {
                                Button(scanner.isPaused ? "Resume Scan" : "Pause Scan") { scanner.togglePause() }
                            } else if !folders.isEmpty {
                                Button("Rescan All") { scanner.scan() }.disabled(busy)
                            }
                            if busy {
                                ProgressView().controlSize(.small)
                                    .accessibilityLabel("Updating Library folders")
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(4)
                .background(dropTarget ? Color.accentColor.opacity(0.13) : Color.clear)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .dropDestination(for: URL.self) { items, _ in
                    let files = items.filter(\.isFileURL)
                    guard !files.isEmpty, !busy else { return false }
                    add(files)
                    return true
                } isTargeted: { dropTarget = $0 }

                if scanner.isScanning {
                    Text(scanner.isPaused ? "Scan paused" : "Scanning Library…")
                        .font(.caption).foregroundStyle(.secondary)
                } else if let summary = scanner.summary, !folders.isEmpty {
                    Text(summary).font(.caption).foregroundStyle(.secondary)
                }

                let paths = Set(folders.filter(\.isAvailable).map(\.path))
                let remaining = suggestions.filter { !paths.contains($0.path) }
                if !remaining.isEmpty {
                    GroupBox("Suggested Places") {
                        VStack(alignment: .leading, spacing: LibrarySettingsLayout.suggestionRowGap) {
                            ForEach(remaining, id: \.path) { url in
                                HStack {
                                    Label(url.lastPathComponent, systemImage: "folder")
                                    Spacer()
                                    Button("Add") { add([url]) }
                                        .disabled(busy)
                                        .accessibilityLabel("Add \(url.lastPathComponent)")
                                }
                            }
                            Text("Vidp counts videos after you choose a folder.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.horizontal, 4)
                }
            }
            .padding(LibrarySettingsLayout.contentInset)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                measuredHeight = height
            }
        }
        .task {
            suggestions = suggestionProvider?() ?? Self.suggestedPlaces()
            await refresh()
            initialLoaded = true
        }
        .task(id: initialLoaded ? measuredHeight : 0) {
            guard initialLoaded, measuredHeight > 0, !didFitInitialHeight else { return }
            // Measure the real native loaded layout once, not an estimated row
            // count. Subsequent folder changes scroll rather than resize a window
            // the owner may have manually positioned.
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled, !didFitInitialHeight else { return }
            didFitInitialHeight = true
            fitInitialHeight?(measuredHeight)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
            guard let window = note.object as? NSWindow,
                  window.contentViewController is NSHostingController<LibrarySettingsView>, !busy else { return }
            suggestions = suggestionProvider?() ?? Self.suggestedPlaces()
            Task { await refresh() }
        }
        .onChange(of: scanner.revision) { _, _ in
            guard !busy else { return }
            Task { await refresh() }
        }
        .alert("Library Folders", isPresented: $showsError) {
            Button("OK", role: .cancel) {}
        } message: { Text(errorMessage) }
        .confirmationDialog("Remove folder from Library?", isPresented: Binding(
            get: { pendingRemoval != nil },
            set: { if !$0 { pendingRemoval = nil } }
        ), titleVisibility: .visible, presenting: pendingRemoval) { folder in
            Button("Remove \(folder.name)", role: .destructive) {
                update { try await scanner.removeFolder(folder.id) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("The files and your playback history stay on your Mac.")
        }
    }

    private func status(for folder: LibraryFolderStore.Folder) -> String? {
        guard folder.isAvailable else { return "Offline" }
        if let count = counts[folder.id] {
            return "\(count) \(count == 1 ? "video" : "videos")"
        }
        if counting.contains(folder.id) { return "Counting videos…" }
        return nil
    }

    @MainActor private func chooseFolders() {
        guard !busy, let window = NSApp.keyWindow else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Add"
        panel.beginSheetModal(for: window) { response in
            if response == .OK { add(panel.urls) }
        }
    }

    @MainActor private func add(_ urls: [URL]) {
        update {
            var errors: [String] = []
            for url in urls {
                do { try await store.add(url) }
                catch { errors.append(url.lastPathComponent + ": " + error.localizedDescription) }
            }
            if errors.count < urls.count { scanner.scan() }
            if !errors.isEmpty {
                errorMessage = errors.joined(separator: "\n")
                showsError = true
            }
        }
    }

    @MainActor private func update(_ operation: @escaping @MainActor () async throws -> Void) {
        edits.enqueue {
            do { try await operation() }
            catch { report(error) }
            await refresh()
        }
    }

    @MainActor private func refresh() async {
        let generation = UUID()
        refreshGeneration = generation
        countTask?.cancel()
        do {
            let latest = try await store.folders()
            guard refreshGeneration == generation else { return }
            folders = latest
            let available = latest.filter(\.isAvailable)
            counts.removeAll()
            counting = Set(available.map(\.id))
            countTask = Task {
                for folder in available {
                    guard !Task.isCancelled, generation == refreshGeneration else { return }
                    let count = try? await store.videoCount(for: folder.id)
                    guard !Task.isCancelled, generation == refreshGeneration else { return }
                    counting.remove(folder.id)
                    counts[folder.id] = count
                }
            }
        } catch {
            guard refreshGeneration == generation else { return }
            counts.removeAll()
            counting.removeAll()
            report(error)
        }
    }

    private func report(_ error: Error) {
        errorMessage = error.localizedDescription
        showsError = true
    }

    private static func suggestedPlaces() -> [URL] {
        let manager = FileManager.default
        let places = [.moviesDirectory, .downloadsDirectory, .desktopDirectory] as [FileManager.SearchPathDirectory]
        let home = places.compactMap { manager.urls(for: $0, in: .userDomainMask).first }
        let drives = manager.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeIsInternalKey],
                                                options: [.skipHiddenVolumes]) ?? []
        return home + drives.filter { (try? $0.resourceValues(forKeys: [.volumeIsInternalKey]))?.volumeIsInternal == false }
    }
}
