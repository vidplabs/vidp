// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit

/// A display-only feedback surface. Its owner places it outside the controls'
// fading hierarchy so that presenting feedback never reveals the HUD.
final class HUDFeedbackPill: NSView {
    private let label = NSTextField(labelWithString: "")
    private let icon = NSImageView()
    private var hideTimer: Timer?
    private let displayTime: TimeInterval
    private let scheduleTimer: (Timer) -> Void
    var displayedText: String { label.stringValue }

    init(displayTime: TimeInterval = 1.8,
         scheduleTimer: @escaping (Timer) -> Void = { RunLoop.main.add($0, forMode: .common) }) {
        self.displayTime = displayTime
        self.scheduleTimer = scheduleTimer
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        isHidden = true
        appearance = NSAppearance(named: .darkAqua)
        setAccessibilityHidden(true) // Announced separately; never a focus stop.

        let content = NSView()
        let surface: NSView
        if #available(macOS 26, *) {
            let glass = NSGlassEffectView()
            glass.style = .regular
            glass.cornerRadius = 16
            glass.contentView = content
            surface = glass
        } else {
            let material = NSVisualEffectView()
            material.material = .hudWindow
            material.blendingMode = .withinWindow
            material.state = .active
            material.wantsLayer = true
            material.layer?.cornerRadius = 16
            material.layer?.masksToBounds = true
            material.addSubview(content)
            surface = material
        }
        label.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        label.lineBreakMode = .byTruncatingTail
        icon.contentTintColor = .labelColor
        icon.imageScaling = .scaleProportionallyDown
        let row = NSStackView(views: [icon, label])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 7
        [surface, content, row].forEach { $0.translatesAutoresizingMaskIntoConstraints = false }
        addSubview(surface)
        content.addSubview(row)
        NSLayoutConstraint.activate([
            surface.leadingAnchor.constraint(equalTo: leadingAnchor),
            surface.trailingAnchor.constraint(equalTo: trailingAnchor),
            surface.topAnchor.constraint(equalTo: topAnchor),
            surface.bottomAnchor.constraint(equalTo: bottomAnchor),
            content.leadingAnchor.constraint(equalTo: surface.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: surface.trailingAnchor),
            content.topAnchor.constraint(equalTo: surface.topAnchor),
            content.bottomAnchor.constraint(equalTo: surface.bottomAnchor),
            row.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 11),
            row.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -11),
            row.topAnchor.constraint(equalTo: content.topAnchor, constant: 6),
            row.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -6),
            icon.widthAnchor.constraint(equalToConstant: 15),
            icon.heightAnchor.constraint(equalToConstant: 15),
            heightAnchor.constraint(greaterThanOrEqualToConstant: 32),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    deinit { hideTimer?.invalidate() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func present(_ text: String, symbol: String, spoken: String? = nil) {
        label.stringValue = text
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        isHidden = false
        hideTimer?.invalidate()
        let announcement = spoken ?? text
        if NSWorkspace.shared.isVoiceOverEnabled, let window {
            NSAccessibility.post(element: window, notification: .announcementRequested, userInfo: [
                .announcement: announcement,
                .priority: NSAccessibilityPriorityLevel.medium.rawValue,
            ])
        }
        let timer = Timer(timeInterval: displayTime, repeats: false) { [weak self] _ in
            self?.dismiss()
        }
        hideTimer = timer
        scheduleTimer(timer)
    }

    func dismiss() {
        hideTimer?.invalidate()
        hideTimer = nil
        isHidden = true
    }
}
