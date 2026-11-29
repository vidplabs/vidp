// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

struct UpdatePlaybackHandoff {
    private static let key = "updater.playbackHandoff"
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    static func absolutePath(
        for path: String, workingDirectory: String = FileManager.default.currentDirectoryPath
    ) -> String {
        // Keep existing absolute paths unchanged so their position keys still match.
        guard !path.hasPrefix("/") else { return path }
        let directory = URL(fileURLWithPath: workingDirectory, isDirectory: true)
        return URL(fileURLWithPath: path, relativeTo: directory).resolvingSymlinksInPath().path
    }

    func record(path: String?, currentBuild: String?, now: Date = .now) {
        guard let path, path.hasPrefix("/"), let currentBuild else {
            defaults.removeObject(forKey: Self.key)
            return
        }
        defaults.set(["path": path, "build": currentBuild, "savedAt": now], forKey: Self.key)
    }

    func takeLaunchFile(explicit: String?, currentBuild: String?, now: Date = .now) -> String? {
        // A SwiftPM launch outside the app bundle must not consume the handoff.
        guard let currentBuild else { return explicit }
        let handoff = defaults.dictionary(forKey: Self.key)
        defaults.removeObject(forKey: Self.key)
        if let explicit { return explicit }

        guard let path = handoff?["path"] as? String, path.hasPrefix("/"),
              let previousBuild = handoff?["build"] as? String,
              previousBuild != currentBuild,
              let savedAt = handoff?["savedAt"] as? Date,
              (0...86_400).contains(now.timeIntervalSince(savedAt))
        else { return nil }

        // If the update or file transfer did not finish, open the homepage.
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
              !isDirectory.boolValue else { return nil }
        return path
    }
}
