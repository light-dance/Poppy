import Foundation
import Combine
import SwiftData
import Synchronization

@main
struct InstallStoreTests {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    private static let files = FileManager.default

    static func main() async {
        do {
            if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--read-bundle-key" {
                let app = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
                print(try AppBundleFingerprint.read(at: app).historyKey)
                return
            }
            try await run()
        } catch {
            print(error)
            exit(1)
        }
    }

    private static func run() async throws {
        let suite = "PoppyTests-\(UUID().uuidString)"
        let root = files.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        guard let defaults = UserDefaults(suiteName: suite) else {
            throw Failure(description: "Could not create isolated preferences")
        }
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(root.appendingPathComponent("Install").path, forKey: "installFolderPath")
        defaults.set(false, forKey: DeleteAfterInstall.storageKey)

        try await testHidesAcrossFolders(in: root, defaults: defaults)
        try await testSwitchDuringInstall(in: root, defaults: defaults)
        try testRefreshDisconnectedFolder(in: root, defaults: defaults)
        try testSampleNotifications(in: root, defaults: defaults)
        try await testReplacedInstallers(in: root, defaults: defaults)
        try await testCleanup(in: root, defaults: defaults)
        try await testPendingCleanup(in: root, defaults: defaults)
        try await testKeptInstaller(in: root, defaults: defaults)
        try await testDelayedDetection(in: root, defaults: defaults)
        try await testDetectionBurst(in: root, defaults: defaults)
        try await testFolderInventory(in: root, defaults: defaults)
        try await testBundleCleanup(in: root, defaults: defaults)
        try await testBusyBundleCleanup(in: root, defaults: defaults)
        try await testReplacementDuringCleanup(in: root, defaults: defaults)
        try await testZipRefresh(in: root, defaults: defaults)
    }

    private static func testZipRefresh(in root: URL, defaults: UserDefaults) async throws {
        let folder = root.appendingPathComponent("Archives", isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        let sample = try makeApp(in: root.appendingPathComponent("Zip input", isDirectory: true))
        let archive = folder.appendingPathComponent("Keep.zip")
        let result = try await Shell.run("/usr/bin/ditto", arguments: ["-ck", "--keepParent", sample.path, archive.path])
        try expect(result.status == 0, "Could not create test ZIP")
        let valid = try Data(contentsOf: archive)
        var documents = valid
        // Rename the package in both ZIP headers without changing the length of the archive.
        while let range = documents.range(of: Data("Sample.app/".utf8)) {
            documents.replaceSubrange(range, with: "Sample.txt/".utf8)
        }
        try expect(documents != valid && documents.count == valid.count, "Expected matching archive sizes")
        let fixedDate = Date(timeIntervalSince1970: 1_700_000_000)
        let store = InstallStore(defaults: defaults, modelContext: nil)
        try documents.write(to: archive)
        try files.setAttributes([.modificationDate: fixedDate], ofItemAtPath: archive.path)
        store.setWatchedFolder(folder)
        try await eventually("Missing initial negative ZIP inspection") {
            store.diagnosticLogEntries.contains { $0.message.contains("List zip ignored") }
        }
        try expect(store.readyItems.isEmpty, "A ZIP of documents was displayed")

        try valid.write(to: archive)
        try files.setAttributes([.modificationDate: fixedDate], ofItemAtPath: archive.path)
        store.setWatchedFolder(folder)
        try await eventually("Same-size ZIP repaired in place stayed hidden") { store.readyItems.count == 1 }
        guard let inspected = store.readyItems.first else { throw Failure(description: "Missing repaired ZIP") }
        try documents.write(to: archive, options: .atomic)
        try files.setAttributes([.modificationDate: fixedDate], ofItemAtPath: archive.path)
        store.handleDetectedInstallable(inspected.url, inspected: inspected.snapshot)
        try expect(store.currentJob == nil, "An old ZIP inspection approved a same-name replacement")
        store.setWatchedFolder(folder)
        try await eventually("Atomic ZIP replacement reused stale cache") {
            store.diagnosticLogEntries.filter { $0.message.contains("List zip ignored") }.count == 2
        }
        try expect(store.readyItems.isEmpty, "A replacement ZIP inherited the old app status")

        let broken = folder.appendingPathComponent("Broken.zip")
        try Data([0]).write(to: broken)
        store.setWatchedFolder(folder)
        try await eventually("Missing retry for unreadable archive") {
            store.diagnosticLogEntries.contains { $0.message.contains("inspection failed for Broken.zip") }
        }
        for _ in 0..<10 { store.setWatchedFolder(folder) }
        let empty = root.appendingPathComponent("Empty", isDirectory: true)
        try files.createDirectory(at: empty, withIntermediateDirectories: false)
        store.setWatchedFolder(empty)
        try await Task.sleep(for: .milliseconds(1_200))
        try expect(store.diagnosticLogEntries.filter { $0.message.contains("Broken.zip") }.count == 1,
                   "Old ZIP inspection kept retrying after changing folders")
        try expect(store.installableItems.isEmpty, "A stale result appeared in the new folder")
    }

    private static func eventually(_ message: String, until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition() {
            guard .now < deadline else { throw Failure(description: message) }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private static func makeApp(in folder: URL) throws -> URL {
        let source = folder.appendingPathComponent("Sample.app", isDirectory: true)
        let contents = source.appendingPathComponent("Contents", isDirectory: true)
        let executable = contents.appendingPathComponent("MacOS/Sample")
        try files.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        let info = ["CFBundlePackageType": "APPL", "CFBundleExecutable": "Sample"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        try Data("inert".utf8).write(to: executable)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        return source
    }

    private static func testKeptInstaller(in root: URL, defaults: UserDefaults) async throws {
        let folder = root.appendingPathComponent("Source", isDirectory: true)
        let source = try makeApp(in: folder)
        let destination = root.appendingPathComponent("Destination", isDirectory: true)
        let configuration = ModelConfiguration(url: root.appendingPathComponent("History.store"))
        let database = try ModelContainer(for: InstallRecord.self, configurations: configuration)
        let store = InstallStore(defaults: defaults, modelContext: ModelContext(database))
        store.setInstallFolder(destination)
        store.setWatchedFolder(folder)
        await store.folderScan?.value
        guard let item = store.readyItems.first else { throw Failure(description: "Missing app fixture") }
        try expect(!DeleteAfterInstall.isEnabled(in: defaults), "Test must leave the source untouched")
        var selections = [InstallableItem]()
        store.performReadyMenuAction(for: item) { selections.append($0) }
        try expect(selections == [item], "The menu ignored the current Ready item")
        var finishedBeforeRefresh = false
        let progress = store.$records.dropFirst().sink { _ in
            finishedBeforeRefresh = store.installingItems.isEmpty && store.installedItems.count == 1
        }
        defer { progress.cancel() }
        store.installNow(item)
        store.performReadyMenuAction(for: item) { selections.append($0) }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while store.records.isEmpty && .now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        guard case .installed(let url, .kept) = store.currentJob?.state else {
            throw Failure(description: "The success notification did not report the retained installer")
        }
        try expect(finishedBeforeRefresh, "A completed install kept spinning until the next folder scan")
        store.performReadyMenuAction(for: item) { selections.append($0) }
        try expect(selections == [item], "A menu action targeted an installing or installed app")
        try expect(files.fileExists(atPath: source.path) && files.fileExists(atPath: url.path),
                   "Expected both the download and installed copy")
        let reloaded = InstallStore(defaults: defaults, modelContext: ModelContext(database))
        reloaded.setWatchedFolder(folder)
        await reloaded.folderScan?.value
        try expect(reloaded.installedItems.count == 1, "Lost the installed source on relaunch")
        try expect(reloaded.records.first?.sourceKey == item.snapshot.historyKey(for: item.kind, contents: item.bundleFingerprint),
                   "Did not persist the source identity")
        let check = Process()
        let output = Pipe()
        check.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        check.arguments = ["--read-bundle-key", source.path]
        check.standardOutput = output
        try check.run()
        check.waitUntilExit()
        let key = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        try expect(check.terminationStatus == 0 && key.trimmingCharacters(in: .newlines) == item.bundleFingerprint?.historyKey,
                   "Bundle comparison changed across processes")
        let other = root.appendingPathComponent("Other source", isDirectory: true)
        _ = try makeApp(in: other)
        reloaded.setWatchedFolder(other)
        await reloaded.folderScan?.value
        try expect(reloaded.readyItems.count == 1, "A download from another folder inherited installed status")
        reloaded.setWatchedFolder(folder)
        await reloaded.folderScan?.value
        try files.moveItem(at: url, to: destination.appendingPathComponent("Moved.app"))
        reloaded.setWatchedFolder(folder)
        await reloaded.folderScan?.value
        store.setWatchedFolder(folder)
        await store.folderScan?.value
        try expect(reloaded.installedItems.isEmpty && store.installedItems.isEmpty,
                   "A missing app was still offered for cleanup")
        try files.moveItem(at: destination.appendingPathComponent("Moved.app"), to: url)
        let versionedKey = reloaded.records.first?.sourceKey
        reloaded.records.first?.sourceKey = item.snapshot.historyKey(for: .appBundle)
        reloaded.setWatchedFolder(folder)
        await reloaded.folderScan?.value
        try expect(reloaded.installedItems.count == 1, "An unchanged retained app lost its directory-only history")
        let executable = source.appendingPathComponent("Contents/MacOS/Sample")
        let previous = try Data(contentsOf: executable)
        let attributes = try files.attributesOfItem(atPath: executable.path)
        try Data(repeating: 65, count: previous.count).write(to: executable)
        if let modified = attributes[.modificationDate] {
            try files.setAttributes([.modificationDate: modified], ofItemAtPath: executable.path)
        }
        try expect(InstallerFileSnapshot.read(at: source) == item.snapshot, "Outer app metadata unexpectedly changed")
        reloaded.setWatchedFolder(folder)
        await reloaded.folderScan?.value
        try expect(reloaded.readyItems.count == 1, "Directory-only history authorized cleanup of an edited app")
        reloaded.records.first?.sourceKey = versionedKey
        reloaded.setWatchedFolder(folder)
        await reloaded.folderScan?.value
        try expect(reloaded.readyItems.count == 1, "A changed executable inherited the old install's cleanup status")
        try files.moveItem(at: source, to: root.appendingPathComponent("Previous.app"))
        _ = try makeApp(in: folder)
        try files.setAttributes([.modificationDate: item.snapshot.modificationDate], ofItemAtPath: source.path)
        reloaded.setWatchedFolder(folder)
        await reloaded.folderScan?.value
        try expect(reloaded.readyItems.count == 1, "A replacement inherited installed status")
        reloaded.records.first?.sourceKey = nil
        reloaded.setWatchedFolder(folder)
        await reloaded.folderScan?.value
        try expect(reloaded.readyItems.count == 1, "Legacy history marked an unrelated download for cleanup")
    }

    private static func testDelayedDetection(in root: URL, defaults: UserDefaults) async throws {
        for replace in [false, true] {
            let folder = root.appendingPathComponent("Manual \(replace)", isDirectory: true)
            let source = try makeApp(in: folder)
            let store = InstallStore(defaults: defaults, modelContext: nil)
            store.setInstallFolder(root.appendingPathComponent("Result \(replace)", isDirectory: true))
            store.setWatchedFolder(folder)
            await store.folderScan?.value
            store.start()
            await store.folderScan?.value
            defer { store.stop() }
            guard let item = store.readyItems.first else { throw Failure(description: "Missing manual installer") }
            store.installNow(item)
            try await eventually("Manual install did not finish") { !store.records.isEmpty }
            try expect(store.records.first?.result == .success, "The manual install failed")
            store.dismissCurrentJob()
            if replace {
                try files.moveItem(at: source, to: root.appendingPathComponent("Old.app"))
                _ = try makeApp(in: folder)
            }
            store.didDetectInstaller(
                item.url, inspected: InstallerFileSnapshot.read(at: item.url),
                contents: try AppBundleFingerprint.read(at: item.url)
            )
            if replace {
                try expect(store.currentJob?.state == .awaitingApproval && store.currentJob?.hasCurrentSource == true,
                           "A fresh same-name download was suppressed")
            } else {
                try expect(store.currentJob == nil, "Delayed detection prompted twice for the same download")
            }
        }
    }

    private static func testDetectionBurst(in root: URL, defaults: UserDefaults) async throws {
        let folder = root.appendingPathComponent("Burst", isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        for index in 0..<20 {
            try Data([1]).write(to: folder.appendingPathComponent("Download-\(index).dmg"))
        }
        let store = InstallStore(defaults: defaults, modelContext: nil)
        store.setWatchedFolder(folder)
        await store.folderScan?.value
        store.start()
        await store.folderScan?.value
        defer { store.stop() }
        var listChanges = 0
        let observation = store.$installableItems.dropFirst().sink { _ in listChanges += 1 }
        defer { observation.cancel() }
        let sources = store.readyItems
        try expect(sources.count == 20, "Missing burst fixtures")
        for item in sources { store.didDetectInstaller(item.url) }
        try expect(listChanges == 0, "Detection republished the whole list for an unchanged folder")
        for item in sources {
            try expect(store.currentJob?.sourceURL == item.url, "Batching changed the approval queue")
            store.cancelCurrentInstall()
        }
        try expect(store.currentJob == nil, "Duplicate prompt after the burst")
    }

    private static func testFolderInventory(in root: URL, defaults: UserDefaults) async throws {
        let folder = root.appendingPathComponent("Inventory", isDirectory: true)
        let app = try makeApp(in: folder)
        let resource = app.appendingPathComponent("Contents/Large resource")
        try Data(repeating: 1, count: 131_072).write(to: resource)
        let loop = app.appendingPathComponent("Contents/Loop")
        try files.createSymbolicLink(at: loop, withDestinationURL: folder)
        let partial = folder.appendingPathComponent("Partial.app", isDirectory: true)
        try files.createDirectory(at: partial, withIntermediateDirectories: false)
        try Data().write(to: folder.appendingPathComponent("Empty.dmg"))

        let store = InstallStore(defaults: defaults, modelContext: nil)
        store.setWatchedFolder(folder)
        let cancelled = store.folderScan
        let empty = root.appendingPathComponent("Switched", isDirectory: true)
        try files.createDirectory(at: empty, withIntermediateDirectories: false)
        store.setWatchedFolder(empty)
        await cancelled?.value
        await store.folderScan?.value
        try expect(cancelled?.isCancelled == true && store.readyItems.isEmpty,
                   "A cancelled scan published results in the new folder")

        store.setWatchedFolder(folder)
        for _ in 0..<12 { store.setWatchedFolder(folder) }
        await store.folderScan?.value
        try expect(store.readyItems.count == 1, "Empty or incomplete installers appeared as ready")
        let size = store.readyItems.first?.sizeBytes ?? 0
        try expect(size >= 131_072 && size < 132_096, "App size did not reflect the bundled files")
        try Data(repeating: 1, count: 65_536).write(to: resource)
        store.setWatchedFolder(folder)
        await store.folderScan?.value
        try expect(store.readyItems.first?.sizeBytes == size - 65_536, "Nested bundle size was stale")
    }

    private static func testBundleCleanup(in root: URL, defaults: UserDefaults) async throws {
        let folder = root.appendingPathComponent("Bundle Cleanup", isDirectory: true)
        let app = try makeApp(in: folder)
        let resource = app.appendingPathComponent("Contents/Resource")
        try Data([1]).write(to: resource)
        let log = Mutex<[URL]>([])
        var trashed: [URL] { log.withLock { $0 } }
        let store = InstallStore(defaults: defaults, modelContext: nil) { url in log.withLock { $0.append(url) } }
        store.setWatchedFolder(folder)
        await store.folderScan?.value
        guard let original = store.readyItems.first else { throw Failure(description: "Missing bundle fixture") }
        try Data([2]).write(to: resource)
        try expect(InstallerFileSnapshot.read(at: app) == original.snapshot, "Fixture changed its outer directory")
        await store.cleanup(original)?.value
        try expect(trashed.isEmpty, "A stale menu removed a bundle with an edited resource")
        await store.folderScan?.value
        guard let fresh = store.readyItems.first else { throw Failure(description: "Edited app did not refresh") }
        let cancelled = store.cleanup(fresh)
        store.setWatchedFolder(root)
        try expect(cancelled?.isCancelled == true, "Folder change did not cancel the in-flight cleanup")
        await cancelled?.value
        try expect(trashed.isEmpty, "Cleanup continued after a folder change")
        store.setWatchedFolder(folder)
        await store.folderScan?.value
        let stale = store.cleanup(original)
        let pending = store.cleanup(fresh)
        try expect(stale?.isCancelled == true && stale != pending, "An earlier check swallowed a new cleanup request")
        let duplicate = store.cleanup(fresh)
        try expect(pending != nil && duplicate == pending, "Repeated cleanup did not reuse the pending check")
        await pending?.value
        await duplicate?.value
        try expect(trashed == [fresh.url], "Repeated cleanup should remove an unchanged app exactly once")

        let moved = Mutex(false)
        let proceed = DispatchSemaphore(value: 0)
        let privateTrash = root.appendingPathComponent("Test Trash.app", isDirectory: true)
        let finishing = InstallStore(defaults: defaults, modelContext: nil) { url in
            try FileManager.default.moveItem(at: url, to: privateTrash)
            moved.withLock { $0 = true }
            precondition(proceed.wait(timeout: .now() + 10) == .success)
        }
        finishing.setWatchedFolder(folder)
        await finishing.folderScan?.value
        let completed = finishing.cleanup(fresh)
        try await eventually("Cleanup did not reach the final move") { moved.withLock { $0 } }
        finishing.setWatchedFolder(root)
        proceed.signal()
        await completed?.value
        try expect(completed?.isCancelled == true && finishing.records.first?.result == .success,
                   "A cancelled task lost the completed cleanup record")
        try expect(files.fileExists(atPath: privateTrash.path) && !files.fileExists(atPath: fresh.url.path),
                   "Cleanup did not preserve the moved fixture")
    }

    private static func testBusyBundleCleanup(in root: URL, defaults: UserDefaults) async throws {
        let folder = root.appendingPathComponent("Busy cleanup", isDirectory: true)
        let app = try makeApp(in: folder)
        try files.copyItem(at: app, to: folder.appendingPathComponent("Other.app", isDirectory: true))
        let log = Mutex<[URL]>([])
        let store = InstallStore(defaults: defaults, modelContext: nil) { url in log.withLock { $0.append(url) } }
        store.setWatchedFolder(folder)
        await store.folderScan?.value
        guard let busy = store.readyItems.first(where: { $0.url.lastPathComponent == "Sample.app" }),
              let other = store.readyItems.first(where: { $0.url.lastPathComponent == "Other.app" }) else {
            throw Failure(description: "Missing coordinated cleanup fixtures")
        }

        // Hold a real coordinated read of a child while deletion requests wait on its parent.
        let held = Mutex(false)
        let setHeld: @Sendable (Bool) -> Void = { value in held.withLock { $0 = value } }
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        DispatchQueue.global().async {
            let reader = NSFileCoordinator(filePresenter: nil)
            let file = app.appendingPathComponent("Contents/MacOS/Sample")
            reader.coordinate(readingItemAt: file, options: [], error: nil) { _ in
                setHeld(true)
                _ = release.wait(timeout: .now() + 12)
                setHeld(false)
            }
        }
        try await eventually("Failed to hold the test bundle open") { held.withLock { $0 } }
        guard let cancelled = store.cleanup(busy) else { throw Failure(description: "Missing cleanup task") }
        try await Task.sleep(for: .milliseconds(100))
        let start = ContinuousClock.now
        cancelled.cancel()
        await cancelled.value
        try expect(start.duration(to: .now) < .seconds(2) && store.records.isEmpty,
                   "Cancellation waited for the coordination deadline or recorded a failure")

        let retry = store.cleanup(busy)
        try expect(retry != nil && retry != cancelled, "A cancelled request blocked retry")
        let next = store.cleanup(other)
        try await eventually("A busy app stalled unrelated cleanups") { store.records.count == 2 }
        await retry?.value
        await next?.value
        try expect(held.withLock { $0 } && store.records.contains {
            $0.sourceName == "Sample.app" && $0.result == .failed && $0.detail.contains("busy")
        }, "A busy app did not report its coordination timeout")
        release.signal()
        try await eventually("Reader did not finish") { !held.withLock { $0 } }
        try expect(log.withLock { $0 } == [other.url], "A cancelled or timed-out cleanup moved the busy app")
    }

    private static func testReplacementDuringCleanup(in root: URL, defaults: UserDefaults) async throws {
        let folder = root.appendingPathComponent("Cleanup race", isDirectory: true)
        let app = try makeApp(in: folder)
        let moved = root.appendingPathComponent("Removed.app", isDirectory: true)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let store = InstallStore(defaults: defaults, modelContext: nil) { url in
            try FileManager.default.moveItem(at: url, to: moved)
            _ = release.wait(timeout: .now() + 12)
        }
        store.setInstallFolder(root.appendingPathComponent("Race destination", isDirectory: true))
        store.setWatchedFolder(folder)
        store.start()
        defer { store.stop() }
        await store.folderScan?.value
        guard let original = store.readyItems.first else { throw Failure(description: "Missing race fixture") }
        store.installNow(original)
        try await eventually("The retained installer did not finish") { !store.installedItems.isEmpty }
        guard let installed = store.installedItems.first, let cleanup = store.cleanup(installed) else {
            throw Failure(description: "Missing cleanup for the installed app")
        }
        try await eventually("Original app did not move") { files.fileExists(atPath: moved.path) }
        _ = try makeApp(in: folder)
        try await eventually("Missing replacement approval") {
            store.diagnosticLogEntries.contains { $0.message == "Queuing detected installer: Sample.app" }
        }
        release.signal()
        await cleanup.value
        guard let replacement = store.currentJob, replacement.state == .awaitingApproval,
              replacement.sourceIdentity != original.snapshot.identity, replacement.hasCurrentVersion else {
            throw Failure(description: "Old cleanup dismissed the replacement's approval")
        }
        try Data([1]).write(to: app.appendingPathComponent("Added"))
        store.reconcileWatcherAfterWake()
        try await eventually("Old cleanup stopped monitoring the replacement") {
            guard let updated = store.currentJob else { return false }
            return updated.id != replacement.id && updated.sourceIdentity == replacement.sourceIdentity
                && updated.hasCurrentVersion
        }
    }

    private static func testCleanup(in root: URL, defaults: UserDefaults) async throws {
        let folder = root.appendingPathComponent("Cleanup", isDirectory: true)
        _ = try makeApp(in: folder)
        let alias = root.appendingPathComponent("Install alias", isDirectory: true)
        try files.createSymbolicLink(at: alias, withDestinationURL: folder)
        let log = Mutex<[URL]>([])
        var trashed: [URL] { log.withLock { $0 } }
        let store = InstallStore(defaults: defaults, modelContext: nil) { url in log.withLock { $0.append(url) } }
        store.setWatchedFolder(folder)
        await store.folderScan?.value
        guard let item = store.readyItems.first else { throw Failure(description: "Missing app fixture") }
        store.promptForLatestInstallableInWatchedFolder()
        store.setInstallFolder(alias)
        await store.folderScan?.value
        store.cleanup(item)
        store.promptForLatestInstallableInWatchedFolder()
        try expect(store.installableItems.isEmpty && store.currentJob == nil && trashed.isEmpty,
                   "An app in the install folder was offered as a download")
        store.setInstallFolder(folder)
        await store.folderScan?.value
        try expect(store.installableItems.isEmpty, "A shared folder offered its own app for cleanup")

        let source = folder.appendingPathComponent("Download.dmg")
        try Data([1]).write(to: source)
        store.setWatchedFolder(folder)
        await store.folderScan?.value
        guard let oldItem = store.readyItems.first else { throw Failure(description: "Missing shared folder DMG") }
        try Data([2]).write(to: source, options: .atomic)
        store.cleanup(oldItem)
        store.hide(oldItem)
        await store.folderScan?.value
        try expect(trashed.isEmpty && store.hiddenInstallableItems.isEmpty, "A stale menu acted on a replacement")
        guard let newItem = store.readyItems.first else { throw Failure(description: "Missing replacement") }
        try Data([3, 4]).write(to: source)
        store.cleanup(newItem)
        store.hide(newItem)
        await store.folderScan?.value
        try expect(trashed.isEmpty, "Deleted a changed file using a stale menu")
        try expect(store.hiddenInstallableItems.isEmpty, "A stale menu hid a changed file with the same inode")

        let another = folder.appendingPathComponent("Another.dmg")
        try Data([5]).write(to: another)
        store.setWatchedFolder(folder)
        await store.folderScan?.value
        let pending = store.readyItems
        try expect(pending.count == 2, "Archives must still work when the folders are the same")
        pending.forEach { store.installNow($0) }
        pending.forEach { store.cleanup($0) }
        try expect(trashed.isEmpty, "Deleted an active or queued installer")
        store.setWatchedFolder(root)
        await store.folderScan?.value
        store.cleanup(pending[0])
        try expect(trashed.isEmpty, "A stale action deleted a source from a different folder")
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while store.records.isEmpty && .now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        store.setWatchedFolder(folder)
        await store.folderScan?.value
        await store.cleanup(pending[0])?.value
        try expect(trashed == [pending[0].url], "Blocked explicit deletion of a current, idle download")
    }

    private static func testPendingCleanup(in root: URL, defaults: UserDefaults) async throws {
        let folder = root.appendingPathComponent("Awaiting", isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        let first = folder.appendingPathComponent("First.dmg")
        try Data([1]).write(to: first)
        try files.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -60)], ofItemAtPath: first.path)
        let log = Mutex<[URL]>([])
        var trashed: [URL] { log.withLock { $0 } }
        let store = InstallStore(defaults: defaults, modelContext: nil) { url in log.withLock { $0.append(url) } }
        store.setWatchedFolder(folder)
        await store.folderScan?.value
        store.promptForLatestInstallableInWatchedFolder()
        let second = folder.appendingPathComponent("Second.dmg")
        try Data([2]).write(to: second)
        store.promptForLatestInstallableInWatchedFolder()
        await store.folderScan?.value
        guard let item = store.readyItems.first(where: { $0.url.lastPathComponent == second.lastPathComponent }) else {
            throw Failure(description: "Missing queued approval")
        }
        store.cleanup(item)
        store.cancelCurrentInstall()
        try expect(trashed.isEmpty, "Cleanup removed a download waiting for its approval")
        try expect(store.currentJob?.sourceURL == item.url, "The next download was not promoted after cancellation")
    }

    private static func testReplacedInstallers(in root: URL, defaults: UserDefaults) async throws {
        let folder = root.appendingPathComponent("Replaced", isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        let file = folder.appendingPathComponent("Same.dmg")
        try Data([1]).write(to: file)
        let store = InstallStore(defaults: defaults, modelContext: nil)
        store.setWatchedFolder(folder)
        await store.folderScan?.value
        store.promptForLatestInstallableInWatchedFolder()
        guard let first = store.currentJob, let oldItem = store.readyItems.first else {
            throw Failure(description: "Missing initial prompt")
        }

        try Data([2]).write(to: file, options: .atomic)
        store.approveCurrentInstall()
        try expect(store.currentJob == nil && store.records.isEmpty, "A replacement inherited approval")
        store.installNow(oldItem)
        await store.folderScan?.value
        try expect(store.currentJob == nil, "A stale menu action started a replacement")
        try expect(store.readyItems.first?.id != oldItem.id, "A stale row matched the new file")
        store.promptForLatestInstallableInWatchedFolder()
        guard let second = store.currentJob else { throw Failure(description: "Missing replacement prompt") }
        try expect(second.id != first.id && second.hasCurrentSource, "Replacement did not get a new prompt")

        try Data([3]).write(to: file, options: .atomic)
        store.promptForLatestInstallableInWatchedFolder()
        try expect(store.currentJob?.id != second.id && store.currentJob?.hasCurrentSource == true,
                   "Detection kept the previous prompt alive")
        store.cancelCurrentInstall()

        // Simulate an explicit second install waiting for the first to cancel.
        let other = folder.appendingPathComponent("Other.dmg")
        try Data([4]).write(to: other)
        store.setWatchedFolder(folder)
        await store.folderScan?.value
        guard let running = store.readyItems.first(where: { $0.url.lastPathComponent == "Other.dmg" }),
              let queued = store.readyItems.first(where: { $0.url.lastPathComponent == "Same.dmg" }) else {
            throw Failure(description: "Missing queue fixtures")
        }
        store.installNow(running)
        store.installNow(queued)
        try expect(store.installingItems.count == 2, "Second install was not queued")
        try Data([5]).write(to: file, options: .atomic)
        store.cancelCurrentInstall()
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while store.currentJob != nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        await store.folderScan?.value
        try expect(store.currentJob == nil && store.readyItems.count == 2,
                   "An explicit queued install was transferred to a replacement")
    }

    private static func testSampleNotifications(in root: URL, defaults: UserDefaults) throws {
        let folder = root.appendingPathComponent("Preview", isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        let realFile = folder.appendingPathComponent("ExampleApp-2.4.1.dmg")
        try Data([1]).write(to: realFile)
        let store = InstallStore(defaults: defaults, modelContext: nil)
        store.setWatchedFolder(folder)
        store.simulateNotification(.awaitingApproval)
        guard let preview = store.simulatedJob else { throw Failure(description: "Missing simulation") }
        var acted = false
        store.performNotificationAction(for: preview) { _ in acted = true }
        try expect(!acted && store.currentJob == nil && store.simulatedJob == nil && store.records.isEmpty,
                   "Sample approval acted on a real installer")

        store.simulateNotification(.failed("Preview"))
        try expect(store.simulatedJob?.state == .failed("Preview"), "Missing failed simulation")
        store.dismissSimulatedNotification()
        try expect(store.simulatedJob == nil, "Failed simulation stayed on screen")
        store.simulateNotification(.installing("Preview"))
        guard let installing = store.simulatedJob else { throw Failure(description: "Missing installing simulation") }
        store.promptForLatestInstallableInWatchedFolder()
        guard let prompt = store.currentJob else { throw Failure(description: "Simulation blocked a real prompt") }
        try expect(store.simulatedJob == nil, "Real prompt did not preempt the simulation")
        store.simulateNotification(.failed("Should not replace a real prompt"))
        try expect(store.simulatedJob == nil, "A debug notification replaced a real prompt")
        store.dismissSimulatedNotification()
        store.performNotificationAction(for: installing) { _ in acted = true }
        try expect(!acted && store.currentJob == prompt && store.simulatedJob == nil,
                   "A debug action affected a real prompt with the same filename")
        store.performNotificationAction(for: prompt) { $0.cancelCurrentInstall() }
        try expect(store.currentJob == nil && store.records.count == 1, "Lost the real prompt's action")
    }

    private static func testRefreshDisconnectedFolder(in root: URL, defaults: UserDefaults) throws {
        let folder = root.appendingPathComponent("Initially missing", isDirectory: true)
        let store = InstallStore(defaults: defaults, modelContext: nil)
        store.setWatchedFolder(folder)
        store.start()
        defer { store.stop() }
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        store.setWatchedFolder(folder)
        try expect(store.diagnosticLogEntries.first?.message.contains("Seeded") == true,
                   "Reselecting an available folder did not retry the watcher immediately")
        let count = store.diagnosticLogEntries.count
        store.setWatchedFolder(folder)
        try expect(store.diagnosticLogEntries.count == count, "A healthy watcher was restarted")
    }

    private static func testSwitchDuringInstall(in root: URL, defaults: UserDefaults) async throws {
        let first = root.appendingPathComponent("One", isDirectory: true)
        let second = root.appendingPathComponent("Two", isDirectory: true)
        for folder in [first, second] {
            try files.createDirectory(at: folder, withIntermediateDirectories: false)
            try Data([1]).write(to: folder.appendingPathComponent("Item.dmg"))
        }
        let store = InstallStore(defaults: defaults, modelContext: nil)
        store.setWatchedFolder(first)
        await store.folderScan?.value
        guard let item = store.readyItems.first else { throw Failure(description: "Missing first installer") }
        store.installNow(item)
        // Switch before the new task can run. The old task still owns the install slot.
        store.setWatchedFolder(second)
        store.promptForLatestInstallableInWatchedFolder()
        try expect(store.currentJob == nil, "Showed a prompt while approval could not start an install")

        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while store.currentJob == nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard let prompt = store.currentJob else { throw Failure(description: "Lost the new folder's prompt") }
        try expect(prompt.sourceURL.deletingLastPathComponent().standardizedFileURL == second.standardizedFileURL,
                   "Prompt belongs to a previous folder")
        try expect(prompt.state == .awaitingApproval && store.records.first?.result == .cancelled,
                   "Expected a cancelled install followed by a working prompt")
        store.setWatchedFolder(second)
        try expect(store.currentJob == prompt, "Choosing the same folder discarded pending work")
        store.cancelCurrentInstall()
        try expect(store.currentJob == nil, "Unexpected duplicate approval")
        store.promptForLatestInstallableInWatchedFolder()
        try files.removeItem(at: second.appendingPathComponent("Item.dmg"))
        store.setWatchedFolder(second)
        try expect(store.currentJob == nil, "Refreshing a paused folder left a deleted installer pending")
    }

    private static func testHidesAcrossFolders(in root: URL, defaults: UserDefaults) async throws {
        let nested = root.appendingPathComponent("Nested", isDirectory: true)
        try files.createDirectory(at: nested, withIntermediateDirectories: false)
        let first = root.appendingPathComponent("Example.dmg")
        let second = nested.appendingPathComponent("Example.dmg")
        try Data([1]).write(to: first)
        try Data([2]).write(to: second)

        let store = InstallStore(defaults: defaults, modelContext: nil)
        store.setWatchedFolder(nested)
        await store.folderScan?.value
        guard let nestedItem = store.readyItems.first else { throw Failure(description: "Missing nested installer") }
        store.hide(nestedItem)
        store.setWatchedFolder(root)
        await store.folderScan?.value
        guard let otherItem = store.readyItems.first else { throw Failure(description: "Hides leaked across folders") }
        store.hide(otherItem)
        store.setWatchedFolder(nested)
        await store.folderScan?.value
        try expect(store.hiddenInstallableItems.map(\.url.standardizedFileURL) == [second.standardizedFileURL],
                   "Lost nested hide after changing folders")

        let reopened = InstallStore(defaults: defaults, modelContext: nil)
        reopened.setWatchedFolder(root)
        await reopened.folderScan?.value
        try expect(reopened.hiddenInstallableItems.map(\.url.standardizedFileURL) == [first.standardizedFileURL],
                   "Lost hide after relaunch")
        try files.removeItem(at: first)
        reopened.setInstallFolder(reopened.installFolderURL)
        await reopened.folderScan?.value
        try expect(defaults.stringArray(forKey: "hiddenInstallablePaths") == [second.standardizedFileURL.path],
                   "Only the deleted item in the scanned folder should be forgotten")
        reopened.setWatchedFolder(nested)
        await reopened.folderScan?.value
        reopened.unhide(nestedItem)
        await reopened.folderScan?.value
        try expect(reopened.readyItems.map(\.url.standardizedFileURL) == [second.standardizedFileURL],
                   "Unhide did not restore installer")
    }

    private static func expect(_ condition: Bool, _ message: String) throws {
        guard condition else { throw Failure(description: message) }
    }
}
