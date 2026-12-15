import CryptoKit
import Darwin
import Foundation

/// A comparison of the files inside a bundle. Reading metadata avoids
/// loading the app's payload or keeping a separate URL and snapshot for every file.
/// Each entry is observed independently. An external writer can still race the
/// scan or change a file between verification and replacement.
nonisolated struct AppBundleFingerprint: Equatable, Sendable {
    /// Logical bytes of regular files, counting hard links once per path.
    /// Directories, symbolic links and special files do not contribute.
    private(set) var sizeBytes: Int64 = 0
    private var count = 0
    private var sum: UInt64 = 0
    private var xor: UInt64 = 0

    var historyKey: String { "\(count):\(sizeBytes):\(sum):\(xor)" }

    static func read(at url: URL, didReadEntry: ((Int) -> Void)? = nil) throws -> Self {
        try Task.checkCancellation()
        var path = url.path
        while path.hasSuffix("/") && path != "/" { path.removeLast() }
        guard url.isFileURL, !path.utf8.contains(0), let root = strdup(path) else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        defer { free(root) }

        // Visit links themselves, never their targets. FTS_NOCHDIR also prevents
        // a background scan from changing the app's process-wide working directory.
        var roots: [UnsafeMutablePointer<CChar>?] = [root, nil]
        let failure = CocoaError(.fileReadUnknown, userInfo: [NSFilePathErrorKey: path])
        guard let tree = fts_open(&roots, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, nil) else {
            throw failure
        }
        defer { fts_close(tree) }

        var result = Self()
        var rootDevice: dev_t?
        while true {
            try Task.checkCancellation()
            errno = 0
            guard let entry = fts_read(tree)?.pointee else {
                guard errno == 0 else { throw failure }
                return result
            }
            let kind = Int32(entry.fts_info)
            if kind == FTS_DP { continue } // Directories are also returned after their contents.
            guard entry.fts_level > 0 || kind == FTS_D,
                  kind == FTS_D || kind == FTS_F || kind == FTS_SL || kind == FTS_SLNONE || kind == FTS_DEFAULT,
                  let attributes = entry.fts_statp?.pointee, let path = entry.fts_path,
                  entry.fts_pathlen >= entry.fts_namelen else {
                // Incomplete walks cannot establish that a bundle is unchanged.
                throw failure
            }
            // FTS_XDEV reports a nested mount point but skips everything under
            // it. Such a partial walk cannot verify the contents of this app.
            if entry.fts_level == 0 { rootDevice = attributes.st_dev }
            guard attributes.st_dev == rootDevice else { throw failure }

            let length = Int(entry.fts_namelen)
            let name = path.advanced(by: Int(entry.fts_pathlen) - length)
            // Swift's Hasher changes with each process. Use fixed-width fields
            // so a retained download also compares correctly after relaunch.
            let parent = entry.fts_level > 0 ? entry.fts_parent?.pointee.fts_ino ?? 0 : 0
            let fields: [UInt64] = [
                parent, UInt64(truncatingIfNeeded: attributes.st_dev), attributes.st_ino,
                UInt64(truncatingIfNeeded: attributes.st_birthtimespec.tv_sec), UInt64(attributes.st_birthtimespec.tv_nsec),
                UInt64(attributes.st_mode), UInt64(bitPattern: attributes.st_size),
                UInt64(truncatingIfNeeded: attributes.st_mtimespec.tv_sec), UInt64(attributes.st_mtimespec.tv_nsec),
                UInt64(truncatingIfNeeded: attributes.st_ctimespec.tv_sec), UInt64(attributes.st_ctimespec.tv_nsec)
            ]
            var hash = SHA256()
            fields.withUnsafeBytes { hash.update(bufferPointer: $0) }
            hash.update(bufferPointer: UnsafeRawBufferPointer(start: name, count: length))

            // Filesystem enumeration order can vary. Avoid sorting or retaining the tree.
            hash.finalize().withUnsafeBytes { digest in
                result.sum &+= digest.loadUnaligned(as: UInt64.self)
                result.xor ^= digest.loadUnaligned(fromByteOffset: 8, as: UInt64.self)
            }
            if kind == FTS_F {
                let (size, overflow) = result.sizeBytes.addingReportingOverflow(attributes.st_size)
                guard !overflow else { throw failure }
                result.sizeBytes = size
            }
            result.count += 1
            didReadEntry?(result.count)
        }
    }
}
