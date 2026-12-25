// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import SwiftUI

/// An already-resolved, value-only snapshot. The independent utility window
/// never opens files, reads the Library database, or infers missing metadata.
struct LibraryItemInfoSnapshot: Equatable {
    struct Row: Equatable, Identifiable {
        let label: String
        let value: String
        var id: String { label }
    }

    let title: String
    let type: String
    let status: String?
    let detailRows: [Row]
    let fileRows: [Row]
    let availabilityReason: String?
    let canReveal: Bool
    let metadataCopyText: String
    let fileCopyText: String
}

enum LibraryItemInfoLayout {
    static let defaultSize = CGSize(width: 360, height: 220)
    static let minimumSize = CGSize(width: 320, height: 220)
    static let maximumSize = CGSize(width: 520, height: 680)
    static let contentInset: CGFloat = 16
    static let rowGap: CGFloat = 6
    static let labelWidth: CGFloat = 84
    static let labelGap: CGFloat = 8
    static let sectionGap: CGFloat = 10
    static let tabHeight: CGFloat = 24
    static let visibleHeightFraction: CGFloat = 0.82

    static func boundedSize(_ preferred: CGSize, available: CGSize) -> CGSize {
        CGSize(width: min(max(minimumSize.width, preferred.width), maximumSize.width, max(0, available.width)),
               height: min(max(minimumSize.height, preferred.height), maximumSize.height, max(0, available.height)))
    }
}

enum LibraryItemInfoTab: String, CaseIterable, Identifiable {
    case details = "Details"
    case file = "File"
    var id: Self { self }
}

@MainActor
final class LibraryItemInfoWindowModel: ObservableObject {
    @Published private(set) var snapshot: LibraryItemInfoSnapshot?
    @Published var tab: LibraryItemInfoTab = .details
    @Published private(set) var presentationGeneration = UUID()
    private var copyMetadataAction: (String) -> Void = { _ in }
    private var copyFileInfoAction: (String) -> Void = { _ in }
    private var revealAction: () -> Void = {}

    func configure(snapshot: LibraryItemInfoSnapshot,
                   copyMetadata: @escaping (String) -> Void,
                   copyFileInfo: @escaping (String) -> Void,
                   showInFinder: @escaping () -> Void) {
        copyMetadataAction = copyMetadata
        copyFileInfoAction = copyFileInfo
        revealAction = showInFinder
        presentationGeneration = UUID()
        tab = .details
        self.snapshot = snapshot
    }

    func update(snapshot: LibraryItemInfoSnapshot) {
        guard self.snapshot != nil else { return }
        self.snapshot = snapshot
    }

    func invalidate() {
        presentationGeneration = UUID()
        snapshot = nil
        copyMetadataAction = { _ in }
        copyFileInfoAction = { _ in }
        revealAction = {}
    }

    func copyMetadata() {
        guard let text = snapshot?.metadataCopyText, !text.isEmpty else { return }
        copyMetadataAction(text)
    }

    func copyFileInfo() {
        guard let text = snapshot?.fileCopyText, !text.isEmpty else { return }
        copyFileInfoAction(text)
    }

    func showInFinder() {
        guard snapshot?.canReveal == true else { return }
        // The routed action still validates actual filesystem availability at
        // invocation time; the window itself never handles a file URL.
        revealAction()
    }
}

/// Handle the utility's standard close equivalent without forwarding it to
/// the player window. The app menu also disables playback actions while this
/// independent window owns focus.
final class LibraryItemInfoNativeWindow: NSWindow {
    var onNativeClose: (() -> Void)?

    override func close() {
        // A utility may be configured or reused while hidden; AppKit does
        // not guarantee a delegate close notification in that state.
        onNativeClose?()
        super.close()
    }

    static func isCloseEquivalent(_ event: NSEvent) -> Bool {
        event.type == .keyDown
            && event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command
            && event.charactersIgnoringModifiers?.lowercased() == "w"
    }

    override func animationResizeTime(_ newWindowFrame: NSRect) -> TimeInterval { 0.18 }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if Self.isCloseEquivalent(event) {
            performClose(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// Independent native utility window owned by the Library item-action route.
/// A new item resets Details/File selection; an asynchronous refresh for that
/// item keeps the selected tab; measured content drives the panel height.
@MainActor
final class LibraryItemInfoWindow: NSWindowController, NSWindowDelegate {
    let model: LibraryItemInfoWindowModel
    private(set) var measuredNaturalHeight: CGFloat?
    private(set) var measuredFooterFrame: CGRect?
    var onClose: (() -> Void)?

    init(waitBeforeFit: @escaping @MainActor (LibraryItemInfoTab, CGFloat) async -> Void = { _, _ in
        try? await Task.sleep(for: .milliseconds(120))
    }) {
        let model = LibraryItemInfoWindowModel()
        self.model = model
        let host = NSHostingController(rootView: LibraryItemInfoContent(model: model))
        // The controller owns the panel dimensions. Default SwiftUI hosting
        // constraints otherwise replace contentMinSize on snapshot/tab changes
        // (observed 735pt minimum when opening a short offline record).
        host.sizingOptions = []
        let window = LibraryItemInfoNativeWindow(contentViewController: host)
        window.title = "Get Info"
        window.styleMask = [.titled, .closable, .resizable]
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        window.onNativeClose = { [weak self] in self?.invalidatePresentation() }
        constrainToScreen(window)
        window.setContentSize(LibraryItemInfoLayout.boundedSize(LibraryItemInfoLayout.defaultSize, available: availableContentSize(for: window)))
        window.center()
        host.rootView = LibraryItemInfoContent(model: model, fitContent: { [weak self] height in
            self?.fitContent(height: height)
        }, footerChanged: { [weak self] frame in
            self?.measuredFooterFrame = frame
        }, waitBeforeFit: waitBeforeFit)
    }

    required init?(coder: NSCoder) { nil }

    /// Configure without showing the utility. This is also useful for native
    /// sizing/selection tests that must not activate an application window.
    func configure(snapshot: LibraryItemInfoSnapshot,
                   copyMetadata: @escaping (String) -> Void,
                   copyFileInfo: @escaping (String) -> Void,
                   showInFinder: @escaping () -> Void) {
        window?.title = "\(snapshot.title) Info"
        model.configure(snapshot: snapshot, copyMetadata: copyMetadata, copyFileInfo: copyFileInfo, showInFinder: showInFinder)
    }

    func present(snapshot: LibraryItemInfoSnapshot,
                 copyMetadata: @escaping (String) -> Void,
                 copyFileInfo: @escaping (String) -> Void,
                 showInFinder: @escaping () -> Void) {
        prepareForPresentation(snapshot: snapshot, copyMetadata: copyMetadata, copyFileInfo: copyFileInfo, showInFinder: showInFinder)
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    /// The same preflight used immediately before showing the actual panel.
    /// A hidden reused window must fit new Details content before it is
    /// ordered on screen, never reveal the previous File tab's dimensions.
    func prepareForPresentation(snapshot: LibraryItemInfoSnapshot,
                                copyMetadata: @escaping (String) -> Void,
                                copyFileInfo: @escaping (String) -> Void,
                                showInFinder: @escaping () -> Void) {
        configure(snapshot: snapshot, copyMetadata: copyMetadata, copyFileInfo: copyFileInfo, showInFinder: showInFinder)
        guard let window else { return }
        constrainToScreen(window)
        guard !window.isVisible else { return }
        // A separate, non-scrolling measurement uses precisely the selected
        // tab's native controls/rows at the existing width. The visible view
        // keeps its regular scroll and fitting behavior.
        let current = window.contentRect(forFrameRect: window.frame).size
        let width = LibraryItemInfoLayout.boundedSize(current, available: availableContentSize(for: window)).width
        let measurement = NSHostingController(rootView: LibraryItemInfoContent(model: model, measurementOnly: true))
        measurement.view.appearance = window.effectiveAppearance
        let natural = measurement.sizeThatFits(in: CGSize(width: width, height: 10_000))
        fitContent(height: natural.height, animate: false)
        window.contentView?.layoutSubtreeIfNeeded()
    }

    func update(snapshot: LibraryItemInfoSnapshot) {
        guard model.snapshot != nil else { return }
        window?.title = "\(snapshot.title) Info"
        model.update(snapshot: snapshot)
    }

    func windowWillClose(_ notification: Notification) {
        invalidatePresentation()
    }

    func invalidateAndClose() {
        invalidatePresentation()
        close()
    }

    private func invalidatePresentation() {
        guard model.snapshot != nil || onClose != nil else { return }
        model.invalidate()
        let callback = onClose
        onClose = nil
        callback?()
    }

    private func availableContentSize(for window: NSWindow) -> CGSize {
        guard let screen = window.screen ?? NSScreen.main else { return LibraryItemInfoLayout.maximumSize }
        var frame = screen.visibleFrame
        frame.size.height *= LibraryItemInfoLayout.visibleHeightFraction
        return window.contentRect(forFrameRect: frame).size
    }

    private func constrainToScreen(_ window: NSWindow) {
        let available = availableContentSize(for: window)
        window.contentMinSize = LibraryItemInfoLayout.boundedSize(LibraryItemInfoLayout.minimumSize, available: available)
        window.contentMaxSize = LibraryItemInfoLayout.boundedSize(LibraryItemInfoLayout.maximumSize, available: available)
    }

    // SwiftUI may clear the hosting window's AppKit min/max metadata as
    // views re-layout. Enforce the same dimensions on native drag resizing.
    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        let proposed = sender.contentRect(forFrameRect: CGRect(origin: .zero, size: frameSize)).size
        let bounded = LibraryItemInfoLayout.boundedSize(proposed, available: availableContentSize(for: sender))
        return sender.frameRect(forContentRect: CGRect(origin: .zero, size: bounded)).size
    }

    private func fitContent(height: CGFloat, animate: Bool = true) {
        guard height.isFinite, height > 0, model.snapshot != nil, let window else { return }
        let available = availableContentSize(for: window)
        constrainToScreen(window)
        measuredNaturalHeight = height
        let current = window.contentRect(forFrameRect: window.frame).size
        let desired = LibraryItemInfoLayout.boundedSize(
            CGSize(width: current.width, height: ceil(height)), available: available)
        guard abs(current.height - desired.height) > 0.5 || abs(current.width - desired.width) > 0.5 else { return }
        // Preserve the user's position and width. Expand downwards or shrink
        // upwards from the same top edge, except when the visible screen
        // requires moving the panel to keep its entire frame accessible.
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

private struct LibraryItemInfoContent: View {
    @ObservedObject var model: LibraryItemInfoWindowModel
    var fitContent: ((CGFloat) -> Void)? = nil
    var footerChanged: ((CGRect) -> Void)? = nil
    var measurementOnly = false
    var waitBeforeFit: @MainActor (LibraryItemInfoTab, CGFloat) async -> Void = { _, _ in
        try? await Task.sleep(for: .milliseconds(120))
    }
    @State private var tabsHeight: CGFloat = 0
    @State private var rowHeight: CGFloat = 0
    @State private var footerHeight: CGFloat = 0

    private var secondary: Color { Color.primary.opacity(0.60) }
    private var sectionGap: CGFloat { LibraryItemInfoLayout.sectionGap }
    private var measuredHeight: CGFloat {
        tabsHeight + rowHeight + footerHeight
            + 2 * sectionGap + 2 * LibraryItemInfoLayout.contentInset
    }

    private struct FitRequest: Equatable {
        let generation: UUID
        let tab: LibraryItemInfoTab
        let height: CGFloat
    }

    var body: some View {
        if let snapshot = model.snapshot {
            if measurementOnly {
                VStack(alignment: .leading, spacing: sectionGap) {
                    tabs
                    selectedRows(snapshot)
                    footer(snapshot)
                }
                .padding(LibraryItemInfoLayout.contentInset)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            } else {
                let request = FitRequest(generation: model.presentationGeneration, tab: model.tab, height: measuredHeight)
                VStack(alignment: .leading, spacing: sectionGap) {
                    tabs
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { tabsHeight = $0 }

                    ScrollView {
                        selectedRows(snapshot)
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { rowHeight = $0 }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    // Keep the viewport flexible to the current native window,
                    // not to the incoming tab’s row height. The footer stays at
                    // the bottom during the fit animation; measured rows still
                    // determine the final compact window height.
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                    footer(snapshot)
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("libraryItemInfoContent")) } action: {
                            footerHeight = $0.height
                            footerChanged?($0)
                        }
                }
                .padding(LibraryItemInfoLayout.contentInset)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .coordinateSpace(name: "libraryItemInfoContent")
                .task(id: request) {
                    guard tabsHeight > 0, footerHeight > 0 else { return }
                    await waitBeforeFit(request.tab, request.height)
                    guard !Task.isCancelled, request.generation == model.presentationGeneration,
                          request.tab == model.tab else { return }
                    fitContent?(request.height)
                }
            }
        }
    }

    private var tabs: some View {
        LibraryItemInfoTabs(selection: $model.tab)
            .frame(maxWidth: .infinity)
            .frame(height: LibraryItemInfoLayout.tabHeight)
    }

    private func selectedRows(_ snapshot: LibraryItemInfoSnapshot) -> some View {
        VStack(alignment: .leading, spacing: LibraryItemInfoLayout.rowGap) {
            if let reason = snapshot.availabilityReason, !reason.isEmpty {
                Text(reason)
                    .font(.system(size: 12))
                    .foregroundStyle(secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            rows(model.tab == .details ? snapshot.detailRows : snapshot.fileRows)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func rows(_ rows: [LibraryItemInfoSnapshot.Row]) -> some View {
        VStack(alignment: .leading, spacing: LibraryItemInfoLayout.rowGap) {
            ForEach(rows) { row in
                HStack(alignment: .top, spacing: LibraryItemInfoLayout.labelGap) {
                    Text(row.label)
                        .font(.system(size: 12))
                        .foregroundStyle(secondary)
                        .multilineTextAlignment(.trailing)
                        .frame(width: LibraryItemInfoLayout.labelWidth, alignment: .trailing)
                    Text(row.value)
                        .font(.system(size: 12))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .accessibilityElement(children: .contain)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func footer(_ snapshot: LibraryItemInfoSnapshot) -> some View {
        HStack(spacing: sectionGap) {
            Spacer(minLength: 0)
            switch model.tab {
            case .details:
                Button("Copy Metadata", action: model.copyMetadata)
                    .disabled(snapshot.metadataCopyText.isEmpty)
            case .file:
                Button("Show in Finder", action: model.showInFinder)
                    .disabled(!snapshot.canReveal)
                    .help(snapshot.canReveal ? "Show in Finder" : (snapshot.availabilityReason ?? "File unavailable"))
                Button("Copy File Info", action: model.copyFileInfo)
                    .disabled(snapshot.fileCopyText.isEmpty)
            }
        }
    }
}


/// The native segmented control fills the compact utility width rather than
/// keeping the intrinsic width of its two labels.
struct LibraryItemInfoTabs: NSViewRepresentable {
    @Binding var selection: LibraryItemInfoTab

    func makeCoordinator() -> Coordinator { Coordinator(selection: $selection) }

    func makeNSView(context: Context) -> NSSegmentedControl {
        let control = NSSegmentedControl(labels: LibraryItemInfoTab.allCases.map(\.rawValue),
                                         trackingMode: .selectOne,
                                         target: context.coordinator,
                                         action: #selector(Coordinator.select(_:)))
        control.segmentDistribution = .fillEqually
        control.setContentHuggingPriority(.defaultLow, for: .horizontal)
        control.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        control.setAccessibilityLabel("Information tab")
        return control
    }

    func updateNSView(_ control: NSSegmentedControl, context: Context) {
        context.coordinator.selection = $selection
        control.selectedSegment = LibraryItemInfoTab.allCases.firstIndex(of: selection) ?? 0
    }

    final class Coordinator: NSObject {
        var selection: Binding<LibraryItemInfoTab>
        init(selection: Binding<LibraryItemInfoTab>) { self.selection = selection }
        @objc func select(_ sender: NSSegmentedControl) {
            let index = sender.selectedSegment
            guard LibraryItemInfoTab.allCases.indices.contains(index) else { return }
            selection.wrappedValue = LibraryItemInfoTab.allCases[index]
        }
    }
}
