import Foundation

/// A directory read never owns a SwiftData model or reads mutable view state.
nonisolated struct InstallerInventory: Sendable {
    struct Installation: Sendable {
        let name: String
        let key: String?
        let date: Date
        let path: String
    }

    let items: [InstallableItem]
    let paths: Set<String>

    static func sameDirectory(_ first: URL, _ second: URL) -> Bool {
        let watched = first.resolvingSymlinksInPath()
        let destination = second.resolvingSymlinksInPath()
        if watched == destination { return true }
        guard let folder = InstallerFileSnapshot.read(at: watched) else { return false }
        return folder.identity == InstallerFileSnapshot.read(at: destination)?.identity
    }

    @concurrent
    static func read(
        folder: URL, destination: URL, installations: [Installation]
    ) async -> Self? {
        guard !Task.isCancelled, let urls = try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [], options: [.skipsHiddenFiles]
        ) else { return nil }

        let includeApps = !sameDirectory(folder, destination)
        let history = Dictionary(grouping: installations, by: \.name)
        var items = [InstallableItem]()
        var paths = Set<String>()
        for url in urls {
            guard !Task.isCancelled else { return nil }
            guard let kind = InstallableKind(url: url) else { continue }
            paths.insert(url.standardizedFileURL.path)
            guard let snapshot = InstallerFileSnapshot.read(at: url), kind.accepts(snapshot) else { continue }

            let bundle: AppBundleFingerprint?
            if kind == .appBundle {
                guard includeApps, AppBundleMetadata.executableURL(in: url) != nil,
                      let contents = try? AppBundleFingerprint.read(at: url),
                      InstallerFileSnapshot.read(at: url) == snapshot else { continue }
                bundle = contents
            } else {
                guard snapshot.size > 0 else { continue }
                bundle = nil
            }
            let date = (try? url.resourceValues(forKeys: [.addedToDirectoryDateKey]))?.addedToDirectoryDate
                ?? snapshot.identity.creationDate
            let status = installedStatus(
                for: url, snapshot: snapshot, kind: kind, bundle: bundle, installerDate: date,
                history: history[url.lastPathComponent] ?? [], destination: destination
            )
            items.append(InstallableItem(
                url: url, snapshot: snapshot, bundleFingerprint: bundle, kind: kind,
                status: status, metadataDate: date, sizeBytes: bundle?.sizeBytes ?? snapshot.size
            ))
        }
        items.sort {
            if $0.snapshot.modificationDate == $1.snapshot.modificationDate { return $0.url.path < $1.url.path }
            return $0.snapshot.modificationDate > $1.snapshot.modificationDate
        }
        return Self(items: items, paths: paths)
    }

    private static func installedStatus(
        for sourceURL: URL, snapshot: InstallerFileSnapshot, kind: InstallableKind,
        bundle: AppBundleFingerprint?, installerDate: Date, history: [Installation], destination: URL
    ) -> InstallableItem.Status {
        if !history.isEmpty {
            // Older rows have no key. Preserve them in history without marking
            // a new download with the same name as safe for cleanup.
            let key = snapshot.historyKey(for: kind, contents: bundle)
            let legacyKey = kind == .appBundle ? snapshot.historyKey(for: kind) : nil
            for record in history where record.key == key || (legacyKey != nil && record.key == legacyKey) {
                let app = URL(fileURLWithPath: record.path, isDirectory: true)
                guard AppBundleMetadata.executableURL(in: app) != nil else { continue }
                if record.key != key {
                    // A directory-only key cannot vouch for the contents. Only
                    // preserve its cleanup action for an exact copy of the app.
                    guard let bundle, !Task.isCancelled,
                          FileManager.default.contentsEqual(atPath: sourceURL.path, andPath: app.path),
                          (try? AppBundleFingerprint.read(at: sourceURL)) == bundle else { continue }
                }
                return .installed(appURL: app, installedAt: record.date)
            }
            return .ready
        }
        var names = [sourceURL.deletingPathExtension().lastPathComponent]
        if kind != .appBundle, let range = names[0].range(of: #"[-_ ]\d"#, options: .regularExpression) {
            let prefix = String(names[0][..<range.lowerBound])
            if !prefix.isEmpty { names.append(prefix) }
        }
        for name in names {
            let app = destination.appendingPathComponent(name + ".app", isDirectory: true)
            guard let added = (try? app.resourceValues(forKeys: [.addedToDirectoryDateKey]))?.addedToDirectoryDate,
                  added > max(installerDate, snapshot.modificationDate),
                  AppBundleMetadata.executableURL(in: app) != nil else { continue }
            return .installed(appURL: app, installedAt: added)
        }
        return .ready
    }
}
