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

        // macOS zipinfo can replace Unicode bytes with '?' or produce invalid UTF-8. Only use
        // bsdtar after zipinfo checked the central directory, since it can also list partial archives.
        var output = listing.output
        if output.isEmpty || output.contains("?") || output.contains("\u{fffd}") {
            listing = try await Shell.run(
                "/usr/bin/env",
                arguments: [
                    "LC_ALL=en_US.UTF-8", "/usr/bin/bsdtar", "--options", "zip:!mac-ext",
                    "-tf", "/dev/fd/0", "--include", "*/Info.plist"
                ],
                standardInputURL: zipURL
            )
            try Task.checkCancellation()
            try checkStatus(listing)
            output = listing.output.replacingOccurrences(of: "\\\\", with: "\\")
        }

        var best: AppEntry?
        for line in output.split(separator: "\n") where line.hasSuffix("/Info.plist") {
            guard let candidate = AppEntry(line) else { continue }
            if let current = best, !candidate.isPreferred(over: current) { continue }
            best = candidate
        }
        return best?.path
    }

    static func containsAppBundle(_ zipURL: URL) async -> Bool {
        (try? await findAppEntry(in: zipURL)) != nil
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
