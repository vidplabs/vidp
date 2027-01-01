// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import CMPV
import QuartzCore

// MARK: - HUD Overlay

/// A scrub may resume only the playback it temporarily paused. System
/// sleep or a changed file invalidates that intent even if tracking ends later.
struct HUDScrubResumeIntent {
    private var shouldResume = false

    mutating func begin(wasPlaying: Bool) { shouldResume = wasPlaying }
    mutating func invalidate() { shouldResume = false }
    mutating func takeResume() -> Bool {
        let resume = shouldResume
        invalidate()
        return resume
    }
}

/// Slider that reports when a scrub gesture begins and ends so the HUD can
/// pause on hold and resume on release.
final class ScrubSlider: HUDPointingSlider {
    var onBegin: (() -> Void)?
    var onEnd: (() -> Void)?
    var onFocus: (() -> Void)?
    var mediaDuration: Double = 0

    func setBufferedEnd(_ end: Double?, position: Double, duration: Double) {
        guard let cell = cell as? HUDBufferedSliderCell else { return }
        let fraction = HUDBufferedSliderCell.bufferedFraction(end, position: position, duration: duration)
        if cell.bufferedFraction != fraction {
            cell.bufferedFraction = fraction
            needsDisplay = true
        }
    }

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
class PlayerControlButton: NSButton {
    override var isEnabled: Bool {
        didSet { window?.invalidateCursorRects(for: self) }
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if usesHUDCursorRect { addHUDPointingHandCursorRect() }
    }

    var usesHUDCursorRect: Bool { true }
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

enum HUDMetrics {
    static let inset: CGFloat = 28
    static let capsulePadding: CGFloat = 12
    static let smallGap: CGFloat = 8
    static let mediumGap: CGFloat = 12
    static let largeGap: CGFloat = 16
    static let transportGap: CGFloat = 24
    static let playDiameter: CGFloat = 86
    static let skipDiameter: CGFloat = 56
    static let topScrimHeight: CGFloat = 144
    static let bottomScrimHeight: CGFloat = 192
    static let fadeDuration: TimeInterval = 0.22
    static let tapDuration: TimeInterval = 0.12
    static let seekDuration: TimeInterval = 0.08
}

/// Defer a background single click until AppKit's double-click window closes.
final class HUDVideoClick {
    private var timer: Timer?

    func schedule(after delay: TimeInterval = NSEvent.doubleClickInterval, action: @escaping () -> Void) {
        cancel()
        timer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            self?.timer = nil
            action()
        }
    }

    func cancel() {
        timer?.invalidate()
        timer = nil
    }

    deinit { cancel() }
}

final class HUDScrimView: NSView {
    private let gradient = CAGradientLayer()

    init(top: Bool) {
        super.init(frame: .zero)
        wantsLayer = true
        gradient.colors = [
            NSColor.black.withAlphaComponent(0.42).cgColor,
            NSColor.black.withAlphaComponent(0).cgColor,
        ]
        gradient.startPoint = CGPoint(x: 0.5, y: top ? 1 : 0)
        gradient.endPoint = CGPoint(x: 0.5, y: top ? 0 : 1)
        layer?.addSublayer(gradient)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradient.frame = bounds
        CATransaction.commit()
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

final class HUDOverlayView: NSView {
    private var hideTimer: Timer?
    private var displayTimer: Timer?
    private var voiceOverObservation: NSKeyValueObservation?
    private var contentLayoutObservation: NSKeyValueObservation?
    private(set) var isPaused: Bool = false
    private(set) var isFileLoaded: Bool = false
    private let hideDelay: TimeInterval = 3.0
    private let topScrim = HUDScrimView(top: true)
    private let bottomScrim = HUDScrimView(top: false)
    private(set) var controlsVisible = false
    weak var playerView: PlayerView?

    private let metadataCapsule = HUDMetadataCapsule()
    private var auxiliaryOverflow: HUDControlSurface!
    private var headerTopConstraint: NSLayoutConstraint!
    private var metadataWidthConstraint: NSLayoutConstraint!
    private var dockBottomConstraint: NSLayoutConstraint!
    private(set) var feedbackDockTopAnchor: NSLayoutYAxisAnchor!
    private(set) var feedbackHeaderBottomAnchor: NSLayoutYAxisAnchor!
    private var transportCenterConstraint: NSLayoutConstraint!
    private var supportControl: NSView!
    private var playGlass: HUDControlSurface!
    private var rewindGlass: HUDControlSurface!
    private var forwardGlass: HUDControlSurface!
    private var settingsGlass: HUDControlSurface!
    private var nextGlass: HUDControlSurface!
    private var queueGlass: HUDControlSurface!
    private var queueSidebar: HUDQueueSidebar?
    private var queueSidebarFrame: NSRect?
    private weak var queuePreviousFocus: NSView?
    var isQueueOpen: Bool { queueSidebar != nil }
    var onTrackSelected: ((String, Int) -> Void)?
    var isDraggingProgress: Bool { isScrubbing }
    var onScrubEnded: (() -> Void)?
    var queueSnapshot: (() -> HUDQueueSnapshot?)?
    var playlistAvailable = true {
        didSet { needsLayout = true }
    }
    var onQueueSelection: ((String) -> Void)?
    var onQueueDismiss: (() -> Void)?
    private var muteGlass: HUDControlSurface!
    // These SF Symbol names are counterintuitive: the first draws outward arrows.
    private static let fullscreenEnterSymbol = "arrow.down.left.and.arrow.up.right"
    private static let fullscreenExitSymbol = "arrow.up.right.and.arrow.down.left"
    private var fullscreenGlass: HUDControlSurface!
    private var volumeSlider: HUDVolumeSlider!
    private var audioGlass: HUDControlSurface!
    private var subsGlass: HUDControlSurface!
    private var settingsPopover: HUDSettingsPopover?
    private weak var settingsPreviousFocus: NSView?
    var isSettingsPopoverOpen: Bool { settingsPopover != nil }
    private(set) var isPlaybackMenuOpen = false
    private var audioOptionsAvailable = false
    private var subtitleOptionsAvailable = false
    private var docksTracksInOverflow = false
    /// nil: this playback is not an eligible indexed Library item.
    var autoDeleteEnabled: Bool? {
        didSet {
            guard oldValue != autoDeleteEnabled else { return }
            settingsPopover?.updateAutoDelete(autoDeleteEnabled)
            needsLayout = true
        }
    }
    var onAutoDeleteToggle: (() -> Void)?
    var transportStack: NSStackView!
    var onPiPToggle: (() -> Void)?
    var onFullscreenToggle: (() -> Void)?
    var onBack: (() -> Void)?
    var onSupport: (() -> Void)?

    private var elapsedLabel: NSTextField!
    private var endTimeButton: HUDTimeButton!
    private var progressBar: ScrubSlider!
    private var wasHidden = false
    private var isScrubbing = false
    private var scrubResumeIntent = HUDScrubResumeIntent()
    private var controlSurfaces: [HUDControlSurface] = []
    private var smoothTimer: Timer?
    // mpv_command blocks the main thread; seeking on every mouseMove stalls the
    // slider's tracking loop. Coalesce.
    private let seekMinInterval: TimeInterval = 1.0 / 20.0
    private var pendingSeek: Double?
    private var lastSeekAt: TimeInterval = -1

    let playbackFeedback = HUDFeedbackPill()
    let stateFeedback = HUDFeedbackPill()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        alphaValue = 0
        isHidden = true
        addSubview(topScrim)
        addSubview(bottomScrim)

        rewindGlass = makeTransportButton(
            symbol: "gobackward.10", label: "Rewind 10 seconds", pointSize: 28, diameter: HUDMetrics.skipDiameter,
            action: #selector(rewindTapped))
        playGlass = makeTransportButton(
            symbol: "play.fill", label: "Play", pointSize: 42, diameter: HUDMetrics.playDiameter,
            action: #selector(playTapped))
        forwardGlass = makeTransportButton(
            symbol: "goforward.10", label: "Forward 10 seconds", pointSize: 28, diameter: HUDMetrics.skipDiameter,
            action: #selector(forwardTapped))

        transportStack = NSStackView(views: [rewindGlass.view, playGlass.view, forwardGlass.view])
        transportStack.spacing = HUDMetrics.transportGap
        transportStack.alignment = .centerY
        transportStack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(transportStack)

        transportCenterConstraint = transportStack.centerYAnchor.constraint(equalTo: centerYAnchor)
        NSLayoutConstraint.activate([
            transportStack.centerXAnchor.constraint(equalTo: centerXAnchor),
            transportCenterConstraint,
        ])

        metadataCapsule.translatesAutoresizingMaskIntoConstraints = false
        addSubview(metadataCapsule)
        let supportGlass = makeTransportButton(
            symbol: "cup.and.saucer.fill", label: "Support on Buy Me a Coffee", pointSize: 14,
            diameter: HUDTopBarLayout.height, action: #selector(supportTapped),
            width: HUDTopBarLayout.supportWidth)
        supportGlass.setBackgroundTint(HUDTopBarLayout.supportFill)
        supportGlass.button.image = nil
        let image = NSImageView()
        image.image = NSImage(systemSymbolName: "cup.and.saucer.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 16, weight: .medium))
        image.contentTintColor = HUDTopBarLayout.supportInk
        image.widthAnchor.constraint(equalToConstant: HUDTopBarLayout.supportIconSize).isActive = true
        image.heightAnchor.constraint(equalToConstant: HUDTopBarLayout.supportIconSize).isActive = true
        let coffeeTitle = NSTextField(labelWithString: HUDTopBarLayout.supportTitle)
        coffeeTitle.font = HUDTopBarLayout.supportFont
        coffeeTitle.textColor = HUDTopBarLayout.supportInk
        let coffeeContent = ClickThroughStackView(views: [image, coffeeTitle])
        coffeeContent.spacing = HUDTopBarLayout.supportGap
        coffeeContent.alignment = .centerY
        coffeeContent.identifier = NSUserInterfaceItemIdentifier("HUDCoffeeContent")
        centerTopBarContent(coffeeContent, in: supportGlass.button)
        supportControl = supportGlass.view
        supportControl.isHidden = true  // The first layout shows it only if room is available.

        let closeGlass = makeTransportButton(
            symbol: "xmark", label: "Close player and return to home screen", pointSize: 15,
            diameter: HUDTopBarLayout.height, action: #selector(backTapped))
        auxiliaryOverflow = makeTransportButton(
            symbol: "ellipsis", label: "More playback controls", pointSize: 15,
            diameter: HUDTopBarLayout.height, action: #selector(auxiliaryOverflowTapped(_:)))
        auxiliaryOverflow.button.setAccessibilityRole(.menuButton)
        auxiliaryOverflow.view.isHidden = true
        let header = NSStackView(views: [
            auxiliaryOverflow.view, supportGlass.view, closeGlass.view,
        ])
        header.identifier = NSUserInterfaceItemIdentifier("HUDTopBarActions")
        header.spacing = HUDMetrics.mediumGap
        header.alignment = .centerY
        header.translatesAutoresizingMaskIntoConstraints = false
        addSubview(header)
        feedbackHeaderBottomAnchor = header.bottomAnchor
        headerTopConstraint = header.topAnchor.constraint(equalTo: topAnchor, constant: HUDMetrics.inset)
        metadataWidthConstraint = metadataCapsule.widthAnchor.constraint(equalToConstant: 2 * HUDMetadataCapsule.horizontalPadding)
        metadataWidthConstraint.priority = .defaultHigh
        let metadataTrailingLimit = metadataCapsule.trailingAnchor.constraint(
            lessThanOrEqualTo: header.leadingAnchor, constant: -HUDMetrics.largeGap)
        metadataTrailingLimit.priority = .init(999)
        NSLayoutConstraint.activate([
            headerTopConstraint,
            metadataWidthConstraint,
            metadataTrailingLimit,
            metadataCapsule.heightAnchor.constraint(equalToConstant: HUDTopBarLayout.height),
            metadataCapsule.topAnchor.constraint(equalTo: header.topAnchor),
            metadataCapsule.leadingAnchor.constraint(equalTo: leadingAnchor, constant: HUDMetrics.inset),
            header.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -HUDMetrics.inset),
        ])

        audioGlass = makeTrackPill(symbol: "waveform", title: "Audio", label: "Audio tracks",
                                   action: #selector(audioTapped(_:)))
        subsGlass = makeTrackPill(symbol: "captions.bubble", title: "Subtitles", label: "Subtitles",
                                  action: #selector(subtitleTapped(_:)))
        audioGlass.view.isHidden = true
        subsGlass.view.isHidden = true
        // Bottom progress bar
        let timeFont = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular)

        elapsedLabel = NudgeUpLabel(labelWithString: "00:00:00")
        elapsedLabel.font = timeFont
        elapsedLabel.textColor = .white
        elapsedLabel.translatesAutoresizingMaskIntoConstraints = false

        endTimeButton = HUDTimeButton()
        endTimeButton.onToggle = { [weak self] in self?.resetHideTimer() }
        endTimeButton.onFocus = { [weak self] in self?.revealControls() }

        progressBar = ScrubSlider(
            value: 0, minValue: 0, maxValue: 1,
            target: self, action: #selector(scrubChanged))
        progressBar.cell = HUDBufferedSliderCell()
        progressBar.minValue = 0
        progressBar.maxValue = 1
        progressBar.doubleValue = 0
        progressBar.target = self
        progressBar.action = #selector(scrubChanged)
        progressBar.isContinuous = true
        progressBar.setAccessibilityLabel("Playback position")
        progressBar.setAccessibilityHelp("Use the arrow keys to seek.")
        progressBar.isEnabled = false
        elapsedLabel.setAccessibilityLabel("Elapsed time")
        progressBar.trackFillColor = AppSettings.progressNSColor
        progressBar.translatesAutoresizingMaskIntoConstraints = false
        progressBar.onBegin = { [weak self] in self?.scrubBegan() }
        progressBar.onEnd = { [weak self] in self?.scrubEnded() }
        progressBar.onFocus = { [weak self] in self?.revealControls() }

        let barRow = NSStackView(views: [elapsedLabel, progressBar, endTimeButton])
        barRow.spacing = 10
        barRow.alignment = .centerY
        barRow.translatesAutoresizingMaskIntoConstraints = false

        let diameter = HUDBottomDock.controlHeight
        let nextFont = NSFont.systemFont(ofSize: 13, weight: .semibold)
        let nextIconWidth: CGFloat = 16
        let nextGap: CGFloat = 6
        let nextWidth = ceil(("Next" as NSString).size(withAttributes: [.font: nextFont]).width)
            + nextIconWidth + nextGap + 2 * HUDMetrics.capsulePadding
        muteGlass = makeVolumeCapsule(height: diameter)
        updateDockVolume(100, muted: false)
        nextGlass = makeTransportButton(
            symbol: "forward.end.fill", label: "Next video", pointSize: 13, diameter: diameter,
            action: #selector(nextTapped), width: nextWidth)
        let nextIcon = NSImageView(image: nextGlass.button.image ?? NSImage())
        nextIcon.contentTintColor = .white
        nextIcon.widthAnchor.constraint(equalToConstant: nextIconWidth).isActive = true
        let nextTitle = NSTextField(labelWithString: "Next")
        nextTitle.font = nextFont
        nextTitle.textColor = .white
        let nextContent = ClickThroughStackView(views: [nextIcon, nextTitle])
        nextContent.spacing = nextGap
        nextContent.alignment = .centerY
        nextGlass.button.image = nil
        centerTopBarContent(nextContent, in: nextGlass.button)
        nextGlass.view.isHidden = true
        queueGlass = makeTransportButton(symbol: "list.bullet", label: "Playlist",
                                         pointSize: 15, diameter: diameter, action: #selector(queueTapped))
        queueGlass.button.toolTip = "Playlist"
        queueGlass.view.identifier = NSUserInterfaceItemIdentifier("HUDDockQueue")
        queueGlass.view.isHidden = true

        settingsGlass = makeTransportButton(
            symbol: "gearshape", label: "Settings", pointSize: 15, diameter: diameter,
            action: #selector(settingsTapped))
        settingsGlass.view.identifier = NSUserInterfaceItemIdentifier("HUDDockSettings")
        settingsGlass.button.setAccessibilityHelp("Opens playback settings.")
        let pipGlass = makeTransportButton(
            symbol: "pip.enter", label: "Toggle Picture in Picture", pointSize: 15,
            diameter: diameter, action: #selector(pipTapped))
        fullscreenGlass = makeTransportButton(
            symbol: Self.fullscreenEnterSymbol, label: "Enter full screen",
            pointSize: 15, diameter: diameter, action: #selector(fullscreenTapped))
        updateFullscreenControl(isFullscreen: false)

        func group(_ views: [NSView], name: String) -> NSStackView {
            let row = NSStackView(views: views)
            row.identifier = NSUserInterfaceItemIdentifier(name)
            row.spacing = HUDMetrics.smallGap
            row.alignment = .centerY
            row.translatesAutoresizingMaskIntoConstraints = false
            return row
        }
        let left = group([muteGlass.view, nextGlass.view, queueGlass.view], name: "HUDDockLeft")
        let right = group([audioGlass.view, subsGlass.view, settingsGlass.view, pipGlass.view, fullscreenGlass.view], name: "HUDDockRight")
        let bottomRightRow = NSView()
        bottomRightRow.addSubview(left)
        bottomRightRow.addSubview(right)
        let controlGap = right.leadingAnchor.constraint(greaterThanOrEqualTo: left.trailingAnchor,
                                                        constant: HUDMetrics.smallGap)
        controlGap.priority = .defaultLow
        NSLayoutConstraint.activate([
            left.leadingAnchor.constraint(equalTo: bottomRightRow.leadingAnchor),
            left.centerYAnchor.constraint(equalTo: bottomRightRow.centerYAnchor),
            right.trailingAnchor.constraint(equalTo: bottomRightRow.trailingAnchor),
            right.centerYAnchor.constraint(equalTo: bottomRightRow.centerYAnchor),
            controlGap,
        ])
        let dock = HUDBottomDock(scrubberRow: barRow, controlRow: bottomRightRow)
        feedbackDockTopAnchor = dock.topAnchor
        dock.translatesAutoresizingMaskIntoConstraints = false
        addSubview(dock)
        updateControlAccessibility()
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(accessibilityDisplayOptionsChanged(_:)),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: NSWorkspace.shared)

        dockBottomConstraint = dock.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -HUDMetrics.inset)
        NSLayoutConstraint.activate([
            dock.leadingAnchor.constraint(equalTo: leadingAnchor, constant: HUDMetrics.inset),
            dock.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -HUDMetrics.inset),
            dockBottomConstraint,
            elapsedLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 60),
            endTimeButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 70),
        ])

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

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        contentLayoutObservation = window?.observe(\.contentLayoutRect, options: [.new]) { [weak self] observedWindow, _ in
            // Library toolbar removal and video-driven resizing can settle the
            // native title bar after the HUD's initial layout pass.
            DispatchQueue.main.async { [weak self, weak observedWindow] in
                guard let self, let observedWindow, self.window === observedWindow else { return }
                self.needsLayout = true
                self.layoutSubtreeIfNeeded()
            }
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let trafficLightsDepth: CGFloat?
        if let window, !window.styleMask.contains(.fullScreen) {
            trafficLightsDepth = [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton]
                .compactMap { window.standardWindowButton($0) }
                .filter { !$0.isHiddenOrHasHiddenAncestor }
                .map { bounds.maxY - $0.convert($0.bounds, to: self).minY }.max()
        } else {
            trafficLightsDepth = nil
        }
        let defaultHeader = HUDTopBarLayout(width: bounds.width, trafficLightsDepth: trafficLightsDepth)
        let dockLayout = HUDBottomDock.Layout(bounds: bounds, topInset: defaultHeader.topInset)
        let headerBottom = bounds.maxY - defaultHeader.topInset - HUDTopBarLayout.height
        let sidebarFrame = HUDQueueSidebar.frame(in: bounds, headerBottom: headerBottom,
                                                 dockTop: dockLayout.frame.maxY)
        queueSidebarFrame = sidebarFrame
        let nextWidth = nextGlass.view.isHidden ? 0 : nextGlass.widthConstraint.constant
        let withQueue = nextWidth + queueGlass.widthConstraint.constant + (nextWidth > 0 ? HUDMetrics.smallGap : 0)
        let canShowQueue = isFileLoaded && playlistAvailable && sidebarFrame != nil
            && HUDBottomDock.availableVolumeWidth(windowWidth: bounds.width, nextWidth: withQueue, trackWidth: 0)
                >= HUDBottomDock.minimumVolumeWidth
        if queueGlass.view.isHidden == canShowQueue { queueGlass.view.isHidden = !canShowQueue }
        let leftControlsWidth = canShowQueue ? withQueue : nextWidth
        if let queueSidebar {
            if canShowQueue, let sidebarFrame {
                queueSidebar.frame = queueSidebar.fittedFrame(in: sidebarFrame)
            } else {
                dismissQueueSidebar()
            }
        }
        let trackWidth = (audioOptionsAvailable ? audioGlass.widthConstraint.constant + HUDMetrics.smallGap : 0)
            + (subtitleOptionsAvailable ? subsGlass.widthConstraint.constant + HUDMetrics.smallGap : 0)
        let volumeBudget = HUDBottomDock.availableVolumeWidth(
            windowWidth: bounds.width, nextWidth: leftControlsWidth, trackWidth: trackWidth)
        docksTracksInOverflow = trackWidth > 0 && volumeBudget < HUDBottomDock.minimumVolumeWidth
        let hideAudio = !audioOptionsAvailable || docksTracksInOverflow
        let hideSubtitles = !subtitleOptionsAvailable || docksTracksInOverflow
        if audioGlass.view.isHidden != hideAudio { audioGlass.view.isHidden = hideAudio }
        if subsGlass.view.isHidden != hideSubtitles { subsGlass.view.isHidden = hideSubtitles }
        let volumeWidth = HUDBottomDock.volumeCapsuleWidth(
            windowWidth: bounds.width, nextWidth: leftControlsWidth, trackWidth: docksTracksInOverflow ? 0 : trackWidth)
        if muteGlass.widthConstraint.constant != volumeWidth {
            muteGlass.widthConstraint.constant = volumeWidth
        }
        if dockBottomConstraint.constant != -dockLayout.inset {
            dockBottomConstraint.constant = -dockLayout.inset
        }
        if transportCenterConstraint.constant != -dockLayout.transportOffset {
            transportCenterConstraint.constant = -dockLayout.transportOffset
        }
        let showOverflow = isFileLoaded && docksTracksInOverflow
        if auxiliaryOverflow.view.isHidden == showOverflow { auxiliaryOverflow.view.isHidden = !showOverflow }
        let header = HUDTopBarLayout(
            width: bounds.width, trafficLightsDepth: trafficLightsDepth, includesOverflow: showOverflow)
        if headerTopConstraint.constant != header.topInset { headerTopConstraint.constant = header.topInset }
        if supportControl.isHidden == header.showsSupport { supportControl.isHidden = !header.showsSupport }
        positionSettingsPopover()
        let capsuleWidth = min(header.capsuleBudget, metadataCapsule.preferredWidth)
        let showCapsule = metadataCapsule.hasTitle && capsuleWidth >= metadataCapsule.minimumReadableWidth
        if metadataCapsule.isHidden == showCapsule { metadataCapsule.isHidden = !showCapsule }
        let width = showCapsule ? capsuleWidth : 2 * HUDMetadataCapsule.horizontalPadding
        if metadataWidthConstraint.constant != width { metadataWidthConstraint.constant = width }
        let topHeight = min(HUDMetrics.topScrimHeight, bounds.height / 2)
        let bottomHeight = min(HUDMetrics.bottomScrimHeight, bounds.height / 2)
        topScrim.frame = NSRect(x: bounds.minX, y: bounds.maxY - topHeight,
                               width: bounds.width, height: topHeight)
        bottomScrim.frame = NSRect(x: bounds.minX, y: bounds.minY,
                                  width: bounds.width, height: bottomHeight)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // Keep the native macOS 26 surface and its original view hierarchy.
    final class HUDControlSurface {
        let view: NSView
        let button: NSButton
        let radius: CGFloat
        let widthConstraint: NSLayoutConstraint
        private var appliedAccessibilityAppearance = false
        private var backgroundTint: NSColor?

        init(button: PlayerControlButton, width: CGFloat, height: CGFloat, content: NSView? = nil) {
            let content = content ?? button
            self.button = button
            radius = min(width, height) / 2

            if #available(macOS 26, *) {
                let glass = NSGlassEffectView()
                glass.style = .clear
                glass.cornerRadius = radius
                glass.contentView = content
                view = glass
            } else {
                let material = NSVisualEffectView()
                material.material = .hudWindow
                material.blendingMode = .withinWindow
                material.state = .active
                material.appearance = NSAppearance(named: .vibrantDark)
                button.usesHUDVibrancy = true
                button.contentTintColor = .labelColor
                content.translatesAutoresizingMaskIntoConstraints = false
                material.addSubview(content)
                NSLayoutConstraint.activate([
                    content.leadingAnchor.constraint(equalTo: material.leadingAnchor),
                    content.trailingAnchor.constraint(equalTo: material.trailingAnchor),
                    content.topAnchor.constraint(equalTo: material.topAnchor),
                    content.bottomAnchor.constraint(equalTo: material.bottomAnchor),
                ])
                view = material
            }

            view.translatesAutoresizingMaskIntoConstraints = false
            widthConstraint = view.widthAnchor.constraint(equalToConstant: width)
            NSLayoutConstraint.activate([
                widthConstraint,
                view.heightAnchor.constraint(equalToConstant: height),
            ])
        }

        func setBackgroundTint(_ tint: NSColor?) {
            backgroundTint = tint
            if #available(macOS 26, *), let glass = view as? NSGlassEffectView {
                glass.tintColor = tint
            }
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
            if reduceTransparency {
                // Blend the tint over black without making the backing translucent.
                if let tint = backgroundTint?.usingColorSpace(.sRGB) {
                    let alpha = tint.alphaComponent
                    view.layer?.backgroundColor = NSColor(
                        srgbRed: tint.redComponent * alpha,
                        green: tint.greenComponent * alpha,
                        blue: tint.blueComponent * alpha,
                        alpha: 1).cgColor
                } else {
                    view.layer?.backgroundColor = NSColor.black.cgColor
                }
            } else {
                view.layer?.backgroundColor = isLegacy ? backgroundTint?.cgColor : nil
            }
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
        diameter: CGFloat, action: Selector?, width: CGFloat? = nil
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

        return makeControlSurface(button: button, width: width ?? diameter, height: diameter)
    }

    private func makeTrackPill(symbol: String, title: String, label: String, action: Selector) -> HUDControlSurface {
        let font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        let iconWidth: CGFloat = 16
        let spacing: CGFloat = 6
        let width = ceil((title as NSString).size(withAttributes: [.font: font]).width)
            + iconWidth + spacing + 2 * HUDMetrics.capsulePadding
        let surface = makeTransportButton(symbol: symbol, label: label, pointSize: 14,
            diameter: HUDBottomDock.controlHeight, action: action, width: width)
        let icon = NSImageView(image: surface.button.image ?? NSImage())
        icon.contentTintColor = .white
        icon.widthAnchor.constraint(equalToConstant: iconWidth).isActive = true
        let text = NSTextField(labelWithString: title)
        text.font = font
        text.textColor = .white
        let content = ClickThroughStackView(views: [icon, text])
        content.spacing = spacing
        content.alignment = .centerY
        surface.button.image = nil
        surface.button.setAccessibilityHelp("Opens the track selection menu.")
        centerTopBarContent(content, in: surface.button)
        return surface
    }

    private func makeVolumeCapsule(height: CGFloat) -> HUDControlSurface {
        let button = HUDPointingButton(frame: .zero)
        button.target = self
        button.action = #selector(muteTapped)
        button.onFocus = { [weak self] in self?.revealControls() }
        button.focusRingType = .exterior
        button.isBordered = false
        button.contentTintColor = .white
        button.translatesAutoresizingMaskIntoConstraints = false

        let slider = HUDVolumeSlider(value: 100, minValue: 0, maxValue: 100,
                                   target: self, action: #selector(volumeSliderChanged(_:)))
        slider.isContinuous = true
        slider.trackFillColor = .white
        slider.focusRingType = .exterior
        slider.setAccessibilityLabel("Volume")
        slider.setAccessibilityHelp("Use the arrow keys to adjust playback volume.")
        slider.toolTip = "Volume"
        slider.onFocus = { [weak self] in self?.revealControls() }
        slider.translatesAutoresizingMaskIntoConstraints = false
        volumeSlider = slider

        let content = NSView()
        content.addSubview(button)
        content.addSubview(slider)
        NSLayoutConstraint.activate([
            button.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: HUDMetrics.capsulePadding),
            button.widthAnchor.constraint(equalToConstant: 24),
            button.heightAnchor.constraint(equalToConstant: 30),
            button.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            slider.leadingAnchor.constraint(equalTo: button.trailingAnchor, constant: 6),
            slider.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -HUDMetrics.capsulePadding),
            slider.centerYAnchor.constraint(equalTo: content.centerYAnchor),
        ])
        let surface = HUDControlSurface(button: button, width: 100, height: height, content: content)
        surface.view.identifier = NSUserInterfaceItemIdentifier("HUDVolumeCapsule")
        controlSurfaces.append(surface)
        return surface
    }

    @objc private func volumeSliderChanged(_ sender: NSSlider) {
        playerView?.setVolumeLevel(Int(sender.doubleValue.rounded()))
        resetHideTimer()
    }

    private func centerTopBarContent(_ content: NSView, in button: NSButton) {
        content.translatesAutoresizingMaskIntoConstraints = false
        content.setAccessibilityHidden(true)
        button.addSubview(content)
        NSLayoutConstraint.activate([
            content.centerXAnchor.constraint(equalTo: button.centerXAnchor),
            content.centerYAnchor.constraint(equalTo: button.centerYAnchor),
        ])
    }

    private func animateTransportTap(_ surface: HUDControlSurface) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let animation = CAKeyframeAnimation(keyPath: "transform.scale")
        animation.values = [1.0, 0.95, 1.0]
        animation.duration = HUDMetrics.tapDuration
        surface.view.layer?.add(animation, forKey: "hudTransportTap")
    }

    @objc private func rewindTapped() {
        animateTransportTap(rewindGlass)
        playerView?.seek(seconds: -10)
        resetHideTimer()
    }
    @objc private func playTapped() {
        animateTransportTap(playGlass)
        playerView?.cyclePause()
        resetHideTimer()
    }
    @objc private func forwardTapped() {
        animateTransportTap(forwardGlass)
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

    private func showTrackMenu(type: String, property: String, for surface: HUDControlSurface) {
        guard let playerView, isFileLoaded, !isPlaybackMenuOpen,
              let menu = makeTrackMenu(type: type, property: property, tracks: playerView.trackList())
        else { return }
        showPlaybackMenu(menu, surface: surface, aboveTrailingEdge: true)
    }

    private func makeTrackMenu(type: String, property: String, tracks allTracks: [[String: Any]]) -> NSMenu? {
        let tracks = allTracks.filter { ($0["type"] as? String) == type }
        guard !tracks.isEmpty else { return nil }
        let menu = NSMenu()
        let sel = #selector(trackMenuItemTapped(_:))
        if type == "sub" {
            let off = NSMenuItem(title: "Off", action: sel, keyEquivalent: "")
            off.target = self
            off.representedObject = property
            off.tag = 0
            let current = tracks.first { ($0["selected"] as? Int64) == 1 }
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
        return menu
    }

    func makeAuxiliaryMenu(tracks: [[String: Any]]) -> NSMenu {
        let menu = NSMenu(title: "More Playback Controls")
        func item(_ label: String, action: Selector? = nil, submenu: NSMenu? = nil) {
            let row = NSMenuItem(title: label, action: action, keyEquivalent: "")
            row.target = self
            row.submenu = submenu
            menu.addItem(row)
        }
        if tracks.filter({ ($0["type"] as? String) == "audio" }).count > 1,
           let audio = makeTrackMenu(type: "audio", property: "aid", tracks: tracks) {
            item("Audio tracks", submenu: audio)
        }
        if let subtitles = makeTrackMenu(type: "sub", property: "sid", tracks: tracks) {
            item("Subtitles", submenu: subtitles)
        }
        return menu
    }

    @objc private func auxiliaryOverflowTapped(_ sender: NSButton) {
        guard let playerView, isFileLoaded, !isPlaybackMenuOpen else { return }
        let menu = makeAuxiliaryMenu(tracks: playerView.trackList())
        showPlaybackMenu(menu, surface: auxiliaryOverflow)
    }

    // Both top-bar More and dock track menus share the native trailing-edge
    // alignment and standard HUD gap; only the presentation direction changes.
    static func playbackMenuAnchor(bounds: NSRect, flipped: Bool, menuSize: NSSize, above: Bool) -> NSPoint {
        let gap = HUDMetrics.smallGap
        let y: CGFloat
        if above { y = flipped ? bounds.minY - gap - menuSize.height : bounds.maxY + gap + menuSize.height }
        else { y = flipped ? bounds.maxY + gap : bounds.minY - gap }
        return NSPoint(x: bounds.maxX - menuSize.width, y: y)
    }

    @objc private func pipTapped() {
        onPiPToggle?()
        resetHideTimer()
    }

    @objc private func muteTapped() {
        playerView?.toggleMute()
        resetHideTimer()
    }

    private func showPlaybackMenu(_ menu: NSMenu, surface: HUDControlSurface, aboveTrailingEdge: Bool = false) {
        revealControls()
        hideTimer?.invalidate()
        isPlaybackMenuOpen = true
        defer {
            isPlaybackMenuOpen = false
            resetHideTimer()
        }
        // Anchor to the visible glass, not its inner native button. On
        // modern AppKit an image-only button can be vertically inset while
        // the text-backed track buttons fill their entire glass surface.
        let anchor = surface.view
        menu.minimumWidth = max(menu.minimumWidth, anchor.bounds.width)
        let point = Self.playbackMenuAnchor(bounds: anchor.bounds, flipped: anchor.isFlipped,
                                            menuSize: menu.size, above: aboveTrailingEdge)
        menu.popUp(positioning: nil, at: point, in: anchor)
    }

    func updateDockVolume(_ volume: Int, muted: Bool) {
        volumeSlider.update(level: volume, muted: muted,
                            maximum: playerView?.maximumVolume ?? PlayerVolumePolicy.normalMaximum)
        updateMuteIcon(muted: muted)
    }

    func updateMuteIcon(muted: Bool) {
        let label = muted ? "Unmute" : "Mute"
        muteGlass.button.setAccessibilityLabel(label)
        muteGlass.button.toolTip = label
        let name = muted ? "speaker.slash.fill" : "speaker.wave.2.fill"
        let config = NSImage.SymbolConfiguration(pointSize: 15, weight: .medium)
        muteGlass.button.image =
            NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
    }

    func setMuted(_ muted: Bool) {
        let volume = Int(playerView?.doubleProperty("volume") ?? 100)
        updateDockVolume(volume, muted: muted)
        if muted {
            guard isFileLoaded else { return }
            playbackFeedback.present("Muted", symbol: "speaker.slash.fill")
        } else {
            showVolumeIndicator(volume)
        }
    }

    func updateFullscreenControl(isFullscreen: Bool, showFeedback: Bool = false) {
        let symbol = isFullscreen ? Self.fullscreenExitSymbol : Self.fullscreenEnterSymbol
        fullscreenGlass.button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 15, weight: .medium))
        let action = isFullscreen ? "Exit full screen" : "Enter full screen"
        fullscreenGlass.button.setAccessibilityLabel(action)
        fullscreenGlass.button.toolTip = action
        if showFeedback {
            // The dock shows the next action; the toast describes the action just completed.
            showStateFeedback(isFullscreen ? "Full screen" : "Full screen off",
                              symbol: isFullscreen ? Self.fullscreenEnterSymbol : Self.fullscreenExitSymbol)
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
        let hidden = !(playerView?.delegate?.playerHasNext() ?? false)
        guard nextGlass.view.isHidden != hidden else { return }
        nextGlass.view.isHidden = hidden
        needsLayout = true
    }

    @objc private func subtitleTapped(_ sender: NSButton) {
        showTrackMenu(type: "sub", property: "sid", for: subsGlass)
    }

    @objc private func audioTapped(_ sender: NSButton) {
        showTrackMenu(type: "audio", property: "aid", for: audioGlass)
    }

    func refreshTrackButtons() {
        guard let pv = playerView else { return }
        let tracks = pv.trackList()
        let audioCount = tracks.filter { ($0["type"] as? String) == "audio" }.count
        let subCount = tracks.filter { ($0["type"] as? String) == "sub" }.count
        updateTrackAvailability(audio: audioCount > 1, subtitles: subCount > 0,
                                subtitlesEnabled: tracks.contains {
                                    ($0["type"] as? String) == "sub" && ($0["selected"] as? Int64) == 1
                                })
        needsLayout = true
        refreshNextButton()
    }

    func updateTrackAvailability(audio: Bool, subtitles: Bool, subtitlesEnabled: Bool) {
        audioOptionsAvailable = audio
        subtitleOptionsAvailable = subtitles
        updateSubtitleHighlight(subtitlesEnabled)
        needsLayout = true
    }

    private func updateSubtitleHighlight(_ enabled: Bool) {
        let tint = NSColor(srgbRed: 62 / 255, green: 144 / 255, blue: 1, alpha: 0.30)
        let ink = enabled ? NSColor(srgbRed: 170 / 255, green: 199 / 255, blue: 1, alpha: 1) : .white
        subsGlass.setBackgroundTint(enabled ? tint : nil)
        if let content = subsGlass.button.subviews.first as? ClickThroughStackView {
            for child in content.arrangedSubviews {
                (child as? NSImageView)?.contentTintColor = ink
                (child as? NSTextField)?.textColor = ink
            }
        }
        subsGlass.button.setAccessibilityValue(enabled ? "On" : "Off")
        subsGlass.button.toolTip = enabled ? "Subtitles: On" : "Subtitles: Off"
        updateControlAccessibility()
    }

    @objc private func queueTapped() { toggleQueueSidebar() }

    func toggleQueueSidebar() {
        if isQueueOpen { dismissQueueSidebar(); return }
        guard isFileLoaded, playlistAvailable, !isPlaybackMenuOpen else { return }
        layoutSubtreeIfNeeded()
        guard !queueGlass.view.isHidden, let frame = queueSidebarFrame, let snapshot = queueSnapshot?() else { return }
        dismissSettingsPopover()
        queuePreviousFocus = window?.firstResponder as? NSView
        revealControls()
        let sidebar = HUDQueueSidebar()
        sidebar.frame = frame
        sidebar.onClose = { [weak self] in self?.dismissQueueSidebar() }
        sidebar.onSelect = { [weak self] path in self?.onQueueSelection?(path) }
        queueSidebar = sidebar
        addSubview(sidebar, positioned: .above, relativeTo: nil)
        sidebar.update(snapshot, currentDuration: playerView?.doubleProperty("duration"))
        sidebar.updatePlayingProgress(position: playerView?.doubleProperty("time-pos"),
                                      duration: playerView?.doubleProperty("duration"))
        sidebar.frame = sidebar.fittedFrame(in: frame)
        window?.makeFirstResponder(sidebar)
        queueGlass.button.setAccessibilityValue("Open")
        hideTimer?.invalidate()
    }

    func updateQueueSnapshot(_ snapshot: HUDQueueSnapshot) {
        guard let sidebar = queueSidebar, let frame = queueSidebarFrame else { return }
        sidebar.update(snapshot, currentDuration: playerView?.doubleProperty("duration"))
        sidebar.updatePlayingProgress(position: playerView?.doubleProperty("time-pos"),
                                      duration: playerView?.doubleProperty("duration"))
        sidebar.frame = sidebar.fittedFrame(in: frame)
    }

    func dismissQueueSidebar(restoreFocus: Bool = true) {
        guard let sidebar = queueSidebar else { return }
        let previousFocus = queuePreviousFocus
        queuePreviousFocus = nil
        queueSidebar = nil
        sidebar.removeFromSuperview()
        onQueueDismiss?()
        queueGlass.button.setAccessibilityValue("Closed")
        if restoreFocus, let window {
            if let previousFocus, previousFocus.window === window,
               !previousFocus.isHiddenOrHasHiddenAncestor,
               window.makeFirstResponder(previousFocus) {
                // Preserve keyboard navigation when opened from the dock.
            } else {
                window.makeFirstResponder(playerView)
            }
        }
        resetHideTimer()
    }

    @objc private func settingsTapped() { toggleSettingsPopover() }

    func toggleSettingsPopover() {
        if isSettingsPopoverOpen {
            dismissSettingsPopover()
            return
        }
        guard isFileLoaded, !isPlaybackMenuOpen else { return }
        dismissQueueSidebar()
        settingsPreviousFocus = window?.firstResponder as? NSView
        revealControls()
        layoutSubtreeIfNeeded()
        let popover = HUDSettingsPopover()
        popover.onAutoPiPChange = { [weak self] enabled in
            AppSettings.setAutoPictureInPicture(enabled)
            self?.showStateFeedback(enabled ? "Auto PiP on" : "Auto PiP off", symbol: "pip")
        }
        popover.onAutoDeleteToggle = { [weak self] in
            guard let self, self.isFileLoaded, self.autoDeleteEnabled != nil else { return }
            self.onAutoDeleteToggle?()
        }
        popover.updateAutoDelete(autoDeleteEnabled)
        popover.updateVolumeBoost(playerView?.volumeBoostEnabled ?? false)
        popover.onVolumeBoostChange = { [weak self, weak popover] enabled in
            guard let self, let player = self.playerView, self.isFileLoaded else {
                popover?.updateVolumeBoost(false)
                return
            }
            player.setVolumeBoostEnabled(enabled)
            popover?.updateVolumeBoost(player.volumeBoostEnabled)
            self.updateDockVolume(Int(player.doubleProperty("volume") ?? 100), muted: player.boolProperty("mute") ?? false)
            self.showStateFeedback(player.volumeBoostEnabled ? "Volume Boost on" : "Volume Boost off",
                                   symbol: "speaker.wave.3")
        }
        popover.onSpeedChange = { [weak self] speed in
            self?.playerView?.setSpeed(speed)
            let value = speed.formatted(.number.precision(.fractionLength(0...2)))
            self?.showStateFeedback("Speed · \(value)x", symbol: "speedometer")
        }
        popover.updateAutoPiP(AppSettings.autoPictureInPicture)
        popover.updateSpeed(playerView?.doubleProperty("speed") ?? 1.0)
        settingsPopover = popover
        addSubview(popover, positioned: .above, relativeTo: nil)
        positionSettingsPopover()
        window?.makeFirstResponder(popover)
        hideTimer?.invalidate()
    }

    func dismissSettingsPopover(restoreFocus: Bool = true) {
        guard let popover = settingsPopover else { return }
        let previousFocus = settingsPreviousFocus
        settingsPreviousFocus = nil
        settingsPopover = nil
        popover.removeFromSuperview()
        if restoreFocus, let window {
            let restored: Bool
            if let previousFocus, previousFocus.window === window,
               !previousFocus.isHiddenOrHasHiddenAncestor,
               (previousFocus as? NSControl)?.isEnabled != false {
                restored = window.makeFirstResponder(previousFocus)
            } else {
                restored = false
            }
            if !restored { window.makeFirstResponder(playerView) }
        }
        resetHideTimer()
    }

    func dismissSettingsPopoverOnOutsideClick(at windowPoint: NSPoint) {
        guard let popover = settingsPopover else { return }
        let point = convert(windowPoint, from: nil)
        let anchor = settingsGlass.view.convert(settingsGlass.view.bounds, to: self)
        if !popover.frame.contains(point), !anchor.contains(point) {
            dismissSettingsPopover(restoreFocus: false)
        }
    }

    private func positionSettingsPopover() {
        guard let popover = settingsPopover else { return }
        let anchor = settingsGlass.view.convert(settingsGlass.view.bounds, to: self)
        popover.frame = HUDSettingsPopover.frame(above: anchor, in: bounds, contentHeight: popover.fittedHeight)
    }

    func updateSettingsSpeed(_ speed: Double) { settingsPopover?.updateSpeed(speed) }

    @objc private func settingsDidChange() {
        settingsPopover?.updateAutoPiP(AppSettings.autoPictureInPicture)
    }

    @objc private func trackMenuItemTapped(_ sender: NSMenuItem) {
        guard let property = sender.representedObject as? String else { return }
        playerView?.setTrack(property, id: sender.tag)
        if property == "sid" { refreshTrackButtons() }
        onTrackSelected?(property, sender.tag)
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
        smoothTimer?.invalidate()
        smoothTimer = nil
        let wasPlaying = pv.boolProperty("pause") == false
        scrubResumeIntent.begin(wasPlaying: wasPlaying)
        if wasPlaying { pv.pause() }
        // Sync the slider to the click position immediately so the jump is
        // instant rather than waiting for the next updateDisplay().
        let duration = pv.doubleProperty("duration") ?? 0
        let pos = pv.doubleProperty("time-pos") ?? 0
        if duration > 0 { progressBar.doubleValue = pos / duration }
    }

    func invalidatePendingScrubResume() {
        scrubResumeIntent.invalidate()
    }

    private func scrubEnded() {
        if let target = pendingSeek {
            pendingSeek = nil
            if target.isFinite { playerView?.seekAbsolute(target) }
        }
        if scrubResumeIntent.takeResume() {
            playerView?.unpause()
        }
        isScrubbing = false
        onScrubEnded?()
    }

    func updateDisplay() {
        guard let pv = playerView, !isScrubbing else { return }
        let pos = pv.doubleProperty("time-pos") ?? 0
        let dur = pv.doubleProperty("duration") ?? 0
        queueSidebar?.updatePlayingProgress(position: pos, duration: dur)
        let canSeek = dur.isFinite && dur > 0
        if progressBar.isEnabled != canSeek { progressBar.isEnabled = canSeek }
        progressBar.mediaDuration = dur
        let target = canSeek && pos.isFinite ? min(1, max(0, pos / dur)) : 0
        let bufferEnd = canSeek ? pv.doubleProperty("demuxer-cache-time") : nil
        progressBar.setBufferedEnd(bufferEnd, position: pos, duration: dur)
        elapsedLabel.stringValue = HUDTimeButton.timestamp(pos)
        endTimeButton.update(position: pos, duration: dur)

        smoothTimer?.invalidate()
        smoothTimer = nil
        // On reveal, snap to the actual playback position rather than animate
        // from the point where the controls were previously hidden.
        if wasHidden || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            progressBar.doubleValue = target
            wasHidden = false
        } else if target != progressBar.doubleValue {
            let start = progressBar.doubleValue
            let began = ProcessInfo.processInfo.systemUptime
            smoothTimer = Self.scheduleDisplayTimer(interval: 1.0 / 60.0) {
                [weak self] timer in
                guard let self else { timer.invalidate(); return }
                let elapsed = ProcessInfo.processInfo.systemUptime - began
                let fraction = min(1, elapsed / HUDMetrics.seekDuration)
                self.progressBar.doubleValue = start + (target - start) * fraction
                if fraction >= 1 {
                    timer.invalidate()
                    self.smoothTimer = nil
                }
            }
        }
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

    /// The HUD covers the video. Ignore interactive controls and their
    /// glass wrappers, but accept the display-only background and title.
    func isVideoBackgroundHit(_ hit: NSView) -> Bool {
        var view: NSView? = hit
        while let current = view {
            if current === self { return true }
            if current === queueSidebar { return false }
            if current is NSControl && !(current is NSTextField) { return false }
            if controlSurfaces.contains(where: { $0.view === current }) { return false }
            view = current.superview
        }
        return false
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard controlsVisible else { return nil }
        return super.hitTest(point)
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
        showHUD()
        startHideTimer()
    }

    override func mouseExited(with event: NSEvent) {
        guard isFileLoaded else { return }
        if isPaused {
            startHideTimer()
        } else {
            hideHUD()
        }
    }

    /// Capture the intended state before waiting to rule out a double-click.
    func captureVideoClickAction() -> () -> Void {
        let shouldShow = !controlsVisible
        return { [weak self] in self?.applyVideoClickVisibility(shouldShow) }
    }

    func toggleHUDVisibility() {
        applyVideoClickVisibility(!controlsVisible)
    }

    /// Return whether Escape closed a nonmodal HUD panel.
    func dismissKeyboardPanel() -> Bool {
        if isSettingsPopoverOpen {
            dismissSettingsPopover()
            return true
        }
        if isQueueOpen {
            dismissQueueSidebar()
            return true
        }
        return false
    }

    private func applyVideoClickVisibility(_ shouldShow: Bool) {
        guard isFileLoaded else { return }
        let wasVisible = controlsVisible
        if shouldShow {
            revealControls()
        } else if controlsVisible {
            guard !isPlaybackMenuOpen, !isSettingsPopoverOpen, !isQueueOpen, !NSWorkspace.shared.isVoiceOverEnabled else { return }
            if let focusedView = window?.firstResponder as? NSView,
               focusedView.isDescendant(of: self), let playerView {
                window?.makeFirstResponder(playerView)
            }
            hideHUD(explicit: true)
        }
        if controlsVisible != wasVisible {
            showStateFeedback(controlsVisible ? "Controls shown" : "Controls hidden",
                              symbol: controlsVisible ? "eye" : "eye.slash")
        }
    }

    private func showHUD() {
        guard isFileLoaded, !controlsVisible else { return }
        controlsVisible = true
        setAccessibilityHidden(false)
        animateVisibility(true)
        setSubPos(8)
        startDisplayTimer()

    }

    private func hideHUD(explicit: Bool = false) {
        guard controlsVisible, explicit || (!isPaused && !shouldKeepControlsVisible) else { return }
        hideTimer?.invalidate()
        controlsVisible = false
        setAccessibilityHidden(true)
        animateVisibility(false)
        setSubPos(100)
        if !explicit { NSCursor.setHiddenUntilMouseMoves(true) }
        stopDisplayTimer()
    }

    private func animateVisibility(_ visible: Bool) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                ? 0 : HUDMetrics.fadeDuration
            animator().alphaValue = visible ? 1 : 0
        }
    }

    func showStateFeedback(_ text: String, symbol: String) {
        guard isFileLoaded else { return }
        stateFeedback.present(text, symbol: symbol)
    }

    func showVolumeIndicator(_ volume: Int) {
        guard isFileLoaded else { return }
        playbackFeedback.present("Volume · \(volume)%", symbol: "speaker.wave.2",
                                 spoken: "Volume \(volume) percent")
    }

    func showSkipIndicator(seconds: Double, position: Double) {
        guard isFileLoaded, seconds.isFinite, abs(seconds) < Double(Int.max),
              position.isFinite, position >= 0 else { return }
        let step = Int(seconds.rounded())
        guard step != 0 else { return }
        let forward = step > 0
        let jump = "\(forward ? "+" : "−")\(abs(step))s"
        playbackFeedback.present("\(jump) · \(HUDTimeButton.timestamp(position))",
                                 symbol: forward ? "goforward" : "gobackward",
                                 spoken: "\(forward ? "Forward" : "Back") \(abs(step)) seconds, \(ScrubSlider.spokenTime(position))")
    }

    private func setSubPos(_ pos: Int) {
        guard isFileLoaded else { return }
        playerView?.setProperty("sub-pos", String(pos))
    }

    private func startHideTimer() {
        hideTimer?.invalidate()
        guard controlsVisible, !isPaused, !isPlaybackMenuOpen, !isSettingsPopoverOpen, !isQueueOpen else { return }
        hideTimer = Timer.scheduledTimer(withTimeInterval: hideDelay, repeats: false) { [weak self] _ in
            guard let self, self.isFileLoaded else { return }
            // Focused or VoiceOver-driven controls stay up; check again later so
            // the HUD still hides once focus returns to the video.
            if self.shouldKeepControlsVisible {
                self.startHideTimer()
                return
            }
            self.hideHUD()
        }
    }

    private var shouldKeepControlsVisible: Bool {
        if isPlaybackMenuOpen || isSettingsPopoverOpen || isQueueOpen || NSWorkspace.shared.isVoiceOverEnabled { return true }
        guard let focusedView = window?.firstResponder as? NSView else { return false }
        return focusedView.isDescendant(of: self)
    }

    func revealControls() {
        showHUD()
        resetHideTimer()
    }

    // Native menus track events in a nested run loop. Keep only the
    // timeline's refresh/interpolation active in that mode; unrelated timers
    // (including HUD hiding and playback state persistence) stay unchanged.
    static func scheduleDisplayTimer(interval: TimeInterval, block: @escaping @Sendable (Timer) -> Void) -> Timer {
        let timer = Timer(timeInterval: interval, repeats: true, block: block)
        RunLoop.main.add(timer, forMode: .default)
        RunLoop.main.add(timer, forMode: .eventTracking)
        return timer
    }

    private func startDisplayTimer() {
        displayTimer?.invalidate()
        displayTimer = Self.scheduleDisplayTimer(interval: 0.25) {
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
        showHUD()
        startHideTimer()
    }

    func setFileLoaded(_ loaded: Bool) {
        isFileLoaded = loaded
        isHidden = !loaded
        setAccessibilityHidden(!loaded || !controlsVisible)
        progressBar.isEnabled = false
        progressBar.mediaDuration = 0
        progressBar.setBufferedEnd(nil, position: 0, duration: 0)
        progressBar.doubleValue = 0
        elapsedLabel.stringValue = HUDTimeButton.timestamp(0)
        endTimeButton.update(position: 0, duration: 0)
        if loaded {
            updateSettingsSpeed(playerView?.doubleProperty("speed") ?? 1.0)
            if NSWorkspace.shared.isVoiceOverEnabled { revealControls() }
        }
        needsLayout = true
        if !loaded {
            invalidatePendingScrubResume()
            autoDeleteEnabled = nil
            playbackFeedback.dismiss()
            stateFeedback.dismiss()
            dismissQueueSidebar(restoreFocus: false)
            queueGlass.view.isHidden = true
            dismissSettingsPopover(restoreFocus: false)
            hideTimer?.invalidate()
            controlsVisible = false
            stopDisplayTimer()
            alphaValue = 0
            updateTrackAvailability(audio: false, subtitles: false, subtitlesEnabled: false)
            audioGlass.view.isHidden = true
            subsGlass.view.isHidden = true
            nextGlass.view.isHidden = true
        }
    }

    func setMediaMetadata(_ media: ParsedMedia, fallbackTitle: String) {
        metadataCapsule.setMedia(media, fallbackTitle: fallbackTitle)
        // Seed nonzero content geometry before the first layout. The layout
        // pass still caps the capsule against the visible right-side controls.
        metadataWidthConstraint.constant = max(2 * HUDMetadataCapsule.horizontalPadding,
                                               min(metadataCapsule.preferredWidth,
                                                   HUDTopBarLayout(width: bounds.width, trafficLightsDepth: nil).capsuleBudget))
        needsLayout = true
    }
}
