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
        count.stringValue = "\(snapshot.items.count)"
        count.setAccessibilityLabel("\(snapshot.items.count) item\(snapshot.items.count == 1 ? "" : "s") in playlist")
        var durationRows: [(HUDQueueSnapshot.Item, NSButton, NSTextField)] = []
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
            if item.status == .watched {
                let indicator = Self.makeDoneIndicator()
                button.addSubview(indicator)
                NSLayoutConstraint.activate([
                    indicator.trailingAnchor.constraint(equalTo: button.trailingAnchor, constant: -10),
                    indicator.centerYAnchor.constraint(equalTo: button.centerYAnchor),
                    indicator.widthAnchor.constraint(equalToConstant: 16),
                    indicator.heightAnchor.constraint(equalToConstant: 16),
                    text.trailingAnchor.constraint(equalTo: indicator.leadingAnchor, constant: -8),
                ])
            } else {
                text.trailingAnchor.constraint(equalTo: button.trailingAnchor, constant: -8).isActive = true
            }
            Self.updateRow(item, button: button, details: details,
                           duration: item.isPlaying ? currentDuration : nil)
            if item.isPlaying {
                button.action = nil
                button.target = nil
                button.isEnabled = false
                playingButton = button
            } else {
                rowButtons.append(button)
                durationRows.append((item, button, details))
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
            for (item, button, details) in durationRows {
                if Task.isCancelled { return }
                let path = item.path
                let asset = AVURLAsset(url: URL(fileURLWithPath: path))
                var seconds = try? await asset.load(.duration).seconds
                if Self.durationLabel(seconds) == nil && !Task.isCancelled {
                    seconds = await Task.detached(priority: .utility) { HUDQueueDurationProbe.measure(path) }.value
                }
                guard !Task.isCancelled, self != nil else { return }
                Self.updateRow(item, button: button, details: details, duration: seconds)
            }
        }
    }

    private static func makeDoneIndicator() -> NSView {
        let icon = QueueStatusIcon()
        icon.image = NSImage(systemSymbolName: "checkmark.circle", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 14, weight: .medium))
        icon.identifier = NSUserInterfaceItemIdentifier("HUDQueueDoneIndicator")
        icon.contentTintColor = .secondaryLabelColor
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.setAccessibilityHidden(true) // The row already announces Done.
        return icon
    }

    private static func updateRow(_ item: HUDQueueSnapshot.Item, button: NSButton,
                                  details: NSTextField, duration: Double?) {
        let time = durationLabel(duration)
        let status = item.status == .watched ? nil : item.status.rawValue
        details.stringValue = [item.metadata, status, time].compactMap { $0 }.joined(separator: " · ")
        details.isHidden = details.stringValue.isEmpty
        button.setAccessibilityValue(item.status.rawValue)
        button.setAccessibilityHelp([item.metadata, time].compactMap { $0 }.joined(separator: ", "))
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

    private final class QueueStatusIcon: NSImageView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    private final class QueueDocumentView: NSView {
        override var isFlipped: Bool { true }
    }
}
