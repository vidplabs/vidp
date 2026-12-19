// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import AVFoundation

final class HUDQueueSidebar: NSView {
    static let width: CGFloat = 320
    static let radius: CGFloat = 20
    static let padding: CGFloat = 12
    static let gap: CGFloat = 8
    static let rightInset: CGFloat = 28
    static let verticalClearance = HUDMetrics.largeGap
    private static let rowHeight: CGFloat = 42
    private let header = NSStackView()
    private let rows = NSStackView()
    private let closeButton = PlayerControlButton(frame: .zero)
    private let count = NSTextField(labelWithString: "")
    private var durationTask: Task<Void, Never>?
    private var snapshot: HUDQueueSnapshot?
    private var rowButtons: [NSButton] = []
    private var playingProgress: (NSButton, QueueProgressLine)?
    private var playingFraction: Double?
    var onClose: (() -> Void)?
    var onSelect: ((String) -> Void)?
    override var acceptsFirstResponder: Bool { true }

    init() {
        let content = NSView()
        let surface: NSView
        if #available(macOS 26, *) {
            let glass = NSGlassEffectView()
            glass.style = .regular
            glass.cornerRadius = Self.radius
            glass.contentView = content
            surface = glass
        } else {
            let material = NSVisualEffectView()
            material.material = .hudWindow
            material.blendingMode = .withinWindow
            material.state = .active
            material.wantsLayer = true
            material.layer?.cornerRadius = Self.radius
            material.layer?.masksToBounds = true
            material.addSubview(content)
            surface = material
        }
        super.init(frame: .zero)
        identifier = NSUserInterfaceItemIdentifier("HUDQueueSidebar")
        appearance = NSAppearance(named: .darkAqua)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Playlist")

        let title = NSTextField(labelWithString: "Playlist")
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        count.textColor = .secondaryLabelColor
        count.setContentHuggingPriority(.required, for: .horizontal)
        closeButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: nil)
        closeButton.bezelStyle = .roundRect
        closeButton.controlSize = .small
        closeButton.target = self
        closeButton.action = #selector(close)
        closeButton.setAccessibilityLabel("Close playlist")
        closeButton.focusRingType = .exterior
        closeButton.setContentHuggingPriority(.required, for: .horizontal)
        [title, count, NSView(), closeButton].forEach { header.addArrangedSubview($0) }
        header.alignment = .centerY
        header.spacing = Self.gap

        let scroll = NSScrollView()
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let document = QueueDocumentView()
        document.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = document
        document.addSubview(rows)
        rows.translatesAutoresizingMaskIntoConstraints = false
        rows.orientation = .vertical
        rows.alignment = .leading
        rows.spacing = Self.gap
        let stack = NSStackView(views: [header, scroll])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = Self.gap
        for view in [surface, content, stack] { view.translatesAutoresizingMaskIntoConstraints = false }
        addSubview(surface)
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            surface.leadingAnchor.constraint(equalTo: leadingAnchor),
            surface.trailingAnchor.constraint(equalTo: trailingAnchor),
            surface.topAnchor.constraint(equalTo: topAnchor),
            surface.bottomAnchor.constraint(equalTo: bottomAnchor),
            content.leadingAnchor.constraint(equalTo: surface.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: surface.trailingAnchor),
            content.topAnchor.constraint(equalTo: surface.topAnchor),
            content.bottomAnchor.constraint(equalTo: surface.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: Self.padding),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -Self.padding),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: Self.padding),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -Self.padding),
            header.widthAnchor.constraint(equalTo: stack.widthAnchor),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            rows.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            rows.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            rows.topAnchor.constraint(equalTo: document.topAnchor),
            rows.bottomAnchor.constraint(equalTo: document.bottomAnchor),
        ])
        nextKeyView = closeButton
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    deinit { durationTask?.cancel() }

    static func frame(in bounds: NSRect, headerBottom: CGFloat, dockTop: CGFloat) -> NSRect? {
        let width = min(Self.width, bounds.width - 2 * rightInset)
        let bottom = max(bounds.minY, dockTop) + verticalClearance
        let top = min(bounds.maxY, headerBottom) - verticalClearance
        let height = top - bottom
        guard width >= 120, height >= 72 else { return nil }
        return NSRect(x: bounds.maxX - rightInset - width, y: bottom, width: width, height: height)
    }

    func fittedFrame(in available: NSRect) -> NSRect {
        let count = snapshot?.items.count ?? 0
        let listHeight = CGFloat(count) * Self.rowHeight + CGFloat(max(0, count - 1)) * Self.gap
        let preferred = ceil(header.fittingSize.height) + Self.padding * 2 + Self.gap + listHeight
        let height = min(available.height, preferred)
        return NSRect(x: available.minX, y: available.maxY - height, width: available.width, height: height)
    }

    func update(_ snapshot: HUDQueueSnapshot, currentDuration: Double?) {
        guard self.snapshot != snapshot else { return }
        self.snapshot = snapshot
        durationTask?.cancel()
        for row in rows.arrangedSubviews { rows.removeArrangedSubview(row); row.removeFromSuperview() }
        rowButtons.removeAll()
        playingProgress = nil
        playingFraction = nil
        count.stringValue = "\(snapshot.items.count)"
        count.setAccessibilityLabel("\(snapshot.items.count) item\(snapshot.items.count == 1 ? "" : "s") in playlist")
        var durationRows: [(HUDQueueSnapshot.Item, NSButton, NSTextField, QueueProgressLine)] = []
        var playingButton: NSButton?
        for (index, item) in snapshot.items.enumerated() {
            let button = HUDPointingButton(title: "", target: self, action: #selector(selectItem(_:)))
            button.tag = index
            button.controlSize = .small
            // Paint the row itself, not the smaller inset AppKit bezel.
            button.isBordered = false
            button.wantsLayer = true
            button.layer?.cornerRadius = Self.gap
            let fill = item.isPlaying
                ? NSColor.controlAccentColor.withAlphaComponent(0.28)
                : NSColor.white.withAlphaComponent(0.09)
            button.layer?.backgroundColor = fill.cgColor
            button.focusRingType = .exterior
            button.setAccessibilityLabel(item.title)
            button.setAccessibilityHelp(item.metadata ?? "Play this video")
            let title = NSTextField(labelWithString: item.title)
            title.font = .systemFont(ofSize: 13, weight: item.isPlaying ? .semibold : .regular)
            title.lineBreakMode = .byTruncatingTail
            title.setAccessibilityHidden(true)
            let details = NSTextField(labelWithString: "")
            details.font = .systemFont(ofSize: 11)
            details.textColor = .secondaryLabelColor
            details.lineBreakMode = .byTruncatingTail
            details.setAccessibilityHidden(true)
            let text = ClickThroughStackView(views: [title, details])
            text.orientation = .vertical
            text.alignment = .leading
            text.spacing = 2
            text.translatesAutoresizingMaskIntoConstraints = false
            text.setAccessibilityHidden(true)
            button.addSubview(text)
            NSLayoutConstraint.activate([
                button.heightAnchor.constraint(equalToConstant: Self.rowHeight),
                text.leadingAnchor.constraint(equalTo: button.leadingAnchor, constant: 8),
                text.centerYAnchor.constraint(equalTo: button.centerYAnchor),
                title.widthAnchor.constraint(equalTo: text.widthAnchor),
                details.widthAnchor.constraint(equalTo: text.widthAnchor),
            ])
            let line = QueueProgressLine()
            button.addSubview(line)
            NSLayoutConstraint.activate([
                text.trailingAnchor.constraint(equalTo: button.trailingAnchor, constant: -8),
                line.leadingAnchor.constraint(equalTo: button.leadingAnchor, constant: Self.gap),
                line.trailingAnchor.constraint(equalTo: button.trailingAnchor, constant: -Self.gap),
                line.bottomAnchor.constraint(equalTo: button.bottomAnchor),
                line.heightAnchor.constraint(equalToConstant: 2),
            ])
            Self.updateRow(item, button: button, details: details, line: line,
                           duration: item.isPlaying ? currentDuration : nil)
            if item.isPlaying {
                button.action = nil
                button.target = nil
                button.isEnabled = false
                playingButton = button
                playingProgress = (button, line)
            } else {
                rowButtons.append(button)
                durationRows.append((item, button, details, line))
            }
            rows.addArrangedSubview(button)
            button.widthAnchor.constraint(equalTo: rows.widthAnchor).isActive = true
        }
        let focusable = [closeButton as NSButton] + rowButtons
        for (current, next) in zip(focusable, Array(focusable.dropFirst()) + [closeButton]) {
            current.nextKeyView = next
        }
        if let playingButton {
            DispatchQueue.main.async { [weak self, weak playingButton] in
                self?.layoutSubtreeIfNeeded()
                if let playingButton {
                    playingButton.scrollToVisible(playingButton.bounds.insetBy(dx: 0, dy: -36))
                }
            }
        }
        durationTask = Task { @MainActor [weak self] in
            for (item, button, details, line) in durationRows {
                if Task.isCancelled { return }
                let path = item.path
                let asset = AVURLAsset(url: URL(fileURLWithPath: path))
                var seconds = try? await asset.load(.duration).seconds
                if Self.durationLabel(seconds) == nil && !Task.isCancelled {
                    seconds = await Task.detached(priority: .utility) { HUDQueueDurationProbe.measure(path) }.value
                }
                guard !Task.isCancelled, self != nil else { return }
                Self.updateRow(item, button: button, details: details, line: line, duration: seconds)
            }
        }
    }

    func updatePlayingProgress(position: Double?, duration: Double?) {
        guard let (button, line) = playingProgress,
              let value = HUDQueueProgress.fraction(position: position, duration: duration),
              value != playingFraction else { return }
        playingFraction = value
        line.fraction = value
        let accessibility = Self.accessibilityStatus(.playing, progress: value)
        if button.accessibilityValue() as? String != accessibility {
            button.setAccessibilityValue(accessibility)
        }
    }

    private static func updateRow(_ item: HUDQueueSnapshot.Item, button: NSButton,
                                  details: NSTextField, line: QueueProgressLine, duration: Double?) {
        let time = durationLabel(duration)
        let fraction = item.progress ?? HUDQueueProgress.fraction(position: item.savedPosition, duration: duration)
        line.fraction = fraction
        details.stringValue = [item.metadata, item.status.rawValue, time].compactMap { $0 }.joined(separator: " · ")
        details.isHidden = details.stringValue.isEmpty
        button.setAccessibilityValue(accessibilityStatus(item.status, progress: fraction))
        button.setAccessibilityHelp([item.metadata, time].compactMap { $0 }.joined(separator: ", "))
    }

    private static func accessibilityStatus(_ status: HUDQueueSnapshot.Status, progress: Double?) -> String {
        guard let progress else { return status.rawValue }
        return "\(status.rawValue), \(progress.formatted(.percent.precision(.fractionLength(0)))) played"
    }

    static func durationLabel(_ duration: Double?) -> String? {
        guard let duration, duration.isFinite, duration > 0, duration < Double(Int.max) else { return nil }
        let seconds = Int(duration)
        let minutes = seconds / 60
        if minutes >= 60 { return String(format: "%d:%02d:%02d", minutes / 60, minutes % 60, seconds % 60) }
        return String(format: "%d:%02d", minutes, seconds % 60)
    }

    @objc private func close() { onClose?() }

    @objc private func selectItem(_ sender: NSButton) {
        guard let snapshot, snapshot.items.indices.contains(sender.tag) else { return }
        let item = snapshot.items[sender.tag]
        if !item.isPlaying { onSelect?(item.path) }
    }

    final class QueueProgressLine: NSView {
        var fraction: Double? {
            didSet { isHidden = !(fraction.map { $0.isFinite && $0 > 0 } ?? false); needsDisplay = true }
        }

        init() {
            super.init(frame: .zero)
            identifier = NSUserInterfaceItemIdentifier("HUDQueueProgressLine")
            translatesAutoresizingMaskIntoConstraints = false
            setAccessibilityHidden(true)
            isHidden = true
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func draw(_ dirtyRect: NSRect) {
            guard let fraction, fraction.isFinite, fraction > 0 else { return }
            NSColor.white.withAlphaComponent(0.18).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 1, yRadius: 1).fill()
            var filled = bounds
            filled.size.width *= min(1, fraction)
            NSColor.white.setFill()
            NSBezierPath(roundedRect: filled, xRadius: min(1, filled.width / 2), yRadius: 1).fill()
        }
    }

    private final class QueueDocumentView: NSView {
        override var isFlipped: Bool { true }
    }
}
