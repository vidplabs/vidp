// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import SwiftUI
import VidpLibrary

/// Stitch V2 Settings measurements are independent of the Library content grid.
enum LibrarySettingsLayout {
    static let width: CGFloat = 570
    static let minimumWidth: CGFloat = 485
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
final class LibrarySettingsWindow: NSWindowController, NSWindowDelegate {
    private let scanner: LibraryScanActions
    private let data: LibrarySettingsData
    private let edits = LibrarySettingsEdits()
    private var openingTask: Task<Void, Never>?
    private var widthFitTask: Task<Void, Never>?
    private(set) var measuredNaturalHeight: CGFloat?
    private var measuredGeneration: UUID?
    private var measuredWidth: CGFloat?

    /// Read-only diagnostic of the actual model backing the native Settings
    /// fit. Invisible test windows do not expose reliable accessibility rows.
    var visibilityFitState: (generation: UUID, measuredGeneration: UUID?, measuredWidth: CGFloat?,
                             loaded: Bool, refreshing: Bool, failed: Bool, counting: Bool,
                             folders: Set<Int64>, entries: Set<LibraryFolderStore.VisibilityEntry.ID>, overrides: Set<String>) {
        (data.generation, measuredGeneration, measuredWidth, data.visibilityLoaded, data.isRefreshing, data.visibilityLoadFailed,
         !data.counting.isEmpty, Set(data.folders.map(\.id)),
         Set(data.visibilityEntries.map(\.id)), Set(data.classificationOverrides.map(\.id)))
    }

    init(scanner: LibraryScanActions, suggestedPlaces: (() -> [URL])? = nil) {
        self.scanner = scanner
        let data = LibrarySettingsData(scanner: scanner, suggestionProvider: suggestedPlaces)
        self.data = data
        let host = NSHostingController(rootView: LibrarySettingsView(scanner: scanner, data: data, edits: edits))
        // Explicit native fitting owns the panel dimensions; SwiftUI's
        // default hosting bounds otherwise override them during re-layout.
        host.sizingOptions = []
        let window = NSWindow(contentViewController: host)
        window.title = "Settings"
        window.styleMask = [.titled, .closable, .resizable]
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        constrainToScreen(window)
        window.setContentSize(LibrarySettingsLayout.initialContentSize(
            height: LibrarySettingsLayout.minimumHeight, available: availableContentSize(for: window)))
        window.center()
        host.rootView = LibrarySettingsView(scanner: scanner, data: data, edits: edits, fitCurrentContent: { [weak self] generation in
            self?.measureAndFit(generation: generation)
        })
    }

    required init?(coder: NSCoder) { nil }

    func show() {
        if let window, window.isVisible { window.makeKeyAndOrderFront(nil); return }
        guard openingTask == nil else { return }
        openingTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.openingTask = nil }
            await self.prepareForPresentation()
            guard !Task.isCancelled else { return }
            self.showWindow(nil)
            self.window?.makeKeyAndOrderFront(nil)
        }
    }

    /// Refresh the real current rows and measure them before ordering a
    /// hidden panel. Both the preflight and visible body share one model.
    func prepareForPresentation() async {
        guard let window, !window.isVisible else { return }
        data.refreshSuggestions()
        while !Task.isCancelled {
            let revision = scanner.revision
            if await data.refresh(), revision == scanner.revision { break }
        }
        guard !Task.isCancelled else { return }
        measureAndFit(generation: data.generation, animate: false)
    }

    /// Do not depend on the scroll document delivering a SwiftUI geometry
    /// callback for a newly published model. AppKit's native document can
    /// grow while that callback still holds the previous height (macOS 15).
    /// Measure the same non-scrolling content used by preflight at the real
    /// current native width for every settled model/width request.
    private func measureAndFit(generation: UUID, animate: Bool = true) {
        guard generation == data.generation, data.initialLoaded, !data.isRefreshing, let window else { return }
        let current = window.contentRect(forFrameRect: window.frame).size
        let width = boundedSize(current, available: availableContentSize(for: window)).width
        let measurement = NSHostingController(rootView: LibrarySettingsView(
            scanner: scanner, data: data, edits: edits, measurementOnly: true))
        measurement.view.appearance = window.effectiveAppearance
        let proposal = CGSize(width: width, height: 10_000)
        let initial = measurement.sizeThatFits(in: proposal)
        // Materialize native controls before preflight fitting: SwiftUI's
        // first proposal may still use their regular intrinsic size, prior
        // to applying the requested controlSize environment.
        measurement.view.frame = CGRect(origin: .zero, size: CGSize(width: width, height: initial.height))
        measurement.view.layoutSubtreeIfNeeded()
        let size = measurement.sizeThatFits(in: proposal)
        guard generation == data.generation, !data.isRefreshing, size.height.isFinite, size.height > 0 else { return }
        measuredGeneration = generation
        measuredWidth = width
        fitContent(height: size.height, animate: animate)
        window.contentView?.layoutSubtreeIfNeeded()
    }

    func windowDidResize(_ notification: Notification) {
        guard let window, window.isVisible, data.initialLoaded, !data.isRefreshing else { return }
        let width = window.contentRect(forFrameRect: window.frame).width
        guard abs(width - (measuredWidth ?? 0)) > 0.5 else { return }
        let generation = data.generation
        widthFitTask?.cancel()
        widthFitTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled, let self, self.window?.isVisible == true else { return }
            self.measureAndFit(generation: generation)
        }
    }

    private func availableContentSize(for window: NSWindow) -> CGSize {
        guard let screen = window.screen ?? NSScreen.main else {
            return CGSize(width: LibrarySettingsLayout.width, height: LibrarySettingsLayout.maximumHeight)
        }
        return window.contentRect(forFrameRect: screen.visibleFrame).size
    }

    private func boundedSize(_ proposed: CGSize, available: CGSize) -> CGSize {
        CGSize(width: min(max(LibrarySettingsLayout.minimumWidth, proposed.width), max(0, available.width)),
               height: LibrarySettingsLayout.fittingHeight(content: proposed.height, available: available.height))
    }

    private func constrainToScreen(_ window: NSWindow) {
        let available = availableContentSize(for: window)
        window.contentMinSize = boundedSize(CGSize(width: LibrarySettingsLayout.minimumWidth, height: LibrarySettingsLayout.minimumHeight), available: available)
        window.contentMaxSize = CGSize(width: available.width, height: min(LibrarySettingsLayout.maximumHeight, available.height))
    }

    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        let proposed = sender.contentRect(forFrameRect: CGRect(origin: .zero, size: frameSize)).size
        let bounded = boundedSize(proposed, available: availableContentSize(for: sender))
        return sender.frameRect(forContentRect: CGRect(origin: .zero, size: bounded)).size
    }

    private func fitContent(height: CGFloat, animate: Bool = true) {
        guard data.initialLoaded, !data.isRefreshing, height.isFinite, height > 0, let window else { return }
        measuredNaturalHeight = height
        constrainToScreen(window)
        let current = window.contentRect(forFrameRect: window.frame).size
        let desired = boundedSize(CGSize(width: current.width, height: height), available: availableContentSize(for: window))
        guard abs(desired.width - current.width) > 0.5 || abs(desired.height - current.height) > 0.5 else { return }
        let previous = window.frame
        var frame = window.frameRect(forContentRect: CGRect(origin: .zero, size: desired))
        frame.origin = CGPoint(x: previous.minX, y: previous.maxY - frame.height)
        if let visible = (window.screen ?? NSScreen.main)?.visibleFrame {
            frame.origin.x = max(visible.minX, min(frame.minX, visible.maxX - frame.width))
            frame.origin.y = max(visible.minY, min(frame.minY, visible.maxY - frame.height))
        }
        window.setFrame(frame, display: true, animate: animate && window.isVisible && window.alphaValue > 0 && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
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

/// One actual scoped scan request. A global scan has no folder feedback.
struct LibraryScopedScanFeedback: Equatable {
    enum Phase: Equatable {
        case scanning
        case completed(String)
        case failed(String)
    }

    let id: UUID
    let folderID: Int64
    let phase: Phase
}

@MainActor
final class LibraryScanActions: ObservableObject {
    let store: LibraryFolderStore

    init(store: LibraryFolderStore = LibraryFolderStore()) {
        self.store = store
    }
    @Published private(set) var isAutoDeleteExecuting = false
    func setAutoDeleteExecuting(_ executing: Bool) { isAutoDeleteExecuting = executing }
    @Published private(set) var isScanning = false
    /// nil denotes a complete Library scan while isScanning is true.
    @Published private(set) var scanningFolderID: Int64?
    @Published private(set) var isPaused = false
    @Published private(set) var revision = 0
    @Published private(set) var playbackRevision = 0
    @Published private(set) var summary: String?
    @Published private(set) var scopedFeedback: LibraryScopedScanFeedback?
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
        let request = UUID()
        scopedFeedback = id.map { .init(id: request, folderID: $0, phase: .scanning) }
        Task {
            let phase: LibraryScopedScanFeedback.Phase
            do {
                let result = try await store.scan(id, control: handle)
                let message = result.unavailableFolders > 0
                    ? "\(result.indexedFiles) videos checked · \(result.unavailableFolders) offline"
                    : "\(result.indexedFiles) videos checked"
                summary = message
                phase = result.unavailableFolders > 0 ? .failed(message) : .completed(message)
            } catch {
                summary = error.localizedDescription
                phase = .failed(error.localizedDescription)
            }
            scopedFeedback = id.map { .init(id: request, folderID: $0, phase: phase) }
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

    /// Item actions update the shared Library and open Settings without a
    /// filesystem rescan. Publish only after the underlying edit commits.
    func publishLibraryItemChange() {
        revision += 1
    }

    @discardableResult
    func restoreItemVisibility(_ id: LibraryFolderStore.VisibilityEntry.ID) async throws -> Bool {
        let changed = try await store.restoreLibraryVisibility(id)
        if changed { publishLibraryItemChange() }
        return changed
    }

    @discardableResult
    func resetItemClassification(_ id: String) async throws -> Int {
        let changed = try await store.resetOtherClassification(id)
        if changed > 0 { publishLibraryItemChange() }
        return changed
    }

    /// The caller must obtain explicit consent before enabling. Disabling
    /// cancels every stored rule/pending action inside the same store write.
    func setAutoDeleteMasterEnabled(_ enabled: Bool) async throws {
        try await store.setAutoDeleteMasterEnabled(enabled)
        publishLibraryItemChange()
    }

    /// Update both defaults atomically; the store preserves eligible
    /// existing deadlines and re-evaluates watched eligibility.
    func setAutoDeleteDefaults(delayHours: Int, retainedEpisodes: Int) async throws {
        try await store.setAutoDeleteDefaults(delayHours: delayHours, retainedEpisodes: retainedEpisodes)
        publishLibraryItemChange()
    }

    /// Cancel a movie's rule and pending deletion together, cancel one
    /// series episode, or disable the whole selected rule. The store owns
    /// scope/identity validation; this action never moves or deletes files.
    func cancelAutoDelete(_ id: String) async throws {
        try await store.cancelAutoDelete(id)
        publishLibraryItemChange()
    }

    /// Re-read folder availability immediately; a full scan may be queued or
    /// take time to settle the indexed media state on a disconnected volume.
    func volumeChanged() {
        revision += 1
        scan()
    }

    func refreshAutoDeleteEligibility() async {
        do {
            if try await store.recomputeAutoDelete() { publishLibraryItemChange() }
        } catch { NSLog("vidp: Auto-delete watched reconciliation deferred (\(type(of: error)))") }
    }

    /// Refresh shelves after the final checkpoint, without rescanning any folders.
    func reloadAfterPlayback(using session: LibraryPlaybackSession) {
        session.flush { [weak self] in
            DispatchQueue.main.async {
                guard let self else { return }
                self.playbackRevision += 1
                Task { @MainActor in await self.refreshAutoDeleteEligibility() }
            }
        }
    }

    func togglePause() {
        guard let control else { return }
        isPaused.toggle()
        control.setPaused(isPaused)
    }
}

/// Shared settings data for hidden preflight and live view. Refreshes are
/// generation-checked so a superseded query cannot resize the current panel.
@MainActor
private final class LibrarySettingsData: ObservableObject {
    private let scanner: LibraryScanActions
    private let suggestionProvider: (() -> [URL])?
    @Published private(set) var folders: [LibraryFolderStore.Folder] = []
    @Published private(set) var visibilityEntries: [LibraryFolderStore.VisibilityEntry] = []
    @Published private(set) var classificationOverrides: [LibraryFolderStore.ClassificationOverride] = []
    @Published private(set) var autoDeleteConfiguration: LibraryAutoDeleteConfiguration?
    @Published private(set) var autoDeleteEntries: [LibraryAutoDeleteEntry] = []
    @Published private(set) var autoDeleteLoadFailed = false
    @Published private(set) var visibilityLoaded = false
    @Published private(set) var visibilityLoadFailed = false
    @Published private(set) var suggestions: [URL] = []
    @Published private(set) var counts: [Int64: Int] = [:]
    @Published private(set) var counting: Set<Int64> = []
    @Published private(set) var generation = UUID()
    @Published private(set) var initialLoaded = false
    @Published private(set) var isRefreshing = false
    @Published var errorMessage: String?
    private var countTask: Task<Void, Never>?

    init(scanner: LibraryScanActions, suggestionProvider: (() -> [URL])?) {
        self.scanner = scanner
        self.suggestionProvider = suggestionProvider
    }

    func refreshSuggestions() {
        suggestions = suggestionProvider?() ?? Self.suggestedPlaces()
    }

    @discardableResult
    func refresh() async -> Bool {
        let token = UUID()
        generation = token
        isRefreshing = true
        countTask?.cancel()
        let store = scanner.store
        do {
            let latest = try await store.folders()
            guard generation == token else { return false }
            folders = latest
            let available = latest.filter(\.isAvailable)
            counts.removeAll()
            counting = Set(available.map(\.id))
            countTask = Task {
                for folder in available {
                    guard !Task.isCancelled, token == generation else { return }
                    let count = try? await store.videoCount(for: folder.id)
                    guard !Task.isCancelled, token == generation else { return }
                    counting.remove(folder.id)
                    counts[folder.id] = count
                }
            }
        } catch {
            guard generation == token else { return false }
            counts.removeAll()
            counting.removeAll()
            errorMessage = error.localizedDescription
        }
        do {
            let latestVisibility = try await store.libraryVisibilityEntries()
            let latestOverrides = try await store.classificationOverrides()
            guard generation == token else { return false }
            visibilityEntries = latestVisibility
            classificationOverrides = latestOverrides
            visibilityLoaded = true
            visibilityLoadFailed = false
        } catch {
            guard generation == token else { return false }
            visibilityLoaded = true
            visibilityLoadFailed = true
            errorMessage = error.localizedDescription
        }
        do {
            let configuration = try await store.autoDeleteConfiguration()
            let latestAutoDelete = try await store.autoDeleteEntries()
            guard generation == token else { return false }
            autoDeleteConfiguration = configuration
            autoDeleteEntries = latestAutoDelete
            autoDeleteLoadFailed = false
        } catch {
            guard generation == token else { return false }
            autoDeleteLoadFailed = true
            errorMessage = error.localizedDescription
        }

        initialLoaded = true
        isRefreshing = false
        return true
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

private struct LibrarySettingsView: View {
    @ObservedObject var scanner: LibraryScanActions
    @ObservedObject var data: LibrarySettingsData
    @ObservedObject var edits: LibrarySettingsEdits
    var fitCurrentContent: ((UUID) -> Void)? = nil
    var measurementOnly = false
    private var store: LibraryFolderStore { scanner.store }
    private var folders: [LibraryFolderStore.Folder] { data.folders }
    private var visibilityEntries: [LibraryFolderStore.VisibilityEntry] { data.visibilityEntries }
    private var classificationOverrides: [LibraryFolderStore.ClassificationOverride] { data.classificationOverrides }
    private var visibilityLoaded: Bool { data.visibilityLoaded }
    private var visibilityLoadFailed: Bool { data.visibilityLoadFailed }
    private var suggestions: [URL] { data.suggestions }
    private var counts: [Int64: Int] { data.counts }
    private var counting: Set<Int64> { data.counting }
    @State private var pendingRemoval: LibraryFolderStore.Folder?
    @State private var dropTarget = false
    @AppStorage(LibraryStartLocation.defaultsKey) private var startLocation = LibraryStartLocation.library
    private var busy: Bool { edits.isBusy || scanner.isAutoDeleteExecuting }

    private struct FitRequest: Equatable {
        let generation: UUID
        let ready: Bool
        let counts: [Int64: Int]
        let counting: Set<Int64>
        let suggestions: [URL]
        let scanning: Bool
        let paused: Bool
        let summary: String?
        let busy: Bool
    }

    var body: some View {
        if measurementOnly {
            settingsContent.frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            let request = FitRequest(generation: data.generation, ready: data.initialLoaded && !data.isRefreshing,
                                     counts: counts, counting: counting, suggestions: suggestions,
                                     scanning: scanner.isScanning, paused: scanner.isPaused, summary: scanner.summary, busy: busy)
            ScrollView {
                settingsContent
                    .fixedSize(horizontal: false, vertical: true)
            }
            .scrollBounceBehavior(.basedOnSize)
            .task {
                if !data.initialLoaded {
                    data.refreshSuggestions()
                    await data.refresh()
                }
            }
            .task(id: request) {
                guard request.ready else { return }
                try? await Task.sleep(for: .milliseconds(120))
                guard !Task.isCancelled, data.generation == request.generation, !data.isRefreshing else { return }
                fitCurrentContent?(request.generation)
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
                guard let window = note.object as? NSWindow,
                      window.contentViewController is NSHostingController<LibrarySettingsView>, !busy else { return }
                data.refreshSuggestions()
                Task { await data.refresh() }
            }
            .onChange(of: scanner.revision) { _, _ in
                guard !busy else { return }
                Task { await data.refresh() }
            }
            .alert("Library Folders", isPresented: Binding(get: { data.errorMessage != nil }, set: { if !$0 { data.errorMessage = nil } })) {
                Button("OK", role: .cancel) { data.errorMessage = nil }
            } message: { Text(data.errorMessage ?? "") }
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
    }

    private var settingsContent: some View {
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

            hiddenAndIgnoredSection

            GroupBox("Auto-delete after watching") {
                VStack(alignment: .leading, spacing: LibrarySettingsLayout.folderRowGap) {
                    LibraryAutoDeleteMasterControls(configuration: data.autoDeleteConfiguration,
                                                    isBusy: busy || data.isRefreshing,
                                                    loadFailed: data.autoDeleteLoadFailed,
                                                    requestMasterChange: requestAutoDeleteMasterChange,
                                                    saveDefaults: { delay, gap in
                        update { try await scanner.setAutoDeleteDefaults(delayHours: delay, retainedEpisodes: gap) }
                    })

                    if !data.autoDeleteEntries.isEmpty {
                        Divider()
                        LibraryAutoDeleteSettingsSection(entries: data.autoDeleteEntries,
                                                         isBusy: busy,
                                                         loadFailed: data.autoDeleteLoadFailed) { id in
                            update { try await scanner.cancelAutoDelete(id) }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 4)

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
    }

    private var hiddenEntries: [LibraryFolderStore.VisibilityEntry] {
        visibilityEntries.filter { entry in
            if case .file = entry.id { return false }
            return true
        }
    }

    private var ignoredEntries: [LibraryFolderStore.VisibilityEntry] {
        visibilityEntries.filter { entry in
            if case .file = entry.id { return true }
            return false
        }
    }

    private var hiddenAndIgnoredSection: some View {
        GroupBox("Hidden & Ignored") {
            VStack(alignment: .leading, spacing: LibrarySettingsLayout.folderRowGap) {
                Text("Items removed from library or files excluded from rescans")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if !visibilityLoaded {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel("Loading hidden and ignored items")
                } else if visibilityLoadFailed {
                    Text("Could not load hidden and ignored items.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                } else if hiddenEntries.isEmpty && ignoredEntries.isEmpty && classificationOverrides.isEmpty {
                    Text("No hidden, ignored, or overridden items.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                } else {
                    if !hiddenEntries.isEmpty {
                        visibilityHeading("Hidden")
                        ForEach(hiddenEntries) { entry in visibilityRow(entry) }
                    }
                    if !ignoredEntries.isEmpty {
                        if !hiddenEntries.isEmpty { Divider() }
                        visibilityHeading("Ignored")
                        ForEach(ignoredEntries) { entry in visibilityRow(entry) }
                    }
                    if !classificationOverrides.isEmpty {
                        if !hiddenEntries.isEmpty || !ignoredEntries.isEmpty { Divider() }
                        visibilityHeading("Other Videos")
                        ForEach(classificationOverrides) { entry in
                            restorationRow(title: entry.title,
                                           subtitle: "\(entry.fileCount) \(entry.fileCount == 1 ? "file" : "files")",
                                           actionTitle: "Reset") {
                                update { _ = try await scanner.resetItemClassification(entry.id) }
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 4)
    }

    private func visibilityHeading(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 13, weight: .semibold))
            .accessibilityAddTraits(.isHeader)
    }

    private func visibilityRow(_ entry: LibraryFolderStore.VisibilityEntry) -> some View {
        restorationRow(title: visibilityTitle(entry), subtitle: visibilitySubtitle(entry),
                       actionTitle: "Restore") {
            update { _ = try await scanner.restoreItemVisibility(entry.id) }
        }
    }

    private func visibilityTitle(_ entry: LibraryFolderStore.VisibilityEntry) -> String {
        if case .file = entry.id { return entry.filename ?? entry.title }
        return entry.title
    }

    private func visibilitySubtitle(_ entry: LibraryFolderStore.VisibilityEntry) -> String? {
        let availability: String?
        switch entry.availability {
        case .online: availability = nil
        case .offline: availability = "Folder unavailable"
        case .missing: availability = "File missing"
        case .unregistered: availability = "Folder not in Library"
        }
        let type: String?
        if case .file = entry.id { type = nil } else { type = entry.type }
        let parts = [type, entry.folderName, availability].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func restorationRow(title: String, subtitle: String?, actionTitle: String,
                                action: @escaping () -> Void) -> some View {
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(title)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(subtitle)
                }
            }
            Spacer(minLength: 8)
            Button(actionTitle, action: action)
                .disabled(busy)
                .accessibilityLabel("\(actionTitle) \(title)")
        }
        .padding(.horizontal, LibrarySettingsLayout.folderRowHorizontalInset)
        .padding(.vertical, LibrarySettingsLayout.folderRowVerticalInset)
        .frame(minHeight: LibrarySettingsLayout.folderRowMinimumHeight)
    }

    private func status(for folder: LibraryFolderStore.Folder) -> String? {
        guard folder.isAvailable else { return "Offline" }
        if let count = counts[folder.id] {
            return "\(count) \(count == 1 ? "video" : "videos")"
        }
        if counting.contains(folder.id) { return "Counting videos…" }
        return nil
    }

    @MainActor private func requestAutoDeleteMasterChange(_ enabled: Bool) {
        guard !busy, !data.isRefreshing, !data.autoDeleteLoadFailed,
              let current = data.autoDeleteConfiguration, current.enabled != enabled else { return }

        // OFF is the protective stop: do not delay cancellation by asking for
        // another destructive-action confirmation. The inline Settings copy
        // explicitly explains the cancellation of all rules and pending work.
        if !enabled {
            update { try await scanner.setAutoDeleteMasterEnabled(false) }
            return
        }

        guard let window = NSApp.keyWindow,
              window.contentViewController is NSHostingController<LibrarySettingsView>,
              window.attachedSheet == nil else { return }
        let alert = LibraryAutoDeleteMasterConsent.enableAlert()
        alert.beginSheetModal(for: window) { response in
            guard LibraryAutoDeleteMasterConsent.isExplicitEnable(response) else { return }
            update { try await scanner.setAutoDeleteMasterEnabled(true) }
        }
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
                data.errorMessage = errors.joined(separator: "\n")
            }
        }
    }

    @MainActor private func update(_ operation: @escaping @MainActor () async throws -> Void) {
        edits.enqueue {
            do { try await operation() }
            catch { data.errorMessage = error.localizedDescription }
            await data.refresh()
        }
    }

}


/// Native consent for the single master OFF -> ON transition. A Cancel,
/// Escape/close, or default Return is never accepted as authorization.
@MainActor
enum LibraryAutoDeleteMasterConsent {
    static func enableAlert() -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Enable automatic permanent deletion?"
        alert.informativeText = "This allows you to opt in to auto-delete for individual movies or TV shows. Opted-in files qualify when marked watched, automatically or manually, subject to the configured delay and series buffer. Vidp permanently deletes the file and its watch history. Files are not moved to Trash and there is no Undo. Enabling this setting alone does not create any deletion rules."
        let cancel = alert.addButton(withTitle: "Cancel")
        cancel.keyEquivalent = "\r"
        let enable = alert.addButton(withTitle: "Enable")
        enable.keyEquivalent = ""
        enable.hasDestructiveAction = true
        return alert
    }

    static func isExplicitEnable(_ response: NSApplication.ModalResponse) -> Bool {
        response == .alertSecondButtonReturn
    }
}

struct LibraryAutoDeleteMasterControls: View {
    let configuration: LibraryAutoDeleteConfiguration?
    let isBusy: Bool
    let loadFailed: Bool
    let requestMasterChange: (Bool) -> Void
    let saveDefaults: (Int, Int) -> Void

    static let delayChoices = [1, 6, 12, 24, 48, 72, 168]
    static let retainedChoices = Array(1...5)

    @State private var delayHours = 24
    @State private var retainedEpisodes = 1

    private var enabled: Bool { configuration?.enabled == true }
    private var controlsDisabled: Bool { isBusy || loadFailed || configuration == nil }
    private var defaultsDisabled: Bool { controlsDisabled || !enabled }
    private var changedDefaults: Bool {
        guard let configuration else { return false }
        return configuration.delayHours != delayHours || configuration.retainedEpisodes != retainedEpisodes
    }

    static func canApplyDefaults(delayHours: Int, retainedEpisodes: Int) -> Bool {
        delayChoices.contains(delayHours) && retainedChoices.contains(retainedEpisodes)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: LibrarySettingsLayout.folderRowGap) {
            Toggle("Enable Auto-delete after watching", isOn: Binding(
                get: { enabled },
                set: { value in
                    guard !controlsDisabled, enabled != value else { return }
                    requestMasterChange(value)
                }
            ))
            .toggleStyle(.switch)
            .controlSize(.small)
            .disabled(controlsDisabled)
            .accessibilityLabel("Enable Auto-delete after watching")

            Text("Permanently deletes opted-in watched files. No Trash or Undo. Turning off cancels all rules and pending deletions.")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if loadFailed {
                Text("Could not refresh auto-delete settings.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }

            // The default-off state stays compact. Timing controls become
            // relevant only after the explicit master consent; no disabled
            // configuration rows inflate the ordinary Library Settings panel.
            if enabled {
                Picker("Deletion delay", selection: $delayHours) {
                    if !Self.delayChoices.contains(delayHours) {
                        Text("\(delayHours) hours (current)").tag(delayHours).disabled(true)
                    }
                    ForEach(Self.delayChoices, id: \.self) { hours in
                        Text("\(hours) \(hours == 1 ? "hour" : "hours")").tag(hours)
                    }
                }
                .pickerStyle(.menu)
                .disabled(defaultsDisabled)

                Picker("Retain completed episodes", selection: $retainedEpisodes) {
                    if !Self.retainedChoices.contains(retainedEpisodes) {
                        Text("\(retainedEpisodes) (current)").tag(retainedEpisodes).disabled(true)
                    }
                    ForEach(Self.retainedChoices, id: \.self) { episodes in
                        Text("\(episodes)").tag(episodes)
                    }
                }
                .pickerStyle(.menu)
                .disabled(defaultsDisabled)

                Text("Defaults apply to future eligibility. Existing eligible pending due dates do not move earlier.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack {
                    Spacer(minLength: 0)
                    Button("Apply defaults") {
                        guard !defaultsDisabled, changedDefaults,
                              Self.canApplyDefaults(delayHours: delayHours, retainedEpisodes: retainedEpisodes) else { return }
                        saveDefaults(delayHours, retainedEpisodes)
                    }
                    .disabled(defaultsDisabled || !changedDefaults
                              || !Self.canApplyDefaults(delayHours: delayHours, retainedEpisodes: retainedEpisodes))
                }
            }
        }
        .onAppear(perform: syncDrafts)
        .onChange(of: configuration?.delayHours) { _, _ in syncDrafts() }
        .onChange(of: configuration?.retainedEpisodes) { _, _ in syncDrafts() }
        .onChange(of: configuration?.enabled) { _, _ in syncDrafts() }
    }

    private func syncDrafts() {
        guard let configuration else { return }
        delayHours = configuration.delayHours
        retainedEpisodes = configuration.retainedEpisodes
    }
}

/// Management only: the user can disable a rule or cancel one pending deletion.
/// Rows are real persisted entries, and due/held reasons come from the store.
struct LibraryAutoDeleteSettingsSection: View {
    let entries: [LibraryAutoDeleteEntry]
    let isBusy: Bool
    let loadFailed: Bool
    let cancel: (String) -> Void

    struct RuleGroup: Identifiable {
        let id: String
        let rule: LibraryAutoDeleteEntry?
        let pending: [LibraryAutoDeleteEntry]

        var showsRuleAction: Bool {
            guard let rule else { return false }
            return rule.isSeries || pending.isEmpty
        }

        var actionEntries: [LibraryAutoDeleteEntry] {
            (showsRuleAction ? rule.map { [$0] } ?? [] : []) + pending
        }

        func pendingTitle(for entry: LibraryAutoDeleteEntry) -> String? {
            // A movie title appears once, on its rule. A series shows the
            // actual episode number under its rule; orphaned entries retain
            // their full title so they can still be individually canceled.
            rule == nil ? entry.title : entry.episodeLabel
        }
    }

    static func groupedEntries(_ entries: [LibraryAutoDeleteEntry]) -> [RuleGroup] {
        let byRule = Dictionary(grouping: entries, by: \.ruleID)
        var seen = Set<String>()
        return entries.compactMap { entry in
            guard seen.insert(entry.ruleID).inserted, let members = byRule[entry.ruleID] else { return nil }
            return RuleGroup(id: entry.ruleID, rule: members.first(where: \.isRule),
                             pending: members.filter { !$0.isRule })
        }
    }

    static func actionTitle(for entry: LibraryAutoDeleteEntry) -> String {
        entry.isRule ? "Disable rule" : "Cancel pending"
    }

    static func actionAccessibilityLabel(for entry: LibraryAutoDeleteEntry) -> String {
        if !entry.isRule && !entry.isSeries {
            return "Cancel pending and disable auto-delete for \(entry.title)"
        }
        return "\(actionTitle(for: entry)) for \(entry.title)"
    }

    @MainActor
    func cancelEntry(_ entry: LibraryAutoDeleteEntry) {
        guard !isBusy, !loadFailed, Self.groupedEntries(entries).flatMap(\.actionEntries).contains(where: { $0.id == entry.id }) else { return }
        cancel(entry.id)
    }

    var body: some View {
        if !entries.isEmpty {
            VStack(alignment: .leading, spacing: LibrarySettingsLayout.folderRowGap) {
                Text("Rules and pending deletions")
                    .font(.system(size: 13, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Text("Pending deletions show their due time or hold status. Canceling a movie also disables its rule. Canceling an individual episode leaves the series rule enabled; Disable rule cancels all its pending episodes.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if loadFailed {
                    Text("Could not refresh auto-delete entries.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }

                ForEach(Self.groupedEntries(entries)) { group in
                    VStack(alignment: .leading, spacing: 6) {
                        if let rule = group.rule {
                            entryRow(rule, title: rule.title, showAction: group.showsRuleAction)
                        }
                        ForEach(group.pending) { pending in
                            entryRow(pending, title: group.pendingTitle(for: pending))
                                .padding(.leading, group.rule != nil && pending.episodeLabel != nil ? 12 : 0)
                        }
                    }
                    .padding(.horizontal, LibrarySettingsLayout.folderRowHorizontalInset)
                    .padding(.vertical, LibrarySettingsLayout.folderRowVerticalInset)
                    .frame(minHeight: LibrarySettingsLayout.folderRowMinimumHeight)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func entryRow(_ entry: LibraryAutoDeleteEntry, title: String?, showAction: Bool = true) -> some View {
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                if let title {
                    Text(title)
                        .font(.system(size: entry.isRule ? 13 : 12, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(entry.title)
                }
                if !entry.detail.isEmpty {
                    Text(entry.detail)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .help(entry.detail)
                }
            }
            Spacer(minLength: 8)
            if showAction {
                Button(Self.actionTitle(for: entry)) { cancelEntry(entry) }
                    .disabled(isBusy || loadFailed)
                    .accessibilityLabel(Self.actionAccessibilityLabel(for: entry))
            }
        }
    }
}
