import Darwin
import Foundation

nonisolated enum ZipArchiveInspector {
    /// Return the path of the outermost app, preferring the actual app to an accompanying uninstaller.
    @concurrent
    static func findAppEntry(in zipURL: URL) async throws -> String? {
        try Task.checkCancellation()
        // zipinfo treats brackets and other characters in an archive path as wildcards.
        // Pass the actual file on stdin and list only bundle metadata, even for very large apps.
        var listing = try await Shell.run(
            "/usr/bin/zipinfo",
            arguments: ["-1", "/dev/fd/0", "*/Info.plist"],
            standardInputURL: zipURL
        )
        try Task.checkCancellation()
        // No matching files, or a valid empty ZIP, are both final answers.
        if listing.status == 11 || (listing.status == 1 && listing.output.hasPrefix("Empty zipfile.")) {
            return nil
        }
        try checkStatus(listing)

        // zipinfo can replace Unicode bytes with '?' and display control characters as '^J'.
        // bsdtar also lists partial archives, so first verify the central directory with zipinfo.
        let output = listing.output
        let escaped = output.isEmpty || output.contains("?") || output.contains("^") || output.contains("\u{fffd}")
        if escaped {
            listing = try await Shell.run(
                "/usr/bin/env",
                arguments: [
                    "LC_ALL=C", "/usr/bin/bsdtar", "--options", "zip:!mac-ext",
                    "-tf", "/dev/fd/0", "--include", "*/Info.plist"
                ],
                standardInputURL: zipURL
            )
            try Task.checkCancellation()
            try checkStatus(listing)
        }

        var best: AppEntry?
        for line in listing.output.split(separator: "\n") where line.hasSuffix("/Info.plist") {
            guard let entry = escaped ? unescapePath(line) : line, let candidate = AppEntry(entry) else { continue }
            if let current = best, !candidate.isPreferred(over: current) { continue }
            best = candidate
        }
        return best?.path
    }

    /// FAT volumes derive change time from modification time. Filling a preallocated ZIP and
    /// restoring its timestamp can leave every stat field identical. Check the filesystem only
    /// on a failed inspection, off the main thread.
    @concurrent
    static func stalledFooterIfNeeded(at url: URL, matching file: InstallerFileSnapshot) async -> Data? {
        guard !Task.isCancelled, file.changeDate == file.modificationDate else { return nil }
        var volume = statfs()
        guard statfs(url.path, &volume) == 0 else { return nil }
        let name = withUnsafeBytes(of: volume.f_fstypename) {
            String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
        }
        guard name == "exfat" || name == "msdos" else { return nil }
        return await footer(at: url, matching: file)
    }

    /// Look for a newly written end record without repeatedly inspecting the whole archive.
    @concurrent
    static func footer(at url: URL, matching file: InstallerFileSnapshot) async -> Data? {
        guard !Task.isCancelled, url.isFileURL, file.isRegularFile, file.size > 0 else { return nil }
        let descriptor = open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_dev == file.identity.device, info.st_ino == file.identity.inode, info.st_size == file.size
        else { return nil }
        var bytes = Data(count: Int(min(file.size, 512)))
        let count = bytes.withUnsafeMutableBytes { buffer in
            pread(descriptor, buffer.baseAddress, buffer.count, file.size - Int64(buffer.count))
        }
        return count == bytes.count ? bytes : nil
    }

    static func containsAppBundle(_ zipURL: URL) async -> Bool {
        (try? await findAppEntry(in: zipURL)) != nil
    }

    // In a UTF-8 locale bsdtar can escape only part of a multi-byte character. The C locale
    // escapes all non-ASCII bytes. Decode after splitting lines so embedded newlines stay in names.
    private static func unescapePath(_ line: Substring) -> Substring? {
        guard line.contains("\\") else { return line }
        let controls: [Character: UInt8] = ["\\": 92, "a": 7, "b": 8, "t": 9, "n": 10, "v": 11, "f": 12, "r": 13]
        var remaining = line
        var bytes: [UInt8] = []
        while let slash = remaining.firstIndex(of: "\\") {
            bytes.append(contentsOf: remaining[..<slash].utf8)
            remaining = remaining[remaining.index(after: slash)...]
            guard let first = remaining.first else { return nil }
            if let byte = controls[first] {
                bytes.append(byte)
                remaining.removeFirst()
            } else {
                let octal = remaining.prefix(3)
                guard octal.count == 3, let byte = UInt8(octal, radix: 8), byte != 0 else { return nil }
                bytes.append(byte)
                remaining.removeFirst(3)
            }
        }
        bytes.append(contentsOf: remaining.utf8)
        guard let path = String(bytes: bytes, encoding: .utf8) else { return nil }
        return path[...]
    }

    private static func checkStatus(_ result: ShellResult) throws {
        guard result.status == 0 else {
            let message = result.error.isEmpty ? result.output : result.error
            throw InstallServiceError.archiveReadFailed(message.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    private struct AppEntry {
        let path: String
        let depth: Int
        let isUninstaller: Bool

        init?(_ entry: Substring) {
            guard !entry.hasPrefix("/") else { return nil }
            let components = entry.split(separator: "/").filter { $0 != "." }
            guard !components.contains(where: { $0 == ".." || $0 == "__MACOSX" || $0.hasPrefix("._") }),
                  let index = components.firstIndex(where: { $0.lowercased().hasSuffix(".app") }),
                  components[index].count > 4 else { return nil }

            // A plain file or symlink named *.app isn't a bundle. Ignore nested helpers in other apps.
            let metadata = components[(index + 1)...]
            guard metadata.elementsEqual(["Contents", "Info.plist"]) || metadata.elementsEqual(["Info.plist"]) else {
                return nil
            }
            path = components[...index].joined(separator: "/")
            depth = index
            isUninstaller = components[index].localizedCaseInsensitiveContains("uninstall")
        }

        func isPreferred(over other: Self) -> Bool {
            if isUninstaller != other.isUninstaller { return !isUninstaller }
            if depth != other.depth { return depth < other.depth }
            return path.localizedStandardCompare(other.path) == .orderedAscending
        }
    }
}
