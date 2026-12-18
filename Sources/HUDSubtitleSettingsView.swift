// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit

final class HUDSubtitleSettingsView: NSView {
    static let visibleHeight: CGFloat = 210
    let resetButton = HUDPointingButton(title: "Reset", target: nil, action: nil)
    private let preview = NSTextField(labelWithString: "Sample caption")
    private let bold = HUDPointingSwitch()
    private let italic = HUDPointingSwitch()
    private var groups: [NSSegmentedControl] = []
    private var actions: [(Int) -> Void] = []
    private var borderWidthControl: NSSegmentedControl?
    private var shadowWidthControl: NSSegmentedControl?
    private let rows = NSStackView()
    private let scroll = NSScrollView()

    var keyboardControls: [NSView] {
        [groups[0], groups[1], groups[2], italic, bold] + groups.dropFirst(3).map { $0 as NSView }
    }

    init() {
        super.init(frame: .zero)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Subtitle appearance")
        preview.alignment = .center
        preview.maximumNumberOfLines = 1
        preview.setAccessibilityLabel("Sample caption preview")
        let heading = NSTextField(labelWithString: "Subtitles")
        heading.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        resetButton.target = self
        resetButton.action = #selector(resetAppearance)
        resetButton.controlSize = .small
        resetButton.bezelStyle = .roundRect
        resetButton.focusRingType = .exterior
        resetButton.setAccessibilityLabel("Reset Subtitle Appearance")
        resetButton.toolTip = "Restore default subtitle appearance"
        resetButton.setContentHuggingPriority(.required, for: .horizontal)
        let header = NSStackView(views: [heading, NSView(), resetButton])
        header.alignment = .centerY

        rows.orientation = .vertical
        rows.alignment = .leading
        rows.spacing = 8
        rows.translatesAutoresizingMaskIntoConstraints = false
        addGroup("Font", labels: ["Sans", "Display", "Mono"], action: { AppSettings.setSubFontName(HUDSubtitlePresets.fonts[$0]) })
        addGroup("Colour", labels: ["White", "Yellow", "Blue", "Coral"], action: { AppSettings.setSubColor(HUDSubtitlePresets.colors[$0]) })
        for (index, color) in HUDSubtitlePresets.colors.enumerated() {
            if let ink = AppSettings.color(fromMPV: color) {
                groups[1].setImage(Self.swatch(ink), forSegment: index)
                groups[1].setImageScaling(.scaleNone, forSegment: index)
            }
        }
        addGroup("Size", labels: ["S", "M", "L", "XL"], action: { AppSettings.setSubFontSize(HUDSubtitlePresets.sizes[$0]) })
        addSwitch("Italic", control: italic, action: #selector(changeItalic))
        addSwitch("Bold", control: bold, action: #selector(changeBold))
        addGroup("Border colour", labels: ["Black", "Slate", "None"], action: { AppSettings.setSubBorderColor(HUDSubtitlePresets.borderColors[$0]) })
        borderWidthControl = addGroup("Border width", labels: HUDSubtitlePresets.borderWidths.map(HUDSubtitlePresets.numberLabel),
                 action: { AppSettings.setSubBorderSize(HUDSubtitlePresets.borderWidths[$0]) })
        addGroup("Shadow", labels: HUDSubtitlePresets.Shadow.allCases.map(\.rawValue),
                 action: { AppSettings.setSubShadowStyle(HUDSubtitlePresets.Shadow.allCases[$0]) })
        shadowWidthControl = addGroup("Shadow width", labels: HUDSubtitlePresets.shadowWidths.map(HUDSubtitlePresets.numberLabel),
                 action: { AppSettings.setSubShadowOffset(HUDSubtitlePresets.shadowWidths[$0]) })

        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        let document = FlippedDocument()
        document.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = document
        document.addSubview(rows)
        NSLayoutConstraint.activate([
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            rows.topAnchor.constraint(equalTo: document.topAnchor),
            rows.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            rows.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -12),
            rows.bottomAnchor.constraint(equalTo: document.bottomAnchor),
        ])

        let stack = NSStackView(views: [header, preview, scroll])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 7
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            header.widthAnchor.constraint(equalTo: stack.widthAnchor),
            preview.widthAnchor.constraint(equalTo: stack.widthAnchor),
            preview.heightAnchor.constraint(equalToConstant: 36),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 50),
        ])
        refresh()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func refresh() {
        resetButton.isEnabled = !AppSettings.subtitleAppearanceIsDefault()
        let p = HUDSubtitlePresets.self
        let fontName = AppSettings.subFontName.isEmpty ? p.fonts[0] : AppSettings.subFontName
        let borderEnabled = AppSettings.allowsSubtitleBorderWidth()
        let border = p.colorIndex(borderEnabled ? AppSettings.subBorderColor : p.borderColors[2],
                                  in: p.borderColors)
        let shadow = AppSettings.subShadowStyle
        borderWidthControl?.isEnabled = borderEnabled
        shadowWidthControl?.isEnabled = shadow != .none
        let selected = [
            p.fonts.firstIndex(of: fontName),
            p.colorIndex(AppSettings.subColor, in: p.colors),
            p.sizes.firstIndex(of: AppSettings.subFontSize),
            border,
            p.borderWidths.firstIndex(of: AppSettings.subBorderSize),
            p.Shadow.allCases.firstIndex(of: shadow),
            p.shadowWidths.firstIndex(of: AppSettings.subShadowOffset),
        ]
        for (control, index) in zip(groups, selected) where control.selectedSegment != (index ?? -1) {
            control.selectedSegment = index ?? -1
        }
        bold.state = AppSettings.subBold ? .on : .off
        italic.state = AppSettings.subItalic ? .on : .off

        let size = max(12, min(27, AppSettings.subFontSize * 0.65))
        var attributes: [NSAttributedString.Key: Any] = [
            .font: AppSettings.hudFont(named: fontName, size: size, bold: AppSettings.subBold, italic: AppSettings.subItalic),
            .foregroundColor: AppSettings.color(fromMPV: AppSettings.subColor) ?? NSColor.white,
        ]
        if let ink = AppSettings.color(fromMPV: AppSettings.subBorderColor), ink.alphaComponent > 0 {
            attributes[.strokeColor] = ink
            attributes[.strokeWidth] = -min(3, max(0, AppSettings.subBorderSize)) * 2
        }
        if shadow != .none {
            let shade = NSShadow()
            let offset = max(0, AppSettings.subShadowOffset)
            shade.shadowOffset = NSSize(width: offset, height: -offset)
            shade.shadowBlurRadius = shadow == .soft ? offset * 1.5 : 0
            shade.shadowColor = AppSettings.color(fromMPV: shadow.mpvColor)
            attributes[.shadow] = shade
        }
        preview.attributedStringValue = NSAttributedString(string: "Sample caption", attributes: attributes)
        preview.alignment = .center
    }

    @discardableResult
    private func addGroup(_ name: String, labels: [String], action: @escaping (Int) -> Void) -> NSSegmentedControl {
        let control = HUDPointingSegments(labels: labels, trackingMode: .selectOne, target: self, action: #selector(changePreset(_:)))
        control.segmentDistribution = .fillEqually
        control.setAccessibilityLabel(name)
        control.controlSize = .small
        for (index, label) in labels.enumerated() { control.setToolTip(label, forSegment: index) }
        groups.append(control)
        actions.append(action)
        rows.addArrangedSubview(NSTextField(labelWithString: name))
        rows.addArrangedSubview(control)
        control.widthAnchor.constraint(equalTo: rows.widthAnchor).isActive = true
        return control
    }

    private func addSwitch(_ name: String, control: NSSwitch, action: Selector) {
        control.controlSize = .small
        control.target = self
        control.action = action
        control.setAccessibilityLabel(name)
        let title = NSTextField(labelWithString: name)
        title.setAccessibilityHidden(true)
        let row = NSStackView(views: [title, NSView(), control])
        row.alignment = .centerY
        rows.addArrangedSubview(row)
        row.widthAnchor.constraint(equalTo: rows.widthAnchor).isActive = true
    }

    @objc private func changePreset(_ control: NSSegmentedControl) {
        guard control.isEnabled, let group = groups.firstIndex(where: { $0 === control }),
              control.selectedSegment >= 0 else { return }
        actions[group](control.selectedSegment)
        refresh()
    }

    @objc private func resetAppearance() { AppSettings.resetSubtitleAppearance(); refresh() }

    @objc private func changeBold() { AppSettings.setSubBold(bold.state == .on); refresh() }
    @objc private func changeItalic() { AppSettings.setSubItalic(italic.state == .on); refresh() }

    private static func swatch(_ color: NSColor) -> NSImage {
        NSImage(size: NSSize(width: 9, height: 9), flipped: false) { rect in
            color.setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: 0.5, dy: 0.5)).fill()
            return true
        }
    }

    private final class FlippedDocument: NSView {
        override var isFlipped: Bool { true }
    }
}
