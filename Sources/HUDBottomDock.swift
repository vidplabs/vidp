// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit

final class HUDBottomDock: NSView {
    static let rowGap: CGFloat = 12
    static let scrubberHeight: CGFloat = 24
    static let controlHeight: CGFloat = 36
    static let height = rowGap + scrubberHeight + controlHeight

    static let minimumVolumeWidth: CGFloat = 78

    static func availableVolumeWidth(windowWidth: CGFloat, nextWidth: CGFloat, trackWidth: CGFloat) -> CGFloat {
        let innerWidth = windowWidth - 2 * HUDMetrics.inset
        let rightWidth = 3 * controlHeight + 2 * HUDMetrics.smallGap + trackWidth
        let nextSpace = nextWidth > 0 ? nextWidth + HUDMetrics.smallGap : 0
        return innerWidth - rightWidth - nextSpace - HUDMetrics.smallGap
    }

    static func volumeCapsuleWidth(windowWidth: CGFloat, nextWidth: CGFloat, trackWidth: CGFloat = 0) -> CGFloat {
        max(minimumVolumeWidth, min(150, availableVolumeWidth(
            windowWidth: windowWidth, nextWidth: nextWidth, trackWidth: trackWidth)))
    }

    struct Layout {
        let inset: CGFloat
        let transportOffset: CGFloat
        let frame: NSRect

        init(bounds: NSRect, topInset: CGFloat) {
            let headerBottom = bounds.maxY - topInset - HUDTopBarLayout.height
            let clearance = HUDMetrics.smallGap
            let room = headerBottom - bounds.minY - height - HUDMetrics.playDiameter - 2 * clearance
            // Keep the playback button sizes; use less bottom margin and
            // lift the center row only when the window is short.
            inset = max(clearance, min(HUDMetrics.inset, room))
            let dockTop = bounds.minY + inset + height
            let halfPlay = HUDMetrics.playDiameter / 2
            let required = dockTop + clearance + halfPlay - bounds.midY
            let available = headerBottom - clearance - halfPlay - bounds.midY
            transportOffset = max(0, min(required, available))
            frame = NSRect(x: bounds.minX + HUDMetrics.inset, y: bounds.minY + inset,
                           width: max(0, bounds.width - 2 * HUDMetrics.inset), height: height)
        }
    }

    init(scrubberRow: NSView, controlRow: NSView) {
        super.init(frame: .zero)
        identifier = NSUserInterfaceItemIdentifier("HUDBottomDock")
        controlRow.identifier = NSUserInterfaceItemIdentifier("HUDDockControlRow")
        for row in [scrubberRow, controlRow] {
            row.translatesAutoresizingMaskIntoConstraints = false
            addSubview(row)
        }
        NSLayoutConstraint.activate([
            scrubberRow.topAnchor.constraint(equalTo: topAnchor),
            scrubberRow.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrubberRow.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrubberRow.heightAnchor.constraint(equalToConstant: Self.scrubberHeight),
            controlRow.heightAnchor.constraint(equalToConstant: Self.controlHeight),
            controlRow.topAnchor.constraint(equalTo: scrubberRow.bottomAnchor, constant: Self.rowGap),
            controlRow.leadingAnchor.constraint(equalTo: scrubberRow.leadingAnchor),
            controlRow.trailingAnchor.constraint(equalTo: scrubberRow.trailingAnchor),
            controlRow.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

}

final class HUDTimeButton: HUDPointingButton {
    private static let remainingKey = "hudShowsRemainingTime"
    private let defaults: UserDefaults
    private var position: Double = 0
    private var duration: Double = 0
    var onToggle: (() -> Void)?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        super.init(frame: .zero)
        target = self
        action = #selector(toggleMode)
        isBordered = false
        focusRingType = .default
        identifier = NSUserInterfaceItemIdentifier("HUDDockEndTime")
        update(position: 0, duration: 0)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    @objc private func toggleMode() {
        defaults.set(!defaults.bool(forKey: Self.remainingKey), forKey: Self.remainingKey)
        update(position: position, duration: duration)
        onToggle?()
    }

    func update(position: Double, duration: Double) {
        self.position = position
        self.duration = duration
        let remaining = defaults.bool(forKey: Self.remainingKey)
        let seconds = remaining ? max(0, duration - position) : duration
        let display = (remaining ? "-" : "") + Self.timestamp(seconds)
        if title != display {
            attributedTitle = NSAttributedString(string: display, attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular),
                .foregroundColor: NSColor.white.withAlphaComponent(0.8),
            ])
        }
        setAccessibilityLabel(remaining ? "Remaining time" : "Total duration")
        setAccessibilityValue(ScrubSlider.spokenTime(seconds))
        toolTip = remaining ? "Show total duration" : "Show remaining time"
    }

    static func timestamp(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0, seconds < Double(Int.max) else { return "00:00:00" }
        let total = Int(seconds)
        return String(format: "%02lld:%02lld:%02lld", Int64(total / 3600),
                      Int64(total / 60 % 60), Int64(total % 60))
    }
}

final class HUDBufferedSliderCell: NSSliderCell {
    var bufferedFraction: Double?

    static func bufferedFraction(_ end: Double?, position: Double, duration: Double) -> Double? {
        guard let end, end.isFinite, position.isFinite, end > position,
              duration.isFinite, duration > 0 else { return nil }
        return min(1, max(0, end / duration))
    }

    override func drawBar(inside rect: NSRect, flipped: Bool) {
        super.drawBar(inside: rect, flipped: flipped)
        guard isEnabled, let end = bufferedFraction, end > doubleValue else { return }
        let radius = rect.height / 2
        let travel = max(0, rect.width - 2 * radius)
        let rtl = controlView?.userInterfaceLayoutDirection == .rightToLeft
        func x(_ fraction: Double) -> CGFloat {
            rect.minX + radius + travel * (rtl ? 1 - fraction : fraction)
        }
        let startX = x(doubleValue)
        let endX = x(end)
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).addClip()
        NSColor.white.withAlphaComponent(0.42).setFill()
        NSBezierPath(rect: NSRect(x: min(startX, endX), y: rect.minY,
                                 width: abs(endX - startX), height: rect.height)).fill()
    }
}


final class HUDVolumeSlider: HUDPointingSlider {
    var onFocus: (() -> Void)?
    private var muted = false
    private var savedLevel = 100

    func update(level: Int, muted: Bool, maximum: Int = PlayerVolumePolicy.normalMaximum) {
        maxValue = Double(maximum)
        savedLevel = min(maximum, max(0, level))
        self.muted = muted
        doubleValue = muted ? 0 : Double(savedLevel)
        toolTip = muted ? "Muted" : "Volume: \(savedLevel)%"
    }

    override func becomeFirstResponder() -> Bool {
        onFocus?()
        return super.becomeFirstResponder()
    }

    override func accessibilityValueDescription() -> String? {
        muted ? "Muted. \(savedLevel) percent when unmuted." : "\(Int(doubleValue)) percent"
    }
}
