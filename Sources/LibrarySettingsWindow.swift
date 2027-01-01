// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import Combine
import SwiftUI
import VidpLibrary

/// The embedded Settings form shares the Library's pane geometry, never
/// resizes the main window, and remains readable in the compact split view.
enum LibraryEmbeddedSettingsLayout {
    static let horizontalInset: CGFloat = 40
    static let compactInset: CGFloat = 24
    static let verticalInset = LibrarySpacing.verticalInset
    static let headerTopInset = LibraryV2BrowsePresentation.topInset
    static let firstSectionGap = LibraryV2BrowsePresentation.headerGap(for: .settings)
    static let headerHeight = headerTopInset + LibrarySpacing.compactControlHeight + firstSectionGap
    static let sectionGap: CGFloat = 24
    static let headingGap: CGFloat = 10
    static let rowHorizontalInset: CGFloat = 16
    static let rowVerticalInset: CGFloat = 12
    static let radius: CGFloat = 12
    static let folderRowGap = headingGap
    static let metadataGap: CGFloat = 3
    static let controlGap: CGFloat = 8
    static let episodeRowGap = controlGap
    static let folderRowHorizontalInset = rowHorizontalInset
    static let folderRowVerticalInset = rowVerticalInset
    static let folderRowMinimumHeight: CGFloat = 48
    static let folderActionSize: CGFloat = 28
    static let suggestionRowGap = controlGap
}

typealias LibrarySettingsLayout = LibraryEmbeddedSettingsLayout

/// Settings content roles are separate from tab/section headings.
/// Native button, switch and menu chrome remains system-controlled.
enum LibrarySettingsTextRole: CaseIterable {
    case subheader, itemTitle, settingLabel, subtitle, information, status

    var size: CGFloat {
        switch self {
        case .subheader, .itemTitle, .settingLabel: 13
        case .subtitle, .information, .status: 12
        }
    }
    var weight: Font.Weight {
        switch self {
        case .subheader: .semibold
        case .itemTitle: .medium
        default: .regular
        }
    }
    var muted: Bool {
        switch self {
        case .subtitle, .information, .status: true
        default: false
        }
    }
}

extension View {
    func librarySettingsText(_ role: LibrarySettingsTextRole) -> some View {
        font(.system(size: role.size, weight: role.weight))
            .foregroundStyle(role.muted ? Color.secondary : Color.primary)
    }
}

/// Preserve native control chrome and its full intrinsic label. Metadata may
/// wrap/truncate as before, but actionable labels never compete with titles.
extension View {
    func librarySettingsIntrinsicControl() -> some View {
        fixedSize(horizontal: true, vertical: false).layoutPriority(1)
    }
}

/// Same semantic 1pt hairline as the Folder section.
struct LibrarySettingsDivider: View {
    @Environment(\.colorScheme) private var colorScheme
    var body: some View {
        Rectangle().fill(LibraryV2Theme.hairline(colorScheme))
            .frame(height: 1).accessibilityHidden(true)
    }
}

struct LibrarySettingsSeparatedRows<Item: Identifiable, Row: View>: View {
    let items: [Item]
    var subsection = false
    @ViewBuilder let row: (Item) -> Row

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                if index > 0 || subsection {
                    LibrarySettingsDivider()
                        .padding(.horizontal, subsection ? LibrarySettingsLayout.rowHorizontalInset : 0)
                }
                row(item)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Match the Library Sort control's native pull-down placement. A direct
/// menu-style Picker aligns the selected row over the trigger; embedding an
/// inline Picker in Menu retains selection/checkmarks without that overlap.
struct LibrarySettingsSelectionMenu<Selection: Hashable, Choices: View>: View {
    let title: String
    let valueTitle: String
    @Binding var selection: Selection
    @ViewBuilder let choices: () -> Choices

    var body: some View {
        Menu {
            Picker(title, selection: $selection, content: choices)
                .pickerStyle(.inline)
                .labelsHidden()
        } label: {
            Text(valueTitle)
                .frame(height: LibrarySpacing.compactControlLabelHeight)
        }
        .frame(height: LibrarySpacing.compactControlHeight)
        .librarySettingsIntrinsicControl()
        .libraryActionCursor()
        .accessibilityLabel(title)
        .accessibilityValue(valueTitle)
    }
}

/// AppDelegate owns actual app metadata, command routing, and update
/// availability. Settings displays only the supplied facts and invokes the
/// existing native actions; an isolated preview has no live capabilities.
@MainActor
final class LibrarySettingsAppActions: ObservableObject {
    @Published var canCheckForUpdates: Bool
    @Published var canManageAppBundle: Bool
    @Published var version: String?
    @Published var build: String?
    @Published var copyright: String?
    let makeDefaultPlayer: () -> Void
    let checkForUpdates: () -> Void
    let showSupport: () -> Void
    let showLicences: () -> Void
    let showSourceCode: () -> Void
    let removeApp: () -> Void

    init(canCheckForUpdates: Bool = false, canManageAppBundle: Bool = false,
         version: String? = nil, build: String? = nil, copyright: String? = nil,
         makeDefaultPlayer: @escaping () -> Void = {}, checkForUpdates: @escaping () -> Void = {},
         showSupport: @escaping () -> Void = {}, showLicences: @escaping () -> Void = {},
         showSourceCode: @escaping () -> Void = {}, removeApp: @escaping () -> Void = {}) {
        self.canCheckForUpdates = canCheckForUpdates
        self.canManageAppBundle = canManageAppBundle
        self.version = version
        self.build = build
        self.copyright = copyright
        self.makeDefaultPlayer = makeDefaultPlayer
        self.checkForUpdates = checkForUpdates
        self.showSupport = showSupport
        self.showLicences = showLicences
        self.showSourceCode = showSourceCode
        self.removeApp = removeApp
    }

    static var unavailable: LibrarySettingsAppActions { .init() }

    static func versionLine(version: String?, build: String?) -> String? {
        let version = version?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let build = build?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !version.isEmpty && !build.isEmpty { return "Version \(version) (Build \(build))" }
        if !version.isEmpty { return "Version \(version)" }
        if !build.isEmpty { return "Build \(build)" }
        return nil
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

/// Coalesce a burst of durable playback checkpoints into one in-flight
/// reconciliation and, if a new checkpoint arrives during it, a trailing pass.
/// All callers await the shared drain so idle disk work cannot outrun a refresh.
@MainActor
final class LibraryAutoDeleteReconciliation {
    private let operation: @MainActor () async -> Void
    private var dirty = false
    private var inFlight: Task<Void, Never>?

    init(operation: @escaping @MainActor () async -> Void) {
        self.operation = operation
    }

    func request() async {
        dirty = true
        if let inFlight {
            await inFlight.value
            return
        }
        let task = Task { @MainActor in
            while dirty {
                dirty = false
                await operation()
            }
            inFlight = nil
        }
        inFlight = task
        await task.value
    }
}

@MainActor
final class LibraryScanActions: ObservableObject {
    let store: LibraryFolderStore
    let settingsEdits: LibrarySettingsEdits
    init(store: LibraryFolderStore = LibraryFolderStore()) {
        self.store = store
        settingsEdits = LibrarySettingsEdits()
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
                let message = LibraryV2BrowsePresentation.scanSummary(result)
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
            } else {
                // Reconciliation deliberately defers while the store scans.
                // Retry after the entire queued scan sequence so a watched
                // checkpoint committed during scanning is never lost.
                await refreshAutoDeleteEligibility()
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

    private var checkpointNeedsPublish = false
    private lazy var autoDeleteReconciliation = LibraryAutoDeleteReconciliation { [weak self] in
        guard let self else { return }
        // The checkpoint may already have withdrawn durable requests, even
        // if the physical reconciliation is deferred or returns no change.
        // Coalesce both invalidation notifications and physical refreshes.
        var changed = self.checkpointNeedsPublish
        self.checkpointNeedsPublish = false
        defer { if changed { self.publishLibraryItemChange() } }
        do {
            if try await self.store.recomputeAutoDelete() { changed = true }
        } catch { NSLog("vidp: Auto-delete watched reconciliation deferred (\(type(of: error)))") }
    }

    func refreshAutoDeleteEligibility(afterCheckpoint: Bool = false) async {
        if afterCheckpoint { checkpointNeedsPublish = true }
        await autoDeleteReconciliation.request()
    }

    /// Idle timer entry point: only changed eligibility, due work or bounded
    /// retries need physical checks. Explicit event refreshes remain coalesced.
    func pollAutoDelete(now: Date = Date()) async throws -> Bool {
        let result = try await store.pollAutoDelete(now: now)
        if result.changed { publishLibraryItemChange() }
        return result.hasDue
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

/// Shared settings data for the embedded pane. Refreshes are generation-checked
/// so a superseded query cannot replace the current rows.
@MainActor
final class LibrarySettingsData: ObservableObject {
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
    @Published private(set) var inventories: [Int64: LibraryFolderStore.VideoInventory] = [:]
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
            inventories.removeAll()
            counting = Set(available.map(\.id))
            countTask = Task {
                let indexed = try? await store.folderVideoInventories()
                guard !Task.isCancelled, token == generation else { return }
                counting.removeAll()
                if let indexed {
                    inventories = Dictionary(uniqueKeysWithValues: available.map {
                        ($0.id, indexed[$0.id] ?? .init(sizes: []))
                    })
                }
            }
        } catch {
            guard generation == token else { return false }
            inventories.removeAll()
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

/// A weak native-window anchor belongs to the actual hosting pane. Sheet
/// confirmations can therefore never attach to another utility/player window.
@MainActor
private final class LibrarySettingsHostReference: ObservableObject {
    weak var window: NSWindow?
}

private struct LibrarySettingsHostProbe: NSViewRepresentable {
    let reference: LibrarySettingsHostReference

    final class Probe: NSView {
        weak var reference: LibrarySettingsHostReference?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            reference?.window = window
        }
    }

    func makeNSView(context: Context) -> Probe {
        let view = Probe()
        view.reference = reference
        return view
    }

    func updateNSView(_ view: Probe, context: Context) {
        view.reference = reference
        reference.window = view.window
    }
}

struct LibraryEmbeddedSettingsPane: View {
    @ObservedObject var scanner: LibraryScanActions
    @ObservedObject private var appActions: LibrarySettingsAppActions
    @StateObject private var data: LibrarySettingsData
    @ObservedObject private var edits: LibrarySettingsEdits
    @StateObject private var hostReference = LibrarySettingsHostReference()
    @Environment(\.colorScheme) private var colorScheme
    let contentInset: CGFloat
    let compact: Bool

    @MainActor
    init(scanner: LibraryScanActions, appActions: LibrarySettingsAppActions? = nil,
         contentInset: CGFloat = LibraryEmbeddedSettingsLayout.horizontalInset, compact: Bool = false,
         suggestedPlaces: (() -> [URL])? = nil,
         data: LibrarySettingsData? = nil) {
        self.scanner = scanner
        self.appActions = appActions ?? .unavailable
        self.contentInset = contentInset
        self.compact = compact
        _data = StateObject(wrappedValue: data ?? LibrarySettingsData(scanner: scanner, suggestionProvider: suggestedPlaces))
        _edits = ObservedObject(wrappedValue: scanner.settingsEdits)
    }

    private var store: LibraryFolderStore { scanner.store }
    private var folders: [LibraryFolderStore.Folder] { data.folders }
    private var visibilityEntries: [LibraryFolderStore.VisibilityEntry] { data.visibilityEntries }
    private var classificationOverrides: [LibraryFolderStore.ClassificationOverride] { data.classificationOverrides }
    private var visibilityLoaded: Bool { data.visibilityLoaded }
    private var visibilityLoadFailed: Bool { data.visibilityLoadFailed }
    private var inventories: [Int64: LibraryFolderStore.VideoInventory] { data.inventories }
    private var counting: Set<Int64> { data.counting }
    @State private var pendingRemoval: LibraryFolderStore.Folder?
    @State private var dropTarget = false
    @AppStorage(LibraryStartLocation.defaultsKey) private var startLocation = LibraryStartLocation.library
    @AppStorage(PlaybackOpeningPresentation.defaultsKey) private var openVideosInFullscreen = false
    @AppStorage(LibraryPlaybackRequest.folderPlaylistDefaultsKey) private var automaticFolderPlaylists = false
    private var busy: Bool { edits.isBusy || scanner.isAutoDeleteExecuting }

    var body: some View {
        ScrollView(.vertical) {
            settingsContent
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("library-settings-form")
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, contentInset)
                .padding(.bottom, LibraryEmbeddedSettingsLayout.verticalInset)
        }
        .scrollBounceBehavior(.basedOnSize)
        .background { LibraryV2Theme.canvas(colorScheme) }
        .background { LibrarySettingsHostProbe(reference: hostReference).frame(width: 0, height: 0) }
        .task {
            data.refreshSuggestions()
            // A caller may supply an already-loaded isolated fixture. Live
            // navigation always reloads if its model has not loaded yet.
            if !data.initialLoaded { await data.refresh() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
            guard let window = note.object as? NSWindow, hostReference.window === window, !busy else { return }
            data.refreshSuggestions()
            Task { await data.refresh() }
        }
        .onChange(of: scanner.revision) { _, _ in
            guard !busy else { return }
            Task { await data.refresh() }
        }
        .alert("Library Settings", isPresented: Binding(get: { data.errorMessage != nil }, set: { if !$0 { data.errorMessage = nil } })) {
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

    private var settingsContent: some View {
        VStack(alignment: .leading, spacing: LibraryEmbeddedSettingsLayout.sectionGap) {
            generalSection
            foldersSection
            if !eligibleSuggestions.isEmpty { suggestedSection }
            autoDeleteSection
            hiddenAndIgnoredSection
            separator
            appAndSupportSection
            separator
            HStack(spacing: LibrarySettingsLayout.controlGap) {
                Text("Remove Vidp").librarySettingsText(.settingLabel)
                Spacer()
                Button("Remove Vidp…", action: appActions.removeApp)
                    .librarySettingsIntrinsicControl()
                    .disabled(!appActions.canManageAppBundle || busy)
            }
        }
    }

    private func section<Rows: View>(_ title: String, @ViewBuilder rows: () -> Rows) -> some View {
        VStack(alignment: .leading, spacing: LibraryEmbeddedSettingsLayout.headingGap) {
            Text(title)
                .font(LibraryHeadingTypography.sectionFont)
                .tracking(LibraryHeadingTypography.sectionTracking)
                .foregroundStyle(LibraryHeadingTypography.color)
                .accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 0, content: rows)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(LibraryV2Theme.surface(colorScheme), in: RoundedRectangle(cornerRadius: LibraryEmbeddedSettingsLayout.radius))
                .overlay {
                    RoundedRectangle(cornerRadius: LibraryEmbeddedSettingsLayout.radius)
                        .strokeBorder(LibraryV2Theme.hairline(colorScheme), lineWidth: 1)
                        .allowsHitTesting(false)
                }
        }
    }

    private var separator: some View { LibrarySettingsDivider() }

    private func paddedRow<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .padding(.horizontal, LibraryEmbeddedSettingsLayout.rowHorizontalInset)
            .padding(.vertical, LibraryEmbeddedSettingsLayout.rowVerticalInset)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var generalSection: some View {
        section("General") {
            paddedRow {
                HStack(spacing: LibrarySettingsLayout.controlGap) {
                    Text("Start in").librarySettingsText(.settingLabel)
                    Spacer(minLength: 8)
                    LibrarySettingsSelectionMenu(title: "Start in",
                        valueTitle: startLocation == .library ? "Library Home" : "Player",
                        selection: $startLocation) {
                        Text("Library Home").tag(LibraryStartLocation.library)
                        Text("Player").tag(LibraryStartLocation.player)
                    }
                }
            }
            separator
            paddedRow {
                Toggle(isOn: $openVideosInFullscreen) {
                    Text("Open videos in fullscreen").librarySettingsText(.settingLabel)
                }
                .toggleStyle(.switch)
                .controlSize(.mini)
                .libraryActionCursor()
                .disabled(busy)
                .help("Open newly selected videos in fullscreen. Playlist changes retain the current view.")
            }
            separator
            paddedRow {
                Toggle(isOn: $automaticFolderPlaylists) {
                    Text("Automatic folder playlists").librarySettingsText(.settingLabel)
                }
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .libraryActionCursor()
                    .disabled(busy)
                    .help("Play neighboring files when opening a movie or other video from the Library. TV series always follow episode order.")
            }
            separator
            paddedRow {
                HStack(spacing: LibrarySettingsLayout.controlGap) {
                    Text("Default video player").librarySettingsText(.settingLabel)
                    Spacer()
                    Button("Make Default Player", action: appActions.makeDefaultPlayer)
                        .librarySettingsIntrinsicControl()
                        .disabled(!appActions.canManageAppBundle || busy)
                }
            }
        }
    }

    private var foldersSection: some View {
        section("Folders") {
            paddedRow {
                Text("Vidp only looks in folders you add. Removing a folder doesn’t delete its files or playback history.").librarySettingsText(.information)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if folders.isEmpty {
                separator
                paddedRow { Text("No folders added").librarySettingsText(.status) }
            }
            ForEach(folders) { folder in
                separator
                paddedRow { folderRow(folder) }
            }
            separator
            paddedRow {
                HStack(spacing: LibrarySettingsLayout.controlGap) {
                    Button("Add Folder…") { chooseFolders() }
                        .librarySettingsIntrinsicControl().disabled(busy)
                    Text("or drop folders here").librarySettingsText(.information)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    if busy {
                        ProgressView().controlSize(.small)
                            .accessibilityLabel("Updating Library folders")
                    }
                }
            }
            if scanner.isScanning || (scanner.summary != nil && !folders.isEmpty) {
                separator
                paddedRow {
                    Text(scanner.isScanning ? (scanner.isPaused ? "Scan paused" : "Scanning Library…") : (scanner.summary ?? ""))
                        .librarySettingsText(.status)
                }
            }
        }
        .background(dropTarget ? Color.accentColor.opacity(0.13) : Color.clear)
        .clipShape(RoundedRectangle(cornerRadius: LibraryEmbeddedSettingsLayout.radius))
        .dropDestination(for: URL.self) { items, _ in
            let files = items.filter(\.isFileURL)
            guard !files.isEmpty, !busy else { return false }
            add(files)
            return true
        } isTargeted: { dropTarget = $0 }
    }

    private func folderRow(_ folder: LibraryFolderStore.Folder) -> some View {
        Group {
            if compact {
                VStack(alignment: .leading, spacing: LibraryEmbeddedSettingsLayout.headingGap) {
                    folderDetails(folder)
                    HStack(spacing: LibrarySettingsLayout.controlGap) { folderControls(folder); Spacer(minLength: 0) }
                }
            } else {
                HStack(alignment: .center, spacing: LibrarySettingsLayout.controlGap) {
                    folderDetails(folder)
                    Spacer(minLength: 8)
                    folderControls(folder)
                }
            }
        }
        .frame(maxWidth: .infinity, minHeight: LibrarySettingsLayout.folderRowMinimumHeight, alignment: .leading)
    }

    private func folderDetails(_ folder: LibraryFolderStore.Folder) -> some View {
        VStack(alignment: .leading, spacing: LibrarySettingsLayout.metadataGap) {
            Text(folder.name).librarySettingsText(.itemTitle)
                .lineLimit(1).help(folder.name)
            Text(folder.path).librarySettingsText(.subtitle)
                .lineLimit(1).truncationMode(.middle).help(folder.path)
            if let status = status(for: folder) {
                Text(status).librarySettingsText(.status)
            }
        }
    }

    private func folderControls(_ folder: LibraryFolderStore.Folder) -> some View {
        HStack(spacing: LibrarySettingsLayout.controlGap) {
            Text("Contains").librarySettingsText(.settingLabel)
            LibrarySettingsSelectionMenu(title: "Content type for \(folder.name)",
                valueTitle: folder.hint.title, selection: Binding(
                get: { folder.hint },
                set: { hint in update { try await store.setHint(hint, for: folder.id) } }
            )) {
                ForEach(LibraryFolderStore.Hint.allCases, id: \.self) { hint in
                    Text(hint.title).tag(hint)
                }
            }
            .disabled(busy)
            Button { scanner.scan(folder.id) } label: { Image(systemName: "arrow.clockwise") }
                .frame(width: LibrarySettingsLayout.folderActionSize, height: LibrarySettingsLayout.folderActionSize)
                .disabled(busy || scanner.isScanning || !folder.isAvailable)
                .accessibilityLabel("Rescan \(folder.name)").help("Rescan \(folder.name)")
            Button { pendingRemoval = folder } label: { Image(systemName: "minus.circle") }
                .frame(width: LibrarySettingsLayout.folderActionSize, height: LibrarySettingsLayout.folderActionSize)
                .disabled(busy)
                .accessibilityLabel("Remove \(folder.name)").help("Remove \(folder.name)")
        }
    }

    private var eligibleSuggestions: [URL] {
        let registered = Set(folders.map { URL(fileURLWithPath: $0.path).standardizedFileURL.resolvingSymlinksInPath().path })
        var seen = Set<String>()
        return data.suggestions.filter { url in
            let path = url.standardizedFileURL.resolvingSymlinksInPath().path
            var isDirectory: ObjCBool = false
            return !registered.contains(path) && seen.insert(path).inserted
                && FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
        }
    }

    private var suggestedSection: some View {
        section("Suggested Places") {
            let suggestions = eligibleSuggestions
            ForEach(suggestions, id: \.path) { url in
                if url.path != suggestions.first?.path { separator }
                paddedRow {
                    HStack(spacing: LibrarySettingsLayout.controlGap) {
                        Label(url.lastPathComponent, systemImage: "folder").librarySettingsText(.itemTitle)
                        Spacer()
                        Button("Add") { add([url]) }
                            .librarySettingsIntrinsicControl()
                            .disabled(busy)
                            .accessibilityLabel("Add \(url.lastPathComponent)")
                    }
                }
            }
            separator
            paddedRow { Text("Vidp counts videos after you choose a folder.").librarySettingsText(.information) }
        }
    }

    private var autoDeleteSection: some View {
        section("Auto-delete after watching") {
            paddedRow {
                LibraryAutoDeleteMasterControls(configuration: data.autoDeleteConfiguration,
                                                isBusy: busy || data.isRefreshing,
                                                loadFailed: data.autoDeleteLoadFailed,
                                                compact: compact,
                                                requestMasterChange: requestAutoDeleteMasterChange,
                                                saveDefaults: { delay, gap in
                    update { try await scanner.setAutoDeleteDefaults(delayHours: delay, retainedEpisodes: gap) }
                })
            }
            if !data.autoDeleteEntries.isEmpty {
                separator
                LibraryAutoDeleteSettingsSection(entries: data.autoDeleteEntries,
                                                 isBusy: busy, loadFailed: data.autoDeleteLoadFailed) { id in
                    update { try await scanner.cancelAutoDelete(id) }
                }
                .padding(.top, LibraryEmbeddedSettingsLayout.rowVerticalInset)
                .padding(.bottom, LibraryEmbeddedSettingsLayout.rowVerticalInset)
            }
        }
    }

    private var appAndSupportSection: some View {
        section("App & Support") {
            paddedRow {
                VStack(alignment: .leading, spacing: LibrarySettingsLayout.metadataGap) {
                    Text("About Vidp").librarySettingsText(.itemTitle)
                    if let versionLine = LibrarySettingsAppActions.versionLine(version: appActions.version, build: appActions.build) {
                        Text(versionLine).librarySettingsText(.subtitle)
                    }
                    if let copyright = appActions.copyright, !copyright.isEmpty { Text(copyright).librarySettingsText(.subtitle) }
                    Text("Licensed under GPL-3.0-or-later. Vidp comes with no warranty.").librarySettingsText(.information)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            separator
            paddedRow { commandRow("Licences", button: "Open", action: appActions.showLicences) }
            separator
            paddedRow { commandRow("Source Code", button: "Open", action: appActions.showSourceCode) }
            separator
            paddedRow { commandRow("Check for Updates", button: "Check for Updates", enabled: appActions.canCheckForUpdates, action: appActions.checkForUpdates) }
            separator
            paddedRow { commandRow("Buy Me a Coffee", button: "Buy Me a Coffee…", action: appActions.showSupport) }
        }
    }

    private func commandRow(_ title: String, button: String, enabled: Bool = true,
                            action: @escaping () -> Void) -> some View {
        HStack(alignment: .center, spacing: LibrarySettingsLayout.controlGap) {
            Text(title).librarySettingsText(.settingLabel)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            // Native button intrinsic sizes preserve the entire action label
            // rather than letting the form compress it to an ellipsis.
            Button(button, action: action)
                .librarySettingsIntrinsicControl()
                .disabled(!enabled || busy)
                .accessibilityLabel(title)
        }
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
        section("Hidden & Ignored") {
            VStack(alignment: .leading, spacing: LibrarySettingsLayout.folderRowGap) {
                paddedRow {
                    Text("Items removed from library or files excluded from rescans").librarySettingsText(.information)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if !visibilityLoaded {
                    paddedRow {
                        ProgressView().controlSize(.small)
                            .accessibilityLabel("Loading hidden and ignored items")
                    }
                } else if visibilityLoadFailed {
                    paddedRow { Text("Could not load hidden and ignored items.").librarySettingsText(.status) }
                } else if hiddenEntries.isEmpty && ignoredEntries.isEmpty && classificationOverrides.isEmpty {
                    paddedRow { Text("No hidden, ignored, or overridden items.").librarySettingsText(.status) }
                } else {
                    if !hiddenEntries.isEmpty {
                        visibilityHeading("Hidden")
                        LibrarySettingsSeparatedRows(items: hiddenEntries, subsection: true) { entry in visibilityRow(entry) }
                    }
                    if !ignoredEntries.isEmpty {
                        if !hiddenEntries.isEmpty { Divider() }
                        visibilityHeading("Ignored")
                        LibrarySettingsSeparatedRows(items: ignoredEntries, subsection: true) { entry in visibilityRow(entry) }
                    }
                    if !classificationOverrides.isEmpty {
                        if !hiddenEntries.isEmpty || !ignoredEntries.isEmpty { Divider() }
                        visibilityHeading("Other Videos")
                        LibrarySettingsSeparatedRows(items: classificationOverrides, subsection: true) { entry in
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
    }

    private func visibilityHeading(_ title: String) -> some View {
        Text(title)
            .librarySettingsText(.subheader)
            .accessibilityAddTraits(.isHeader)
            .padding(.horizontal, LibraryEmbeddedSettingsLayout.rowHorizontalInset)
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
        HStack(alignment: .center, spacing: LibrarySettingsLayout.controlGap) {
            VStack(alignment: .leading, spacing: LibrarySettingsLayout.metadataGap) {
                Text(title)
                    .librarySettingsText(.itemTitle)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(title)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .librarySettingsText(.subtitle)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(subtitle)
                }
            }
            Spacer(minLength: 8)
            Button(actionTitle, action: action)
                .librarySettingsIntrinsicControl()
                .disabled(busy)
                .accessibilityLabel("\(actionTitle) \(title)")
        }
        .padding(.horizontal, LibrarySettingsLayout.folderRowHorizontalInset)
        .padding(.vertical, LibrarySettingsLayout.folderRowVerticalInset)
        .frame(minHeight: LibrarySettingsLayout.folderRowMinimumHeight)
    }

    private func status(for folder: LibraryFolderStore.Folder) -> String? {
        guard folder.isAvailable else { return "Offline" }
        if let inventory = inventories[folder.id] {
            return LibraryV2BrowsePresentation.settingsFolderSummary(inventory)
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

        guard let window = hostReference.window, window.isKeyWindow,
              window.attachedSheet == nil else { return }
        let alert = LibraryAutoDeleteMasterConsent.enableAlert()
        alert.beginSheetModal(for: window) { response in
            guard LibraryAutoDeleteMasterConsent.isExplicitEnable(response) else { return }
            update { try await scanner.setAutoDeleteMasterEnabled(true) }
        }
    }

    @MainActor private func chooseFolders() {
        guard !busy, let window = hostReference.window, window.isKeyWindow, window.attachedSheet == nil else { return }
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
        alert.informativeText = "This allows you to opt in to auto-delete for individual movies or TV shows. Opted-in files qualify when marked watched, automatically or manually, subject to the configured delay and series buffer. Vidp permanently deletes the file and its watch history, and removes its immediate folder if completely empty and not a registered Library folder. A series rule expires when all its episodes are deleted. Files are not moved to Trash and there is no Undo. Enabling this setting alone does not create any deletion rules."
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
    var compact: Bool = false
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

    static func delayTitle(_ hours: Int) -> String {
        if !delayChoices.contains(hours) { return "\(hours) hours (current)" }
        return "\(hours) \(hours == 1 ? "hour" : "hours")"
    }

    static func retainedTitle(_ episodes: Int) -> String {
        retainedChoices.contains(episodes) ? "\(episodes)" : "\(episodes) (current)"
    }

    static func canApplyDefaults(delayHours: Int, retainedEpisodes: Int) -> Bool {
        delayChoices.contains(delayHours) && retainedChoices.contains(retainedEpisodes)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: LibrarySettingsLayout.folderRowGap) {
            Toggle(isOn: Binding(
                get: { enabled },
                set: { value in
                    guard !controlsDisabled, enabled != value else { return }
                    requestMasterChange(value)
                }
            )) {
                Text("Enable Auto-delete after watching").librarySettingsText(.settingLabel)
            }
            .toggleStyle(.switch)
            .controlSize(.mini)
            .libraryActionCursor()
            .disabled(controlsDisabled)
            .accessibilityLabel("Enable Auto-delete after watching")

            Text("Permanently deletes opted-in watched files and their immediate folder if empty (never a Library root). No Trash or Undo. Turning off cancels rules and pending deletions.").librarySettingsText(.information)
                .fixedSize(horizontal: false, vertical: true)

            if loadFailed {
                Text("Could not refresh auto-delete settings.").librarySettingsText(.status)
            }

            // The default-off state stays compact. Timing controls become
            // relevant only after the explicit master consent; no disabled
            // configuration rows inflate the ordinary Library Settings panel.
            if enabled {
                timingRow("Deletion delay") {
                    LibrarySettingsSelectionMenu(title: "Deletion delay",
                        valueTitle: Self.delayTitle(delayHours), selection: $delayHours) {
                        if !Self.delayChoices.contains(delayHours) {
                            Text(Self.delayTitle(delayHours)).tag(delayHours).disabled(true)
                        }
                        ForEach(Self.delayChoices, id: \.self) { hours in
                            Text(Self.delayTitle(hours)).tag(hours)
                        }
                    }
                    .disabled(defaultsDisabled)
                }

                timingRow("Retain completed episodes") {
                    LibrarySettingsSelectionMenu(title: "Retain completed episodes",
                        valueTitle: Self.retainedTitle(retainedEpisodes), selection: $retainedEpisodes) {
                        if !Self.retainedChoices.contains(retainedEpisodes) {
                            Text(Self.retainedTitle(retainedEpisodes)).tag(retainedEpisodes).disabled(true)
                        }
                        ForEach(Self.retainedChoices, id: \.self) { episodes in
                            Text(Self.retainedTitle(episodes)).tag(episodes)
                        }
                    }
                    .disabled(defaultsDisabled)
                }

                Text("Defaults apply to future eligibility. Existing eligible pending due dates do not move earlier.").librarySettingsText(.information)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: LibrarySettingsLayout.controlGap) {
                    Spacer(minLength: 0)
                    Button("Apply defaults") {
                        guard !defaultsDisabled, changedDefaults,
                              Self.canApplyDefaults(delayHours: delayHours, retainedEpisodes: retainedEpisodes) else { return }
                        saveDefaults(delayHours, retainedEpisodes)
                    }
                    .librarySettingsIntrinsicControl()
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

    @ViewBuilder
    private func timingRow<Control: View>(_ title: String, @ViewBuilder control: () -> Control) -> some View {
        if compact {
            VStack(alignment: .leading, spacing: LibraryEmbeddedSettingsLayout.headingGap) {
                Text(title).librarySettingsText(.settingLabel)
                control()
            }
        } else {
            HStack(spacing: LibrarySettingsLayout.controlGap) {
                Text(title).librarySettingsText(.settingLabel)
                control()
            }
        }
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

        /// A movie has just one pending request. Its one action centers
        /// alongside the entire movie row, not a separate due-only row.
        var combinedMoviePending: LibraryAutoDeleteEntry? {
            guard rule?.isSeries == false, pending.count == 1 else { return nil }
            return pending.first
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

    static func movieLocation(for entry: LibraryAutoDeleteEntry) -> String? {
        guard !entry.isSeries, let path = entry.moviePath else { return nil }
        return (path as NSString).abbreviatingWithTildeInPath
    }

    static func actionAccessibilityLabel(for entry: LibraryAutoDeleteEntry) -> String {
        let subject = [entry.title, movieLocation(for: entry)].compactMap { $0 }.joined(separator: ", ")
        if !entry.isRule && !entry.isSeries {
            return "Cancel pending and disable auto-delete for \(subject)"
        }
        return "\(actionTitle(for: entry)) for \(subject)"
    }

    @MainActor
    func cancelEntry(_ entry: LibraryAutoDeleteEntry) {
        guard !isBusy, !loadFailed, Self.groupedEntries(entries).flatMap(\.actionEntries).contains(where: { $0.id == entry.id }) else { return }
        cancel(entry.id)
    }

    var body: some View {
        if !entries.isEmpty {
            VStack(alignment: .leading, spacing: LibrarySettingsLayout.folderRowGap) {
                VStack(alignment: .leading, spacing: LibrarySettingsLayout.folderRowGap) {
                    Text("Rules and pending deletions")
                        .librarySettingsText(.subheader)
                        .accessibilityAddTraits(.isHeader)
                    Text("Pending deletions show their due time or hold status. Canceling a movie also disables its rule. Canceling an individual episode leaves the series rule enabled; Disable rule cancels all its pending episodes.").librarySettingsText(.information)
                        .fixedSize(horizontal: false, vertical: true)
                    if loadFailed {
                        Text("Could not refresh auto-delete entries.").librarySettingsText(.status)
                    }
                }
                .padding(.horizontal, LibrarySettingsLayout.folderRowHorizontalInset)

                LibrarySettingsSeparatedRows(items: Self.groupedEntries(entries), subsection: true) { group in
                    VStack(alignment: .leading, spacing: LibrarySettingsLayout.episodeRowGap) {
                        if let rule = group.rule, let pending = group.combinedMoviePending {
                            entryRow(rule, title: rule.title, combinedPending: pending)
                        } else {
                            if let rule = group.rule {
                                entryRow(rule, title: rule.title, showAction: group.showsRuleAction)
                            }
                            ForEach(group.pending) { pending in
                                entryRow(pending, title: group.pendingTitle(for: pending))
                                    .padding(.top, group.rule != nil && pending.episodeLabel != nil && pending.id == group.pending.first?.id ? LibrarySettingsLayout.headingGap - LibrarySettingsLayout.episodeRowGap : 0)
                            }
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

    private func entryRow(_ entry: LibraryAutoDeleteEntry, title: String?, showAction: Bool = true,
                          combinedPending: LibraryAutoDeleteEntry? = nil) -> some View {
        let action = combinedPending ?? entry
        return HStack(alignment: .center, spacing: LibrarySettingsLayout.controlGap) {
            VStack(alignment: .leading, spacing: LibrarySettingsLayout.metadataGap) {
                if let title {
                    Text(title)
                        .librarySettingsText(.itemTitle)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(entry.title)
                }
                // The rule header owns a movie's exact location; the pending
                // row only repeats it when no parent header is available.
                if title != nil, let location = Self.movieLocation(for: entry) {
                    Text(location)
                        .librarySettingsText(.subtitle)
                        .fixedSize(horizontal: false, vertical: true)
                        .help(location)
                }
                if !entry.detail.isEmpty {
                    Text(entry.detail)
                        .librarySettingsText(entry.isRule ? .information : .status)
                        .fixedSize(horizontal: false, vertical: true)
                        .help(entry.detail)
                }
                if let pending = combinedPending, !pending.detail.isEmpty {
                    Text(pending.detail)
                        .librarySettingsText(.status)
                        .fixedSize(horizontal: false, vertical: true)
                        .help(pending.detail)
                }
            }
            Spacer(minLength: 8)
            if showAction {
                Button(Self.actionTitle(for: action)) { cancelEntry(action) }
                    .librarySettingsIntrinsicControl()
                    .disabled(isBusy || loadFailed)
                    .accessibilityLabel(Self.actionAccessibilityLabel(for: action))
            }
        }
    }
}
