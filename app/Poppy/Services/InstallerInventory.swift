import Foundation

/// A directory read never owns a SwiftData model or reads mutable view state.
nonisolated struct InstallerInventory: Sendable {
    struct Installation: Sendable {
        let id: UUID
        let name: String
        let key: String?
        let bundleIdentifier: String?
        let date: Date
        let path: String
    }

    struct Destination: Hashable, Sendable {
        let path: String
        let bundleIdentifier: String?
    }

    struct Applications: Sendable {
        var identities = [Destination: InstallerFileSnapshot.Identity]()
        var recordIDs = Set<UUID>()
    }

    private struct Application {
        let identity: InstallerFileSnapshot.Identity
        let bundleIdentifier: String?

        func matches(_ expected: String?) -> Bool {
            guard let expected else { return true }
            return bundleIdentifier?.caseInsensitiveCompare(expected) == .orderedSame
        }
    }

    /// The final path component must itself be a bundle directory, even if
    /// its parent is an alias of another install folder.
    private static func application(at url: URL) -> Application? {
        guard url.isFileURL, url.baseURL == nil, (url.host ?? "").isEmpty, url.path.hasPrefix("/"),
              url.pathExtension.lowercased() == "app",
              let bundle = InstallerFileSnapshot.read(at: url), bundle.isDirectory,
              let metadata = AppBundleMetadata.validatedApplication(in: url),
              InstallerFileSnapshot.read(at: url)?.identity == bundle.identity else { return nil }
        return Application(identity: bundle.identity, bundleIdentifier: metadata.bundleIdentifier)
    }

    static func validApplication(
        at url: URL, expectedBundleIdentifier: String? = nil
    ) -> InstallerFileSnapshot.Identity? {
        guard let app = application(at: url), app.matches(expectedBundleIdentifier) else { return nil }
        return app.identity
    }

    @concurrent
    static func openableApplication(
        at url: URL, matching expected: InstallerFileSnapshot.Identity?, expectedBundleIdentifier: String?
    ) async -> URL? {
        // Updating an app can replace its entire directory. A verified bundle
        // identifier survives that update. Untagged destinations still use the inode.
        guard !Task.isCancelled,
              let identity = validApplication(at: url, expectedBundleIdentifier: expectedBundleIdentifier),
              expectedBundleIdentifier != nil || expected == nil || identity == expected else { return nil }
        let resolved = url.resolvingSymlinksInPath()
        guard InstallerFileSnapshot.read(at: resolved)?.identity == identity else { return nil }
        return resolved
    }

    /// An older untagged record must not bypass a newer known identity,
    /// including when the installation folder was accessed through an alias.
    private struct Destinations {
        let latest: [String: Installation]
        let taggedByName: [String: [Installation]]

        init(_ history: [Installation]) {
            latest = Dictionary(history.map { ($0.path, $0) }, uniquingKeysWith: { $0.date >= $1.date ? $0 : $1 })
            let tagged = latest.values.filter { $0.bundleIdentifier != nil && $0.path.hasPrefix("/") }
            taggedByName = Dictionary(grouping: tagged) { ($0.path as NSString).lastPathComponent.lowercased() }
        }

        func identifier(at path: String, for app: Application) -> String? {
            let record = latest[path]
            if let identifier = record?.bundleIdentifier { return identifier }
            let name = (path as NSString).lastPathComponent.lowercased()
            return taggedByName[name]?.filter { candidate in
                guard candidate.date > (record?.date ?? .distantPast) else { return false }
                let url = URL(fileURLWithPath: candidate.path, isDirectory: true)
                return InstallerFileSnapshot.read(at: url)?.identity == app.identity
            }.max(by: { $0.date < $1.date })?.bundleIdentifier
        }
    }

    /// Keep all visible cleanup actions. History contributes at most one more
    /// row per actual app, regardless of installer name or install-folder alias.
    @concurrent
    static func applications(
        installations: [Installation], watched: [Destination]
    ) async -> Applications {
        let destinations = Destinations(installations)
        var result = Applications()
        var checked = Set<String>()
        var apps = [String: Application]()
        var represented = Set<InstallerFileSnapshot.Identity>()
        func identity(at destination: Destination) -> InstallerFileSnapshot.Identity? {
            let path = destination.path
            guard path.hasPrefix("/"), !path.utf8.contains(0) else { return nil }
            if checked.insert(path).inserted {
                apps[path] = application(at: URL(fileURLWithPath: path, isDirectory: true))
            }
            guard let app = apps[path],
                  app.matches(destination.bundleIdentifier ?? destinations.identifier(at: path, for: app)) else { return nil }
            result.identities[destination] = app.identity
            return app.identity
        }

        for destination in watched {
            guard !Task.isCancelled else { return result }
            if let id = identity(at: destination) { represented.insert(id) }
        }
        for record in installations.sorted(by: { $0.date > $1.date }) {
            guard !Task.isCancelled else { return result }
            let destination = Destination(path: record.path, bundleIdentifier: record.bundleIdentifier)
            if let id = identity(at: destination), represented.insert(id).inserted {
                result.recordIDs.insert(record.id)
            }
        }
        return result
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
        let destinations = Destinations(installations)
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
            let (status, identifier) = installedStatus(
                for: url, snapshot: snapshot, kind: kind, bundle: bundle, installerDate: date,
                history: history[url.lastPathComponent] ?? [], destinations: destinations, destination: destination
            )
            items.append(InstallableItem(
                url: url, snapshot: snapshot, bundleFingerprint: bundle, kind: kind,
                status: status, metadataDate: date, sizeBytes: bundle?.sizeBytes ?? snapshot.size,
                installedBundleIdentifier: identifier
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
        bundle: AppBundleFingerprint?, installerDate: Date, history: [Installation],
        destinations: Destinations, destination: URL
    ) -> (InstallableItem.Status, String?) {
        if !history.isEmpty {
            // Older rows have no key. Preserve them in history without marking
            // a new download with the same name as safe for cleanup.
            let key = snapshot.historyKey(for: kind, contents: bundle)
            let legacyKey = kind == .appBundle ? snapshot.historyKey(for: kind) : nil
            for record in history where record.key == key || (legacyKey != nil && record.key == legacyKey) {
                guard record.path.hasPrefix("/") else { continue }
                let app = URL(fileURLWithPath: record.path, isDirectory: true)
                guard let current = application(at: app) else { continue }
                let expected = record.bundleIdentifier ?? destinations.identifier(at: record.path, for: current)
                guard current.matches(expected) else { continue }
                if record.key != key {
                    // A directory-only key cannot vouch for the contents. Only
                    // preserve its cleanup action for an exact copy of the app.
                    guard let bundle, !Task.isCancelled,
                          FileManager.default.contentsEqual(atPath: sourceURL.path, andPath: app.path),
                          (try? AppBundleFingerprint.read(at: sourceURL)) == bundle else { continue }
                }
                return (.installed(appURL: app, installedAt: record.date), current.bundleIdentifier)
            }
            return (.ready, nil)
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
                  let current = application(at: app),
                  current.matches(destinations.identifier(at: app.path, for: current)) else { continue }
            return (.installed(appURL: app, installedAt: added), current.bundleIdentifier)
        }
        return (.ready, nil)
    }
}
