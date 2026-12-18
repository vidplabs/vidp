// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit

/// In-window, anchored above the gear. AppKit draws the glass and controls.
final class HUDSettingsPopover: NSView {
    static let width: CGFloat = 320
    static let playbackHeight: CGFloat = 105
    static let height = playbackHeight + HUDSubtitleSettingsView.visibleHeight
    static let gap: CGFloat = 12
    static let radius: CGFloat = 16
    static let padding: CGFloat = 12
    static let spacing: CGFloat = 8
    static let speeds = [0.5, 1.0, 1.25, 1.5, 2.0]

    private let autoPiPSwitch = HUDPointingSwitch()
    private let speedControl = HUDPointingSegments(frame: .zero)
    private let subtitleSettings = HUDSubtitleSettingsView()
    private let surface: NSView
    var onAutoPiPChange: ((Bool) -> Void)?
    var onSpeedChange: ((Double) -> Void)?
    override var acceptsFirstResponder: Bool { true }

    init() {
        let content = NSView()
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
        identifier = NSUserInterfaceItemIdentifier("HUDSettingsPopover")
        appearance = NSAppearance(named: .darkAqua)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Playback settings")

        surface.translatesAutoresizingMaskIntoConstraints = false
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(surface)
        NSLayoutConstraint.activate([
            surface.leadingAnchor.constraint(equalTo: leadingAnchor),
            surface.trailingAnchor.constraint(equalTo: trailingAnchor),
            surface.topAnchor.constraint(equalTo: topAnchor),
            surface.bottomAnchor.constraint(equalTo: bottomAnchor),
            content.leadingAnchor.constraint(equalTo: surface.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: surface.trailingAnchor),
            content.topAnchor.constraint(equalTo: surface.topAnchor),
            content.bottomAnchor.constraint(equalTo: surface.bottomAnchor),
        ])

        autoPiPSwitch.controlSize = .small
        autoPiPSwitch.target = self
        autoPiPSwitch.action = #selector(autoPiPChanged)
        autoPiPSwitch.setAccessibilityLabel("Auto Picture in Picture")
        autoPiPSwitch.setContentHuggingPriority(.required, for: .horizontal)
        let pipLabel = NSTextField(labelWithString: "Auto PiP")
        pipLabel.setAccessibilityHidden(true)
        let pipRow = NSStackView(views: [pipLabel, NSView(), autoPiPSwitch])
        pipRow.alignment = .centerY
        pipRow.spacing = Self.spacing

        let speedLabels = ["0.5x", "1x", "1.25x", "1.5x", "2x"]
        speedControl.segmentCount = speedLabels.count
        speedControl.trackingMode = .selectOne
        speedControl.segmentDistribution = .fillEqually
        for (index, label) in speedLabels.enumerated() {
            speedControl.setLabel(label, forSegment: index)
        }
        speedControl.controlSize = .small
        speedControl.target = self
        speedControl.action = #selector(speedChanged)
        speedControl.setAccessibilityLabel("Playback speed")
        let speedLabel = NSTextField(labelWithString: "Playback speed")
        speedLabel.setAccessibilityHidden(true)
        let stack = NSStackView(views: [pipRow, speedLabel, speedControl, subtitleSettings])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = Self.spacing
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: Self.padding),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: Self.padding),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -Self.padding),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor, constant: -Self.padding),
            pipRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            speedControl.widthAnchor.constraint(equalTo: stack.widthAnchor),
            subtitleSettings.widthAnchor.constraint(equalTo: stack.widthAnchor),
            subtitleSettings.heightAnchor.constraint(equalToConstant: HUDSubtitleSettingsView.visibleHeight - Self.spacing),
        ])
        nextKeyView = autoPiPSwitch
        autoPiPSwitch.nextKeyView = speedControl
        let controls = [autoPiPSwitch, speedControl, subtitleSettings.resetButton] as [NSView] + subtitleSettings.keyboardControls
        for (control, next) in zip(controls, controls.dropFirst() + [autoPiPSwitch]) {
            control.nextKeyView = next
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    static func frame(above anchor: NSRect, in bounds: NSRect) -> NSRect {
        let panelWidth = min(width, max(0, bounds.width - 2 * HUDMetrics.smallGap))
        let x = max(bounds.minX + HUDMetrics.smallGap,
                    min(anchor.maxX - panelWidth, bounds.maxX - HUDMetrics.smallGap - panelWidth))
        return NSRect(x: x, y: anchor.maxY + gap, width: panelWidth, height: height)
    }

    func updateAutoPiP(_ enabled: Bool) {
        autoPiPSwitch.state = enabled ? .on : .off
        subtitleSettings.refresh()
    }

    func updateSpeed(_ speed: Double) {
        speedControl.selectedSegment = Self.speeds.firstIndex { abs($0 - speed) < 0.0001 } ?? -1
    }

    @objc private func autoPiPChanged() { onAutoPiPChange?(autoPiPSwitch.state == .on) }

    @objc private func speedChanged() {
        let index = speedControl.selectedSegment
        guard Self.speeds.indices.contains(index) else { return }
        onSpeedChange?(Self.speeds[index])
    }
}
