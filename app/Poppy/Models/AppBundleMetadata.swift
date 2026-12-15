import Foundation

/// Core Foundation reads bundle metadata directly from a physical path. Use the
/// default local file manager for the accompanying checks so they inspect the same files.
nonisolated enum AppBundleMetadata {
    /// Read the current files without loading code. Bundle(url:) can keep returning the
    /// first metadata it saw for a path, even after an incomplete download finishes.
    static func applicationInfo(in appURL: URL) -> [String: Any]? {
        let files = FileManager.default
        guard
            appURL.pathExtension.lowercased() == "app",
            let app = try? files.attributesOfItem(atPath: appURL.path),
            app[.type] as? FileAttributeType == .typeDirectory,
            let info = CFBundleCopyInfoDictionaryForURL(appURL as CFURL) as? [String: Any], !info.isEmpty,
            info["CFBundlePackageType"] == nil || info["CFBundlePackageType"] as? String == "APPL"
        else { return nil }
        return info
    }

    static func bundleIdentifier(in info: [String: Any]) -> String? {
        guard let value = info["CFBundleIdentifier"] as? String else { return nil }
        let identifier = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return identifier.isEmpty ? nil : identifier
    }

    /// An unverified path for observing an incomplete copy. Never use this to validate an app.
    static func expectedExecutableURL(in appURL: URL) -> URL? {
        guard let info = applicationInfo(in: appURL) else { return nil }
        return expectedExecutableURL(in: appURL, info: info)
    }

    private static func expectedExecutableURL(in appURL: URL, info: [String: Any]) -> URL? {
        let files = FileManager.default
        let name = info["CFBundleExecutable"] as? String ?? appURL.deletingPathExtension().lastPathComponent
        guard !name.isEmpty, !name.contains("/"), !name.utf8.contains(0) else { return nil }
        let hasContents = files.fileExists(atPath: appURL.appendingPathComponent("Contents/Info.plist").path)
        let directory = hasContents ? appURL.appendingPathComponent("Contents/MacOS", isDirectory: true) : appURL
        return directory.appendingPathComponent(name, isDirectory: false)
    }

    /// Only use links inside the bundle. A link back to a download or mounted image
    /// will break when the installer is cleaned up.
    static func resolvedFileURL(_ file: URL, in appURL: URL) -> URL? {
        let resolved = file.resolvingSymlinksInPath()
        var relationship: FileManager.URLRelationship = .other
        try? FileManager.default.getRelationship(
            &relationship, ofDirectoryAt: appURL.resolvingSymlinksInPath(), toItemAt: resolved
        )
        return relationship == .contains ? resolved : nil
    }

    static func executableURL(in appURL: URL) -> URL? {
        validatedApplication(in: appURL)?.executable
    }

    /// Derive the identifier from the same metadata that selected the executable.
    static func validatedApplication(in appURL: URL) -> (executable: URL, bundleIdentifier: String?)? {
        let files = FileManager.default
        guard
            let info = applicationInfo(in: appURL),
            let path = expectedExecutableURL(in: appURL, info: info),
            let executable = resolvedFileURL(path, in: appURL),
            let attributes = try? files.attributesOfItem(atPath: executable.path),
            attributes[.type] as? FileAttributeType == .typeRegular,
            let size = attributes[.size] as? NSNumber, size.int64Value > 0,
            files.isExecutableFile(atPath: executable.path)
        else { return nil }
        return (executable, bundleIdentifier(in: info))
    }
}
