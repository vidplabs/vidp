// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import SwiftUI
import VidpLibrary
import XCTest
@testable import Vidp

final class LibraryV2RenderingTests: XCTestCase {
    @MainActor
    private func capture(_ view: NSView, name: String) throws {
        view.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        XCTAssertGreaterThan(data.count, 1000)
        if let path = ProcessInfo.processInfo.environment["VIDP_DESIGN_QA_DIR"] {
            try data.write(to: URL(fileURLWithPath: path).appendingPathComponent(name + ".png"))
        }
    }

    @MainActor
    private func render<V: View>(_ view: V, width: CGFloat, height: CGFloat, mode: ColorScheme, name: String) async throws {
        let host = NSHostingView(rootView: view.frame(width: width, height: height)
            .environment(\.colorScheme, mode))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: mode == .dark ? .darkAqua : .aqua)
        window.contentView = host
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(80))
        try capture(host, name: name)
    }

    @MainActor
    func testDetailFactsAlignShortColumnsWithEllipsizedValues() throws {
        func field(_ text: String, color: Color) -> some View {
            LibraryDetailFacts.factValue(text, scheme: .dark)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(color)
        }
        let grid = LazyVGrid(columns: LibraryDetailFacts.columns(windowWidth: 1220),
                             alignment: .leading, spacing: 12) {
            field("Audio: English", color: Color(red: 1, green: 0, blue: 0))
            field("Subtitles: English, Hindi, French, Spanish, Japanese, Mandarin Chinese, Italian, Portuguese", color: Color(red: 0, green: 1, blue: 0))
            field("File: MKV", color: Color(red: 0, green: 0, blue: 1))
        }
        .frame(width: 520, height: 150, alignment: .topLeading)
        .background(.black)
        let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(ImageRenderer(content: grid).cgImage))
        func coloredRows(x: Int, channel: Int) -> [Int] {
            (0..<bitmap.pixelsHigh).filter { y in
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { return false }
                let values = [color.redComponent, color.greenComponent, color.blueComponent]
                return values[channel] > 0.7 && values.enumerated().allSatisfy { $0.offset == channel || $0.element < 0.3 }
            }
        }
        let audio = coloredRows(x: 140, channel: 0)
        let subtitles = coloredRows(x: 326, channel: 1)
        let file = coloredRows(x: 514, channel: 2)
        XCTAssertNotNil(audio.first)
        XCTAssertNotNil(subtitles.first)
        XCTAssertNotNil(file.first)
        XCTAssertEqual(audio.first, subtitles.first)
        XCTAssertEqual(file.first, subtitles.first)
        XCTAssertEqual(subtitles.count, audio.count, "Overflowing subtitles stay exactly one line")
        XCTAssertEqual(subtitles.count, file.count)
        XCTAssertEqual(LibraryDetailFacts.columns(windowWidth: 760).count, 1)
        XCTAssertEqual(LibraryDetailFacts.columns(windowWidth: 899).count, 1)
        XCTAssertEqual(LibraryDetailFacts.columns(windowWidth: 900).count, 3)
        XCTAssertEqual(LibraryDetailFacts.columns(windowWidth: 1220).map(\.spacing), [40, 40, 40])
    }

    @MainActor
    func testUnifiedDetailFactsRenderAndPreserveKnownFields() async throws {
        let movieFile = LibraryDisplayMetadata.fileInfo(relativePath: "Example Movie.mkv", fileSize: 2_400_000_000, folderPath: "/Volumes/QA")
        let episodeFile = LibraryDisplayMetadata.fileInfo(relativePath: "Show/Season 1/Episode.mp4", fileSize: 1_234_567, folderPath: "/Volumes/QA")
        let tracks = LibraryTrackDetails(audio: ["English", "Hindi"], subtitles: ["English", "French", "Spanish", "Japanese", "Mandarin Chinese", "Italian", "Portuguese"])
        for file in [movieFile, episodeFile] {
            XCTAssertEqual(LibraryDetailFacts.fields(fileInfo: file, tracks: tracks), [
                .init(label: "Audio", value: "English, Hindi"),
                .init(label: "Subtitles", value: tracks.subtitles.joined(separator: ", ")),
                .init(label: "File", value: file.joined(separator: " · "))
            ])
        }
        XCTAssertEqual(LibraryDetailFacts.fields(fileInfo: ["MP4", "/Volumes/QA"], tracks: nil),
                       [.init(label: "File", value: "MP4 · /Volumes/QA")])
        XCTAssertEqual(LibraryDetailFacts.fields(fileInfo: [], tracks: .init(audio: [], subtitles: ["English"])),
                       [.init(label: "Subtitles", value: "English")])
        XCTAssertTrue(LibraryDetailFacts.fields(fileInfo: [], tracks: nil).isEmpty)

        for (name, file) in [("movie", movieFile), ("episode", episodeFile)] {
            for windowWidth: CGFloat in [1220, 760] {
                let inset = LibrarySpacing.contentInset(forWindowWidth: windowWidth)
                let contentWidth = windowWidth - 220
                let component = LibraryDetailFacts(fileInfo: file, tracks: tracks)
                    .environment(\.libraryWindowWidth, windowWidth)
                    .environment(\.libraryContentInset, inset)
                try await render(component, width: contentWidth, height: 260, mode: .dark,
                                 name: "unified-detail-\(name)-\(Int(windowWidth))")
            }
        }
    }

    @MainActor
    func testUnifiedDetailFactsSingleLineAtWideAndNarrowWidths() async throws {
        let longLanguages = Array(repeating: ["English", "Hindi", "French", "Spanish", "Japanese", "Mandarin Chinese", "Portuguese"], count: 4).flatMap { $0 }
        let longPath = "/Volumes/QA/" + Array(repeating: "very-long-containing-folder", count: 10).joined(separator: "/")
        let longFile = ["MKV", "2.4 GB", longPath]
        let longTracks = LibraryTrackDetails(audio: longLanguages, subtitles: longLanguages.reversed())
        let shortTracks = LibraryTrackDetails(audio: ["English"], subtitles: ["Hindi"])
        let fullFields = LibraryDetailFacts.fields(fileInfo: longFile, tracks: longTracks)
        XCTAssertEqual(fullFields.map(\.value), [longLanguages.joined(separator: ", "),
                                                 longTracks.subtitles.joined(separator: ", "),
                                                 longFile.joined(separator: " · ")],
                       "Presentation never pre-truncates the full tooltip/accessibility value")
        for windowWidth: CGFloat in [1220, 760] {
            let width = windowWidth - 220
            let inset = LibrarySpacing.contentInset(forWindowWidth: windowWidth)
            let short = LibraryDetailFacts(fileInfo: ["MKV", "2.4 GB", "/QA"], tracks: shortTracks)
                .environment(\.libraryWindowWidth, windowWidth)
                .environment(\.libraryContentInset, inset)
                .frame(width: width)
            let overflowing = LibraryDetailFacts(fileInfo: longFile, tracks: longTracks)
                .environment(\.libraryWindowWidth, windowWidth)
                .environment(\.libraryContentInset, inset)
                .frame(width: width)
            let shortImage = try XCTUnwrap(ImageRenderer(content: short).cgImage)
            let longImage = try XCTUnwrap(ImageRenderer(content: overflowing).cgImage)
            XCTAssertEqual(longImage.height, shortImage.height, "Long values must not increase row height at \(windowWidth)pt")
            XCTAssertEqual(longImage.width, shortImage.width)
            for mode in [ColorScheme.dark, .light] {
                try await render(overflowing, width: width, height: 160, mode: mode,
                                 name: "detail-ellipsized-\(Int(windowWidth))-\(mode == .dark ? "dark" : "light")")
            }
        }

        // Actual shared value rendering at a width where a short value fits
        // is identical to ordinary one-line text (no unnecessary ellipsis).
        let short = "English"
        let value = LibraryDetailFacts.factValue(short, scheme: .dark).frame(width: 160, alignment: .leading)
        let reference = Text(short).font(.system(size: 12))
            .foregroundStyle(LibraryV2Theme.secondary(.dark))
            .frame(width: 160, alignment: .leading)
        let actual = NSBitmapImageRep(cgImage: try XCTUnwrap(ImageRenderer(content: value).cgImage))
        let expected = NSBitmapImageRep(cgImage: try XCTUnwrap(ImageRenderer(content: reference).cgImage))
        XCTAssertEqual(actual.representation(using: .png, properties: [:]), expected.representation(using: .png, properties: [:]))
    }

    @MainActor
    func testArtworkHoverMagnifiesOnlyInsideFixedAperture() throws {
        func specimen(hovered: Bool, reduceMotion: Bool, size: CGSize) -> some View {
            VStack(spacing: 8) {
                LibraryArtworkViewport(size: size, hovered: hovered, reduceMotion: reduceMotion) {
                    ZStack {
                        Color(red: 1, green: 0, blue: 0)
                        Color.white.frame(width: 2, height: 20).offset(x: 64)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay(alignment: .topLeading) {
                    Color(red: 0, green: 1, blue: 0).frame(width: 16, height: 10).padding(10)
                }
                Color(red: 0, green: 0, blue: 1).frame(width: size.width, height: 36)
            }
            .padding(8).background(.black)
        }
        for size in [LibraryHomeLayout.posterCard, LibraryHomeLayout.continueCard] {
            func bitmap(_ hovered: Bool, _ motion: Bool) throws -> NSBitmapImageRep {
                let renderer = ImageRenderer(content: specimen(hovered: hovered, reduceMotion: motion, size: size))
                renderer.scale = 4
                return NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
            }
            let normal = try bitmap(false, false)
            let hover = try bitmap(true, false)
            let reduced = try bitmap(true, true)
            XCTAssertEqual(normal.pixelsWide, hover.pixelsWide)
            XCTAssertEqual(normal.pixelsHigh, hover.pixelsHigh)
            // At the top, outer margin, stationary overlay, and external
            // label, every pixel remains identical to the unhovered specimen.
            func crop(_ bitmap: NSBitmapImageRep, _ rect: CGRect) throws -> Data {
                let cg = try XCTUnwrap(bitmap.cgImage)
                return try XCTUnwrap(NSBitmapImageRep(cgImage: try XCTUnwrap(cg.cropping(to: rect)))
                    .representation(using: .png, properties: [:]))
            }
            let width = CGFloat(normal.pixelsWide), height = CGFloat(normal.pixelsHigh)
            let regions = [
                CGRect(x: 0, y: 0, width: width, height: 32),
                CGRect(x: 0, y: 32, width: 32, height: height - 32),
                CGRect(x: 72, y: 72, width: 64, height: 40),
                CGRect(x: 0, y: (size.height + 16) * 4, width: width, height: 36 * 4)
            ]
            for region in regions { XCTAssertEqual(try crop(normal, region), try crop(hover, region)) }
            let all = CGRect(x: 0, y: 0, width: width, height: height)
            XCTAssertNotEqual(try crop(normal, all), try crop(hover, all), "Embedded artwork actually zooms")
            XCTAssertEqual(try crop(normal, all), try crop(reduced, all), "Reduce Motion leaves geometry unchanged")
        }
    }

    @MainActor
    func testUnfilledCardSlotAndPlayFirstPlaybackStrip() throws {
        for mode: ColorScheme in [.dark, .light] {
            let glyphColor = LibraryV2Theme.primary(mode).opacity(0.85)
            for (symbol, pointSize) in [("ellipsis", 15.0), ("film", 13.0), ("tv", 13.0)] {
                let renderer = ImageRenderer(content: LibraryCardSlotIcon(symbol: symbol, pointSize: pointSize, foreground: glyphColor))
                renderer.scale = 4
                let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
                XCTAssertEqual(bitmap.pixelsWide, 96)
                XCTAssertEqual(bitmap.pixelsHigh, 80)
                // Corners are completely transparent, not a visible scrim.
                for point in [(4, 4), (92, 4), (4, 76), (92, 76)] {
                    XCTAssertLessThan(try XCTUnwrap(bitmap.colorAt(x: point.0, y: point.1)).alphaComponent, 0.01)
                }
            }
        }
        let renderer = ImageRenderer(content: LibraryWidePlaybackStrip(progress: 0.5, playbackTime: "18m left", unavailable: false))
        renderer.scale = 4
        let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
        XCTAssertEqual(bitmap.pixelsHigh, 88)
        XCTAssertLessThan(try XCTUnwrap(bitmap.colorAt(x: 4, y: 4)).alphaComponent, 0.01)
        // Play glyph is taller than, and precedes, the four-point track.
        let heights = (0..<bitmap.pixelsWide).map { x in
            (0..<bitmap.pixelsHigh).filter { y in (bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.5 }.count
        }
        let trackPixels = Int(LibraryCardProgressTrack.height * renderer.scale)
        let firstPlay = try XCTUnwrap(heights.firstIndex(where: { $0 > trackPixels + 2 }))
        let trackStart = try XCTUnwrap((firstPlay..<heights.count).first(where: { x in
            x + 60 < heights.count && heights[x...x+60].allSatisfy { $0 > 5 && $0 <= trackPixels + 1 }
        }))
        XCTAssertLessThan(firstPlay, trackStart)
        XCTAssertGreaterThanOrEqual(firstPlay, 8 * 4)
        let noTrack = ImageRenderer(content: LibraryWidePlaybackStrip(progress: nil, playbackTime: "18m left", unavailable: false))
        noTrack.scale = 4
        let runtime = try XCTUnwrap(noTrack.cgImage)
        XCTAssertEqual(runtime.height, bitmap.pixelsHigh)
        XCTAssertEqual(bitmap.pixelsWide - runtime.width, (36 + 6) * 4, "Only the exact 36pt progress and its 6pt gap are removed when no progress exists")
    }

    @MainActor
    func testWidePlaybackLabelsUseNormalSystemFontWithoutTabularDigits() throws {
        // The entire shared strip should render identically to native
        // proportional system text, keeping its existing controls and insets.
        func reference(progress: Double?, playbackTime: String?, unavailable: Bool) -> some View {
            HStack(spacing: 6) {
                if unavailable {
                    Image(systemName: "externaldrive.badge.xmark").font(.system(size: 12))
                    Text("Unavailable").font(.system(size: 11, weight: .regular, design: .default))
                } else {
                    Image(systemName: "play.fill").font(.system(size: 12, weight: .semibold))
                    if let progress { LibraryCardProgressTrack(progress: progress) }
                    if let playbackTime {
                        Text(playbackTime).font(.system(size: 11, weight: .regular, design: .default))
                            .lineLimit(1).minimumScaleFactor(0.75)
                    }
                }
            }
            .foregroundStyle(.white.opacity(0.88))
            .padding(.horizontal, 8).frame(height: 22)
        }
        func image<V: View>(_ view: V) throws -> NSBitmapImageRep {
            let renderer = ImageRenderer(content: view)
            renderer.scale = 4
            return NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
        }
        let fixtures: [(Double?, String?, Bool, String)] = [
            (0.5, "18m left", false, "remaining"),
            (0.8, "1h 11m left", false, "remaining-long"),
            (nil, "2h 41m", false, "runtime"),
            (nil, nil, true, "unavailable")
        ]
        for (progress, time, unavailable, name) in fixtures {
            let actual = try image(LibraryWidePlaybackStrip(progress: progress, playbackTime: time, unavailable: unavailable))
            let expected = try image(reference(progress: progress, playbackTime: time, unavailable: unavailable))
            XCTAssertEqual(actual.pixelsHigh, 88)
            XCTAssertEqual(actual.pixelsWide, expected.pixelsWide)
            let data = try XCTUnwrap(actual.representation(using: .png, properties: [:]))
            XCTAssertEqual(data, expected.representation(using: .png, properties: [:]),
                           "Exactly proportional native SF rendering including existing play and progress controls")
            if let path = ProcessInfo.processInfo.environment["VIDP_DESIGN_QA_DIR"] {
                try data.write(to: URL(fileURLWithPath: path).appendingPathComponent("wide-playback-normal-\(name).png"))
            }
        }
    }

    @MainActor
    func testPinnedBrowseHeadersRemainOpaqueWhileNativeContentScrolls() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("QA Movies")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for index in 1...24 {
            try Data(repeating: UInt8(index), count: 1_100_000 + index)
                .write(to: folder.appendingPathComponent("QA Film \(index) (2024).mkv"))
        }
        let store = LibraryFolderStore(databaseURL: root.appendingPathComponent("Library.sqlite"))
        try await store.add(folder); _ = try await store.scan()
        let indexed = try await store.indexedVideos()
        XCTAssertEqual(indexed.filter { $0.kind == "movie" }.count, 24)
        let folders = try await store.folders()
        let folderID = try XCTUnwrap(folders.first?.id)
        let scanner = LibraryScanActions(store: store)
        func rightScroll(in view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView, scroll.bounds.width > 350,
               let document = scroll.documentView, document.bounds.height > scroll.contentView.bounds.height + 150 {
                return scroll
            }
            return view.subviews.lazy.compactMap { rightScroll(in: $0) }.first
        }
        func bitmap(_ view: NSView) throws -> NSBitmapImageRep {
            view.layoutSubtreeIfNeeded()
            let result = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: result)
            return result
        }
        func colorDistance(_ first: NSBitmapImageRep, _ second: NSBitmapImageRep, x: Int, y: Int) -> CGFloat {
            guard let a = first.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB),
                  let b = second.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { return 1 }
            return max(abs(a.redComponent - b.redComponent), abs(a.greenComponent - b.greenComponent), abs(a.blueComponent - b.blueComponent))
        }
        for mode: ColorScheme in [.dark, .light] {
            for width: CGFloat in [1220, 760] {
                for (destination, query, label): (LibraryDestination, String, String) in [(.movies, "", "movies"), (.folder(folderID), "", "folder"), (.search, "QA Film", "search")] {
                    let shell = LibraryWindowShellView(playerContainer: NSView(), scanner: scanner, startLocation: .library,
                        initialDestination: destination, initialSearchQuery: query) { _ in XCTFail("Rendering cannot play") }
                    let window = SettingsLayoutTestWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 720),
                        styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
                    window.isReleasedWhenClosed = false
                    window.titleVisibility = .hidden; window.titlebarAppearsTransparent = true
                    window.appearance = NSAppearance(named: mode == .dark ? .darkAqua : .aqua)
                    window.contentView = shell
                    window.alphaValue = 0; window.orderBack(nil)
                    window.setContentSize(CGSize(width: width, height: 720))
                    defer { window.close() }
                    let deadline = ContinuousClock.now + .seconds(5)
                    while rightScroll(in: shell) == nil && ContinuousClock.now < deadline {
                        shell.layoutSubtreeIfNeeded()
                        try await Task.sleep(for: .milliseconds(40))
                    }
                    let scroll = try XCTUnwrap(rightScroll(in: shell))
                    let doc = try XCTUnwrap(scroll.documentView)
                    let shellRect = window.convertToScreen(shell.convert(shell.bounds, to: nil))
                    let scrollRect = window.convertToScreen(scroll.convert(scroll.bounds, to: nil))
                    let headerHeight = shellRect.maxY - scrollRect.maxY + scroll.contentInsets.top
                    XCTAssertGreaterThan(headerHeight, 32, label)
                    // Give the native lazy grid time to mount and render its
                    // initial visible cells after the scroll document appears.
                    try await Task.sleep(for: .milliseconds(120))
                    shell.layoutSubtreeIfNeeded()
                    window.displayIfNeeded()
                    let before = try bitmap(shell)
                    let clip = scroll.contentView
                    func visibleDocumentRect() -> CGRect {
                        doc.convert(clip.bounds, from: clip).intersection(doc.bounds)
                    }
                    let originalViewport = visibleDocumentRect()
                    XCTAssertFalse(originalViewport.isEmpty)
                    let origin = clip.bounds.origin
                    // Legacy native chrome can reserve more than 140pt
                    // (Search reached 171pt in CI). Move beyond that reserve
                    // so the visible document itself advances in every case.
                    let distance = max(140, headerHeight + 100)
                    let delta = doc.isFlipped ? distance : -distance
                    clip.scroll(to: CGPoint(x: origin.x, y: origin.y + delta))
                    scroll.reflectScrolledClipView(clip)
                    try await Task.sleep(for: .milliseconds(120))
                    shell.layoutSubtreeIfNeeded()
                    window.displayIfNeeded()
                    let movedViewport = visibleDocumentRect()
                    XCTAssertFalse(movedViewport.isEmpty)
                    XCTAssertGreaterThan(abs(clip.bounds.minY - origin.y), 80, label)
                    XCTAssertGreaterThan(abs(movedViewport.minY - originalViewport.minY), 80,
                                         "A different region of the real poster document must be visible")
                    let after = try bitmap(shell)
                    let scale = CGFloat(before.pixelsWide) / shell.bounds.width

                    // On headless macOS 26, AppKit can cache the same layer
                    // backing for the offscreen Movies grid after a native
                    // scroll, even while the visible document rect moves.
                    // Verify real scrolling via native document geometry, and
                    // independently compare the painted header against the
                    // actual semantic canvas (not just a possibly stale frame).
                    let swatch = NSHostingView(rootView: LibraryV2Theme.canvas(mode).frame(width: 12, height: 12))
                    swatch.frame = NSRect(x: 0, y: 0, width: 12, height: 12)
                    let reference = try bitmap(swatch)
                    let canvas = try XCTUnwrap(reference.colorAt(x: reference.pixelsWide / 2,
                        y: reference.pixelsHigh / 2)?.usingColorSpace(.deviceRGB))
                    func matchesCanvas(_ frame: NSBitmapImageRep, x: Int, y: Int) -> Bool {
                        guard let color = frame.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { return false }
                        return max(abs(color.redComponent - canvas.redComponent),
                                   abs(color.greenComponent - canvas.greenComponent),
                                   abs(color.blueComponent - canvas.blueComponent)) < 0.04
                            && color.alphaComponent > 0.98
                    }
                    var changedHeaderSamples = 0, totalHeaderSamples = 0
                    for y in stride(from: 4, to: Int((headerHeight - 3) * scale), by: 6) {
                        for x in stride(from: Int(235 * scale), to: before.pixelsWide - Int(20 * scale), by: 8) {
                            totalHeaderSamples += 1
                            if colorDistance(before, after, x: x, y: y) > 0.08 { changedHeaderSamples += 1 }
                        }
                    }
                    XCTAssertGreaterThan(totalHeaderSamples, 100)
                    XCTAssertLessThan(Double(changedHeaderSamples) / Double(totalHeaderSamples), 0.01,
                        "Pinned semantic canvas must not change when cards scroll behind it: \(label) width \(width)")
                    // The bottom padding of the pinned header contains no text
                    // or controls, and must be the opaque canvas in both frames.
                    let bottomY = Int((headerHeight - 5) * scale)
                    let xs = Array(stride(from: Int(260 * scale), to: before.pixelsWide - Int(30 * scale), by: 8))
                    XCTAssertFalse(xs.isEmpty)
                    for frame in [before, after] {
                        let matches = xs.filter { matchesCanvas(frame, x: $0, y: bottomY) }.count
                        XCTAssertGreaterThan(Double(matches) / Double(xs.count), 0.9,
                            "Header padding must paint the opaque semantic canvas: \(label) width \(width) \(mode)")
                    }
                    print("Pinned browse \(label) \(width) \(mode): reserved \(headerHeight), changed header \(changedHeaderSamples)/\(totalHeaderSamples), scroll \(originalViewport) -> \(movedViewport)")
                    if let directory = ProcessInfo.processInfo.environment["VIDP_DESIGN_QA_DIR"] {
                        let file = "browse-pinned-\(label)-\(Int(width))-\(mode == .dark ? "dark" : "light")-scrolled.png"
                        try XCTUnwrap(after.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: directory).appendingPathComponent(file))
                    }
                }
            }
        }
    }

    @MainActor
    func testExactArtworkFootprintPaletteAndNativeV2Surfaces() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("QA Movies")
        let season = folder.appendingPathComponent("QA Series/Season 01")
        try FileManager.default.createDirectory(at: season, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        // Select one synthetic display title for each normalized FNV palette.
        var titles: [Int: String] = [:]
        for i in 1...100 {
            let title = "Fixture Movie \(i)"
            titles[LibraryPosterStyle(displayTitle: title).backgroundIndex] = title
        }
        XCTAssertEqual(titles.count, 5)
        let movies = (0..<5).map { folder.appendingPathComponent(titles[$0]! + " (2017).mkv") }
        let episodes = (1...4).map { season.appendingPathComponent("QA Series S01E0\($0) - Episode Name \($0).mkv") }
        for (i, url) in (movies + episodes).enumerated() {
            try Data(repeating: UInt8(i), count: 1_100_000 + i).write(to: url)
        }
        let db = root.appendingPathComponent("Library.sqlite")
        let store = LibraryFolderStore(databaseURL: db)
        try await store.add(folder)
        _ = try await store.scan()
        for row in try await store.indexedVideos() {
            _ = try await store.saveTrackMetadata(.init(audio: ["English", "Hindi"], subtitles: ["English"], duration: 9840), for: row)
        }
        let defaultsName = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let session = LibraryPlaybackSession(defaults: defaults, databaseURL: db)
        for url in movies.prefix(3) + episodes.prefix(1) {
            session.savePosition(path: url.path, position: 1200, duration: 9840)
            await withCheckedContinuation { continuation in session.flush { continuation.resume() } }
        }
        let rows = try await store.indexedVideos()
        let availableFolders = try await store.folders()
        let folderID = try XCTUnwrap(availableFolders.first?.id)
        let movieRows = rows.filter { $0.kind == "movie" }.sorted {
            LibraryPosterStyle(video: $0).backgroundIndex < LibraryPosterStyle(video: $1).backgroundIndex
        }
        XCTAssertEqual(Set(movieRows.map { LibraryPosterStyle(video: $0).backgroundIndex }).count, 5)
        let movie = try XCTUnwrap(movieRows.first)
        let showID = try XCTUnwrap(rows.first(where: { $0.kind == "episode" })?.showID)
        let series = LibraryPosterEntry.episodes(rows, showID: showID)
        XCTAssertEqual(series.count, 4)
        let episode = try XCTUnwrap(series.first)
        XCTAssertEqual(LibrarySpacing.contentInset(forWindowWidth: 1032), 40)
        XCTAssertEqual(LibrarySpacing.contentInset(forWindowWidth: 1031), 24)
        XCTAssertEqual(LibraryHomeLayout.minimumWindowSize.width, 760)
        XCTAssertEqual(LibraryHomeLayout.posterFootprint, CGSize(width: 168, height: 296))
        XCTAssertEqual(LibraryHomeLayout.continueCard, CGSize(width: 294, height: 196))
        XCTAssertTrue(try XCTUnwrap(LibraryVideoCard.portraitMetadata(video: movie, seriesMetadata: nil)).hasPrefix("2017"))

        // Actual local-only and synthetic enriched artwork use the same footprint.
        let dummy = NSImage(size: NSSize(width: 168, height: 252), flipped: false) { rect in
            NSColor.systemBlue.setFill(); rect.fill(); return true
        }
        for mode: ColorScheme in [.dark, .light] {
            let suffix = mode == .dark ? "dark" : "light"
            let grid = HStack(alignment: .top, spacing: 20) {
                ForEach(movieRows) { row in
                    LibraryVideoCard(video: row, portraitStatus: .new, showType: true) {}
                }
            }.padding(.horizontal, 40).frame(height: 320, alignment: .top)
                .background(LibraryV2Theme.canvas(mode))
            try await render(grid, width: 1000, height: 320, mode: mode, name: "v2-five-palettes-" + suffix)
            let fallback = NSHostingView(rootView: LibraryVideoCard(video: movie, showType: false) {})
            let enriched = NSHostingView(rootView: LibraryVideoCard(video: movie, showType: false, posterArtwork: Image(nsImage: dummy)) {})
            XCTAssertEqual(fallback.fittingSize, LibraryHomeLayout.posterFootprint)
            XCTAssertEqual(enriched.fittingSize, LibraryHomeLayout.posterFootprint)
            let pair = HStack(alignment: .top, spacing: 20) {
                LibraryVideoCard(video: movie, showType: false) {}
                LibraryVideoCard(video: movie, showType: false, posterArtwork: Image(nsImage: dummy)) {}
            }.background(LibraryV2Theme.canvas(mode))
            try await render(pair, width: 356, height: 296, mode: mode, name: "v2-fallback-enriched-" + suffix)

            let scanner = LibraryScanActions(store: store)
            for (destination, query, width, name) in [
                (LibraryDestination.home, "", CGFloat(1220), "home"),
                (.home, "", 760, "home-narrow"),
                (.search, "Fixture", 1220, "search-results"),
                (.search, "No Such Video", 1220, "search-empty"),
                (.folder(folderID), "", 1220, "folder-online"),
                (.folder(folderID), "", 760, "folder-narrow"),
            ] {
                let shell = LibraryWindowShellView(playerContainer: NSView(), scanner: scanner, startLocation: .library,
                                                  initialDestination: destination, initialSearchQuery: query) { _ in XCTFail("Render cannot play") }
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 720),
                                      styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.titleVisibility = .hidden
                window.titlebarAppearsTransparent = true
                window.appearance = NSAppearance(named: mode == .dark ? .darkAqua : .aqua)
                window.contentView = shell
                window.alphaValue = 0
                window.orderBack(nil)
                defer { window.close() }
                try await Task.sleep(for: .milliseconds(220))
                try capture(shell, name: "v2-" + name + "-" + suffix)
            }

            let moviePage = LibraryMoviePage(video: movie, heroHeight: .constant(0), scrollOffset: .constant(0),
                canPlay: { $0.isOnline }, play: { _ in XCTFail("Render cannot play") }, back: {}, loadTracks: { $0.trackMetadata },
                markWatched: { _,_ in }, fileInfo: { _ in ["MKV", "1.1 MB", "~/QA"] }, availabilityReason: { _ in nil })
            try await render(moviePage, width: 1000, height: 720, mode: mode, name: "v2-movie-" + suffix)
            let seriesPage = LibrarySeriesPage(episodes: series, heroHeight: .constant(0), scrollOffset: .constant(0),
                canPlay: { $0.isOnline }, play: { _ in XCTFail("Render cannot play") }, back: {}, loadTracks: { $0.trackMetadata },
                markWatched: { _,_ in }, fileInfo: { _ in ["MKV", "1.1 MB", "~/QA"] }, availabilityReason: { _ in nil })
            try await render(seriesPage, width: 1000, height: 720, mode: mode, name: "v2-series-" + suffix)
            let landscape = HStack(spacing: 20) {
                LibraryVideoCard.continueWatching(video: episode, title: "Episode 1", hasMenu: true, showType: false,
                    seasonEpisode: true) {}
                LibraryVideoCard.continueWatching(video: episode, title: "Episode 1", hasMenu: true, showType: false, canPlay: false, seasonEpisode: true) {}
            }.background(LibraryV2Theme.canvas(mode))
            try await render(landscape, width: 608, height: 196, mode: mode, name: "v2-hover-unavailable-" + suffix)
        }

        // Synthetic unavailable bookmark in this test-only database, without
        // disconnecting or modifying any user volume or files.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        process.arguments = [db.path, "UPDATE library_folder SET bookmark = X'' WHERE id = \(folderID)"]
        try process.run(); process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let unavailableFolders = try await store.folders()
        XCTAssertFalse(try XCTUnwrap(unavailableFolders.first).isAvailable)
        for mode: ColorScheme in [.dark, .light] {
            let scanner = LibraryScanActions(store: store)
            let shell = LibraryWindowShellView(playerContainer: NSView(), scanner: scanner, startLocation: .library,
                                              initialDestination: .folder(folderID)) { _ in XCTFail("Unavailable cannot play") }
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1220, height: 720),
                                  styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.appearance = NSAppearance(named: mode == .dark ? .darkAqua : .aqua)
            window.contentView = shell
            window.alphaValue = 0
            window.orderBack(nil)
            defer { window.close() }
            try await Task.sleep(for: .milliseconds(220))
            try capture(shell, name: "v2-folder-offline-" + (mode == .dark ? "dark" : "light"))
        }
    }
}
