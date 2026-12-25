// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import XCTest
@testable import Vidp

final class LibraryItemInfoWindowTests: XCTestCase {
    private func snapshot(title: String = "QA title", available: Bool = true,
                          longPath: Bool = false, pathComponents: Int = 25) -> LibraryItemInfoSnapshot {
        let path = longPath ? Array(repeating: "synthetic-folder-component", count: pathComponents).joined(separator: "/") : "~/QA/Example.mkv"
        return LibraryItemInfoSnapshot(
            title: title, type: "Movie", status: available ? "New" : "Offline",
            detailRows: [.init(label: "Title", value: title), .init(label: "Type", value: "Movie"),
                         .init(label: "Year", value: "2024"), .init(label: "Runtime", value: "60 min"),
                         .init(label: "Playback", value: "Unwatched"), .init(label: "Availability", value: available ? "Available" : "Offline")],
            fileRows: [.init(label: "File Name", value: "Example.mkv"),
                       .init(label: "Location", value: path),
                       .init(label: "File Size", value: "42 MB"), .init(label: "Container", value: "MKV"),
                       .init(label: "Audio", value: "English"), .init(label: "Subtitles", value: "English")],
            availabilityReason: available ? nil : "Reconnect the external volume.",
            canReveal: available, metadataCopyText: "Title: " + title,
            fileCopyText: "Location: " + path)
    }

    func testInfoLayoutMatchesContractAndCapsBothAxesToVisibleScreen() {
        XCTAssertEqual(LibraryItemInfoLayout.defaultSize, CGSize(width: 360, height: 220))
        XCTAssertEqual(LibraryItemInfoLayout.minimumSize, CGSize(width: 320, height: 220))
        XCTAssertEqual(LibraryItemInfoLayout.maximumSize, CGSize(width: 520, height: 680))
        XCTAssertEqual(LibraryItemInfoLayout.contentInset, 16)
        XCTAssertEqual(LibraryItemInfoLayout.rowGap, 6)
        XCTAssertEqual(LibraryItemInfoLayout.labelGap, 8)
        XCTAssertEqual(LibraryItemInfoLayout.tabHeight, 24)
        XCTAssertEqual(LibraryItemInfoLayout.labelWidth, 84)
        XCTAssertEqual(LibraryItemInfoLayout.boundedSize(CGSize(width: 1000, height: 1000), available: CGSize(width: 1000, height: 1000)), CGSize(width: 520, height: 680))
        XCTAssertEqual(LibraryItemInfoLayout.boundedSize(.zero, available: CGSize(width: 1000, height: 1000)), CGSize(width: 320, height: 220))
        XCTAssertEqual(LibraryItemInfoLayout.boundedSize(CGSize(width: 1000, height: 1000), available: CGSize(width: 480, height: 635)), CGSize(width: 480, height: 635))
    }

    @MainActor
    func testIndependentCopyActionsRefreshCurrentSnapshotAndProtectOfflineReveal() {
        let model = LibraryItemInfoWindowModel()
        var metadata: [String] = []
        var file: [String] = []
        var reveals = 0
        model.configure(snapshot: snapshot(), copyMetadata: { metadata.append($0) },
                        copyFileInfo: { file.append($0) }, showInFinder: { reveals += 1 })

        XCTAssertEqual(model.tab, .details)
        model.copyMetadata()
        XCTAssertEqual(metadata, ["Title: QA title"])
        XCTAssertTrue(file.isEmpty)
        model.tab = .file
        model.copyFileInfo()
        model.showInFinder()
        XCTAssertEqual(file, ["Location: ~/QA/Example.mkv"])
        XCTAssertEqual(reveals, 1)

        let offline = snapshot(available: false, longPath: true)
        model.update(snapshot: offline)
        XCTAssertEqual(model.tab, .file, "Async refresh must not change the open tab")
        model.showInFinder()
        XCTAssertEqual(reveals, 1, "A newly unavailable item must not reveal")
        model.copyFileInfo()
        XCTAssertEqual(file.last, offline.fileCopyText, "Cached known fields remain copyable")

        var replacementCopies = 0
        model.configure(snapshot: snapshot(title: "Other item"), copyMetadata: { _ in replacementCopies += 1 },
                        copyFileInfo: { _ in XCTFail("Old file action must not carry across items") },
                        showInFinder: { XCTFail("Not invoked") })
        XCTAssertEqual(model.tab, .details)
        model.copyMetadata()
        XCTAssertEqual(replacementCopies, 1)
        XCTAssertEqual(metadata.count, 1)
    }

    @MainActor
    func testNativeCloseEquivalentDoesNotSwallowModifiedShortcutsOrCopy() throws {
        func event(_ key: String, _ flags: NSEvent.ModifierFlags) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                                         timestamp: 0, windowNumber: 0, context: nil,
                                         characters: key, charactersIgnoringModifiers: key,
                                         isARepeat: false, keyCode: 0))
        }
        XCTAssertTrue(LibraryItemInfoNativeWindow.isCloseEquivalent(try event("w", .command)))
        XCTAssertFalse(LibraryItemInfoNativeWindow.isCloseEquivalent(try event("w", [.command, .shift])))
        XCTAssertFalse(LibraryItemInfoNativeWindow.isCloseEquivalent(try event("w", [.command, .option])))
        XCTAssertFalse(LibraryItemInfoNativeWindow.isCloseEquivalent(try event("c", .command)))
        XCTAssertFalse(LibraryItemInfoNativeWindow.isCloseEquivalent(try event("w", [])))
    }

    @MainActor
    func testNativeInfoFitsSelectedTabAndKeepsTopAnchor() async throws {
        guard let screen = NSScreen.main else { throw XCTSkip("Native rendering requires a display") }
        // Keep the real SwiftUI fit task suspended while inspecting the
        // intermediate native geometry. A 40ms sleep cannot guarantee that
        // XCTest resumes before the production 120ms debounce on a busy Mac.
        var fitHeld = false
        var heldRequest: (tab: LibraryItemInfoTab, height: CGFloat)?
        let controller = LibraryItemInfoWindow(waitBeforeFit: { tab, height in
            if fitHeld {
                heldRequest = (tab, height)
                while fitHeld && !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(10))
                }
            }
            try? await Task.sleep(for: .milliseconds(120))
        })
        let window = try XCTUnwrap(controller.window)
        let content = try XCTUnwrap(window.contentView)
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.close() }
        func settle() async throws {
            for _ in 0..<20 {
                try await Task.sleep(for: .milliseconds(40))
                content.layoutSubtreeIfNeeded()
            }
        }
        func nativeTabs(in view: NSView) -> NSSegmentedControl? {
            if let tabs = view as? NSSegmentedControl { return tabs }
            return view.subviews.lazy.compactMap { nativeTabs(in: $0) }.first
        }
        func assertFooterAtBottom(_ phase: String, file: StaticString = #filePath, line: UInt = #line) throws {
            let footer = try XCTUnwrap(controller.measuredFooterFrame, file: file, line: line)
            let bottom = content.bounds.height - footer.maxY
            print("Info footer \(phase): panel \(content.bounds.height), footer bottom \(footer.maxY), inset \(bottom)")
            XCTAssertEqual(bottom, LibraryItemInfoLayout.contentInset, accuracy: 1, "Footer must stay window-anchored", file: file, line: line)
        }
        func assertBeforeFit(_ phase: String, previousHeight: CGFloat, selecting tab: LibraryItemInfoTab) async throws {
            let previousNaturalHeight = try XCTUnwrap(controller.measuredNaturalHeight)
            fitHeld = true
            heldRequest = nil
            defer { fitHeld = false }
            controller.model.tab = tab
            let deadline = ContinuousClock.now + .seconds(10)
            // Wait for the actual new tab and its changed row measurement,
            // not for a presumed amount of elapsed time. The fitter remains
            // blocked even if the runner does not schedule us promptly.
            let selectedSegment = LibraryItemInfoTab.allCases.firstIndex(of: tab)
            func newMeasurementIsHeld() -> Bool {
                heldRequest?.tab == tab
                    && heldRequest?.height != previousNaturalHeight
                    && nativeTabs(in: content)?.selectedSegment == selectedSegment
            }
            while !newMeasurementIsHeld() && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
                content.layoutSubtreeIfNeeded()
            }
            guard newMeasurementIsHeld() else {
                XCTFail("Did not observe a suspended fit for the selected tab's measured content")
                return
            }
            // Deliberately outwait the real debounce while the gate is held
            // to cover the slow-scheduler case that failed on CI.
            try await Task.sleep(for: .milliseconds(180))
            content.layoutSubtreeIfNeeded()
            XCTAssertTrue(newMeasurementIsHeld(), "New tab must still be waiting to fit")
            XCTAssertEqual(content.bounds.height, previousHeight, accuracy: 1)
            try assertFooterAtBottom(phase)
        }
        func assertFits(file: StaticString = #filePath, line: UInt = #line) throws {
            var visible = (window.screen ?? screen).visibleFrame
            visible.size.height *= LibraryItemInfoLayout.visibleHeightFraction
            let available = window.contentRect(forFrameRect: visible).size
            let natural = try XCTUnwrap(controller.measuredNaturalHeight)
            let size = content.bounds.size
            let expected = LibraryItemInfoLayout.boundedSize(CGSize(width: size.width, height: ceil(natural)), available: available)
            print("Info fit line \(line) tab \(controller.model.tab.rawValue): natural \(natural), actual \(size), expected \(expected), frame \(window.frame), min \(window.contentMinSize)")
            XCTAssertEqual(size.height, expected.height, accuracy: 1, "Panel fits natural selected content, capped by the screen", file: file, line: line)
            let tabs = try XCTUnwrap(nativeTabs(in: content), file: file, line: line)
            // Native AppKit controls can have decorative frame overhangs; the
            // visual/layout alignment rect, not the raw bounds, must fill the
            // allocated SwiftUI slot. Check both edges in window coordinates.
            let parent = try XCTUnwrap(tabs.superview, file: file, line: line)
            let alignment = parent.convert(tabs.alignmentRect(forFrame: tabs.frame), to: content)
            let native = tabs.convert(tabs.bounds, to: content)
            let expectedLeft = content.bounds.minX + LibraryItemInfoLayout.contentInset
            let expectedRight = content.bounds.maxX - LibraryItemInfoLayout.contentInset
            print("Info tabs frame \(native), alignment \(alignment), native insets \(tabs.alignmentRectInsets), parent \(parent.convert(parent.bounds, to: content))")
            XCTAssertEqual(alignment.minX, expectedLeft, accuracy: 1, file: file, line: line)
            XCTAssertEqual(alignment.maxX, expectedRight, accuracy: 1, file: file, line: line)
            // The 24pt contract belongs to the allocated native height. Classic
            // AppKit's alignment rectangle can be shorter by its own bezel
            // insets; an independently configured native control provides the
            // expected geometry on the running OS, not a fixed OS tolerance.
            let reference = NSSegmentedControl(labels: LibraryItemInfoTab.allCases.map(\.rawValue),
                                               trackingMode: .selectOne, target: nil, action: nil)
            reference.segmentDistribution = .fillEqually
            reference.appearance = tabs.effectiveAppearance
            reference.frame = CGRect(origin: .zero, size: CGSize(width: native.width, height: LibraryItemInfoLayout.tabHeight))
            let referenceAlignment = reference.alignmentRect(forFrame: reference.frame)
            XCTAssertEqual(native.height, LibraryItemInfoLayout.tabHeight, accuracy: 1, file: file, line: line)
            XCTAssertEqual(alignment.height, referenceAlignment.height, accuracy: 1, file: file, line: line)
            XCTAssertEqual(alignment.width, referenceAlignment.width, accuracy: 1, file: file, line: line)
            XCTAssertEqual(alignment.midY, native.midY - reference.frame.midY + referenceAlignment.midY, accuracy: 1, file: file, line: line)
            XCTAssertEqual(native.minY, content.bounds.minY + LibraryItemInfoLayout.contentInset, accuracy: 1, file: file, line: line)
            XCTAssertTrue(native.insetBy(dx: -1, dy: -1).contains(alignment), "Native hit frame must cover the entire aligned control", file: file, line: line)
            XCTAssertTrue(content.bounds.insetBy(dx: -1, dy: -1).contains(native), "Native control must remain inside the utility panel", file: file, line: line)
            for fraction: CGFloat in [0.25, 0.75] {
                let point = NSPoint(x: alignment.minX + fraction * alignment.width, y: alignment.midY)
                XCTAssertTrue(tabs.bounds.contains(content.convert(point, to: tabs)), "Both segment centers must be inside the native hit bounds", file: file, line: line)
            }
            XCTAssertEqual(tabs.selectedSegment, LibraryItemInfoTab.allCases.firstIndex(of: controller.model.tab), file: file, line: line)
            try assertFooterAtBottom("settled \(controller.model.tab.rawValue)", file: file, line: line)
        }
        controller.configure(snapshot: snapshot(longPath: true), copyMetadata: { _ in }, copyFileInfo: { _ in }, showInFinder: {})
        try await settle()
        try assertFits()
        let minFrame = controller.windowWillResize(window, to: CGSize(width: 10, height: 10))
        let minContent = window.contentRect(forFrameRect: CGRect(origin: .zero, size: minFrame)).size
        XCTAssertEqual(minContent, LibraryItemInfoLayout.minimumSize)
        let maxFrame = controller.windowWillResize(window, to: CGSize(width: 2000, height: 2000))
        let maxContent = window.contentRect(forFrameRect: CGRect(origin: .zero, size: maxFrame)).size
        XCTAssertLessThanOrEqual(maxContent.height, LibraryItemInfoLayout.maximumSize.height)
        XCTAssertLessThanOrEqual(maxContent.width, LibraryItemInfoLayout.maximumSize.width)
        let compactHeight = content.bounds.height
        let width = content.bounds.width
        let top = window.frame.maxY
        try await assertBeforeFit("Details → File", previousHeight: compactHeight, selecting: .file)
        try await settle()
        try assertFits()
        let expandedHeight = content.bounds.height
        let actualTop = window.frame.maxY
        XCTAssertGreaterThan(expandedHeight, compactHeight + 40, "Long file content expands only its selected tab")
        XCTAssertEqual(content.bounds.width, width, accuracy: 1)
        if window.frame.minY > (window.screen ?? screen).visibleFrame.minY + 1 {
            XCTAssertEqual(actualTop, top, accuracy: 1)
        }
        try await assertBeforeFit("File → Details", previousHeight: expandedHeight, selecting: .details)
        try await settle()
        try assertFits()
        XCTAssertEqual(content.bounds.height, compactHeight, accuracy: 1, "Returning to Details removes long File dead space")
        XCTAssertEqual(window.frame.maxY, actualTop, accuracy: 1)

        controller.model.tab = .file
        try await settle()
        controller.update(snapshot: snapshot(longPath: false))
        try await settle()
        try assertFits()
        XCTAssertLessThan(content.bounds.height, expandedHeight - 40, "Metadata refresh shrinks the selected tab naturally")
        XCTAssertEqual(controller.model.tab, .file)

        for (scheme, appearance) in [("dark", NSAppearance.Name.darkAqua), ("light", NSAppearance.Name.aqua)] {
            window.appearance = NSAppearance(named: appearance)
            for tab in LibraryItemInfoTab.allCases {
                controller.model.tab = tab
                try await settle()
                try assertFits()
                let bitmap = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: content.bounds))
                content.cacheDisplay(in: content.bounds, to: bitmap)
                let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                XCTAssertGreaterThan(png.count, 1000)
                if let path = ProcessInfo.processInfo.environment["VIDP_DESIGN_QA_DIR"] {
                    try png.write(to: URL(fileURLWithPath: path).appendingPathComponent("item-info-compact-\(scheme)-\(tab.rawValue.lowercased()).png"))
                }
                print("LIB-113 compact Info QA \(scheme) \(tab.rawValue): \(content.bounds.width) × \(content.bounds.height)")
            }
        }
        // A pathological long path scrolls after the 82%-screen/680pt cap.
        controller.model.tab = .file
        controller.update(snapshot: snapshot(longPath: true, pathComponents: 100))
        try await settle()
        try assertFits()
        XCTAssertGreaterThan(try XCTUnwrap(controller.measuredNaturalHeight), content.bounds.height + 20)
        let cappedHeight = content.bounds.height
        try await assertBeforeFit("Capped File → Details", previousHeight: cappedHeight, selecting: .details)
        try await settle()
        try assertFits()
        controller.model.tab = .file
        try await settle()
        // Close/reopen while File is tall. The preflight determines the
        // actual frame used by orderFront, before any deferred view layout.
        for pathComponents in [25, 100] {
            controller.model.tab = .file
            controller.update(snapshot: snapshot(longPath: true, pathComponents: pathComponents))
            try await settle()
            let oldFileHeight = content.bounds.height
            XCTAssertGreaterThan(oldFileHeight, compactHeight + 40)
            window.close()
            controller.prepareForPresentation(snapshot: snapshot(), copyMetadata: { _ in }, copyFileInfo: { _ in }, showInFinder: {})
            XCTAssertEqual(controller.model.tab, .details)
            let beforeOrder = window.contentRect(forFrameRect: window.frame).size
            window.orderBack(nil)
            let immediate = window.contentRect(forFrameRect: window.frame).size
            print("Info reopen previous File \(oldFileHeight): pre-order \(beforeOrder.height), immediate \(immediate.height)")
            XCTAssertEqual(beforeOrder.height, compactHeight, accuracy: 1)
            XCTAssertEqual(immediate.height, compactHeight, accuracy: 1)
            try await settle()
            try assertFits()
        }
        controller.model.tab = .file
        controller.update(snapshot: snapshot(longPath: true, pathComponents: 100))
        try await settle()
        // Preserve a manually widened panel on tab change.
        window.setContentSize(CGSize(width: min(420, (window.screen ?? screen).visibleFrame.width), height: content.bounds.height))
        controller.model.tab = .details
        try await settle()
        try assertFits()
        XCTAssertEqual(content.bounds.width, min(420, (window.screen ?? screen).visibleFrame.width), accuracy: 1)
        // Reusing the same independent window must fit newly selected records.
        controller.configure(snapshot: snapshot(title: "Another title", available: false), copyMetadata: { _ in }, copyFileInfo: { _ in }, showInFinder: {})
        try await settle()
        XCTAssertEqual(controller.model.tab, .details)
        XCTAssertEqual(window.title, "Another title Info")
        try assertFits()
    }

    @MainActor
    func testHiddenInfoPreflightMeasuresChangedDetailsAtPreservedWidth() async throws {
        guard NSScreen.main != nil else { throw XCTSkip("Native rendering requires a display") }
        let controller = LibraryItemInfoWindow()
        let window = try XCTUnwrap(controller.window)
        let content = try XCTUnwrap(window.contentView)
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.close() }
        func settle() async throws {
            for _ in 0..<20 {
                try await Task.sleep(for: .milliseconds(40))
                content.layoutSubtreeIfNeeded()
            }
        }
        controller.configure(snapshot: snapshot(longPath: true), copyMetadata: { _ in }, copyFileInfo: { _ in }, showInFinder: {})
        try await settle()
        let width = min(420, (window.screen ?? NSScreen.main!).visibleFrame.width)
        window.setContentSize(CGSize(width: width, height: content.bounds.height))
        controller.model.tab = .file
        try await settle()
        let previousFileHeight = content.bounds.height
        window.close()
        let changed = snapshot(title: Array(repeating: "New longer title", count: 10).joined(separator: " "), available: false)
        controller.prepareForPresentation(snapshot: changed, copyMetadata: { _ in }, copyFileInfo: { _ in }, showInFinder: {})
        let preflight = window.contentRect(forFrameRect: window.frame).size
        XCTAssertEqual(controller.model.tab, .details)
        XCTAssertEqual(preflight.width, width, accuracy: 1)
        XCTAssertGreaterThan(preflight.height, LibraryItemInfoLayout.minimumSize.height + 20)
        XCTAssertLessThan(preflight.height, previousFileHeight)
        window.orderBack(nil)
        XCTAssertEqual(window.contentRect(forFrameRect: window.frame).size.height, preflight.height, accuracy: 1)
        try await settle()
        XCTAssertEqual(content.bounds.height, preflight.height, accuracy: 1, "No correction after first show even when new metadata wraps")
        XCTAssertEqual(content.bounds.width, width, accuracy: 1)
        print("Info reopen changed offline title: pre-order \(preflight), settled \(content.bounds.size)")
    }

}
