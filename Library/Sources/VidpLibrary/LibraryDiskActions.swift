// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import Darwin
import Foundation

/// Explicit user-directed filesystem actions, independent of Hide/Ignore.
/// Trash retains history; only a successful permanent unlink purges its
/// exact media and playback rows.
public enum LibraryDiskRemovalAction: Sendable {
    case trash, permanent
}

public enum LibraryDiskActionError: LocalizedError {
    case unavailable, changed, unsafePath, unavailableDestination, collision, noResult, playing
    case recoveryRequired(String)

    public var errorDescription: String? {
        switch self {
        case .unavailable: "One or more selected files are unavailable. Reconnect the folder or rescan before trying again."
        case .changed: "The selected files changed since they were displayed or confirmed. Rescan and select them again."
        case .unsafePath: "Vidp could not verify this exact video file safely. No file was removed."
        case .unavailableDestination: "The original folder is unavailable or has changed. Restore the file in Finder instead."
        case .collision: "A file already exists at the original location. Vidp will not replace it."
        case .noResult: "The filesystem did not confirm the requested action. Check the file in Finder."
        case .playing: "Close playback before moving or deleting Library files."
        case .recoveryRequired(let path): "The file changed during the operation and could not safely be put back. It was not permanently deleted. Its temporary location is: \(path)"
        }
    }
}

/// Immutable snapshot of exactly what was approved. Only the store can create
/// it; user-facing code gets the actual unique file count and exact filename.
public struct LibraryDiskRemovalPlan: Sendable {
    let target: LibraryFolderStore.ItemActionTarget
    let manifest: [LibraryDiskIndexEntry]
    let files: [LibraryDiskPreparedFile]
    public var fileCount: Int { files.count }
    public var filename: String? { files.count == 1 ? files.first?.url.lastPathComponent : nil }
    public var requiresTrashConfirmation: Bool {
        if case .show = target { return true }
        return false
    }
}

public struct LibraryTrashReceipt: Sendable {
    public let id = UUID()
    let file: LibraryDiskPreparedFile
    let trashedURL: URL
    public var filename: String { file.url.lastPathComponent }
}

public struct LibraryDiskRemovalResult: Sendable {
    public let requestedCount: Int
    public let succeededCount: Int
    public let trashReceipts: [LibraryTrashReceipt]
    public let failures: [String]
    /// Files were deleted successfully, but their exact database purge still
    /// needs retry. These are separate from a failed filesystem operation.
    public let cleanupFailures: [String]
    public let permanentlyDeletedPaths: [String]
    public let needsRescan: Bool
}

public struct LibraryTrashRestoreResult: Sendable {
    public let restoredCount: Int
    public let remaining: [LibraryTrashReceipt]
    public let failures: [String]
    public let needsRescan: Bool
}

struct LibraryDiskIndexEntry: Sendable, Equatable {
    let id: Int64
    let folderID: Int64
    let relativePath: String
    let folderPath: String
    let bookmark: Data
    let scoped: Bool
    let volume: String?
    let state: String
    let size: Int64?
    let mtime: Double?
    let fingerprint: Data?
    let resourceID: Data?
}

struct LibraryDiskNodeIdentity: Sendable, Equatable, Codable {
    let device: Int32
    let inode: UInt64
    let birthSeconds: Int
    let birthNanoseconds: Int

    init(_ value: stat) {
        device = value.st_dev
        inode = value.st_ino
        birthSeconds = value.st_birthtimespec.tv_sec
        birthNanoseconds = value.st_birthtimespec.tv_nsec
    }
}

struct LibraryDiskFileIdentity: Sendable, Equatable, Codable {
    let node: LibraryDiskNodeIdentity
    let size: Int64
    let modifiedSeconds: Int
    let modifiedNanoseconds: Int

    init(_ value: stat) {
        node = LibraryDiskNodeIdentity(value)
        size = value.st_size
        modifiedSeconds = value.st_mtimespec.tv_sec
        modifiedNanoseconds = value.st_mtimespec.tv_nsec
    }
}

struct LibraryDiskPreparedFile: Sendable, Equatable {
    let rows: [LibraryDiskIndexEntry]
    let url: URL
    let identity: LibraryDiskFileIdentity
    let parentIdentity: LibraryDiskNodeIdentity
}

/// The native implementation uses Finder-compatible Trash and a regular-file
/// unlink (never recursive deletion). Tests inject an isolated fake Trash.
struct LibraryDiskOperations: Sendable {
    let trash: @Sendable (URL) throws -> URL?
    let delete: @Sendable (URL) throws -> Void
    let restore: @Sendable (URL, URL) throws -> Void

    static let native = Self(trash: { url in
        var result: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &result)
        return result as URL?
    }, delete: { url in
        // Unlike FileManager.removeItem, unlink cannot remove a directory tree
        // even if an external process replaces the selected file with one.
        guard url.withUnsafeFileSystemRepresentation({ $0.map { Darwin.unlink($0) } ?? -1 }) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }, restore: { source, destination in
        // Trash moves stay on the original volume. Never replace a destination,
        // even if a file appears between our collision check and the rename.
        let result = source.withUnsafeFileSystemRepresentation { from in
            destination.withUnsafeFileSystemRepresentation { to in
                guard let from, let to else { return Int32(-1) }
                return Darwin.renamex_np(from, to, UInt32(RENAME_EXCL))
            }
        }
        guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    })
}

/// Verify non-following file identity and the actual registered directory
/// chain. Foundation's ordinary file URL normalization alone would follow
/// symlinks, which is not safe for a destructive action.
enum LibraryDiskPath {
    static let supportedExtensions: Set<String> = ["mp4", "m4v", "mov", "mkv", "webm", "avi"]

    static func metadata(_ url: URL) throws -> stat {
        var result = stat()
        guard url.withUnsafeFileSystemRepresentation({ path in
            guard let path else { return Int32(-1) }
            return Darwin.lstat(path, &result)
        }) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return result
    }

    static func isAbsent(_ url: URL) throws -> Bool {
        do { _ = try metadata(url); return false }
        catch let error as POSIXError where error.code == .ENOENT { return true }
    }

    static func directoryIdentity(_ url: URL) throws -> LibraryDiskNodeIdentity {
        let value = try metadata(url)
        guard value.st_mode & S_IFMT == S_IFDIR else { throw LibraryDiskActionError.unsafePath }
        return .init(value)
    }

    static func fileIdentity(_ url: URL) throws -> LibraryDiskFileIdentity {
        let value = try metadata(url)
        guard value.st_mode & S_IFMT == S_IFREG else { throw LibraryDiskActionError.unsafePath }
        let resource = try URL(fileURLWithPath: url.path).resourceValues(forKeys: [.isAliasFileKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard resource.isAliasFile != true, resource.isRegularFile == true, resource.isSymbolicLink != true else {
            throw LibraryDiskActionError.unsafePath
        }
        return .init(value)
    }

    static func parentAndFile(base: URL, relative: String) throws -> (URL, LibraryDiskNodeIdentity) {
        let parts = relative.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !parts.isEmpty, parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
              let filename = parts.last, supportedExtensions.contains((filename as NSString).pathExtension.lowercased()) else {
            throw LibraryDiskActionError.unsafePath
        }
        var parent = base
        _ = try directoryIdentity(parent)
        for part in parts.dropLast() {
            parent.appendPathComponent(part, isDirectory: true)
            _ = try directoryIdentity(parent) // lstat rejects every intermediate symlink.
            guard (try parent.resourceValues(forKeys: [.isPackageKey])).isPackage != true else { throw LibraryDiskActionError.unsafePath }
        }
        return (parent.appendingPathComponent(filename, isDirectory: false), try directoryIdentity(parent))
    }

    /// The automatic file unlink succeeded. Only consider its immediate,
    /// truly empty original child directory. Never remove a registered root,
    /// an ancestor of another registered root, a mount, or any other content.
    static func removeEmptyAutoDeleteParent(base: URL, relative: String,
                                            expectedParent: LibraryDiskNodeIdentity,
                                            registeredRoots: [String]) throws {
        let (file, identity) = try parentAndFile(base: base, relative: relative)
        let parent = file.deletingLastPathComponent()
        let path = parent.path
        guard path != base.path, identity == expectedParent,
              identity.device == (try directoryIdentity(base)).device,
              !registeredRoots.contains(where: { root in
                  let registered = (root as NSString).standardizingPath
                  return registered == path || registered.hasPrefix(path + "/")
              }), try isAbsent(file),
              try FileManager.default.contentsOfDirectory(atPath: path).isEmpty else { return }
        let grandparent = parent.deletingLastPathComponent()
        let expectedGrandparent = try directoryIdentity(grandparent)
        try coordinatedRemoval(parent, action: .permanent) { coordinated in
            let (current, currentParent) = try parentAndFile(base: base, relative: relative)
            guard coordinated.standardizedFileURL.path == path, current == file,
                  currentParent == expectedParent, try isAbsent(file),
                  try FileManager.default.contentsOfDirectory(atPath: path).isEmpty else { return }
            // Pin the containing directory and stage the exact name using an
            // exclusive rename, just as for file deletion. An unexpected
            // replacement is restored, never recursively removed.
            let fd = grandparent.withUnsafeFileSystemRepresentation { ptr -> Int32 in
                guard let ptr else { return -1 }
                return Darwin.open(ptr, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            }
            guard fd >= 0 else { return }
            defer { Darwin.close(fd) }
            var actualGrandparent = stat()
            guard fstat(fd, &actualGrandparent) == 0,
                  LibraryDiskNodeIdentity(actualGrandparent) == expectedGrandparent else { return }
            let name = parent.lastPathComponent
            func entryIdentity(_ name: String) -> LibraryDiskNodeIdentity? {
                var info = stat()
                guard name.withCString({ fstatat(fd, $0, &info, AT_SYMLINK_NOFOLLOW) }) == 0,
                      info.st_mode & S_IFMT == S_IFDIR else { return nil }
                return .init(info)
            }
            guard entryIdentity(name) == expectedParent,
                  try directoryIdentity(grandparent) == expectedGrandparent else { return }
            let staged = ".vidp-empty-\(UUID().uuidString)"
            func exclusiveRename(_ from: String, _ to: String) -> Bool {
                from.withCString { source in to.withCString { destination in
                    renameatx_np(fd, source, fd, destination, UInt32(RENAME_EXCL)) == 0
                } }
            }
            guard exclusiveRename(name, staged) else { return }
            func restore() throws {
                guard exclusiveRename(staged, name) else {
                    throw LibraryDiskActionError.recoveryRequired(grandparent.appendingPathComponent(staged).path)
                }
            }
            guard entryIdentity(staged) == expectedParent,
                  (try? directoryIdentity(grandparent)) == expectedGrandparent else { try restore(); return }
            // AT_REMOVEDIR atomically rejects nonempty directories, including
            // hidden files and any content added since the earlier check.
            let removed = staged.withCString { unlinkat(fd, $0, AT_REMOVEDIR) }
            if removed != 0 {
                let code = errno
                try restore()
                if code != ENOTEMPTY && code != EEXIST {
                    throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
                }
            }
        }
    }

    static func matchesIndex(_ file: URL, row: LibraryDiskIndexEntry) throws -> LibraryDiskFileIdentity {
        let identity = try fileIdentity(file)
        let values = try URL(fileURLWithPath: file.path).resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .fileResourceIdentifierKey])
        guard row.resourceID != nil || row.fingerprint != nil,
              identity.size == row.size, values.fileSize.map(Int64.init) == row.size,
              values.contentModificationDate?.timeIntervalSince1970 == row.mtime else { throw LibraryDiskActionError.changed }
        if let resource = row.resourceID {
            let observed: Data?
            if let number = values.fileResourceIdentifier as? NSNumber { observed = Data(number.stringValue.utf8) }
            else { observed = values.fileResourceIdentifier as? Data }
            guard observed == resource else { throw LibraryDiskActionError.changed }
        }
        if let fingerprint = row.fingerprint {
            guard LibraryScanWalk.playbackFingerprint(at: file.path) == fingerprint else { throw LibraryDiskActionError.changed }
        }
        guard try fileIdentity(file) == identity else { throw LibraryDiskActionError.changed }
        return identity
    }

    /// Cooperate with other coordinated writers, then revalidate within the
    /// accessor. There is no fallback from a failed Trash to permanent delete.
    static func coordinatedRemoval<T>(_ url: URL, action: LibraryDiskRemovalAction,
                                       perform: (URL) throws -> T) throws -> T {
        var result: Result<T, Error>?
        var error: NSError?
        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(writingItemAt: url, options: action == .trash ? .forMoving : .forDeleting, error: &error) { item in
            result = Result { try perform(item) }
        }
        if let result { return try result.get() }
        if let error { throw error }
        throw LibraryDiskActionError.noResult
    }

    static func coordinatedRestore(_ source: URL, _ destination: URL,
                                   perform: (URL, URL) throws -> Void) throws {
        var result: Result<Void, Error>?
        var error: NSError?
        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(writingItemAt: source, options: .forMoving, writingItemAt: destination, options: [], error: &error) { from, to in
            result = Result { try perform(from, to) }
        }
        if let result { return try result.get() }
        if let error { throw error }
        throw LibraryDiskActionError.noResult
    }
}
