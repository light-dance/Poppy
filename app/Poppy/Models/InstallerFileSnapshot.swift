import Darwin
import Foundation

/// Reads fresh metadata without following a symlink at the final path component.
/// Ancestor symlinks are resolved normally.
nonisolated struct InstallerFileSnapshot: Hashable, Sendable {
    struct Identity: Hashable, Sendable {
        let device: dev_t
        let inode: ino_t
        let creationDate: Date
    }

    let identity: Identity
    let size: Int64
    let modificationDate: Date
    let changeDate: Date
    private let type: mode_t

    var isDirectory: Bool { type == S_IFDIR }
    var isRegularFile: Bool { type == S_IFREG }
    var isSymbolicLink: Bool { type == S_IFLNK }

    /// Foundation rejects a final directory symlink and can replace an ancestor symlink
    /// with its target path. List the resolved directory but keep each child's configured URL.
    static func contentsOfDirectory(
        at folder: URL, includingPropertiesForKeys keys: [URLResourceKey]? = nil
    ) throws -> [URL] {
        let resolved = folder.resolvingSymlinksInPath()
        let linked = resolved.path != folder.path
        let original = linked ? try readIfPresent(at: resolved) : nil
        let children = try FileManager.default.contentsOfDirectory(
            at: resolved, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]
        )
        guard linked else { return children }

        // A retargeted link must not project the old directory's names onto a new folder.
        guard let original, original.isDirectory, folder.resolvingSymlinksInPath().path == resolved.path,
              try readIfPresent(at: resolved)?.identity == original.identity else {
            throw CocoaError(.fileReadUnknown)
        }
        return children.map { folder.appendingPathComponent($0.lastPathComponent, isDirectory: $0.hasDirectoryPath) }
    }

    // Persist the file's identity and version, never a process-randomized hash.
    // Favor showing a tagged download as Ready over offering to
    // clean up a file rewritten in place with its original mtime restored.
    func historyKey(for kind: InstallableKind, contents: AppBundleFingerprint? = nil) -> String {
        let birth = identity.creationDate.timeIntervalSinceReferenceDate.bitPattern
        let modified = modificationDate.timeIntervalSinceReferenceDate.bitPattern
        let changed = changeDate.timeIntervalSinceReferenceDate.bitPattern
        let key = "\(identity.device):\(identity.inode):\(birth):\(modified):\(changed):\(size)"
        if kind == .appBundle, let contents { return "bundle-v1:" + key + ":" + contents.historyKey }
        return key
    }

    static func read(at url: URL) -> Self? {
        try? readIfPresent(at: url)
    }

    /// A missing entry can be removed from a watcher baseline. Access and I/O failures
    /// must preserve it for retry, or an old installer can look like a new download.
    static func readIfPresent(at url: URL) throws -> Self? {
        guard url.isFileURL else { throw POSIXError(.EINVAL) }
        // A trailing slash makes the system follow directory symlinks.
        var path = url.path
        while path.hasSuffix("/") && path != "/" { path.removeLast() }
        return try readIfPresent(path, relativeTo: AT_FDCWD)
    }

    static func readIfPresent(_ path: String, relativeTo directory: Int32) throws -> Self? {
        guard !path.utf8.contains(0) else { throw POSIXError(.EINVAL) }
        var info = stat()
        let failure = path.withCString { fstatat(directory, $0, &info, AT_SYMLINK_NOFOLLOW) == 0 ? 0 : errno }
        if failure == ENOENT { return nil }
        guard failure == 0 else { throw POSIXError(POSIXErrorCode(rawValue: failure) ?? .EIO) }
        return Self(
            identity: Identity(
                device: info.st_dev,
                inode: info.st_ino,
                creationDate: date(info.st_birthtimespec)
            ),
            size: info.st_size,
            modificationDate: date(info.st_mtimespec),
            changeDate: date(info.st_ctimespec),
            type: info.st_mode & S_IFMT
        )
    }

    private static func date(_ timestamp: timespec) -> Date {
        Date(timeIntervalSince1970: Double(timestamp.tv_sec) + Double(timestamp.tv_nsec) / 1_000_000_000)
    }
}
