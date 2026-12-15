import Combine
import Foundation
import Synchronization

@main
struct InstalledApplicationTests {
    private static let files = FileManager.default

    static func main() async throws {
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        let downloads = root.appendingPathComponent("Downloads", isDirectory: true)
        let destination = root.appendingPathComponent("Apps", isDirectory: true)
        try files.createDirectory(at: downloads, withIntermediateDirectories: false)
        let first = try makeApp("First", in: destination)
        let second = try makeApp("Second", in: destination)
        let other = try makeApp("Other", in: destination)
        let redirect = root.appendingPathComponent("Redirect", isDirectory: false)
        try files.createSymbolicLink(at: redirect, withDestinationURL: destination)
        let alternate = redirect.appendingPathComponent("First.app", isDirectory: true)
        let linked = root.appendingPathComponent("Linked.app", isDirectory: false)
        try files.createSymbolicLink(at: linked, withDestinationURL: other)
        let malformed = try makeApp("Broken", in: destination)
        try files.removeItem(at: malformed.appendingPathComponent("Contents/MacOS/Broken"))
        let missing = destination.appendingPathComponent("Missing.app", isDirectory: true)

        let downloadsA = downloads.appendingPathComponent("Shared.dmg")
        let downloadsB = downloads.appendingPathComponent("Earlier.dmg")
        try Data([1]).write(to: downloadsA)
        try Data([2]).write(to: downloadsB)
        func record(
            _ app: URL?, _ date: TimeInterval, source: URL? = nil, result: InstallRecord.Result = .success
        ) -> InstallRecord {
            InstallRecord(
                appName: app?.deletingPathExtension().lastPathComponent ?? "Cleanup",
                sourceName: source?.lastPathComponent ?? "Shared.dmg",
                sourceKey: source.flatMap { InstallerFileSnapshot.read(at: $0)?.historyKey(for: .diskImage) },
                appURL: app, date: Date(timeIntervalSince1970: date), result: result, detail: ""
            )
        }

        let firstNew = record(alternate, 7, source: downloadsB)
        let secondNew = record(second, 6)
        let records = [
            record(first, 1, source: downloadsA), record(second, 2), record(linked, 3),
            record(malformed, 4), record(missing, 5), secondNew, firstNew,
            record(other, 8, result: .failed), record(nil, 9)
        ]
        let store = InstallStore(defaults: FixtureDefaults(downloads, destination), modelContext: nil)
        store.records = records

        func refresh() async {
            store.setWatchedFolder(downloads)
            await store.folderScan?.value
            await store.applicationScan?.value
        }

        await refresh()
        precondition(!store.isWatching)
        precondition(store.installedItems.count == 2, "Keep both cleanup actions for one destination")
        precondition(store.installedRecordItems == [AppItem(installRecord: secondNew)],
                     "The same source name can install a different app")

        // A missing Downloads volume does not invalidate the installed copies.
        try files.moveItem(at: downloads, to: root.appendingPathComponent("Offline"))
        await refresh()
        precondition(store.installedItems.isEmpty)
        precondition(Set(store.installedRecordItems.map(\.id)) ==
                     Set([firstNew, secondNew].map { AppItem(installRecord: $0).id }))

        var opened = [URL]()
        func click(_ url: URL) async {
            await store.openApp(at: url) { opened.append($0) }.value
            await store.applicationScan?.value
        }

        await click(alternate)
        precondition(opened == [first.resolvingSymlinksInPath()])
        precondition(InstallerInventory.validApplication(at: URL(string: "file://invalid" + first.path)!) == nil)
        for url in [linked, URL(fileURLWithPath: linked.path, isDirectory: true), malformed, missing] {
            await click(url)
        }

        // A new link, different app, or deletion between drawing a row and
        // selecting Open must not launch the wrong app or leave stale rows.
        try files.removeItem(at: second)
        try files.createSymbolicLink(at: second, withDestinationURL: other)
        await click(second)
        precondition(store.installedRecordItems == [AppItem(installRecord: firstNew)])
        try files.moveItem(at: first, to: root.appendingPathComponent("Previous.app"))
        _ = try makeApp("First", in: destination)
        await click(alternate)
        try files.removeItem(at: first)
        await click(alternate)
        precondition(opened.count == 1 && store.installedRecordItems.isEmpty)
        precondition(store.records.map(\.id) == records.map(\.id), "Filtering rows must not edit history")

        try files.moveItem(at: root.appendingPathComponent("Offline"), to: downloads)
        _ = try makeApp("First", in: destination)
        await refresh()
        precondition(store.installedItems.count == 2)
        try files.removeItem(at: first)
        store.refreshInstalledApplications()
        let obsolete = store.applicationScan
        store.refreshInstalledApplications()
        await obsolete?.value
        await store.applicationScan?.value
        precondition(obsolete?.isCancelled == true)
        precondition(store.readyItems.count == 2 && store.installedItems.isEmpty && !store.isWatching)
        try await testBundleIdentity(in: root)
        try await testCleanupDestination(in: root)
        print("Installed application tests passed")
    }

    private static func testCleanupDestination(in root: URL) async throws {
        let downloads = root.appendingPathComponent("Cleanup downloads", isDirectory: true)
        let destination = root.appendingPathComponent("Cleanup apps", isDirectory: true)
        let identifier = "com.example.Keep"
        let app = try makeApp("Keep", in: destination, identifier: identifier)
        let bundle = try makeApp("Keep", in: downloads, identifier: identifier)
        let image = downloads.appendingPathComponent("Keep.dmg")
        try Data([1]).write(to: image)
        let moves = Mutex<[URL]>([])
        let store = InstallStore(defaults: FixtureDefaults(downloads, destination), modelContext: nil) { url in
            moves.withLock { $0.append(url) }
        }
        for source in [image, bundle] {
            let kind = InstallableKind(url: source)!
            let contents = source == bundle ? try AppBundleFingerprint.read(at: source) : nil
            let key = InstallerFileSnapshot.read(at: source)!.historyKey(for: kind, contents: contents)
            store.records.append(InstallRecord(
                appName: "Keep", sourceName: source.lastPathComponent, sourceKey: key, bundleIdentifier: identifier,
                appURL: app, date: Date(), result: .success, detail: ""
            ))
        }
        func refresh() async {
            store.setWatchedFolder(downloads)
            await store.folderScan?.value
            await store.applicationScan?.value
        }
        await refresh()
        let stale = store.installedItems
        precondition(stale.count == 2)
        try files.moveItem(at: app, to: root.appendingPathComponent("Moved.app"))
        for item in stale { await store.cleanup(item)?.value }
        await store.folderScan?.value
        precondition(moves.withLock { $0.isEmpty } && store.readyItems.count == 2,
                     "Cleanup used a missing installed copy")

        _ = try makeApp("Keep", in: destination, identifier: identifier)
        await refresh()
        let current = store.installedItems
        precondition(current.count == 2)
        // Replacing only Info.plist leaves the root identity unchanged.
        let checks = current.compactMap { store.cleanup($0) }
        _ = try makeApp("Keep", in: destination, identifier: "com.example.Other")
        for check in checks { await check.value }
        await store.folderScan?.value
        precondition(moves.withLock { $0.isEmpty } && store.readyItems.count == 2,
                     "Cleanup trusted a different app at the same path")

        _ = try makeApp("Keep", in: destination, identifier: identifier)
        await refresh()
        let broken = store.installedItems
        precondition(broken.count == 2)
        // Keep the directory and its Info.plist but remove the executable
        // after clicking cleanup, before the coordinated verification runs.
        let pending = broken.compactMap { store.cleanup($0) }
        precondition(pending.count == 2)
        try files.removeItem(at: app.appendingPathComponent("Contents/MacOS/Keep"))
        for check in pending { await check.value }
        await store.folderScan?.value
        precondition(moves.withLock { $0.isEmpty } && store.readyItems.count == 2,
                     "Cleanup accepted an installed copy with no executable")

        _ = try makeApp("Keep", in: destination, identifier: identifier)
        await refresh()
        let selected = store.installedItems
        precondition(selected.count == 2)
        try files.moveItem(at: app, to: root.appendingPathComponent("Previous Keep.app"))
        _ = try makeApp("Keep", in: destination, identifier: identifier)
        // A foreground refresh updates the Open cache while the old menu is open.
        store.refreshInstalledApplications()
        await store.applicationScan?.value
        for item in selected { await store.cleanup(item)?.value }
        await store.folderScan?.value
        precondition(moves.withLock { $0.isEmpty },
                     "A stale cleanup used the replacement directory in the Open cache")

        let fresh = store.installedItems
        precondition(fresh.count == 2)
        for item in selected {
            let row = AppItem(installableItem: item)
            precondition(row.matchingInstaller(visible: fresh, hidden: []) == nil,
                         "A stale menu picked up a different installed directory")
        }
        for item in fresh { await store.cleanup(item)?.value }
        let deleted = moves.withLock { $0.map { $0.resolvingSymlinksInPath().path } }
        let expected = [image, bundle].map { $0.resolvingSymlinksInPath().path }
        precondition(deleted.count == 2 && Set(deleted) == Set(expected),
                     "Fresh cleanup did not reach the two selected installers")
    }

    private static func testBundleIdentity(in root: URL) async throws {
        let downloads = root.appendingPathComponent("Tagged downloads", isDirectory: true)
        let destination = root.appendingPathComponent("Tagged apps", isDirectory: true)
        let identifier = "com.example.Tagged"
        _ = try makeApp("Tagged", in: downloads, identifier: identifier)
        let store = InstallStore(
            defaults: FixtureDefaults(downloads, destination), modelContext: nil,
            installer: InstallService(runningAppURLs: { [] })
        )
        func refresh() async {
            store.setWatchedFolder(downloads)
            await store.folderScan?.value
            await store.applicationScan?.value
        }
        await refresh()
        guard let installer = store.readyItems.first else { preconditionFailure("Missing tagged test bundle") }
        var immediate: InstallableItem?
        let observation = store.$installableItems.sink { rows in
            if immediate == nil, let first = rows.first, case .installed = first.status { immediate = first }
        }
        defer { observation.cancel() }
        store.installNow(installer)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while store.records.isEmpty && .now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        await store.folderScan?.value
        await store.applicationScan?.value
        guard let record = store.records.first, record.result == .success, let app = record.appURL,
              let cleanup = store.installedItems.first else { preconditionFailure("Missing installed fixture") }
        precondition(record.bundleIdentifier == identifier && record.sourceKey != nil)
        let identity = InstallerFileSnapshot.read(at: app)!.identity
        precondition(immediate?.installedIdentity == identity && cleanup.installedIdentity == identity)
        precondition(store.currentJob?.installedBundleIdentifier == identifier)
        precondition(AppItem(installableItem: cleanup).installedBundleIdentifier == identifier)
        precondition(AppItem(installRecord: record).installedBundleIdentifier == identifier)

        // A legacy success must not provide a way around the known identity.
        let alias = root.appendingPathComponent("Tagged alias", isDirectory: false)
        try files.createSymbolicLink(at: alias, withDestinationURL: destination)
        let legacy = InstallRecord(
            appName: record.appName, sourceName: record.sourceName, sourceKey: record.sourceKey,
            appURL: alias.appendingPathComponent("Tagged.app", isDirectory: true),
            date: .distantPast, result: .success, detail: ""
        )
        store.records.append(legacy)
        var launched = [URL]()
        // Rewrite only the metadata. The app's directory identity has not changed.
        _ = try makeApp("Tagged", in: destination, identifier: "com.example.Unrelated")
        precondition(InstallerInventory.validApplication(at: app, expectedBundleIdentifier: identifier) == nil)
        await store.openInstalledApp { launched.append($0) }?.value
        await store.applicationScan?.value
        precondition(launched.isEmpty && store.currentJob == nil)
        precondition(store.readyItems.first?.installedIdentity == nil)
        precondition(store.readyItems.count == 1 && store.installedRecordItems.isEmpty)
        await refresh()
        precondition(store.readyItems.count == 1 && store.installedRecordItems.isEmpty)

        // A normal updater can replace the entire directory between drawing a
        // row and clicking Open. Bundle identifiers compare case-insensitively.
        _ = try makeApp("Tagged", in: destination, identifier: identifier)
        await refresh()
        precondition(store.installedItems.count == 1)
        try files.moveItem(at: app, to: root.appendingPathComponent("Old tagged.app"))
        _ = try makeApp("Tagged", in: destination, identifier: identifier.lowercased())
        await store.openApp(at: app, expectedBundleIdentifier: cleanup.installedBundleIdentifier) {
            launched.append($0)
        }.value
        precondition(launched == [app.resolvingSymlinksInPath()])
        try files.moveItem(at: downloads, to: root.appendingPathComponent("Archived downloads"))
        await refresh()
        precondition(store.installedRecordItems == [AppItem(installRecord: record)])

        let padded = " \(identifier) "
        _ = try makeApp("Tagged", in: destination, identifier: padded)
        precondition(AppBundleMetadata.validatedApplication(in: app)?.bundleIdentifier == padded)
        precondition(InstallerInventory.validApplication(at: app, expectedBundleIdentifier: identifier) == nil)
        _ = try makeApp("Tagged", in: destination, identifier: "  ")
        precondition(AppBundleMetadata.validatedApplication(in: app)?.bundleIdentifier == nil)
        await store.openApp(at: app, expectedBundleIdentifier: record.bundleIdentifier) { launched.append($0) }.value
        await store.applicationScan?.value
        precondition(launched.count == 1 && store.installedRecordItems.isEmpty)
        precondition(store.records.count == 2 && legacy.bundleIdentifier == nil)
    }

    private static func makeApp(_ name: String, in folder: URL, identifier: String? = nil) throws -> URL {
        let app = folder.appendingPathComponent(name + ".app", isDirectory: true)
        let contents = app.appendingPathComponent("Contents", isDirectory: true)
        let executable = contents.appendingPathComponent("MacOS/" + name)
        try files.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        var info = ["CFBundlePackageType": "APPL", "CFBundleExecutable": name]
        info["CFBundleIdentifier"] = identifier
        try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        try Data("inert".utf8).write(to: executable)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        return app
    }
}

private nonisolated final class FixtureDefaults: UserDefaults, @unchecked Sendable {
    let paths: [String: String]

    init(_ watched: URL, _ destination: URL) {
        paths = ["watchedFolderPath": watched.path, "installFolderPath": destination.path]
        super.init(suiteName: UUID().uuidString)!
    }

    override func object(forKey key: String) -> Any? {
        if let path = paths[key] { return path }
        return false
    }
    override func bool(forKey key: String) -> Bool { false }
    override func string(forKey key: String) -> String? { paths[key] }
    override func stringArray(forKey key: String) -> [String]? { nil }
    override func set(_ value: Any?, forKey key: String) { preconditionFailure("Unexpected preference write") }
}
