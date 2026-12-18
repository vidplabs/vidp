// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import CMPV

extension Notification.Name {
    static let appSettingsDidChange = Notification.Name("appSettingsDidChange")
}

enum AppSettings {
    private static let d = UserDefaults.standard

    // MARK: - Keys
    private enum K {
        static let autoPictureInPicture = "autoPictureInPicture"
        static let subFontName = "subFontName"
        static let subBold = "subBold"
        static let subItalic = "subItalic"
        static let subFontSize = "subFontSize"
        static let subColor = "subColor"
        static let subBorderColor = "subBorderColor"
        static let subBorderSize = "subBorderSize"
        static let subShadowOffset = "subShadowOffset"
        static let subShadowStyle = "subShadowStyle"
    }

    // MARK: - Defaults
    // Registration domain: the typed accessors below need no fallback logic, and
    // registered values are volatile so they never reach disk. Called once from
    // main.swift, before anything reads a setting.
    private static let subtitleDefaults: [String: Any] = [
        K.subFontName: "",
        K.subBold: true,
        K.subItalic: true,
        K.subFontSize: 30.0,
        K.subColor: "1.0/1.0/1.0/1.0",
        K.subBorderColor: "0.0/0.0/0.0/1.0",
        K.subBorderSize: 3.0,
        K.subShadowOffset: 0.0,
    ]

    static func registerDefaults(in defaults: UserDefaults = .standard) {
        var values = subtitleDefaults
        values[K.autoPictureInPicture] = true
        defaults.register(defaults: values)
    }

    static func subtitleAppearanceIsDefault(in defaults: UserDefaults = .standard) -> Bool {
        for (key, defaultValue) in subtitleDefaults {
            guard let saved = defaults.object(forKey: key) else { continue }
            if key == K.subFontName, saved as? String == HUDSubtitlePresets.fonts[0] { continue }
            if !(saved as? NSObject ?? NSObject()).isEqual(defaultValue) { return false }
        }
        return defaults.string(forKey: K.subShadowStyle).map { $0 == HUDSubtitlePresets.Shadow.none.rawValue } ?? true
    }

    static func resetSubtitleAppearance(in defaults: UserDefaults = .standard) {
        for key in subtitleDefaults.keys { defaults.removeObject(forKey: key) }
        defaults.removeObject(forKey: K.subShadowStyle)
        if defaults === d { notify() }
    }

    // MARK: - Read
    static var autoPictureInPicture: Bool { d.bool(forKey: K.autoPictureInPicture) }

    // Retired HUD appearance preferences always use their defaults.
    static var hudFontName: String { "" }
    static var hudBold: Bool { true }
    static var hudItalic: Bool { false }
    static var hudBorderSize: Double { 0 }
    static let progressNSColor = NSColor.white
    static var subFontName: String { d.string(forKey: K.subFontName) ?? "" }
    static var subBold: Bool { d.bool(forKey: K.subBold) }
    static var subItalic: Bool { d.bool(forKey: K.subItalic) }
    static var subFontSize: Double { d.double(forKey: K.subFontSize) }
    static var subColor: String { d.string(forKey: K.subColor) ?? "" }
    static var subBorderColor: String { d.string(forKey: K.subBorderColor) ?? "" }
    static var subBorderSize: Double { d.double(forKey: K.subBorderSize) }
    static var subShadowOffset: Double { d.double(forKey: K.subShadowOffset) }
    static var subShadowStyle: HUDSubtitlePresets.Shadow { shadowStyle(in: d) }

    static func shadowStyle(in defaults: UserDefaults) -> HUDSubtitlePresets.Shadow {
        if let raw = defaults.string(forKey: K.subShadowStyle),
           let style = HUDSubtitlePresets.Shadow(rawValue: raw) { return style }
        return defaults.double(forKey: K.subShadowOffset) > 0 ? .drop : .none
    }

    static func allowsSubtitleBorderWidth(in defaults: UserDefaults = .standard) -> Bool {
        let color = defaults.string(forKey: K.subBorderColor) ?? ""
        return (Self.color(fromMPV: color)?.alphaComponent ?? 1) > 0 && defaults.double(forKey: K.subBorderSize) > 0
    }
    static var subOverrideASS: Bool { true }

    // MARK: - Write
    static func setAutoPictureInPicture(_ v: Bool) { d.set(v, forKey: K.autoPictureInPicture); notify() }
    static func setSubFontName(_ v: String) { d.set(v, forKey: K.subFontName); notify() }
    static func setSubBold(_ v: Bool) { d.set(v, forKey: K.subBold); notify() }
    static func setSubItalic(_ v: Bool) { d.set(v, forKey: K.subItalic); notify() }
    static func setSubFontSize(_ v: Double) { d.set(v, forKey: K.subFontSize); notify() }
    static func setSubColor(_ v: String) { d.set(v, forKey: K.subColor); notify() }
    static func setSubBorderColor(_ v: String, in defaults: UserDefaults = .standard) {
        defaults.set(v, forKey: K.subBorderColor)
        if (color(fromMPV: v)?.alphaComponent ?? 1) > 0, defaults.double(forKey: K.subBorderSize) <= 0 {
            defaults.set(HUDSubtitlePresets.borderWidths[0], forKey: K.subBorderSize)
        }
        if defaults === d { notify() }
    }
    static func setSubBorderSize(_ v: Double, in defaults: UserDefaults = .standard) {
        guard allowsSubtitleBorderWidth(in: defaults) else { return }
        defaults.set(v, forKey: K.subBorderSize)
        if defaults === d { notify() }
    }
    static func setSubShadowOffset(_ v: Double, in defaults: UserDefaults = .standard) {
        guard shadowStyle(in: defaults) != .none else { return }
        defaults.set(v, forKey: K.subShadowOffset)
        if defaults === d { notify() }
    }
    static func setSubShadowStyle(_ v: HUDSubtitlePresets.Shadow) {
        d.set(v.rawValue, forKey: K.subShadowStyle)
        if v != .none, subShadowOffset <= 0 { d.set(1.0, forKey: K.subShadowOffset) }
        notify()
    }

    // MARK: - Font helpers
    /// Parses mpv's "r/g/b/a" notation (alpha optional); nil when unparseable —
    /// "" splits to zero parts and falls out of the same guard.
    static func color(fromMPV str: String) -> NSColor? {
        let parts = str.split(separator: "/").compactMap { Double($0) }
        guard parts.count >= 3 else { return nil }
        return NSColor(red: CGFloat(parts[0]), green: CGFloat(parts[1]),
                       blue: CGFloat(parts[2]),
                       alpha: parts.count >= 4 ? CGFloat(parts[3]) : 1.0)
    }

    static func hudFont(named name: String, size: CGFloat, bold: Bool = false, italic: Bool = false) -> NSFont {
        var font = name.isEmpty ? .systemFont(ofSize: size) : (NSFont(name: name, size: size) ?? .systemFont(ofSize: size))
        var traits: NSFontTraitMask = []
        if bold { traits.insert(.boldFontMask) }
        if italic { traits.insert(.italicFontMask) }
        if !traits.isEmpty { font = NSFontManager.shared.convert(font, toHaveTrait: traits) }
        return font
    }

    // MARK: - mpv options (before mpv_initialize)
    static func applyOptions(to mpv: OpaquePointer) {
        for (key, value) in subProps {
            mpv_set_option_string(mpv, key, value)
        }
    }

    // MARK: - mpv properties (live, after mpv_initialize)
    static func applySubtitle(to mpv: OpaquePointer) {
        for (key, value) in subProps {
            mpv_set_property_string(mpv, key, value)
        }
    }

    private static var subProps: [(String, String)] {
        [
            ("sub-font", subFontName.isEmpty ? "Helvetica Neue" : subFontName),
            ("sub-font-size", String(Int(subFontSize))),
            ("sub-bold", subBold ? "yes" : "no"),
            ("sub-italic", subItalic ? "yes" : "no"),
            ("sub-color", subColor),
            ("sub-border-color", subBorderColor),
            ("sub-border-size", String(Int(subBorderSize))),
            ("sub-shadow-color", subShadowStyle.mpvColor),
            ("sub-shadow-offset", String(Int(subShadowStyle.effectiveOffset(subShadowOffset)))),
            ("sub-ass-override", subOverrideASS ? "force" : "no"),
        ]
    }

    private static func notify() {
        NotificationCenter.default.post(name: .appSettingsDidChange, object: nil)
    }
}
