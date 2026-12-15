import Foundation

@main
struct LinkedInstallerFolderTests {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    static func main() async {
        do {
            try await run()
        } catch {
            print(error)
            exit(1)
        }
    }

    private static func run() async throws {
        let files = FileManager.default
        let suite = "PoppyLinkedFolderTests-\(UUID().uuidString)"
        let root = files.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        let parent = root.appendingPathComponent("Real", isDirectory: true)
        let folder = parent.appendingPathComponent("Downloads", isDirectory: true)
        let link = root.appendingPathComponent("Selected % folder", isDirectory: true)
        let ancestor = root.appendingPathComponent("Selected parent", isDirectory: true)
        let destination = root.appendingPathComponent("Install", isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        try files.createDirectory(at: destination, withIntermediateDirectories: false)
        try files.createSymbolicLink(at: link, withDestinationURL: folder)
        try files.createSymbolicLink(at: ancestor, withDestinationURL: parent)
        guard let defaults = UserDefaults(suiteName: suite) else { throw Failure(description: "Missing test defaults") }
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(link.path, forKey: "watchedFolderPath")
        defaults.set(destination.path, forKey: "installFolderPath")
        defaults.set(false, forKey: AutoInstallDetectedApplications.storageKey)
        defaults.set(false, forKey: DeleteAfterInstall.storageKey)

        let newest = "Résumé [2] #100%.DMG"
        let older = "Older.dmg"
        for (index, name) in [older, newest, ".Hidden.dmg"].enumerated() {
            let file = folder.appendingPathComponent(name)
            try Data([1]).write(to: file)
            let date = Date(timeIntervalSince1970: 1_700_000_000 + Double(index * 60))
            try files.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
        }
        try files.createSymbolicLink(
            at: folder.appendingPathComponent("Shortcut.dmg"), withDestinationURL: folder.appendingPathComponent(older)
        )
        try await testDeferredMigration(folder: folder, destination: destination, newest: newest, older: older)
        try await testLegacyHiddenPaths(
            folder: folder, directLink: link, selected: ancestor.appendingPathComponent("Downloads", isDirectory: true),
            destination: destination, newest: newest, older: older
        )
        let store = InstallStore(defaults: defaults, modelContext: nil, trashInstaller: { _ in
            throw Failure(description: "Unexpected cleanup")
        })
        store.start()
        defer { _ = store.cancelForTermination() }
        await store.folderScan?.value
        let selected = link.appendingPathComponent(newest).path
        guard store.currentJob == nil, let first = store.readyItems.first,
              store.readyItems.map(\.url.path) == [selected, link.appendingPathComponent(older).path] else {
            throw Failure(description: "A linked folder listed the wrong paths or prompted for existing files")
        }
        store.promptForLatestInstallableInWatchedFolder()
        guard store.currentJob?.sourceURL.path == selected, store.currentJob?.hasCurrentSource == true else {
            throw Failure(description: "Latest installer did not use the linked folder")
        }
        store.hide(first)
        await store.folderScan?.value
        guard store.currentJob == nil, store.hiddenInstallableItems.map(\.url.path) == [selected] else {
            throw Failure(description: "The linked folder lost a hidden item or its pending approval")
        }
        store.promptForLatestInstallableInWatchedFolder()
        guard store.currentJob?.sourceURL.path == link.appendingPathComponent(older).path else {
            throw Failure(description: "Latest installer included a hidden file or a child symlink")
        }

        let indirect = ancestor.appendingPathComponent("Downloads", isDirectory: true)
        store.setWatchedFolder(indirect)
        await store.folderScan?.value
        guard store.readyItems.first?.url.path == indirect.appendingPathComponent(newest).path else {
            throw Failure(description: "A linked ancestor was replaced with the physical directory")
        }
        let fresh = "Immediate.dmg"
        try Data([2]).write(to: folder.appendingPathComponent(fresh))
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while store.currentJob == nil || store.readyItems.count != 3 {
            guard ContinuousClock.now < deadline else { throw Failure(description: "Missed a linked download") }
            try await Task.sleep(for: .milliseconds(25))
        }
        guard let job = store.currentJob, job.approvalBehavior == .manual,
              job.sourceURL.path == indirect.appendingPathComponent(fresh).path,
              store.readyItems.contains(where: { $0.url == job.sourceURL && $0.snapshot.identity == job.sourceIdentity }) else {
            throw Failure(description: "The watcher and list disagree about the selected download")
        }
    }

    private static func testLegacyHiddenPaths(
        folder: URL, directLink: URL, selected: URL, destination: URL, newest: String, older: String
    ) async throws {
        // The old Foundation enumeration returned this physical path for an
        // ancestor link. A direct link and other folders have independent keys.
        let physical = folder.appendingPathComponent(newest).standardizedFileURL.path
        let configured = selected.appendingPathComponent(newest).standardizedFileURL.path
        let original = [
            physical, directLink.appendingPathComponent(older).standardizedFileURL.path,
            folder.appendingPathComponent("Nested/" + older).standardizedFileURL.path,
            folder.appendingPathComponent("Shortcut.dmg").standardizedFileURL.path,
            destination.appendingPathComponent(older).standardizedFileURL.path
        ]

        for manualFirst in [false, true] {
            let suite = "PoppyLegacyHides-\(UUID())"
            guard let defaults = UserDefaults(suiteName: suite) else { throw Failure(description: "Missing test defaults") }
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set(selected.path, forKey: "watchedFolderPath")
            defaults.set(destination.path, forKey: "installFolderPath")
            defaults.set(original, forKey: "hiddenInstallablePaths")
            let store = InstallStore(defaults: defaults, modelContext: nil)
            defer { _ = store.cancelForTermination() }
            store.setWatchedFolder(selected)
            if manualFirst {
                store.promptForLatestInstallableInWatchedFolder()
                guard store.currentJob?.sourceURL.lastPathComponent == older else {
                    throw Failure(description: "A manual prompt rediscovered a hidden installer before the first scan")
                }
            }
            await store.folderScan?.value
            guard store.hiddenInstallableItems.map(\.url.standardizedFileURL.path) == [configured],
                  let hidden = store.hiddenInstallableItems.first,
                  store.readyItems.map(\.url.lastPathComponent) == [older] else {
                throw Failure(description: "Lost an ancestor-link hide or followed a child shortcut")
            }
            store.unhide(hidden)
            await store.folderScan?.value
            let saved = Set(defaults.stringArray(forKey: "hiddenInstallablePaths") ?? [])
            guard saved.isSuperset(of: original), !saved.contains(configured) else {
                throw Failure(description: "Unhiding a migrated item changed another folder's hide")
            }

            let reloaded = InstallStore(defaults: defaults, modelContext: nil)
            defer { _ = reloaded.cancelForTermination() }
            reloaded.setWatchedFolder(selected)
            await reloaded.folderScan?.value
            guard reloaded.hiddenInstallableItems.isEmpty, reloaded.readyItems.count == 2 else {
                throw Failure(description: "An explicit Unhide was undone after relaunch")
            }
            reloaded.setWatchedFolder(directLink)
            await reloaded.folderScan?.value
            guard reloaded.hiddenInstallableItems.map(\.url.lastPathComponent) == [older] else {
                throw Failure(description: "A direct folder link inherited unrelated hidden names")
            }
        }
    }

    private static func testDeferredMigration(
        folder: URL, destination: URL, newest: String, older: String
    ) async throws {
        let files = FileManager.default
        let parent = folder.deletingLastPathComponent()
        for unavailable in [true, false] {
            let suite = "PoppyPendingHides-\(UUID())"
            let link = parent.deletingLastPathComponent().appendingPathComponent(suite, isDirectory: false)
            let selected = link.appendingPathComponent(folder.lastPathComponent, isDirectory: true)
            let other = unavailable ? destination : folder
            if unavailable {
                try Data([4]).write(to: other.appendingPathComponent(older))
            } else {
                try files.createSymbolicLink(at: link, withDestinationURL: parent)
            }

            guard let defaults = UserDefaults(suiteName: suite) else { throw Failure(description: "Missing test defaults") }
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set(selected.path, forKey: "watchedFolderPath")
            defaults.set(destination.path, forKey: "installFolderPath")
            defaults.set([folder.appendingPathComponent(newest).standardizedFileURL.path], forKey: "hiddenInstallablePaths")
            let store = InstallStore(defaults: defaults, modelContext: nil)
            store.setWatchedFolder(selected)
            // Either the first read fails, or the folder changes before it can finish.
            if unavailable { await store.folderScan?.value }
            store.setWatchedFolder(other)
            await store.folderScan?.value
            if !unavailable {
                guard let physical = store.hiddenInstallableItems.first, physical.url.lastPathComponent == newest else {
                    throw Failure(description: "Missing hide in the physical folder")
                }
                store.unhide(physical)
                await store.folderScan?.value
            }
            guard let item = store.readyItems.first(where: { $0.url.lastPathComponent == older }) else {
                throw Failure(description: "Missing second folder fixture")
            }
            store.hide(item)
            await store.folderScan?.value
            _ = store.cancelForTermination()

            let reloaded = InstallStore(defaults: defaults, modelContext: nil)
            defer { _ = reloaded.cancelForTermination() }
            reloaded.setWatchedFolder(other)
            await reloaded.folderScan?.value
            if unavailable { try files.createSymbolicLink(at: link, withDestinationURL: parent) }
            reloaded.setWatchedFolder(selected)
            await reloaded.folderScan?.value
            guard reloaded.hiddenInstallableItems.map(\.url.lastPathComponent) == [newest],
                  reloaded.readyItems.map(\.url.lastPathComponent) == [older] else {
                throw Failure(description: "A different folder completed or changed the pending migration")
            }
            guard defaults.object(forKey: "pendingHiddenPathMigration") == nil else {
                throw Failure(description: "Retained the original hidden names after importing them")
            }
            reloaded.setWatchedFolder(other)
            await reloaded.folderScan?.value
            guard reloaded.hiddenInstallableItems.map(\.url.lastPathComponent) == [older] else {
                throw Failure(description: "Restoring an old hide changed the newer folder's settings")
            }
        }
    }
}
