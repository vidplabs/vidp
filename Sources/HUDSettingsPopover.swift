// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit

/// In-window, anchored above the gear. AppKit draws the glass and controls.
final class HUDSettingsPopover: NSView {
    static let width: CGFloat = 320
    static let playbackHeight: CGFloat = 133
    static let height = playbackHeight + HUDSubtitleSettingsView.visibleHeight
    static let gap: CGFloat = 12
    static let radius: CGFloat = 16
    static let padding: CGFloat = 12
    static let spacing: CGFloat = 8
    static let speeds = [0.5, 1.0, 1.25, 1.5, 2.0]

    private let autoPiPSwitch = HUDPointingSwitch()
    private let autoDeleteSwitch = HUDPointingSwitch()
    private let volumeBoostSwitch = HUDPointingSwitch()
    private let autoDeleteRow = NSStackView()
    private let stack = NSStackView()
    private var autoDeleteRowWidth: NSLayoutConstraint?
    private let scroll = NSScrollView()
    private var documentHeight: NSLayoutConstraint!
    private var autoDeleteEnabled: Bool?
    private var autoDeleteRowHeight: CGFloat = 0
    private var baseContentHeight: CGFloat = HUDSettingsPopover.height
    private var resetScrollOnLayout = true
    private var lastViewportSize: NSSize = .zero
    private final class FlippedDocument: NSView {
        override var isFlipped: Bool { true }
    }
    var fittedHeight: CGFloat {
        baseContentHeight + (autoDeleteEnabled == nil ? 0 : autoDeleteRowHeight + Self.spacing)
    }
    private let speedControl = HUDPointingSegments(frame: .zero)
    private let subtitleSettings = HUDSubtitleSettingsView()
    private let surface: NSView
    var onAutoPiPChange: ((Bool) -> Void)?
    var onAutoDeleteToggle: (() -> Void)?
    var onVolumeBoostChange: ((Bool) -> Void)?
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

        autoDeleteSwitch.controlSize = .small
        autoDeleteSwitch.target = self
        autoDeleteSwitch.action = #selector(autoDeleteChanged)
        autoDeleteSwitch.setAccessibilityLabel("Auto-delete after watching")
        autoDeleteSwitch.setAccessibilityHelp("Applies to the current Library movie or entire series using the global Library Settings preferences.")
        autoDeleteSwitch.setContentHuggingPriority(.required, for: .horizontal)
        let deleteLabel = NSTextField(labelWithString: "Auto-delete after watching")
        deleteLabel.setAccessibilityHidden(true)
        // Measure comparable native controls once, independent of the
        // stack's current frame (its fittingSize changes after layout).
        autoDeleteRowHeight = ceil(max(deleteLabel.intrinsicContentSize.height,
                                      autoDeleteSwitch.intrinsicContentSize.height))
        autoDeleteRow.addArrangedSubview(deleteLabel)
        autoDeleteRow.addArrangedSubview(NSView())
        autoDeleteRow.addArrangedSubview(autoDeleteSwitch)
        autoDeleteRow.alignment = .centerY
        autoDeleteRow.spacing = Self.spacing

        volumeBoostSwitch.controlSize = .small
        volumeBoostSwitch.target = self
        volumeBoostSwitch.action = #selector(volumeBoostChanged)
        volumeBoostSwitch.setAccessibilityLabel("Volume Boost")
        volumeBoostSwitch.setAccessibilityHelp("Allows volume up to 200 percent for this playback queue. Higher levels may distort audio.")
        volumeBoostSwitch.toolTip = "Allow volume up to 200% for this playback queue"
        volumeBoostSwitch.setContentHuggingPriority(.required, for: .horizontal)
        let boostLabel = NSTextField(labelWithString: "Volume Boost")
        boostLabel.setAccessibilityHidden(true)
        let boostRow = NSStackView(views: [boostLabel, NSView(), volumeBoostSwitch])
        boostRow.alignment = .centerY
        boostRow.spacing = Self.spacing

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
        let pipHeight = max(pipLabel.intrinsicContentSize.height, autoPiPSwitch.intrinsicContentSize.height)
        let boostHeight = max(boostLabel.intrinsicContentSize.height, volumeBoostSwitch.intrinsicContentSize.height)
        baseContentHeight = max(Self.height, ceil(2 * Self.padding + 4 * Self.spacing + pipHeight + boostHeight
            + speedLabel.intrinsicContentSize.height + speedControl.intrinsicContentSize.height
            + HUDSubtitleSettingsView.visibleHeight - Self.spacing))
        [pipRow, boostRow, speedLabel, speedControl, subtitleSettings].forEach { stack.addArrangedSubview($0) }
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = Self.spacing
        stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(scroll)
        let document = FlippedDocument()
        document.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = document
        document.addSubview(stack)
        documentHeight = document.heightAnchor.constraint(equalToConstant: fittedHeight)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: content.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            documentHeight,
            stack.topAnchor.constraint(equalTo: document.topAnchor, constant: Self.padding),
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: Self.padding),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -Self.padding),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: document.bottomAnchor, constant: -Self.padding),
            pipRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            boostRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            speedControl.widthAnchor.constraint(equalTo: stack.widthAnchor),
            subtitleSettings.widthAnchor.constraint(equalTo: stack.widthAnchor),
            subtitleSettings.heightAnchor.constraint(equalToConstant: HUDSubtitleSettingsView.visibleHeight - Self.spacing),
        ])
        updateAutoDelete(nil)
    }

    private func updateKeyboardOrder() {
        nextKeyView = autoPiPSwitch
        var controls = [autoPiPSwitch] as [NSView]
        if autoDeleteEnabled != nil { controls.append(autoDeleteSwitch) }
        controls += [volumeBoostSwitch, speedControl, subtitleSettings.resetButton] + subtitleSettings.keyboardControls
        for (control, next) in zip(controls, controls.dropFirst() + [autoPiPSwitch]) {
            control.nextKeyView = next
        }
    }

    override func layout() {
        super.layout()
        guard bounds.width > 0, bounds.height > 0 else { return }
        let needsScroll = fittedHeight > bounds.height + 0.5
        if scroll.hasVerticalScroller != needsScroll {
            scroll.hasVerticalScroller = needsScroll
            resetScrollOnLayout = true
        }
        scroll.layoutSubtreeIfNeeded()
        let viewportSize = scroll.contentView.bounds.size
        if lastViewportSize != viewportSize {
            lastViewportSize = viewportSize
            resetScrollOnLayout = true
        }
        // AppKit can preserve the previous bottom edge when an initially
        // zero-height clip is resized or the document gains/removes a row.
        // A newly shown or resized panel always starts at its actual top.
        if resetScrollOnLayout || !needsScroll {
            scroll.contentView.scroll(to: .zero)
            scroll.reflectScrolledClipView(scroll.contentView)
            resetScrollOnLayout = false
        }
    }

    func updateAutoDelete(_ enabled: Bool?) {
        if (autoDeleteEnabled == nil) != (enabled == nil) { resetScrollOnLayout = true }
        autoDeleteEnabled = enabled
        if enabled != nil, autoDeleteRow.superview == nil {
            stack.insertArrangedSubview(autoDeleteRow, at: 1)
            autoDeleteRowWidth = autoDeleteRow.widthAnchor.constraint(equalTo: stack.widthAnchor)
            autoDeleteRowWidth?.isActive = true
        } else if enabled == nil, autoDeleteRow.superview != nil {
            // Do not keep a hidden arranged subview with a required width.
            // AppKit can retain its stack geometry and compress other rows.
            autoDeleteRowWidth?.isActive = false
            autoDeleteRowWidth = nil
            stack.removeArrangedSubview(autoDeleteRow)
            autoDeleteRow.removeFromSuperview()
        }
        autoDeleteSwitch.state = enabled == true ? .on : .off
        autoDeleteSwitch.isEnabled = enabled != nil
        autoDeleteSwitch.setAccessibilityHidden(enabled == nil)
        documentHeight.constant = fittedHeight
        updateKeyboardOrder()
        needsLayout = true
    }

    @objc private func autoDeleteChanged() {
        guard let enabled = autoDeleteEnabled else { return }
        // The persisted state, not a speculative switch click, is authoritative.
        autoDeleteSwitch.state = enabled ? .on : .off
        onAutoDeleteToggle?()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    static func frame(above anchor: NSRect, in bounds: NSRect, contentHeight: CGFloat = height) -> NSRect {
        let panelWidth = min(width, max(0, bounds.width - 2 * HUDMetrics.smallGap))
        let x = max(bounds.minX + HUDMetrics.smallGap,
                    min(anchor.maxX - panelWidth, bounds.maxX - HUDMetrics.smallGap - panelWidth))
        let y = anchor.maxY + gap
        return NSRect(x: x, y: y, width: panelWidth, height: min(contentHeight, max(0, bounds.maxY - HUDMetrics.smallGap - y)))
    }

    func updateAutoPiP(_ enabled: Bool) {
        autoPiPSwitch.state = enabled ? .on : .off
        subtitleSettings.refresh()
    }

    func updateVolumeBoost(_ enabled: Bool) {
        volumeBoostSwitch.state = enabled ? .on : .off
    }

    @objc private func volumeBoostChanged() { onVolumeBoostChange?(volumeBoostSwitch.state == .on) }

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
