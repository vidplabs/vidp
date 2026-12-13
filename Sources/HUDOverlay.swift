// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import CMPV

// MARK: - HUD Overlay

/// Slider that reports when a scrub gesture begins and ends so the HUD can
/// pause on hold and resume on release.
final class ScrubSlider: NSSlider {
    var onBegin: (() -> Void)?
    var onEnd: (() -> Void)?
    var onFocus: (() -> Void)?
    var mediaDuration: Double = 0

    override func becomeFirstResponder() -> Bool {
        onFocus?()
        return super.becomeFirstResponder()
    }

    override func accessibilityValueDescription() -> String? {
        guard mediaDuration.isFinite, mediaDuration > 0 else { return "Unavailable" }
        return
            "\(Self.spokenTime(doubleValue * mediaDuration)) of \(Self.spokenTime(mediaDuration))"
    }

    /// Localized, pluralized time without zero units, e.g. "1 minute, 30 seconds".
    static func spokenTime(_ seconds: Double, calendar: Calendar = .autoupdatingCurrent) -> String {
        let total = seconds.isFinite ? max(0, seconds.rounded(.down)) : 0
        let formatter = DateComponentsFormatter()
        formatter.calendar = calendar
        formatter.unitsStyle = .full
        if total < 1 {
            formatter.allowedUnits = [.second]
            formatter.zeroFormattingBehavior = .pad
        } else {
            formatter.allowedUnits = [.hour, .minute, .second]
            formatter.zeroFormattingBehavior = [.dropLeading, .dropMiddle, .dropTrailing]
        }
        return formatter.string(from: total) ?? ""
    }

    override func mouseDown(with event: NSEvent) {
        onBegin?()
        super.mouseDown(with: event)
        onEnd?()
    }
}

/// Reveal controls before AppKit moves keyboard focus into them.
final class PlayerControlButton: NSButton {
    var onFocus: (() -> Void)?
    var usesHUDVibrancy = false

    override var allowsVibrancy: Bool { usesHUDVibrancy || super.allowsVibrancy }

    override func becomeFirstResponder() -> Bool {
        onFocus?()
        return super.becomeFirstResponder()
    }
}

final class NudgeUpLabel: NSTextField {
    var yNudge: CGFloat = 1
    override var alignmentRectInsets: NSEdgeInsets {
        NSEdgeInsets(top: yNudge, left: 0, bottom: -yNudge, right: 0)
    }
}

/// OSD indicator (volume/skip) — display-only, never intercepts clicks. A plain
/// NSStackView eats them even at alpha 0: AppKit hit-testing ignores transparency.
final class ClickThroughStackView: NSStackView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

final class HUDOverlayView: NSView {
    private var hideTimer: Timer?
    private var lockedIconTimer: Timer?
    private(set) var controlsLocked = false
    private var lockGlass: HUDControlSurface!
    var onControlsLockToggle: (() -> Void)?
    private var displayTimer: Timer?
    private var voiceOverObservation: NSKeyValueObservation?
    private(set) var isPaused: Bool = false
    private(set) var isFileLoaded: Bool = false
    private let hideDelay: TimeInterval = 3.0
    private let pausedTitleDelay: TimeInterval = 10.0
    weak var playerView: PlayerView?
    private var controlViews: [NSView] = []
    private var isPausedTitleVisible = false

    private var playGlass: HUDControlSurface!
    private var rewindGlass: HUDControlSurface!
    private var forwardGlass: HUDControlSurface!
    private var settingsGlass: HUDControlSurface!
    private var nextGlass: HUDControlSurface!
    private var muteGlass: HUDControlSurface!
    private var audioGlass: HUDControlSurface!
    private var subsGlass: HUDControlSurface!
    private var speedGlass: HUDControlSurface!
    private(set) var isSpeedMenuOpen = false
    var transportStack: NSStackView!
    var onSettingsToggle: (() -> Void)?
    var onPiPToggle: (() -> Void)?
    var onFullscreenToggle: (() -> Void)?
    var onBack: (() -> Void)?
    var onSupport: (() -> Void)?

    private var elapsedLabel: NSTextField!
    private var remainingLabel: NSTextField!
    private var progressBar: NSSlider!
    private var wasHidden = false
    private var isScrubbing = false
    private var wasPlayingBeforeScrub = false
    private var titleCardView: NSView!
    private var titleStack: NSStackView!
    private var titleAccentView: ClickThroughStackView!
    private var pausedTitleAccentView: ClickThroughStackView!
    private var controlSurfaces: [HUDControlSurface] = []

    private enum WidthBand { case top, bottom }
    private enum HUDItem: Hashable {
        case back, support, mute, audio, subtitles, speed, pip, lock, next, settings, fullscreen, title
    }
    private struct WidthButton {
        let id: HUDItem
        let surface: HUDControlSurface
        let hideOrder: Int?
        var emergencyHideOrder: Int? = nil
    }

    private var widthButtons: [WidthBand: [WidthButton]] = [:]
    private var unavailableWidthButtons: Set<HUDItem> = [.audio, .subtitles, .next]
    private var topLeftInset: NSLayoutConstraint!
    private var topRightInset: NSLayoutConstraint!
    private var topRightLockGap: NSLayoutConstraint!
    private var topHUDRows: [NSStackView] = []
    private var titleWidthLimit: NSLayoutConstraint!
    private var metaWidthLimit: NSLayoutConstraint!
    private static let hudControlSpacing: CGFloat = 12
    private static let minimumTitleWidth: CGFloat = 96
    private var titleLabel: NSTextField!
    private var metaLabel: NSTextField!
    private var pausedTitleLabel: NSTextField!
    private var pausedMetaLabel: NSTextField!
    private var metaHeight: NSLayoutConstraint!
    private var smoothTimer: Timer?
    // mpv_command blocks the main thread; seeking on every mouseMove stalls the
    // slider's tracking loop. Coalesce.
    private let seekMinInterval: TimeInterval = 1.0 / 20.0
    private var pendingSeek: Double?
    private var lastSeekAt: TimeInterval = -1

    var volumeLabel: NSTextField!
    var volumeIconView: NSImageView!
    var volumeStack: NSStackView!
    // OSD icons match the 90 play-button presence: base boxes (40/55/48, tuned
    // so all three render the same height), scaled uniformly.
    static let osdScale: CGFloat = 2.25
    // HUD type scale. Fixed, not window-relative: the window is sized from the
    // video's aspect ratio, so width-scaling gave every video a different size.
    static let titlePointSize: CGFloat = 30
    static let metaScale: CGFloat = 2.0 / 3.0
    private static let pausedTitlePointSize: CGFloat = titlePointSize * 1.5
    private static let pausedMetaPointSize: CGFloat = titlePointSize * metaScale * 1.5
    private static let contentInset: CGFloat = 36
    private static let titleAccentWidth: CGFloat = 5
    private static let titleTextInset: CGFloat = 20
    private static let topControlInset: CGFloat = 36
    private static let topControlDiameter: CGFloat = 40
    var volumeIconWidth: NSLayoutConstraint!
    var volumeIconHeight: NSLayoutConstraint!
    var volumeCenterY: NSLayoutConstraint!
    var volumeAboveTransport: NSLayoutConstraint!
    private var volumeHideTimer: Timer?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        alphaValue = 0
        isHidden = true

        rewindGlass = makeTransportButton(
            symbol: "gobackward.10", label: "Rewind 10 seconds", pointSize: 28, diameter: 60,
            action: #selector(rewindTapped))
        playGlass = makeTransportButton(
            symbol: "play.fill", label: "Play", pointSize: 42, diameter: 90,
            action: #selector(playTapped))
        forwardGlass = makeTransportButton(
            symbol: "goforward.10", label: "Forward 10 seconds", pointSize: 28, diameter: 60,
            action: #selector(forwardTapped))

        transportStack = NSStackView(views: [rewindGlass.view, playGlass.view, forwardGlass.view])
        transportStack.spacing = 44
        transportStack.alignment = .centerY
        transportStack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(transportStack)

        NSLayoutConstraint.activate([
            transportStack.centerXAnchor.constraint(equalTo: centerXAnchor),
            transportStack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])

        // Top-left: back + support buttons
        let backGlass = makeTransportButton(
            symbol: "chevron.left", label: "Back to library", pointSize: 15,
            diameter: Self.topControlDiameter,
            action: #selector(backTapped))
        let supportGlass = makeTransportButton(
            symbol: "heart", label: "Support Vidp — Buy Me a Coffee", pointSize: 15,
            diameter: Self.topControlDiameter,
            action: #selector(supportTapped))
        supportGlass.button.toolTip = "Support Vidp — Buy Me a Coffee"
        let topLeftRow = makeWidthManagedRow(.top, [
            WidthButton(id: .back, surface: backGlass, hideOrder: 40), // Close Video (⌘W)
            WidthButton(id: .support, surface: supportGlass, hideOrder: 10), // App menu
        ])
        topLeftInset = topLeftRow.leadingAnchor.constraint(
            equalTo: leadingAnchor, constant: Self.contentInset)
        NSLayoutConstraint.activate([
            topLeftRow.topAnchor.constraint(equalTo: topAnchor, constant: Self.topControlInset),
            topLeftInset,
        ])

        // Top-right: mute + audio + subtitles + speed + PiP + lock
        muteGlass = makeTransportButton(
            symbol: "speaker.wave.2", label: "Mute", pointSize: 15,
            diameter: Self.topControlDiameter,
            action: #selector(muteTapped))
        audioGlass = makeTransportButton(
            symbol: "waveform", label: "Audio tracks", pointSize: 15,
            diameter: Self.topControlDiameter,
            action: #selector(audioTapped(_:)))
        subsGlass = makeTransportButton(
            symbol: "captions.bubble", label: "Subtitles", pointSize: 15,
            diameter: Self.topControlDiameter,
            action: #selector(subtitleTapped(_:)))
        speedGlass = makeTransportButton(
            symbol: "gauge.with.dots.needle.67percent", label: "Playback speed", pointSize: 15,
            diameter: Self.topControlDiameter, action: #selector(speedTapped(_:)))
        speedGlass.button.setAccessibilityRole(.menuButton)
        speedGlass.button.setAccessibilityHelp("Opens the playback speed menu.")
        let pipGlass = makeTransportButton(
            symbol: "pip.enter", label: "Toggle Picture in Picture", pointSize: 15,
            diameter: Self.topControlDiameter,
            action: #selector(pipTapped))
        let topRow = makeWidthManagedRow(.top, [
            WidthButton(id: .mute, surface: muteGlass, hideOrder: 30), // M
            WidthButton(id: .audio, surface: audioGlass, hideOrder: nil, emergencyHideOrder: 20),
            WidthButton(id: .subtitles, surface: subsGlass, hideOrder: nil, emergencyHideOrder: 30),
            WidthButton(id: .speed, surface: speedGlass, hideOrder: nil, emergencyHideOrder: 10),
            WidthButton(id: .pip, surface: pipGlass, hideOrder: 20), // P
        ])
        lockGlass = makeTransportButton(
            symbol: "lock.open", label: "Lock Controls", pointSize: 15,
            diameter: Self.topControlDiameter, action: #selector(lockTapped))
        lockGlass.button.setAccessibilityValue("Unlocked")
        addSubview(lockGlass.view)
        // Keep the lock separate from the hidden HUD groups so Unlock stays in place.
        widthButtons[.top, default: []].append(
            WidthButton(id: .lock, surface: lockGlass, hideOrder: nil))
        topHUDRows = [topLeftRow, topRow]
        topRightLockGap = topRow.trailingAnchor.constraint(
            equalTo: lockGlass.view.leadingAnchor, constant: -Self.hudControlSpacing)
        topRightInset = lockGlass.view.trailingAnchor.constraint(
            equalTo: trailingAnchor, constant: -Self.contentInset)
        NSLayoutConstraint.activate([
            topRow.topAnchor.constraint(equalTo: topAnchor, constant: Self.topControlInset),
            topRightLockGap,
            lockGlass.view.topAnchor.constraint(equalTo: topAnchor, constant: Self.topControlInset),
            topRightInset,
        ])
        updateSpeedButton()

        // Title above progress bar, left-aligned
        titleAccentView = ClickThroughStackView()
        titleAccentView.wantsLayer = true
        titleAccentView.layer?.backgroundColor = NSColor(white: 1, alpha: 0.5).cgColor
        titleAccentView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(titleAccentView)

        titleCardView = NSView()
        titleCardView.translatesAutoresizingMaskIntoConstraints = false
        titleCardView.wantsLayer = true
        titleCardView.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.68).cgColor
        titleCardView.isHidden = true
        addSubview(titleCardView)

        titleLabel = NSTextField(labelWithString: "")
        titleLabel.font = AppSettings.hudFont(
            named: AppSettings.hudFontName, size: Self.titlePointSize,
            bold: AppSettings.hudBold, italic: AppSettings.hudItalic)
        titleLabel.textColor = .white
        titleLabel.lineBreakMode = .byWordWrapping
        titleLabel.maximumNumberOfLines = 0
        titleLabel.cell?.wraps = true
        titleLabel.cell?.isScrollable = false
        titleLabel.setContentHuggingPriority(.required, for: .vertical)
        titleLabel.setContentCompressionResistancePriority(.required, for: .vertical)
        // Low compression resistance stops long titles pushing the window wider
        // during layout passes (fullscreen exit re-solves window fitting size).
        titleLabel.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        titleLabel.setContentHuggingPriority(.init(1), for: .horizontal)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        applyTitleStyle()

        // Meta line above the title: S01E01 / year at 2/3 size, half opacity
        metaLabel = NSTextField(labelWithString: "")
        metaLabel.font = AppSettings.hudFont(
            named: AppSettings.hudFontName,
            size: Self.titlePointSize * Self.metaScale,
            bold: AppSettings.hudBold, italic: AppSettings.hudItalic)
        metaLabel.textColor = NSColor(white: 1, alpha: 0.5)
        metaLabel.lineBreakMode = .byTruncatingTail
        metaLabel.translatesAutoresizingMaskIntoConstraints = false
        metaLabel.isHidden = true

        pausedTitleLabel = NSTextField(labelWithString: "")
        pausedTitleLabel.font = AppSettings.hudFont(
            named: AppSettings.hudFontName,
            size: Self.pausedTitlePointSize,
            bold: AppSettings.hudBold, italic: AppSettings.hudItalic)
        pausedTitleLabel.textColor = .white
        pausedTitleLabel.lineBreakMode = .byWordWrapping
        pausedTitleLabel.maximumNumberOfLines = 0
        pausedTitleLabel.cell?.wraps = true
        pausedTitleLabel.cell?.isScrollable = false
        pausedTitleLabel.setContentHuggingPriority(.required, for: .vertical)
        pausedTitleLabel.setContentCompressionResistancePriority(.required, for: .vertical)
        pausedTitleLabel.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        pausedTitleLabel.setContentHuggingPriority(.init(1), for: .horizontal)
        pausedTitleLabel.translatesAutoresizingMaskIntoConstraints = false

        pausedMetaLabel = NSTextField(labelWithString: "")
        pausedMetaLabel.font = AppSettings.hudFont(
            named: AppSettings.hudFontName,
            size: Self.pausedMetaPointSize,
            bold: AppSettings.hudBold, italic: AppSettings.hudItalic)
        pausedMetaLabel.textColor = metaLabel.textColor
        pausedMetaLabel.lineBreakMode = .byTruncatingTail
        pausedMetaLabel.translatesAutoresizingMaskIntoConstraints = false
        pausedMetaLabel.isHidden = true

        titleStack = NSStackView(views: [pausedMetaLabel, pausedTitleLabel])
        titleStack.orientation = .vertical
        titleStack.alignment = .leading
        titleStack.spacing = 2
        titleStack.translatesAutoresizingMaskIntoConstraints = false
        titleCardView.addSubview(titleStack)

        pausedTitleAccentView = ClickThroughStackView()
        pausedTitleAccentView.wantsLayer = true
        pausedTitleAccentView.layer?.backgroundColor = NSColor(white: 1, alpha: 0.5).cgColor
        pausedTitleAccentView.translatesAutoresizingMaskIntoConstraints = false
        titleCardView.addSubview(pausedTitleAccentView)

        addSubview(titleLabel)
        addSubview(metaLabel)

        // Bottom progress bar
        let timeFont = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular)

        elapsedLabel = NudgeUpLabel(labelWithString: "00:00:00")
        elapsedLabel.font = timeFont
        elapsedLabel.textColor = .white
        elapsedLabel.translatesAutoresizingMaskIntoConstraints = false

        remainingLabel = NudgeUpLabel(labelWithString: "-00:00:00")
        remainingLabel.font = timeFont
        remainingLabel.textColor = NSColor(white: 1, alpha: 0.6)
        remainingLabel.translatesAutoresizingMaskIntoConstraints = false

        progressBar = ScrubSlider(
            value: 0, minValue: 0, maxValue: 1,
            target: self, action: #selector(scrubChanged))
        progressBar.isContinuous = true
        progressBar.setAccessibilityLabel("Playback position")
        progressBar.setAccessibilityHelp("Use the arrow keys to seek.")
        progressBar.isEnabled = false
        elapsedLabel.setAccessibilityLabel("Elapsed time")
        remainingLabel.setAccessibilityLabel("Remaining time")
        progressBar.trackFillColor = AppSettings.progressNSColor
        progressBar.translatesAutoresizingMaskIntoConstraints = false
        (progressBar as? ScrubSlider)?.onBegin = { [weak self] in self?.scrubBegan() }
        (progressBar as? ScrubSlider)?.onEnd = { [weak self] in self?.scrubEnded() }
        (progressBar as? ScrubSlider)?.onFocus = { [weak self] in self?.revealControls() }

        let barRow = NSStackView(views: [elapsedLabel, progressBar, remainingLabel])
        barRow.spacing = 10
        barRow.alignment = .centerY
        barRow.translatesAutoresizingMaskIntoConstraints = false

        addSubview(barRow)

        // Bottom right: next + settings + fullscreen above progress bar
        nextGlass = makeTransportButton(
            symbol: "chevron.right.2", label: "Next video", pointSize: 15, diameter: 40,
            action: #selector(nextTapped))
        nextGlass.view.isHidden = true
        settingsGlass = makeTransportButton(
            symbol: "gearshape", label: "Settings", pointSize: 15, diameter: 40,
            action: #selector(settingsTapped))
        let fullscreenGlass = makeTransportButton(
            symbol: "arrow.up.left.and.arrow.down.right", label: "Toggle full screen",
            pointSize: 15, diameter: 40,
            action: #selector(fullscreenTapped))
        let bottomRightRow = makeWidthManagedRow(.bottom, [
            WidthButton(id: .next, surface: nextGlass, hideOrder: 10), // L
            WidthButton(id: .settings, surface: settingsGlass, hideOrder: 40), // App menu
            WidthButton(id: .fullscreen, surface: fullscreenGlass, hideOrder: 30), // F
        ])
        titleWidthLimit = titleLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 0)
        metaWidthLimit = metaLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 0)
        NSLayoutConstraint.activate([titleWidthLimit, metaWidthLimit])
        updateControlAccessibility()
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(accessibilityDisplayOptionsChanged(_:)),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: NSWorkspace.shared)

        NSLayoutConstraint.activate([
            titleCardView.leadingAnchor.constraint(equalTo: leadingAnchor),
            titleCardView.trailingAnchor.constraint(equalTo: trailingAnchor),
            titleCardView.topAnchor.constraint(equalTo: topAnchor),
            titleCardView.bottomAnchor.constraint(equalTo: bottomAnchor),
            titleStack.leadingAnchor.constraint(
                equalTo: barRow.leadingAnchor, constant: Self.titleTextInset),
            titleStack.trailingAnchor.constraint(equalTo: barRow.trailingAnchor),
            titleStack.topAnchor.constraint(
                equalTo: titleCardView.topAnchor, constant: Self.topControlInset),
            pausedTitleAccentView.leadingAnchor.constraint(equalTo: barRow.leadingAnchor),
            pausedTitleAccentView.widthAnchor.constraint(equalToConstant: Self.titleAccentWidth),
            pausedTitleAccentView.topAnchor.constraint(equalTo: titleStack.topAnchor),
            pausedTitleAccentView.bottomAnchor.constraint(equalTo: titleStack.bottomAnchor),
            barRow.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.contentInset),
            barRow.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.contentInset),
            barRow.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Self.contentInset),
            bottomRightRow.trailingAnchor.constraint(equalTo: barRow.trailingAnchor),
            bottomRightRow.bottomAnchor.constraint(equalTo: barRow.topAnchor, constant: -12),
            titleAccentView.leadingAnchor.constraint(equalTo: barRow.leadingAnchor),
            titleAccentView.widthAnchor.constraint(equalToConstant: Self.titleAccentWidth),
            titleAccentView.topAnchor.constraint(equalTo: metaLabel.topAnchor),
            titleAccentView.bottomAnchor.constraint(equalTo: titleLabel.bottomAnchor),
            titleLabel.leadingAnchor.constraint(
                equalTo: barRow.leadingAnchor, constant: Self.titleTextInset),
            titleLabel.bottomAnchor.constraint(equalTo: barRow.topAnchor, constant: -8),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: barRow.trailingAnchor),
            metaLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            metaLabel.trailingAnchor.constraint(lessThanOrEqualTo: barRow.trailingAnchor),
            pausedTitleLabel.widthAnchor.constraint(equalTo: titleStack.widthAnchor),
            pausedMetaLabel.widthAnchor.constraint(equalTo: titleStack.widthAnchor),
        ])
        // The time labels may compress on exceptionally narrow portrait videos.
        let preferredTimeWidths = [elapsedLabel, remainingLabel].compactMap { $0 }.map {
            $0.widthAnchor.constraint(greaterThanOrEqualToConstant: 48)
        }
        preferredTimeWidths.forEach { $0.priority = .defaultHigh }
        NSLayoutConstraint.activate(preferredTimeWidths)

        metaHeight = metaLabel.heightAnchor.constraint(equalToConstant: 0)
        metaHeight.isActive = true
        metaLabel.bottomAnchor.constraint(equalTo: titleLabel.topAnchor, constant: -2).isActive =
            true

        controlViews = [
            transportStack, topLeftRow, topRow, barRow, bottomRightRow,
            titleAccentView, titleLabel, metaLabel,
        ]
        controlViews.forEach { $0.alphaValue = 1 }
        setAccessibilityHidden(true)

        addTrackingArea(
            NSTrackingArea(
                rect: .zero,
                options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                owner: self))

        NotificationCenter.default.addObserver(
            self, selector: #selector(settingsDidChange),
            name: .appSettingsDidChange, object: nil)
        voiceOverObservation = NSWorkspace.shared.observe(\.isVoiceOverEnabled) {
            [weak self] _, _ in
            DispatchQueue.main.async { self?.revealControls() }
        }
    }

    override func layout() {
        updateWidthManagedVisibility()
        super.layout()
        pausedTitleLabel.preferredMaxLayoutWidth = max(
            0, bounds.width - 2 * Self.contentInset - Self.titleTextInset)
    }

    /// Add controls through this helper so the view order and width policy are registered together.
    private func makeWidthManagedRow(_ band: WidthBand, _ buttons: [WidthButton]) -> NSStackView {
        widthButtons[band, default: []].append(contentsOf: buttons)
        let row = NSStackView(views: buttons.map { $0.surface.view })
        row.spacing = Self.hudControlSpacing
        row.alignment = .centerY
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        return row
    }

    private func updateWidthManagedVisibility() {
        guard titleWidthLimit != nil else { return }
        let normalControlsVisible = !controlsLocked && !isPausedTitleVisible
        typealias Item = HUDWidthPolicy.Item<HUDItem>
        let spacing = Self.hudControlSpacing
        let usableWidth = max(0, bounds.width - 2 * Self.contentInset)
        for band in [WidthBand.top, .bottom] {
            // Keep the top-right anchor current on resize even if only Unlock is showing.
            if band == .bottom && !normalControlsVisible { continue }
            let buttons = widthButtons[band, default: []]
            var items = buttons.filter { !unavailableWidthButtons.contains($0.id) }.map {
                Item(id: $0.id, minimumWidth: $0.surface.width, hideOrder: $0.hideOrder)
            }
            if band == .bottom, !titleLabel.stringValue.isEmpty {
                items.append(Item(id: .title, minimumWidth: Self.minimumTitleWidth, hideOrder: 20))
            }
            var visible = HUDWidthPolicy.fit(items, within: usableWidth, spacing: spacing)
            if band == .top {
                // At extreme widths, compact against the actual window before
                // dropping buttons without shortcuts. Unlock never disappears.
                let remaining = items.filter { visible.contains($0.id) }
                if HUDWidthPolicy.widthUsed(remaining, spacing: 0) > bounds.width {
                    let emergency = buttons.filter { visible.contains($0.id) }.map {
                        Item(id: $0.id, minimumWidth: $0.surface.width, hideOrder: $0.emergencyHideOrder)
                    }
                    visible = HUDWidthPolicy.fit(emergency, within: bounds.width, spacing: 0)
                }
            }
            for button in buttons where button.id != .lock {
                let hidden = !visible.contains(button.id)
                if button.surface.view.isHidden != hidden {
                    if hidden, let focused = window?.firstResponder as? NSView,
                       focused.isDescendant(of: button.surface.view) {
                        window?.makeFirstResponder(playerView)
                    }
                    button.surface.view.isHidden = hidden
                }
            }
            let visibleItems = items.filter { visible.contains($0.id) }
            if band == .top {
                // Compact the gaps and then the edge padding before displacing a protected control.
                let buttonWidth = HUDWidthPolicy.widthUsed(visibleItems, spacing: 0)
                let gapCount = CGFloat(max(1, visibleItems.count - 1))
                let fittedInset = min(Self.contentInset, max(0, (bounds.width - buttonWidth) / 2))
                let fittedSpacing = min(
                    spacing, max(0, (bounds.width - 2 * fittedInset - buttonWidth) / gapCount))
                for row in topHUDRows where row.spacing != fittedSpacing { row.spacing = fittedSpacing }
                if topRightLockGap.constant != -fittedSpacing { topRightLockGap.constant = -fittedSpacing }
                if topLeftInset.constant != fittedInset { topLeftInset.constant = fittedInset }
                // Keep Unlock anchored at the same inset used by the normal HUD.
                if topRightInset.constant != -fittedInset { topRightInset.constant = -fittedInset }
            } else {
                let buttonItems = visibleItems.filter { $0.id != .title }
                let buttonWidth = HUDWidthPolicy.widthUsed(buttonItems, spacing: spacing)
                let gap = buttonItems.isEmpty ? 0 : spacing
                let width = max(0, usableWidth - buttonWidth - gap - Self.titleTextInset)
                let titleHidden = !visible.contains(.title)
                if titleWidthLimit.constant != width { titleWidthLimit.constant = width }
                if metaWidthLimit.constant != width { metaWidthLimit.constant = width }
                if titleLabel.preferredMaxLayoutWidth != width { titleLabel.preferredMaxLayoutWidth = width }
                let metaHidden = titleHidden || metaLabel.stringValue.isEmpty
                if titleLabel.isHidden != titleHidden { titleLabel.isHidden = titleHidden }
                if titleAccentView.isHidden != titleHidden { titleAccentView.isHidden = titleHidden }
                if metaLabel.isHidden != metaHidden { metaLabel.isHidden = metaHidden }
                if metaHeight.isActive != metaHidden { metaHeight.isActive = metaHidden }
            }
        }
    }

    func updateAvailablePlaybackControls(audio: Bool, subtitles: Bool, next: Bool) {
        for (id, available) in [(HUDItem.audio, audio), (.subtitles, subtitles), (.next, next)] {
            if available { unavailableWidthButtons.remove(id) }
            else { unavailableWidthButtons.insert(id) }
        }
        needsLayout = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // Keep the native macOS 26 surface and its original view hierarchy.
    final class HUDControlSurface {
        let view: NSView
        let button: NSButton
        let radius: CGFloat
        let width: CGFloat
        private var appliedAccessibilityAppearance = false

        init(button: PlayerControlButton, width: CGFloat, height: CGFloat) {
            self.button = button
            self.width = width
            radius = min(width, height) / 2

            if #available(macOS 26, *) {
                let glass = NSGlassEffectView()
                glass.style = .clear
                glass.cornerRadius = radius
                glass.contentView = button
                view = glass
            } else {
                let material = NSVisualEffectView()
                material.material = .hudWindow
                material.blendingMode = .withinWindow
                material.state = .active
                material.appearance = NSAppearance(named: .vibrantDark)
                button.usesHUDVibrancy = true
                button.contentTintColor = .labelColor
                button.translatesAutoresizingMaskIntoConstraints = false
                material.addSubview(button)
                NSLayoutConstraint.activate([
                    button.leadingAnchor.constraint(equalTo: material.leadingAnchor),
                    button.trailingAnchor.constraint(equalTo: material.trailingAnchor),
                    button.topAnchor.constraint(equalTo: material.topAnchor),
                    button.bottomAnchor.constraint(equalTo: material.bottomAnchor),
                ])
                view = material
            }

            view.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                view.widthAnchor.constraint(equalToConstant: width),
                view.heightAnchor.constraint(equalToConstant: height),
            ])
        }

        func updateAccessibility(reduceTransparency: Bool, increaseContrast: Bool) {
            let isLegacy = view is NSVisualEffectView
            let needsOverride = reduceTransparency || increaseContrast
            guard isLegacy || needsOverride || appliedAccessibilityAppearance else { return }
            appliedAccessibilityAppearance = needsOverride
            // AppKit renders both native effects. Add an opaque backing when
            // requested so no video shows through, and an edge for contrast.
            if isLegacy || needsOverride {
                view.wantsLayer = true
                view.layer?.cornerRadius = radius
            }
            if isLegacy {
                view.layer?.masksToBounds = true
            }
            view.layer?.backgroundColor = reduceTransparency ? NSColor.black.cgColor : nil
            view.layer?.borderWidth = increaseContrast ? 2 : 0
            view.layer?.borderColor = increaseContrast ? NSColor.white.cgColor : nil
        }
    }

    private func makeControlSurface(
        button: PlayerControlButton, width: CGFloat, height: CGFloat
    ) -> HUDControlSurface {
        let surface = HUDControlSurface(button: button, width: width, height: height)
        controlSurfaces.append(surface)
        return surface
    }

    @objc private func accessibilityDisplayOptionsChanged(_ notification: Notification) {
        updateControlAccessibility()
    }

    private func updateControlAccessibility() {
        let workspace = NSWorkspace.shared
        for surface in controlSurfaces {
            surface.updateAccessibility(
                reduceTransparency: workspace.accessibilityDisplayShouldReduceTransparency,
                increaseContrast: workspace.accessibilityDisplayShouldIncreaseContrast)
        }
    }

    // MARK: - Transport buttons

    private func makeTransportButton(
        symbol: String, label: String, pointSize: CGFloat,
        diameter: CGFloat, action: Selector
    ) -> HUDControlSurface {
        let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .medium)
        let img =
            NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(config) ?? NSImage()

        let button = PlayerControlButton(image: img, target: self, action: action)
        button.onFocus = { [weak self] in self?.revealControls() }
        button.setAccessibilityLabel(label)
        button.toolTip = label
        button.focusRingType = .exterior
        button.isBordered = false
        button.contentTintColor = .white
        button.wantsLayer = true

        return makeControlSurface(button: button, width: diameter, height: diameter)
    }

    @objc private func rewindTapped() {
        playerView?.seek(seconds: -10)
        resetHideTimer()
    }
    @objc private func playTapped() {
        playerView?.cyclePause()
        resetHideTimer()
    }
    @objc private func forwardTapped() {
        playerView?.seek(seconds: 10)
        resetHideTimer()
    }
    @objc private func backTapped() {
        onBack?()
        resetHideTimer()
    }
    @objc private func supportTapped() {
        onSupport?()
        resetHideTimer()
    }

    private func showTrackMenu(type: String, property: String, for button: NSView) {
        guard let pv = playerView else { return }
        let tracks = pv.trackList().filter { ($0["type"] as? String) == type }
        guard !tracks.isEmpty else { return }
        let menu = NSMenu()
        let sel = #selector(trackMenuItemTapped(_:))
        if type == "sub" {
            let off = NSMenuItem(title: "Off", action: sel, keyEquivalent: "")
            off.target = self
            off.representedObject = property
            off.tag = 0
            let current = pv.trackList().first {
                ($0["type"] as? String) == type && ($0["selected"] as? Int64) == 1
            }
            if current == nil { off.state = .on }
            menu.addItem(off)
        }
        for track in tracks {
            guard let id = track["id"] as? Int64 else { continue }
            let title = (track["title"] as? String) ?? "Track \(id)"
            let lang = (track["lang"] as? String) ?? ""
            let label = lang.isEmpty ? title : "\(lang.uppercased()) — \(title)"
            let item = NSMenuItem(title: label, action: sel, keyEquivalent: "")
            item.target = self
            item.representedObject = property
            item.tag = Int(id)
            if (track["selected"] as? Int64) == 1 { item.state = .on }
            menu.addItem(item)
        }
        showMenuBelowButton(menu, button: button)
        resetHideTimer()
    }

    private func showMenuBelowButton(_ menu: NSMenu, button: NSView) {
        // Open just below the button; NSButton is flipped, so its bottom is maxY.
        let below = button.isFlipped ? button.bounds.maxY + 4 : button.bounds.minY - 4
        menu.popUp(positioning: nil, at: NSPoint(x: button.bounds.minX, y: below), in: button)
    }

    @objc private func pipTapped() {
        onPiPToggle?()
        resetHideTimer()
    }

    @objc private func muteTapped() {
        playerView?.toggleMute()
        resetHideTimer()
    }

    static let playbackSpeeds = [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0]

    @objc private func speedTapped(_ sender: NSButton) {
        guard let playerView, isFileLoaded, !isSpeedMenuOpen else { return }
        let speed = playerView.doubleProperty("speed") ?? 1.0
        revealControls()
        hideTimer?.invalidate()
        isSpeedMenuOpen = true
        defer {
            isSpeedMenuOpen = false
            resetHideTimer()
        }
        showMenuBelowButton(makeSpeedMenu(currentSpeed: speed), button: sender)
    }

    func makeSpeedMenu(currentSpeed: Double) -> NSMenu {
        let menu = NSMenu(title: "Playback Speed")
        for speed in Self.playbackSpeeds {
            let formatted = formatSpeed(speed)
            let item = NSMenuItem(
                title: speed == 1 ? "\(formatted) (Normal)" : formatted,
                action: #selector(speedMenuItemTapped(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = speed
            item.state = abs(currentSpeed - speed) < 0.0001 ? .on : .off
            menu.addItem(item)
        }
        return menu
    }

    @objc private func speedMenuItemTapped(_ sender: NSMenuItem) {
        guard isFileLoaded, let speed = sender.representedObject as? Double else { return }
        playerView?.setSpeed(speed)
    }

    func updateSpeedButton(_ speed: Double = 1.0) {
        let formatted = formatSpeed(speed)
        speedGlass.button.toolTip = "Speed: \(formatted)"
        speedGlass.button.setAccessibilityValue(formatted)
    }

    private func formatSpeed(_ value: Double) -> String {
        let rounded = round(value * 100) / 100
        var text = String(format: "%.2f", rounded)
        if text.hasSuffix(".00") {
            text = String(text.dropLast(3))
        } else if text.hasSuffix("0") {
            text = String(text.dropLast())
        }
        return "\(text)x"
    }

    func updateMuteIcon(muted: Bool) {
        let label = muted ? "Unmute" : "Mute"
        muteGlass.button.setAccessibilityLabel(label)
        muteGlass.button.toolTip = label
        let name = muted ? "speaker.slash.fill" : "speaker.wave.2"
        let config = NSImage.SymbolConfiguration(pointSize: 15, weight: .medium)
        muteGlass.button.image =
            NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
    }

    func setMuted(_ muted: Bool) {
        updateMuteIcon(muted: muted)
        if muted {
            guard volumeLabel != nil else { return }
            volumeLabel.isHidden = false
            setIconBox(40)
            setVolumeIcon("speaker.slash.fill")
            volumeLabel.stringValue = ""
            presentVolumeOSD()
        } else {
            let volume = Int(playerView?.doubleProperty("volume") ?? 100)
            showVolumeIndicator(volume)
        }
    }

    @objc private func fullscreenTapped() {
        onFullscreenToggle?()
        resetHideTimer()
    }

    @objc private func nextTapped() {
        playerView?.nextTrack()
        refreshNextButton()
        resetHideTimer()
    }

    func refreshNextButton() {
        if playerView?.delegate?.playerHasNext() == true { unavailableWidthButtons.remove(.next) }
        else { unavailableWidthButtons.insert(.next) }
        needsLayout = true
    }

    @objc private func subtitleTapped(_ sender: NSButton) {
        showTrackMenu(type: "sub", property: "sid", for: sender)
    }

    @objc private func audioTapped(_ sender: NSButton) {
        showTrackMenu(type: "audio", property: "aid", for: sender)
    }

    func refreshTrackButtons() {
        guard let pv = playerView else { return }
        let tracks = pv.trackList()
        let audioCount = tracks.filter { ($0["type"] as? String) == "audio" }.count
        let subCount = tracks.filter { ($0["type"] as? String) == "sub" }.count
        updateAvailablePlaybackControls(
            audio: audioCount > 1, subtitles: subCount > 0, next: pv.delegate?.playerHasNext() == true)
    }

    @objc private func settingsTapped() {
        onSettingsToggle?()
    }

    @objc private func settingsDidChange() {
        progressBar.trackFillColor = AppSettings.progressNSColor
        applyTitleStyle()
        applyMetaStyle(size: Self.titlePointSize * Self.metaScale)
        applyPausedTitleStyle()
        applyPausedMetaStyle()
        // layout() no longer runs per-pass, so this is what carries a font change
        // to the OSD label.
        volumeLabel?.font = AppSettings.hudFont(
            named: AppSettings.hudFontName,
            size: Self.titlePointSize * Self.osdScale,
            bold: AppSettings.hudBold, italic: AppSettings.hudItalic)
        needsLayout = true
    }

    @objc private func trackMenuItemTapped(_ sender: NSMenuItem) {
        guard let property = sender.representedObject as? String else { return }
        playerView?.setTrack(property, id: sender.tag)
        if let path = playerView?.currentPath {
            UserDefaults.standard.set(sender.tag, forKey: "\(property):\(path)")
        }
        // Remember last explicit choice so it forwards to the next video,
        // which has no per-file saved value yet.
        UserDefaults.standard.set(sender.tag, forKey: "\(property):last")
        resetHideTimer()
    }

    @objc private func scrubChanged() {
        guard let pv = playerView else { return }
        let duration = pv.doubleProperty("duration") ?? 0
        let target = progressBar.doubleValue * duration
        pendingSeek = target
        let now = ProcessInfo.processInfo.systemUptime
        if !isScrubbing || now - lastSeekAt >= seekMinInterval {
            lastSeekAt = now
            pendingSeek = nil
            if target.isFinite { pv.seekAbsolute(target) }
        }
        resetHideTimer()
    }

    private func scrubBegan() {
        guard let pv = playerView else { return }
        isScrubbing = true
        wasPlayingBeforeScrub = !(pv.boolProperty("pause") ?? false)
        if wasPlayingBeforeScrub { pv.cyclePause() }
        // Sync the slider to the click position immediately so the jump is
        // instant rather than waiting for the next updateDisplay().
        let duration = pv.doubleProperty("duration") ?? 0
        let pos = pv.doubleProperty("time-pos") ?? 0
        if duration > 0 { progressBar.doubleValue = pos / duration }
    }

    private func scrubEnded() {
        if let target = pendingSeek {
            pendingSeek = nil
            if target.isFinite { playerView?.seekAbsolute(target) }
        }
        if wasPlayingBeforeScrub {
            playerView?.unpause()
        }
        wasPlayingBeforeScrub = false
        isScrubbing = false
    }

    func updateDisplay() {
        guard let pv = playerView, !isScrubbing else { return }
        let pos = pv.doubleProperty("time-pos") ?? 0
        let dur = pv.doubleProperty("duration") ?? 0
        let canSeek = dur.isFinite && dur > 0
        if progressBar.isEnabled != canSeek { progressBar.isEnabled = canSeek }
        (progressBar as? ScrubSlider)?.mediaDuration = dur
        let target = dur > 0 ? pos / dur : 0
        elapsedLabel.stringValue = formatTime(pos)
        remainingLabel.stringValue = "-\(formatTime(dur - pos))"

        // Coming back from hidden the knob froze where the HUD faded out; snap to
        // the real position instead of gliding from the stale value.
        if wasHidden || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            progressBar.doubleValue = target
            wasHidden = false
            return
        }
        // Interpolate the knob toward the target at ~30fps so it glides
        // smoothly instead of jumping in 250ms steps.
        if target != progressBar.doubleValue {
            smoothTimer?.invalidate()
            smoothTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) {
                [weak self] _ in
                guard let self else { return }
                let current = self.progressBar.doubleValue
                let delta = target - current
                if abs(delta) < 0.0005 {
                    self.progressBar.doubleValue = target
                    self.smoothTimer?.invalidate()
                    self.smoothTimer = nil
                    return
                }
                self.progressBar.doubleValue = current + delta * 0.15
            }
        }
    }

    private func formatTime(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "00:00:00" }
        let total = Int(seconds)
        return String(format: "%02d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
    }

    private func resetHideTimer() {
        guard isFileLoaded else { return }
        startHideTimer()
    }

    func updatePlayIcon(paused: Bool) {
        let label = paused ? "Play" : "Pause"
        playGlass.button.setAccessibilityLabel(label)
        playGlass.button.toolTip = label
        let name = paused ? "play.fill" : "pause.fill"
        let config = NSImage.SymbolConfiguration(pointSize: 42, weight: .medium)
        playGlass.button.image =
            NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
    }

    @objc private func lockTapped() {
        // The second click of a double-click must not immediately lock again.
        if let event = NSApp.currentEvent, event.type == .leftMouseUp, event.clickCount > 1 {
            return
        }
        onControlsLockToggle?()
    }

    func setControlsLocked(_ locked: Bool) {
        guard locked != controlsLocked else { return }
        controlsLocked = locked
        hideTimer?.invalidate()
        lockedIconTimer?.invalidate()
        let label = locked ? "Unlock Controls" : "Lock Controls"
        lockGlass.button.image = NSImage(
            systemSymbolName: locked ? "lock.fill" : "lock.open",
            accessibilityDescription: nil
        )?.withSymbolConfiguration(.init(pointSize: 15, weight: .medium))
        lockGlass.button.setAccessibilityLabel(label)
        lockGlass.button.setAccessibilityValue(locked ? "Locked" : "Unlocked")
        lockGlass.button.toolTip = label
        isPausedTitleVisible = false
        titleCardView.alphaValue = 0
        titleCardView.isHidden = true
        controlViews.forEach {
            $0.alphaValue = locked ? 0 : 1
            $0.isHidden = locked
        }
        lockGlass.view.isHidden = !isFileLoaded
        needsLayout = true
        if locked {
            stopDisplayTimer()
            setSubPos(100)
            // Keep the view live for pointer tracking, even after the icon hides.
            alphaValue = isFileLoaded ? 1 : 0
            showLockedIcon()
        } else if isFileLoaded {
            revealControls()
        }
    }

    func showLockedIcon(flash: Bool = false) {
        guard controlsLocked, isFileLoaded else { return }
        lockGlass.view.isHidden = false
        if flash && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            lockGlass.view.alphaValue = 0.4
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.18
                lockGlass.view.animator().alphaValue = 1
            }
        } else {
            lockGlass.view.alphaValue = 1
        }
        lockedIconTimer?.invalidate()
        guard !NSWorkspace.shared.isVoiceOverEnabled else { return }
        lockedIconTimer = Timer.scheduledTimer(withTimeInterval: hudHideDelay, repeats: false) {
            [weak self] _ in
            guard let self, !NSWorkspace.shared.isVoiceOverEnabled,
                  self.window?.firstResponder !== self.lockGlass.button else { return }
            self.expireLockedIcon(pointerInsidePlayer: self.isPointerOverActivePlayer)
        }
    }

    private var isPointerOverActivePlayer: Bool {
        guard let window, window.isKeyWindow, window.isOnActiveSpace,
              window.occlusionState.contains(.visible), window.attachedSheet == nil else {
            return false
        }
        let mouseInWindow = window.convertPoint(fromScreen: NSEvent.mouseLocation)
        return window.contentLayoutRect.contains(mouseInWindow)
            && visibleRect.contains(convert(mouseInWindow, from: nil))
    }

    func expireLockedIcon(
        pointerInsidePlayer: Bool,
        hideCursor: () -> Void = { NSCursor.setHiddenUntilMouseMoves(true) }
    ) {
        guard controlsLocked, isFileLoaded else { return }
        lockGlass.view.isHidden = true
        if pointerInsidePlayer { hideCursor() }
    }

    func canClickUnlock(at pointInWindow: NSPoint) -> Bool {
        guard controlsLocked, isFileLoaded, !lockGlass.view.isHidden else { return false }
        let local = lockGlass.view.convert(pointInWindow, from: nil)
        return lockGlass.view.bounds.contains(local)
    }

    /// The HUD covers the video. Ignore interactive controls and their
    /// glass wrappers, but accept the display-only background and title.
    func isVideoBackgroundHit(_ hit: NSView) -> Bool {
        var view: NSView? = hit
        while let current = view {
            if current === self { return true }
            if current is NSControl && !(current is NSTextField) { return false }
            if controlSurfaces.contains(where: { $0.view === current }) { return false }
            view = current.superview
        }
        return false
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard alphaValue > 0.01 else { return nil }
        return isPausedTitleVisible ? self : super.hitTest(point)
    }

    override func updateTrackingAreas() {
        for area in trackingAreas where area.owner === self {
            removeTrackingArea(area)
        }
        addTrackingArea(
            NSTrackingArea(
                rect: .zero,
                options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                owner: self))
    }

    override func mouseMoved(with event: NSEvent) {
        guard isFileLoaded else { return }
        if controlsLocked {
            showLockedIcon()
            return
        }
        showHUD()
        startHideTimer()
    }

    override func mouseExited(with event: NSEvent) {
        guard isFileLoaded, !controlsLocked else { return }
        if isPaused {
            startHideTimer()
        } else {
            hideHUD()
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard isPausedTitleVisible else {
            super.mouseDown(with: event)
            return
        }
        showHUD()
        startHideTimer()
    }

    private func showHUD() {
        guard isFileLoaded, !controlsLocked else { return }
        lockGlass.view.isHidden = false
        lockGlass.view.alphaValue = 1
        if isPausedTitleVisible {
            isPausedTitleVisible = false
            setControlsVisible(true)
        }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.2
            self.animator().alphaValue = 1.0
        }
        setSubPos(8)
        startDisplayTimer()
        let volumeAlpha = volumeStack?.alphaValue ?? volumeLabel?.alphaValue ?? 0
        if volumeAlpha > 0.01 {
            volumeCenterY?.isActive = false
            volumeAboveTransport?.isActive = true
            needsLayout = true
        }
    }

    private func hideHUD() {
        guard !controlsLocked, !isPaused, !shouldKeepControlsVisible else { return }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.2
            self.animator().alphaValue = 0.0
        }
        setSubPos(100)
        NSCursor.setHiddenUntilMouseMoves(true)
        stopDisplayTimer()
        volumeCenterY?.isActive = true
        volumeAboveTransport?.isActive = false
    }

    private func showPausedTitleCard() {
        guard isFileLoaded, isPaused, !isPausedTitleVisible, !shouldKeepControlsVisible else {
            return
        }
        isPausedTitleVisible = true
        lockGlass.view.isHidden = true
        titleCardView.isHidden = false
        stopDisplayTimer()
        setSubPos(100)
        volumeStack?.alphaValue = 0
        NSAnimationContext.runAnimationGroup { context in
            context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.25
            controlViews.forEach { $0.animator().alphaValue = 0 }
            titleCardView.animator().alphaValue = 1
        } completionHandler: {
            guard self.isPausedTitleVisible else { return }
            self.controlViews.forEach { $0.isHidden = true }
        }
        volumeCenterY?.isActive = true
        volumeAboveTransport?.isActive = false
    }

    private func setControlsVisible(_ visible: Bool) {
        if visible {
            controlViews.forEach {
                $0.isHidden = false
                $0.alphaValue = 0
            }
            updateWidthManagedVisibility()
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.2
            controlViews.forEach { $0.animator().alphaValue = visible ? 1 : 0 }
            titleCardView.animator().alphaValue = visible ? 0 : 1
        } completionHandler: {
            if !visible {
                guard self.isPausedTitleVisible else { return }
                self.controlViews.forEach { $0.isHidden = true }
            } else {
                guard !self.isPausedTitleVisible else { return }
                self.titleCardView.isHidden = true
            }
        }
    }

    func showVolumeIndicator(_ volume: Int) {
        guard volumeLabel != nil else { return }
        volumeLabel.isHidden = false
        // speaker.wave.2 is width-bound (44x32 @30pt): needs a 55 box
        // to render 40 tall like the other icons.
        setIconBox(55)
        setVolumeIcon("speaker.wave.2")
        volumeLabel.stringValue = "\(volume)%"
        presentVolumeOSD()
    }

    func showSkipIndicator(seconds: Double) {
        guard volumeLabel != nil, isFileLoaded else { return }
        let secs = Int(round(seconds))
        guard secs != 0 else { return }
        let forward = secs >= 0
        let magnitude = abs(secs)
        // Number is baked into the glyph — icon only, no text. Thin outline
        // glyphs get an oversized 48 box (+20% optical) to match the solid ones.
        setIconBox(48)
        if magnitude == 10 || magnitude == 30 {
            setVolumeIcon(forward ? "goforward.\(magnitude)" : "gobackward.\(magnitude)")
            volumeLabel.isHidden = true
        } else {
            volumeLabel.isHidden = false
            setVolumeIcon(forward ? "goforward" : "gobackward")
            volumeLabel.stringValue = "\(forward ? "+" : "-")\(magnitude)s"
        }
        presentVolumeOSD()
    }

    private func setIconBox(_ base: CGFloat) {
        volumeIconWidth?.constant = base * Self.osdScale
        volumeIconHeight?.constant = base * Self.osdScale
    }

    private func setVolumeIcon(_ name: String) {
        let size = Self.titlePointSize * Self.osdScale
        let config = NSImage.SymbolConfiguration(pointSize: size, weight: .semibold)
        volumeIconView?.image =
            NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
    }

    private func presentVolumeOSD() {
        let hudVisible = !controlsLocked && alphaValue > 0.01
        volumeCenterY?.isActive = !hudVisible
        volumeAboveTransport?.isActive = hudVisible
        needsLayout = true
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.15
            (volumeStack ?? volumeLabel)?.animator().alphaValue = 0.5
        }
        volumeHideTimer?.invalidate()
        volumeHideTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: false) {
            [weak self] _ in
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.3
                (self?.volumeStack ?? self?.volumeLabel)?.animator().alphaValue = 0
            }
        }
    }

    private func setSubPos(_ pos: Int) {
        guard isFileLoaded else { return }
        playerView?.setProperty("sub-pos", String(pos))
    }

    private var hudHideDelay: TimeInterval { isPaused ? pausedTitleDelay : hideDelay }

    private func startHideTimer() {
        hideTimer?.invalidate()
        guard !controlsLocked, !isSpeedMenuOpen else { return }
        hideTimer = Timer.scheduledTimer(withTimeInterval: hudHideDelay, repeats: false) { [weak self] _ in
            guard let self, self.isFileLoaded else { return }
            // Focused or VoiceOver-driven controls stay up; check again later so
            // the HUD still hides once focus returns to the video.
            if self.shouldKeepControlsVisible {
                self.startHideTimer()
                return
            }
            if self.isPaused {
                self.showPausedTitleCard()
            } else {
                self.hideHUD()
            }
        }
    }

    private var shouldKeepControlsVisible: Bool {
        if isSpeedMenuOpen || NSWorkspace.shared.isVoiceOverEnabled { return true }
        guard let focusedView = window?.firstResponder as? NSView else { return false }
        return focusedView.isDescendant(of: self)
    }

    func revealControls() {
        if controlsLocked {
            showLockedIcon()
            return
        }
        showHUD()
        resetHideTimer()
    }

    private func startDisplayTimer() {
        displayTimer?.invalidate()
        displayTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) {
            [weak self] _ in
            self?.updateDisplay()
        }
        updateDisplay()
    }

    private func stopDisplayTimer() {
        displayTimer?.invalidate()
        displayTimer = nil
        smoothTimer?.invalidate()
        smoothTimer = nil
        wasHidden = true
    }

    func setPaused(_ paused: Bool) {
        isPaused = paused
        updatePlayIcon(paused: paused)
        guard isFileLoaded else {
            alphaValue = 0
            return
        }
        guard !controlsLocked else { return }
        if paused {
            hideTimer?.invalidate()
            showHUD()
            startHideTimer()
        } else {
            showHUD()
            startHideTimer()
        }
    }

    func setFileLoaded(_ loaded: Bool, preserveLock: Bool = false) {
        isFileLoaded = loaded
        if !loaded && !preserveLock { setControlsLocked(false) }
        isHidden = !loaded
        setAccessibilityHidden(!loaded)
        progressBar.isEnabled = false
        if loaded {
            updateSpeedButton(playerView?.doubleProperty("speed") ?? 1.0)
            if controlsLocked {
                alphaValue = 1
                showLockedIcon()
            } else if NSWorkspace.shared.isVoiceOverEnabled {
                revealControls()
            }
        }
        if !loaded {
            hideTimer?.invalidate()
            lockedIconTimer?.invalidate()
            lockGlass.view.isHidden = true
            isPausedTitleVisible = false
            stopDisplayTimer()
            alphaValue = 0
            controlViews.forEach {
                $0.isHidden = controlsLocked
                $0.alphaValue = controlsLocked ? 0 : 1
            }
            titleCardView.alphaValue = 0
            titleCardView.isHidden = true
            updateAvailablePlaybackControls(audio: false, subtitles: false, next: false)
        }
    }

    func setTitle(_ title: String, meta: String? = nil) {
        applyTitleStyle(text: title)
        metaLabel.stringValue = meta ?? ""
        metaLabel.isHidden = meta?.isEmpty ?? true
        metaHeight.isActive = metaLabel.isHidden
        applyMetaStyle(size: Self.titlePointSize * Self.metaScale)
        applyPausedTitleStyle(text: title)
        pausedMetaLabel.stringValue = meta ?? ""
        pausedMetaLabel.isHidden = meta?.isEmpty ?? true
        applyPausedMetaStyle()
        titleLabel.needsLayout = true
        pausedTitleLabel.needsLayout = true
        needsLayout = true
    }

    private func applyTitleStyle(text: String? = nil) {
        applyHaloStyle(to: titleLabel, color: .white, size: Self.titlePointSize, text: text)
    }

    private func applyMetaStyle(size: CGFloat) {
        applyHaloStyle(to: metaLabel, color: NSColor(white: 1, alpha: 0.5), size: size)
    }

    private func applyPausedTitleStyle(text: String? = nil) {
        applyHaloStyle(
            to: pausedTitleLabel, color: .white, size: Self.pausedTitlePointSize, text: text)
    }

    private func applyPausedMetaStyle() {
        applyHaloStyle(
            to: pausedMetaLabel, color: NSColor(white: 1, alpha: 0.5),
            size: Self.pausedMetaPointSize)
    }

    /// Font first: with an empty label this is the only thing that applies a
    /// font change.
    ///
    /// NB: no .strokeWidth on purpose. AppKit centers a negative stroke on the
    /// glyph path, so half of it eats the fill; a zero-offset shadow renders
    /// fully outside the glyphs, like mpv's subtitle border.
    private func applyHaloStyle(
        to label: NSTextField, color: NSColor,
        size: CGFloat, text: String? = nil
    ) {
        let font = AppSettings.hudFont(
            named: AppSettings.hudFontName, size: size,
            bold: AppSettings.hudBold, italic: AppSettings.hudItalic)
        label.font = font
        let string = text ?? label.attributedStringValue.string
        guard !string.isEmpty else {
            label.attributedStringValue = NSAttributedString(string: "")
            return
        }
        guard AppSettings.hudBorderSize > 0 else {
            label.textColor = color
            label.stringValue = string
            return
        }
        let halo = NSShadow()
        // Black at the label's own alpha, so the dim meta line's halo dims too.
        halo.shadowColor = NSColor(white: 0, alpha: color.alphaComponent)
        halo.shadowBlurRadius = CGFloat(AppSettings.hudBorderSize) * 2
        halo.shadowOffset = .zero
        label.attributedStringValue = NSAttributedString(
            string: string,
            attributes: [
                .font: font,
                .foregroundColor: color,
                .shadow: halo,
            ])
    }
}
