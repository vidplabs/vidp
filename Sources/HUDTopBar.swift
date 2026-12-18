// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit

struct HUDTopBarLayout {
    static let height: CGFloat = 36
    static let trafficLightsGap: CGFloat = 4
    static let supportPadding = HUDMetrics.capsulePadding
    static let supportIconSize: CGFloat = 18
    static let supportGap: CGFloat = 6
    static let supportTitle = "Buy me a coffee"
    static let supportFont = NSFont.systemFont(ofSize: 13, weight: .semibold)
    static let supportFill = NSColor(srgbRed: 1, green: 221.0 / 255, blue: 0, alpha: 1)
    static let supportInk = NSColor(srgbRed: 24.0 / 255, green: 28.0 / 255, blue: 35.0 / 255, alpha: 1)
    static var supportWidth: CGFloat {
        ceil((supportTitle as NSString).size(withAttributes: [.font: supportFont]).width)
            + 2 * supportPadding + supportGap + supportIconSize
    }
    private static let reservedTitleWidth: CGFloat = 64

    let topInset: CGFloat
    let showsSupport: Bool
    let capsuleBudget: CGFloat

    init(width: CGFloat, trafficLightsDepth: CGFloat?, includesOverflow: Bool = false) {
        topInset = max(HUDMetrics.inset, (trafficLightsDepth ?? 0) + Self.trafficLightsGap)
        let available = width - 2 * HUDMetrics.inset - HUDMetrics.largeGap
        let essentials = (includesOverflow ? 3 : 2) * Self.height
            + (includesOverflow ? 2 : 1) * HUDMetrics.mediumGap
        let support = Self.supportWidth + HUDMetrics.mediumGap
        showsSupport = available >= essentials + support + Self.reservedTitleWidth
        capsuleBudget = max(0, available - essentials - (showsSupport ? support : 0))
    }

    static func needsAuxiliaryOverflow(
        bounds: NSRect, topInset: CGFloat, actionCount: Int, actionGap: CGFloat,
        transportOffset: CGFloat = 0, dockFrame: NSRect? = nil
    ) -> Bool {
        guard actionCount > 0 else { return false }
        let rowWidth = CGFloat(actionCount) * height + CGFloat(actionCount - 1) * actionGap
        if rowWidth > bounds.width - 2 * HUDMetrics.inset { return true }
        let row = NSRect(x: bounds.maxX - HUDMetrics.inset - rowWidth,
                         y: bounds.maxY - topInset - 2 * height - HUDMetrics.mediumGap,
                         width: rowWidth, height: height)
        let transportWidth = HUDMetrics.playDiameter + 2 * HUDMetrics.skipDiameter + 2 * HUDMetrics.transportGap
        let transport = NSRect(x: bounds.midX - transportWidth / 2,
                               y: bounds.midY + transportOffset - HUDMetrics.playDiameter / 2,
                               width: transportWidth, height: HUDMetrics.playDiameter)
        let paddedRow = row.insetBy(dx: -HUDMetrics.smallGap, dy: -HUDMetrics.smallGap)
        return paddedRow.intersects(transport) || (dockFrame.map { paddedRow.intersects($0) } ?? false)
    }
}

final class HUDMetadataBadge: NSTextField {
    init(fill: NSColor) {
        super.init(frame: .zero)
        isBordered = false
        isEditable = false
        isSelectable = false
        drawsBackground = false
        wantsLayer = true
        layer?.backgroundColor = fill.cgColor
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.height / 2
    }
}

/// Display only: metadata never consumes a click intended for the video.
final class HUDMetadataCapsule: NSView {
    static let horizontalPadding = HUDMetrics.capsulePadding
    private let title = NSTextField(labelWithString: "")
    private let yearSeparator = NSTextField(labelWithString: "·")
    private let year = NSTextField(labelWithString: "")
    private let season = HUDMetadataBadge(fill: NSColor.white.withAlphaComponent(0.18))
    private let episode = HUDMetadataBadge(
        fill: NSColor(srgbRed: 0.25, green: 0.45, blue: 0.80, alpha: 0.48))
    private let episodeTitle = NSTextField(labelWithString: "")
    private let stack: NSStackView

    var hasTitle: Bool { !title.stringValue.isEmpty }

    var preferredWidth: CGFloat {
        guard hasTitle else { return 0 }
        let visible = stack.views.filter { !$0.isHidden }
        let textWidth = visible.reduce(CGFloat.zero) { $0 + $1.intrinsicContentSize.width }
        return ceil(textWidth + CGFloat(max(0, visible.count - 1)) * stack.spacing + 2 * Self.horizontalPadding)
    }

    var minimumReadableWidth: CGFloat {
        let font = title.font ?? .systemFont(ofSize: 13)
        let ellipsisWidth = ("…" as NSString).size(withAttributes: [.font: font]).width
        return min(preferredWidth, ceil(ellipsisWidth + 2 * Self.horizontalPadding))
    }

    init() {
        stack = NSStackView(views: [title, yearSeparator, year, season, episode, episodeTitle])
        super.init(frame: NSRect(x: 0, y: 0, width: 2 * Self.horizontalPadding,
                                 height: HUDTopBarLayout.height))
        identifier = NSUserInterfaceItemIdentifier("HUDMetadataCapsule")
        isHidden = true
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)

        stack.spacing = 6
        stack.alignment = .centerY
        for label in [title, yearSeparator, year, season, episode, episodeTitle] {
            label.maximumNumberOfLines = 1
            label.lineBreakMode = .byTruncatingTail
            label.textColor = .white
        }
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        episodeTitle.setContentCompressionResistancePriority(.init(150), for: .horizontal)
        for label in [yearSeparator, year, episodeTitle] {
            label.textColor = NSColor.white.withAlphaComponent(0.78)
        }
        yearSeparator.setAccessibilityHidden(true)
        episode.textColor = NSColor(srgbRed: 0.87, green: 0.92, blue: 1, alpha: 1)
        updateTextAppearance()

        let content = NSView()
        if #available(macOS 26, *) {
            let glass = NSGlassEffectView()
            glass.style = .clear
            glass.cornerRadius = HUDTopBarLayout.height / 2
            glass.contentView = content
            pin(glass, in: self)
            content.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                content.leadingAnchor.constraint(equalTo: glass.leadingAnchor),
                content.trailingAnchor.constraint(equalTo: glass.trailingAnchor),
                content.topAnchor.constraint(equalTo: glass.topAnchor),
                content.bottomAnchor.constraint(equalTo: glass.bottomAnchor),
            ])
        } else {
            let material = NSVisualEffectView()
            material.material = .hudWindow
            material.blendingMode = .withinWindow
            material.state = .active
            material.appearance = NSAppearance(named: .vibrantDark)
            material.wantsLayer = true
            material.layer?.cornerRadius = HUDTopBarLayout.height / 2
            material.layer?.masksToBounds = true
            pin(material, in: self)
            pin(content, in: material)
        }
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        // A newly attached glass view can briefly have a zero-width content
        // view before its first layout; let the padding yield on that pass.
        let trailing = stack.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -Self.horizontalPadding)
        trailing.priority = .defaultHigh
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: Self.horizontalPadding),
            trailing,
            stack.centerYAnchor.constraint(equalTo: content.centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func updateTextAppearance() {
        title.font = AppSettings.hudFont(
            named: AppSettings.hudFontName, size: 13, bold: AppSettings.hudBold, italic: AppSettings.hudItalic)
        for label in [yearSeparator, year, season, episode, episodeTitle] {
            label.font = .systemFont(ofSize: 11, weight: .medium)
        }
        applyTextOutline()
    }

    func setMedia(_ media: ParsedMedia, fallbackTitle: String) {
        title.stringValue = media.title.isEmpty ? fallbackTitle : media.title
        update(year, media.year.map { String($0) })
        update(season, media.season.map { "  S\($0)  " })
        update(episode, media.episode.map { String(format: "  E%02d  ", $0) })
        update(episodeTitle, media.episodeTitle)
        yearSeparator.isHidden = year.isHidden || title.stringValue.isEmpty
        applyTextOutline()
        setAccessibilityLabel([title, year, season, episode, episodeTitle]
            .filter { !$0.isHidden }.map { $0.stringValue.trimmingCharacters(in: .whitespaces) }
            .joined(separator: ", "))
    }

    private func applyTextOutline() {
        let size = AppSettings.hudBorderSize
        // Preserve the old OSD text halo without changing the glass surface.
        for label in [title, yearSeparator, year, season, episode, episodeTitle] {
            let text = label.stringValue
            guard !text.isEmpty, let font = label.font, let color = label.textColor else { continue }
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = label.alignment
            paragraph.lineBreakMode = label.lineBreakMode
            var attributes: [NSAttributedString.Key: Any] = [
                .font: font, .foregroundColor: color, .paragraphStyle: paragraph,
            ]
            if size > 0 {
                let halo = NSShadow()
                halo.shadowColor = NSColor(white: 0, alpha: color.alphaComponent)
                halo.shadowBlurRadius = CGFloat(size) * 2
                halo.shadowOffset = .zero
                attributes[.shadow] = halo
            }
            label.attributedStringValue = NSAttributedString(string: text, attributes: attributes)
        }
    }

    private func update(_ label: NSTextField, _ value: String?) {
        label.stringValue = value ?? ""
        label.isHidden = label.stringValue.isEmpty
    }

    private func pin(_ child: NSView, in parent: NSView) {
        child.translatesAutoresizingMaskIntoConstraints = false
        parent.addSubview(child)
        NSLayoutConstraint.activate([
            child.leadingAnchor.constraint(equalTo: parent.leadingAnchor),
            child.trailingAnchor.constraint(equalTo: parent.trailingAnchor),
            child.topAnchor.constraint(equalTo: parent.topAnchor),
            child.bottomAnchor.constraint(equalTo: parent.bottomAnchor),
        ])
    }
}
