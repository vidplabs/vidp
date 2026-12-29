// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import SwiftUI
import VidpLibrary
import XCTest
@testable import Vidp

final class LibraryAutoDeleteSettingsTests: XCTestCase {
    @MainActor
    func testMasterEnableConsentIsExplicitAndCancelIsDefault() {
        let alert = LibraryAutoDeleteMasterConsent.enableAlert()
        XCTAssertEqual(alert.buttons.map(\.title), ["Cancel", "Enable"])
        XCTAssertEqual(alert.buttons[0].keyEquivalent, "\r")
        XCTAssertEqual(alert.buttons[1].keyEquivalent, "")
        XCTAssertTrue(alert.buttons[1].hasDestructiveAction)
        XCTAssertTrue(alert.informativeText.contains("permanently"))
        XCTAssertTrue(alert.informativeText.contains("automatically or manually"))
        XCTAssertTrue(alert.informativeText.contains("not moved to Trash"))
        XCTAssertTrue(alert.informativeText.contains("no Undo"))
        XCTAssertFalse(LibraryAutoDeleteMasterConsent.isExplicitEnable(.alertFirstButtonReturn))
        XCTAssertFalse(LibraryAutoDeleteMasterConsent.isExplicitEnable(.abort))
        XCTAssertFalse(LibraryAutoDeleteMasterConsent.isExplicitEnable(.cancel))
        XCTAssertTrue(LibraryAutoDeleteMasterConsent.isExplicitEnable(.alertSecondButtonReturn))
    }

    @MainActor
    func testMasterUsesCompactNativeSwitchInOffAndEnabledLayouts() throws {
        _ = NSApplication.shared
        func descendants(_ view: NSView) -> [NSView] {
            view.subviews.flatMap { [$0] + descendants($0) }
        }
        var heights: [CGFloat] = []
        for enabled in [false, true] {
            let host = NSHostingView(rootView: LibraryAutoDeleteMasterControls(
                configuration: .init(enabled: enabled), isBusy: false, loadFailed: false,
                requestMasterChange: { _ in XCTFail("Measuring must not request consent") },
                saveDefaults: { _, _ in XCTFail("Measuring must not write defaults") }))
            host.frame = NSRect(x: 0, y: 0, width: 500, height: 500)
            host.layoutSubtreeIfNeeded()
            let height = host.fittingSize.height
            host.frame.size.height = height
            host.layoutSubtreeIfNeeded()
            heights.append(height)
            let nativeSwitch = try XCTUnwrap(descendants(host).compactMap { $0 as? NSSwitch }.first)
            XCTAssertEqual(nativeSwitch.controlSize, .mini)
            let parent = try XCTUnwrap(nativeSwitch.superview)
            let aligned = nativeSwitch.alignmentRect(forFrame: nativeSwitch.frame)
            XCTAssertTrue(parent.bounds.insetBy(dx: -1, dy: -1).contains(aligned),
                          "The actual native control fits its SwiftUI allocation")
            XCTAssertEqual(nativeSwitch.state, enabled ? .on : .off)
            let regularHost = NSHostingView(rootView: Toggle("Enable Auto-delete after watching", isOn: .constant(enabled))
                .toggleStyle(.switch).controlSize(.regular))
            regularHost.frame.size = regularHost.fittingSize
            regularHost.layoutSubtreeIfNeeded()
            let regular = try XCTUnwrap(descendants(regularHost).compactMap { $0 as? NSSwitch }.first)
            XCTAssertEqual(regular.controlSize, .regular)
            let smallHost = NSHostingView(rootView: Toggle("Enable Auto-delete after watching", isOn: .constant(enabled))
                .toggleStyle(.switch).controlSize(.small))
            smallHost.frame.size = smallHost.fittingSize
            smallHost.layoutSubtreeIfNeeded()
            let small = try XCTUnwrap(descendants(smallHost).compactMap { $0 as? NSSwitch }.first)
            XCTAssertEqual(small.controlSize, .small)
            // AppKit on macOS 26 reports the same fitting dimensions for
            // all three control sizes. The selected native .mini size above
            // is the invariant; newer systems may render it smaller.
            XCTAssertLessThanOrEqual(nativeSwitch.fittingSize.height, regular.fittingSize.height)
            XCTAssertLessThanOrEqual(nativeSwitch.fittingSize.height, small.fittingSize.height)
            XCTAssertLessThanOrEqual(nativeSwitch.fittingSize.width, small.fittingSize.width)
            print("Native master switch \(enabled ? "on" : "off"): mini \(nativeSwitch.fittingSize), small \(small.fittingSize), regular \(regular.fittingSize), control allocation \(aligned.size)")
        }
        XCTAssertGreaterThan(heights[1], heights[0], "Global timing options only occupy space when enabled")
        if let directory = ProcessInfo.processInfo.environment["VIDP_DESIGN_QA_DIR"] {
            for (width, compact) in [(760.0, false), (492.0, true)] {
                let host = NSHostingController(rootView: LibraryAutoDeleteMasterControls(
                    configuration: .init(enabled: true), isBusy: false, loadFailed: false, compact: compact,
                    requestMasterChange: { _ in XCTFail("Rendering does not change master") },
                    saveDefaults: { _, _ in XCTFail("Rendering does not write defaults") })
                    .padding(.horizontal, LibraryEmbeddedSettingsLayout.rowHorizontalInset)
                    .padding(.vertical, LibraryEmbeddedSettingsLayout.rowVerticalInset)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(LibraryV2Theme.surface(.dark)).environment(\.colorScheme, .dark))
                let proposal = CGSize(width: width, height: 10_000)
                host.view.frame = CGRect(origin: .zero, size: CGSize(width: width, height: host.sizeThatFits(in: proposal).height))
                host.view.layoutSubtreeIfNeeded()
                let bitmap = try XCTUnwrap(host.view.bitmapImageRepForCachingDisplay(in: host.view.bounds))
                host.view.cacheDisplay(in: host.view.bounds, to: bitmap)
                let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                XCTAssertGreaterThan(png.count, 1000)
                try png.write(to: URL(fileURLWithPath: directory).appendingPathComponent("settings-timing-\(Int(width)).png"))
            }
        }
    }

    @MainActor
    func testGlobalDefaultsUseExactApprovedNativePickerChoices() {
        XCTAssertEqual(LibraryAutoDeleteMasterControls.delayChoices, [1, 6, 12, 24, 48, 72, 168])
        XCTAssertEqual(LibraryAutoDeleteMasterControls.retainedChoices, Array(1...5))
        XCTAssertTrue(LibraryAutoDeleteMasterControls.canApplyDefaults(delayHours: 24, retainedEpisodes: 1))
        XCTAssertTrue(LibraryAutoDeleteMasterControls.canApplyDefaults(delayHours: 168, retainedEpisodes: 5))
        XCTAssertFalse(LibraryAutoDeleteMasterControls.canApplyDefaults(delayHours: 720, retainedEpisodes: 1))
        XCTAssertFalse(LibraryAutoDeleteMasterControls.canApplyDefaults(delayHours: 25, retainedEpisodes: 1))
        XCTAssertFalse(LibraryAutoDeleteMasterControls.canApplyDefaults(delayHours: 24, retainedEpisodes: 6))
        XCTAssertEqual(LibraryAutoDeleteMasterControls.delayTitle(1), "1 hour")
        XCTAssertEqual(LibraryAutoDeleteMasterControls.delayTitle(24), "24 hours")
        XCTAssertEqual(LibraryAutoDeleteMasterControls.delayTitle(25), "25 hours (current)")
        XCTAssertEqual(LibraryAutoDeleteMasterControls.retainedTitle(1), "1")
        XCTAssertEqual(LibraryAutoDeleteMasterControls.retainedTitle(6), "6 (current)")
    }

    @MainActor
    func testOptInSectionFollowsRealEntriesAndCancelActionsNeverDeleteFiles() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("QA Videos")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let movie = folder.appendingPathComponent("QA Example (2024).mkv")
        try Data(repeating: 0x7D, count: 1_100_000).write(to: movie)
        let store = LibraryFolderStore(databaseURL: root.appendingPathComponent("Library.sqlite"))
        try await store.add(folder)
        _ = try await store.scan()
        let scanner = LibraryScanActions(store: store)

        let defaultConfiguration = try await store.autoDeleteConfiguration()
        XCTAssertFalse(defaultConfiguration.enabled)
        XCTAssertEqual(defaultConfiguration.delayHours, 24)
        XCTAssertEqual(defaultConfiguration.retainedEpisodes, 1)
        let defaultEntries = try await store.autoDeleteEntries()
        XCTAssertTrue(defaultEntries.isEmpty, "No rule or pending entry exists by default")
        let disabledCandidate = try await store.autoDeleteCandidate(path: movie.path)
        XCTAssertNil(disabledCandidate, "Master OFF must prevent per-title enrollment")
        let fixture = EmbeddedSettingsFixture(scanner: scanner)
        defer { fixture.window.close() }
        await fixture.load()
        let folderIDs = Set(try await store.folders().map(\.id))
        let baselineHeight = try await fixture.awaitDocument(folders: folderIDs, autoDeleteIDs: [], masterEnabled: false)
        let hostFrame = fixture.window.frame

        // This simulates the Settings callback after the explicit native
        // enable confirmation. It never invokes a real alert or user data.
        try await scanner.setAutoDeleteMasterEnabled(true)
        let enabledConfiguration = try await store.autoDeleteConfiguration()
        XCTAssertTrue(enabledConfiguration.enabled)
        XCTAssertEqual(scanner.revision, 1)
        let masterOnlyEntries = try await store.autoDeleteEntries()
        XCTAssertTrue(masterOnlyEntries.isEmpty, "Master opt-in alone must not enroll anything")
        let loadedCandidate = try await store.autoDeleteCandidate(path: movie.path)
        let candidate = try XCTUnwrap(loadedCandidate)
        try await store.enableAutoDelete(candidate)
        let enabledCandidate = try await store.autoDeleteCandidate(path: movie.path)
        XCTAssertTrue(try XCTUnwrap(enabledCandidate).enabled)
        let rows = try await store.indexedVideos()
        let movieID = try XCTUnwrap(rows.first).id

        // A real session writes canonical checkpoints for the exact indexed
        // file. Its preferences and database are isolated from the app.
        let suite = "vidp.autodelete.settings.qa." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let playback = LibraryPlaybackSession(defaults: defaults, databaseURL: root.appendingPathComponent("Library.sqlite"))
        func checkpoint(_ position: Double) async {
            playback.savePosition(path: movie.path, position: position, duration: 1000)
            await withCheckedContinuation { continuation in
                playback.flush { continuation.resume() }
            }
        }
        let eligibilityTime = Date(timeIntervalSince1970: 2_000_000_000)
        await checkpoint(100)
        _ = try await store.recomputeAutoDelete(now: eligibilityTime)
        let midplay = try await store.autoDeleteEntries()
        let notScheduled = try XCTUnwrap(midplay.first)
        XCTAssertEqual(midplay.count, 1)
        XCTAssertTrue(notScheduled.isRule)
        XCTAssertEqual(notScheduled.detail, "Not scheduled · Deletes 24 hours after it is watched and eligible")
        let unscheduledGroup = try XCTUnwrap(LibraryAutoDeleteSettingsSection.groupedEntries(midplay).first)
        XCTAssertEqual(unscheduledGroup.actionEntries, [notScheduled])
        XCTAssertEqual(LibraryAutoDeleteSettingsSection.actionTitle(for: notScheduled), "Disable rule")
        let unscheduledGeneration = fixture.data.generation
        _ = await fixture.data.refresh()
        let unscheduledHeight = try await fixture.awaitDocument(after: unscheduledGeneration, folders: folderIDs,
            autoDeleteIDs: [notScheduled.id], masterEnabled: true) { $0 > baselineHeight + 48 }
        XCTAssertEqual(fixture.window.frame, hostFrame)
        try fixture.scrollAndCapture("settings-movie-not-scheduled.png", fraction: 0.5)

        // The native rule row changes only after the canonical watched
        // checkpoint is recorded and the exact file becomes eligible.
        await checkpoint(950)
        _ = try await store.recomputeAutoDelete(now: eligibilityTime)
        let entries = try await store.autoDeleteEntries()
        let rule = try XCTUnwrap(entries.first(where: { $0.isRule }))
        let pending = try XCTUnwrap(entries.first(where: { !$0.isRule }))
        XCTAssertNotEqual(rule.id, pending.id)
        XCTAssertEqual(rule.detail, "", "The exact path and actual pending deadline identify the scheduled movie")
        let expectedDue = eligibilityTime.addingTimeInterval(86_400).formatted(date: .abbreviated, time: .shortened)
        XCTAssertEqual(pending.detail, "Due \(expectedDue) · waits until playback and scanning are idle")
        let groups = LibraryAutoDeleteSettingsSection.groupedEntries(entries)
        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(groups.first?.rule, rule)
        XCTAssertEqual(groups.first?.pending, [pending])
        XCTAssertEqual(pending.ruleID, rule.id)
        XCTAssertNil(groups.first?.pendingTitle(for: pending), "Movie title is shown only once; its due status stays under the rule")
        XCTAssertEqual(groups.first?.actionEntries, [pending], "A queued movie has exactly one Cancel pending action")
        XCTAssertFalse(try XCTUnwrap(groups.first).showsRuleAction)
        XCTAssertEqual(groups.first?.combinedMoviePending, pending, "Movie pending action shares the complete centered title/path row")

        let activeGeneration = fixture.data.generation
        _ = await fixture.data.refresh()
        let activeHeight = try await fixture.awaitDocument(after: activeGeneration, folders: folderIDs,
            autoDeleteIDs: Set(entries.map(\.id)), masterEnabled: true) {
            $0 > baselineHeight + 48 && abs($0 - unscheduledHeight) <= 24
        }
        XCTAssertLessThanOrEqual(abs(activeHeight - unscheduledHeight), 24,
            "The pending status replaces the rule status in one compact native movie row")
        try fixture.scrollAndCapture("settings-movie-pending.png", fraction: 0.5)
        XCTAssertEqual(fixture.window.frame, hostFrame, "Auto-delete settings cannot resize the main host")

        var routed: [String] = []
        let management = LibraryAutoDeleteSettingsSection(entries: entries, isBusy: false, loadFailed: false) {
            routed.append($0)
        }
        XCTAssertEqual(LibraryAutoDeleteSettingsSection.actionTitle(for: rule), "Disable rule")
        XCTAssertEqual(LibraryAutoDeleteSettingsSection.actionTitle(for: pending), "Cancel pending")
        XCTAssertEqual(LibraryAutoDeleteSettingsSection.actionAccessibilityLabel(for: rule), "Disable rule for \(rule.title), \((movie.standardizedFileURL.resolvingSymlinksInPath().path as NSString).abbreviatingWithTildeInPath)")
        XCTAssertEqual(LibraryAutoDeleteSettingsSection.actionAccessibilityLabel(for: pending), "Cancel pending and disable auto-delete for \(pending.title), \((movie.standardizedFileURL.resolvingSymlinksInPath().path as NSString).abbreviatingWithTildeInPath)")
        management.cancelEntry(pending)
        management.cancelEntry(rule)
        XCTAssertEqual(routed, [pending.id], "Hidden movie-rule action cannot route a second action")
        LibraryAutoDeleteSettingsSection(entries: entries, isBusy: true, loadFailed: false) {
            routed.append($0)
        }.cancelEntry(rule)
        LibraryAutoDeleteSettingsSection(entries: entries, isBusy: false, loadFailed: true) {
            routed.append($0)
        }.cancelEntry(pending)
        XCTAssertEqual(routed, [pending.id], "Busy and stale-error rows cannot route cancellation")

        // Changing both defaults is atomic and does not move an existing
        // pending due date. The row detail contains the persisted deadline.
        try await scanner.setAutoDeleteDefaults(delayHours: 48, retainedEpisodes: 2)
        let changed = try await store.autoDeleteConfiguration()
        XCTAssertEqual(changed.delayHours, 48)
        XCTAssertEqual(changed.retainedEpisodes, 2)
        XCTAssertEqual(scanner.revision, 2)
        let afterDefaults = try await store.autoDeleteEntries()
        XCTAssertEqual(afterDefaults.first(where: { $0.id == pending.id })?.detail, pending.detail)

        try await scanner.cancelAutoDelete(pending.id)
        let afterPending = try await store.autoDeleteEntries()
        XCTAssertTrue(afterPending.isEmpty, "Cancel pending atomically disables this movie's rule")
        let optOut = try await store.autoDeleteCandidate(path: movie.path)
        XCTAssertEqual(optOut?.enabled, false)
        try await store.setWatched([movieID], watched: true)
        let noReschedule = try await store.autoDeleteEntries()
        XCTAssertTrue(noReschedule.isEmpty, "Another watched write must not reschedule a canceled movie")
        XCTAssertEqual(scanner.revision, 3)
        XCTAssertFalse(scanner.isScanning)
        XCTAssertTrue(FileManager.default.fileExists(atPath: movie.path))

        // A movie with only a rule and no pending deletion still presents
        // Disable rule as its sole action.
        try await store.setWatched([movieID], watched: false)
        let fresh = try await store.autoDeleteCandidate(path: movie.path)
        try await store.enableAutoDelete(XCTUnwrap(fresh))
        let onlyRule = try await store.autoDeleteEntries()
        let single = try XCTUnwrap(onlyRule.first)
        let singleGroup = try XCTUnwrap(LibraryAutoDeleteSettingsSection.groupedEntries(onlyRule).first)
        XCTAssertEqual(singleGroup.actionEntries, [single])
        XCTAssertTrue(singleGroup.showsRuleAction)
        XCTAssertEqual(single.detail, "Not scheduled · Deletes 48 hours after it is watched and eligible")
        try await scanner.cancelAutoDelete(single.id)
        let afterRule = try await store.autoDeleteEntries()
        XCTAssertTrue(afterRule.isEmpty)
        XCTAssertEqual(scanner.revision, 4)
        XCTAssertFalse(scanner.isScanning)

        // Re-enroll the real synthetic movie, schedule another future pending
        // deletion, and turn the master OFF. Both rows disappear atomically.
        try await store.setWatched([movieID], watched: true)
        let reenrollment = try await store.autoDeleteCandidate(path: movie.path)
        try await store.enableAutoDelete(XCTUnwrap(reenrollment))
        let armedAgain = try await store.autoDeleteCandidate(path: movie.path)
        XCTAssertTrue(try XCTUnwrap(armedAgain).enabled)
        let reenrolledRows = try await store.autoDeleteEntries()
        XCTAssertEqual(reenrolledRows.count, 2)
        try await scanner.setAutoDeleteMasterEnabled(false)
        let afterMasterOff = try await store.autoDeleteConfiguration()
        XCTAssertFalse(afterMasterOff.enabled)
        let cleared = try await store.autoDeleteEntries()
        XCTAssertTrue(cleared.isEmpty)
        let blockedAgain = try await store.autoDeleteCandidate(path: movie.path)
        XCTAssertNil(blockedAgain)
        XCTAssertEqual(scanner.revision, 5)
        XCTAssertTrue(FileManager.default.fileExists(atPath: movie.path), "Cancellation/disable never moves or deletes the file")

        _ = await fixture.data.refresh()
        let finalHeight = try await fixture.awaitDocument(folders: folderIDs, autoDeleteIDs: [], masterEnabled: false) { abs($0 - baselineHeight) <= 3 }
        XCTAssertEqual(finalHeight, baselineHeight, accuracy: 3,
                       "After OFF, actual entry rows disappear from the scroll document")
        XCTAssertEqual(fixture.window.frame, hostFrame)

        try await scanner.setAutoDeleteMasterEnabled(true)
        let afterMasterOn = try await store.autoDeleteEntries()
        XCTAssertTrue(afterMasterOn.isEmpty, "Re-enabling must not resurrect canceled rules or pending deletions")
        XCTAssertEqual(scanner.revision, 6)
        XCTAssertFalse(scanner.isScanning)
    }

    @MainActor
    func testGroupedSettingsKeepSameTitleMoviesIndependentAndNestSeriesEpisodes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vidp-auto-delete-groups-" + UUID().uuidString)
        let folder = root.appendingPathComponent("QA Media")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = ["A/QA Movie (2024).mkv", "B/QA Movie (2024).mkv",
                     "QA Series/Season 01/QA Series S01E01.mkv",
                     "QA Series/Season 01/QA Series S01E02.mkv",
                     "QA Series/Season 01/QA Series S01E03.mkv"]
        let files = paths.map { folder.appendingPathComponent($0) }
        for (index, file) in files.enumerated() {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: UInt8(31 + index), count: 1_100_000 + index).write(to: file)
        }
        let store = LibraryFolderStore(databaseURL: root.appendingPathComponent("Library.sqlite"))
        try await store.add(folder); _ = try await store.scan()
        try await store.setAutoDeleteMasterEnabled(true)
        for file in [files[0], files[1], files[2]] {
            let candidate = try await store.autoDeleteCandidate(path: file.path)
            try await store.enableAutoDelete(XCTUnwrap(candidate))
        }
        let unscheduledEntries = try await store.autoDeleteEntries()
        let unscheduledMovies = unscheduledEntries.filter { !$0.isSeries }
        XCTAssertEqual(unscheduledMovies.count, 2)
        XCTAssertEqual(Set(unscheduledMovies.compactMap(\.moviePath)), Set(files.prefix(2).map { $0.standardizedFileURL.resolvingSymlinksInPath().path }))
        XCTAssertEqual(Set(unscheduledMovies.compactMap(LibraryAutoDeleteSettingsSection.movieLocation)).count, 2)
        XCTAssertEqual(Set(unscheduledMovies.map(LibraryAutoDeleteSettingsSection.actionAccessibilityLabel)).count, 2)
        let unscheduledSeries = try XCTUnwrap(unscheduledEntries.first { $0.isSeries })
        XCTAssertTrue(unscheduledSeries.isRule)
        XCTAssertEqual(unscheduledSeries.detail, "No episodes scheduled · 24-hour delay starts once watched and eligible · Retain 1 completed episode until the watched local sequence reaches its last episode")
        XCTAssertEqual(LibraryAutoDeleteSettingsSection.groupedEntries(unscheduledEntries).first { $0.id == unscheduledSeries.id }?.actionEntries, [unscheduledSeries])
        let rows = try await store.indexedVideos()
        let eligibility = Date(timeIntervalSince1970: 2_000_000_000)
        try await store.setWatched(rows.map(\.id), watched: true, now: eligibility)
        let entries = try await store.autoDeleteEntries()
        let groups = LibraryAutoDeleteSettingsSection.groupedEntries(entries)
        XCTAssertEqual(groups.count, 3)
        let movies = groups.filter { $0.pending.allSatisfy { $0.episodeLabel == nil } }
        XCTAssertEqual(movies.count, 2)
        XCTAssertEqual(movies[0].rule?.title, movies[1].rule?.title)
        XCTAssertNotEqual(movies[0].id, movies[1].id, "Identical display titles are not identity")
        XCTAssertEqual(Set(movies.compactMap { $0.rule?.moviePath }), Set(files.prefix(2).map { $0.standardizedFileURL.resolvingSymlinksInPath().path }))
        XCTAssertEqual(Set(movies.flatMap(\.pending).map(LibraryAutoDeleteSettingsSection.actionAccessibilityLabel)).count, 2)
        for movie in movies {
            XCTAssertEqual(movie.pending.count, 1)
            XCTAssertEqual(movie.actionEntries, movie.pending)
            let pending = try XCTUnwrap(movie.pending.first)
            XCTAssertNil(movie.pendingTitle(for: pending))
            XCTAssertEqual(pending.ruleID, movie.id)
            XCTAssertEqual(pending.moviePath, movie.rule?.moviePath)
            XCTAssertEqual(LibraryAutoDeleteSettingsSection.movieLocation(for: pending),
                           movie.rule.flatMap(LibraryAutoDeleteSettingsSection.movieLocation))
            XCTAssertTrue(pending.detail.contains("Due"))
        }
        let series = try XCTUnwrap(groups.first { $0.pending.contains { $0.episodeLabel != nil } })
        XCTAssertEqual(series.pending.count, 3)
        XCTAssertEqual(series.pending.compactMap { series.pendingTitle(for: $0) },
                       ["Season 1 · Episode 1", "Season 1 · Episode 2", "Season 1 · Episode 3"])
        XCTAssertTrue(series.pending.allSatisfy { $0.ruleID == series.id && $0.moviePath == nil })
        XCTAssertNil(unscheduledSeries.moviePath)
        XCTAssertEqual(series.actionEntries, [try XCTUnwrap(series.rule)] + series.pending)
        XCTAssertTrue(series.showsRuleAction)
        XCTAssertNil(series.combinedMoviePending, "Series pending actions remain nested independent episode rows")
        XCTAssertEqual(series.rule?.detail, "Future requests: 24-hour delay starts once watched and eligible · Retain 1 completed episode until the watched local sequence reaches its last episode")
        let due = eligibility.addingTimeInterval(86_400).formatted(date: .abbreviated, time: .shortened)
        XCTAssertTrue(series.pending.allSatisfy { $0.detail == "Due \(due) · waits until playback and scanning are idle" })

        var routed: [String] = []
        let section = LibraryAutoDeleteSettingsSection(entries: entries, isBusy: false, loadFailed: false) { routed.append($0) }
        let cancelEpisode = try XCTUnwrap(series.pending.first)
        section.cancelEntry(cancelEpisode)
        XCTAssertEqual(routed, [cancelEpisode.id])
        // Measure the real native hosting layout at the Settings minimum
        // width, without presenting or activating an app or any alert.
        func naturalHeight(_ entries: [LibraryAutoDeleteEntry]) -> CGFloat {
            let host = NSHostingController(rootView: LibraryAutoDeleteSettingsSection(entries: entries,
                isBusy: false, loadFailed: false, cancel: { _ in }))
            let proposal = CGSize(width: 530 - 2 * LibraryEmbeddedSettingsLayout.compactInset, height: 10_000)
            let initial = host.sizeThatFits(in: proposal)
            host.view.frame = CGRect(origin: .zero, size: CGSize(width: proposal.width, height: initial.height))
            host.view.layoutSubtreeIfNeeded()
            return host.sizeThatFits(in: proposal).height
        }
        let before = naturalHeight(entries)
        // Render the actual pending heading, movie rows and nested series
        // episodes at both approved form widths. The group uses one shared
        // horizontal inset, not a second inset on individual rule rows.
        if let directory = ProcessInfo.processInfo.environment["VIDP_DESIGN_QA_DIR"] {
            for (name, snapshot) in [("not-scheduled", unscheduledEntries), ("pending", entries)] {
              for width: CGFloat in [760, 492] {
                let host = NSHostingController(rootView: LibraryAutoDeleteSettingsSection(entries: snapshot,
                    isBusy: false, loadFailed: false, cancel: { _ in })
                    .padding(.vertical, LibraryEmbeddedSettingsLayout.rowVerticalInset)
                    .background(LibraryV2Theme.surface(.dark))
                    .environment(\.colorScheme, .dark))
                let proposal = CGSize(width: width, height: 10_000)
                let height = host.sizeThatFits(in: proposal).height
                let size = CGSize(width: width, height: height)
                host.view.frame = CGRect(origin: .zero, size: size)
                host.view.layoutSubtreeIfNeeded()
                let bitmap = try XCTUnwrap(host.view.bitmapImageRepForCachingDisplay(in: host.view.bounds))
                host.view.cacheDisplay(in: host.view.bounds, to: bitmap)
                let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                XCTAssertGreaterThan(png.count, 1000)
                try png.write(to: URL(fileURLWithPath: directory).appendingPathComponent("settings-\(name)-\(Int(width)).png"))
              }
            }
        }
        try await store.cancelAutoDelete(cancelEpisode.id)
        let afterCancel = try await store.autoDeleteEntries()
        let updated = LibraryAutoDeleteSettingsSection.groupedEntries(afterCancel)
        XCTAssertEqual(updated.first { $0.id == series.id }?.pending.count, 2)
        XCTAssertEqual(updated.count, 3, "Cancel an episode retains all parent rules")
        let seriesCandidate = try await store.autoDeleteCandidate(path: files[2].path)
        XCTAssertEqual(seriesCandidate?.enabled, true)
        XCTAssertLessThan(naturalHeight(afterCancel), before, "Removing a nested episode refits the Settings document")
        try await store.cancelAutoDelete(series.id)
        let afterDisable = try await store.autoDeleteEntries()
        XCTAssertEqual(LibraryAutoDeleteSettingsSection.groupedEntries(afterDisable).count, 2)
        XCTAssertTrue(afterDisable.allSatisfy { $0.ruleID != series.id })
        XCTAssertTrue(files.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
    }

}
