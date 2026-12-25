// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import CryptoKit
import Darwin
import Foundation

public final class LibraryScanControl: @unchecked Sendable {
    private let condition = NSCondition()
    private var paused = false

    public init() {}

    public func setPaused(_ value: Bool) {
        condition.lock()
        paused = value
        condition.broadcast()
        condition.unlock()
    }

    func checkpoint() throws {
        condition.lock()
        defer { condition.unlock() }
        while paused {
            try Task.checkCancellation()
            _ = condition.wait(until: Date(timeIntervalSinceNow: 0.2))
        }
        try Task.checkCancellation()
    }
}

struct LibraryScanRoot: Sendable {
    let id: Int64
    let url: URL
    let volume: String?
}

enum LibraryScanWalk {
    struct File: Sendable {
        let path: String
        let size: Int64
        let mtime: Double
        let resourceID: Data?
        let fingerprint: Data?
        var finderAddedAt: Double? = nil
    }

    struct Result: Sendable {
        let root: LibraryScanRoot
        let reachable: Bool
        let complete: Bool
        let files: [File]
    }

    private static let supported: Set<String> = ["mp4", "m4v", "mov", "mkv", "webm", "avi"]
    private static let extras: Set<String> = [
        "extras", "featurettes", "behind the scenes", "deleted scenes", "trailers", "samples"
    ]
    private static let keys: Set<URLResourceKey> = [
        .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .isPackageKey,
        .fileSizeKey, .contentModificationDateKey, .fileResourceIdentifierKey
    ]
    private static let minimumBytes: Int64 = 1_000_000
    private static let maximumSampleBytes: Int64 = 150_000_000

    static func walk(_ root: LibraryScanRoot, control: LibraryScanControl) throws -> Result {
        let accessing = root.url.startAccessingSecurityScopedResource()
        defer { if accessing { root.url.stopAccessingSecurityScopedResource() } }
        let manager = FileManager.default
        guard let volume = try? root.url.resourceValues(forKeys: [.isDirectoryKey, .volumeUUIDStringKey]),
              volume.isDirectory == true,
              root.volume == nil || volume.volumeUUIDString == root.volume else {
            return Result(root: root, reachable: false, complete: false, files: [])
        }
        // Distinguish deliberate ignore from unreadable roots: only a complete
        // walk may declare previously indexed files missing.
        guard manager.isReadableFile(atPath: root.url.path) else {
            return Result(root: root, reachable: false, complete: false, files: [])
        }
        if manager.fileExists(atPath: root.url.appendingPathComponent(".vidpignore").path) {
            return Result(root: root, reachable: true, complete: true, files: [])
        }
        var complete = true
        guard let enumeration = manager.enumerator(at: root.url, includingPropertiesForKeys: Array(keys),
                                                   options: [.skipsHiddenFiles, .skipsPackageDescendants],
                                                   errorHandler: { _, _ in complete = false; return true }) else {
            return Result(root: root, reachable: false, complete: false, files: [])
        }
        let original = root.url.path
        let canonical = root.url.withUnsafeFileSystemRepresentation { path -> String in
            guard let path, let resolved = realpath(path, nil) else { return original }
            defer { free(resolved) }
            return String(cString: resolved)
        }
        let prefixes = [original, canonical].map { $0.hasSuffix("/") ? $0 : $0 + "/" }
        var files: [File] = []
        for case let url as URL in enumeration {
            try control.checkpoint()
            guard let info = try? url.resourceValues(forKeys: keys) else {
                complete = false
                enumeration.skipDescendants()
                continue
            }
            // The enumerator does not follow symlinks. Calling skipDescendants
            // on a non-directory can skip entries in its containing folder.
            if info.isSymbolicLink == true { continue }
            if info.isDirectory == true {
                if info.isPackage == true {
                    enumeration.skipDescendants()
                    continue
                }
                let name = url.lastPathComponent.lowercased()
                    .replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "-", with: " ")
                if extras.contains(name) || manager.fileExists(atPath: url.appendingPathComponent(".vidpignore").path) {
                    enumeration.skipDescendants()
                }
                continue
            }
            guard info.isRegularFile == true, supported.contains(url.pathExtension.lowercased()),
                  let bytes = info.fileSize.map(Int64.init), bytes >= minimumBytes,
                  !(bytes < maximumSampleBytes && url.deletingPathExtension().lastPathComponent
                    .localizedCaseInsensitiveContains("sample")),
                  let prefix = prefixes.first(where: { url.path.hasPrefix($0) }) else { continue }

            let resourceID: Data?
            if let number = info.fileResourceIdentifier as? NSNumber {
                resourceID = Data(number.stringValue.utf8)
            } else if let data = info.fileResourceIdentifier as? Data {
                resourceID = data
            } else {
                resourceID = nil
            }
            let fingerprint = try? Self.fingerprint(url, size: bytes)
            // Not all volumes expose Date Added; a failure must not drop the video.
            let finderDate = try? url.resourceValues(forKeys: [.addedToDirectoryDateKey]).addedToDirectoryDate
            files.append(File(path: String(url.path.dropFirst(prefix.count)), size: bytes,
                              mtime: info.contentModificationDate?.timeIntervalSince1970 ?? 0,
                              resourceID: resourceID, fingerprint: fingerprint,
                              finderAddedAt: finderDate?.timeIntervalSince1970))
        }
        return Result(root: root, reachable: true, complete: complete, files: files)
    }

    /// A bounded fresh observation for legacy values that have no fingerprint.
    /// Compare the opened descriptor and pathname before/after reading, so a
    /// replacement or modification while sampling is never accepted.
    struct PlaybackObservation: Sendable {
        let canonicalPath: String
        let identity: LibraryDiskFileIdentity
        let fingerprint: Data
        let mtime: Double?
        let resourceID: Data?

        func stillCurrent(at path: String) -> Bool {
            let resolved = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
            guard resolved.path == canonicalPath,
                  let current = try? LibraryDiskPath.fileIdentity(resolved) else { return false }
            return current == identity
        }
    }

    static func stablePlaybackObservation(at path: String) -> PlaybackObservation? {
        let url = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
        guard let identity = try? LibraryDiskPath.fileIdentity(url), identity.size > 0,
              let metadata = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileResourceIdentifierKey]),
              let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        var before = stat(), after = stat()
        guard fstat(file.fileDescriptor, &before) == 0, before.st_mode & S_IFMT == S_IFREG,
              LibraryDiskFileIdentity(before) == identity,
              let digest = try? fingerprint(file, size: identity.size),
              fstat(file.fileDescriptor, &after) == 0, LibraryDiskFileIdentity(after) == identity else { return nil }
        let resourceID: Data?
        if let number = metadata.fileResourceIdentifier as? NSNumber { resourceID = Data(number.stringValue.utf8) }
        else { resourceID = metadata.fileResourceIdentifier as? Data }
        let observation = PlaybackObservation(canonicalPath: url.path, identity: identity, fingerprint: digest,
            mtime: metadata.contentModificationDate?.timeIntervalSince1970, resourceID: resourceID)
        return observation.stillCurrent(at: path) ? observation : nil
    }

    /// Attach file evidence on the first standalone write. Subsequent
    /// checkpoints do not read the file again.
    static func playbackFingerprint(at path: String) -> Data? {
        let url = URL(fileURLWithPath: path)
        guard let metadata = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              metadata.isRegularFile == true, let size = metadata.fileSize,
              size > 0 else { return nil }
        return try? fingerprint(url, size: Int64(size))
    }

    /// A partial-file identifier for matching moves, not a content integrity check.
    private static func fingerprint(_ url: URL, size: Int64) throws -> Data {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        return try fingerprint(file, size: size)
    }

    private static func fingerprint(_ file: FileHandle, size: Int64) throws -> Data {
        let span = Int(min(size, 65_536))
        guard let head = try file.read(upToCount: span), head.count == span else {
            throw CocoaError(.fileReadUnknown)
        }
        try file.seek(toOffset: UInt64(size) - UInt64(span))
        guard let tail = try file.read(upToCount: span), tail.count == span else {
            throw CocoaError(.fileReadUnknown)
        }
        var hash = SHA256()
        hash.update(data: Data(String(size).utf8))
        hash.update(data: head)
        hash.update(data: tail)
        return Data(hash.finalize())
    }
}
