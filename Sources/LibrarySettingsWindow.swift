// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import SwiftUI
import VidpLibrary

@MainActor
final class LibrarySettingsWindow: NSWindowController {
    init(scanner: LibraryScanActions) {
        let host = NSHostingController(rootView: LibrarySettingsView(scanner: scanner))
        let window = NSWindow(contentViewController: host)
        window.title = "Settings"
        window.styleMask = [.titled, .closable, .resizable]
        window.setContentSize(NSSize(width: 570, height: 520))
        window.contentMinSize = NSSize(width: 485, height: 340)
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
            VStack(alignment: .leading, spacing: 18) {
                Label("Library", systemImage: "film.stack")
                    .font(.title2.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Text("Vidp only looks in folders you add. Removing a folder doesn’t delete its files or playback history.")
                    .foregroundStyle(.secondary)

                Picker("Start in", selection: $startLocation) {
                    Text("Library Home").tag(LibraryStartLocation.library)
                    Text("Player").tag(LibraryStartLocation.player)
                }

                GroupBox("Folders") {
                    VStack(alignment: .leading, spacing: 10) {
                        if folders.isEmpty {
                            Text("No folders added").foregroundStyle(.secondary)
                        }
                        ForEach(folders) { folder in
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(folder.name).fontWeight(.medium)
                                    Text(detail(for: folder))
                                        .font(.caption).foregroundStyle(.secondary)
                                        .lineLimit(1).truncationMode(.middle)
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
                                .disabled(busy || scanner.isScanning || !folder.isAvailable)
                                .accessibilityLabel("Rescan \(folder.name)")
                                .help("Rescan \(folder.name)")
                                Button { pendingRemoval = folder } label: {
                                    Image(systemName: "minus.circle")
                                }
                                .disabled(busy)
                                .accessibilityLabel("Remove \(folder.name)")
                                .help("Remove \(folder.name)")
                            }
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
                        VStack(alignment: .leading, spacing: 8) {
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
            .padding(22)
        }
        .task {
            suggestions = Self.suggestedPlaces()
            await refresh()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
            guard let window = note.object as? NSWindow,
                  window.contentViewController is NSHostingController<LibrarySettingsView>, !busy else { return }
            suggestions = Self.suggestedPlaces()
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

    private func detail(for folder: LibraryFolderStore.Folder) -> String {
        guard folder.isAvailable else { return "Offline · " + folder.path }
        if let count = counts[folder.id] {
            return "\(count) \(count == 1 ? "video" : "videos") · " + folder.path
        }
        if counting.contains(folder.id) { return "Counting videos… · " + folder.path }
        return folder.path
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
