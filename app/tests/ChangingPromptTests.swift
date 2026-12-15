import Foundation

@main
struct ChangingPromptTests {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    static func main() async {
        do {
            async let growing: Void = run("Growing", checkGrowing)
            async let queued: Void = run("Queued", checkQueue)
            async let resumed: Void = run("Resumed", checkResumed)
            async let paused: Void = run("Paused", checkPaused)
            async let restricted: Void = run("Restricted", checkRestrictedResume)
            async let active: Void = run("Active", checkRestrictedActiveWatch)
            async let switched: Void = run("Reconnect", checkReconnect)
            async let archives: Void = run("ZIP", checkArchive)
            async let bundles: Void = run("App", checkApp)
            async let nested: Void = run("Nested", checkNestedApp)
            async let resumeApps: Void = run("ResumedApps", checkResumedApps)
            async let access: Void = run("AppAccess", checkUnreadableApp)
            async let timers: Void = checkInterruptedTimers()
            _ = try await (growing, queued, resumed, paused, restricted, active,
                           switched, archives, bundles, nested, resumeApps, access, timers)
        } catch {
            print(error)
            exit(1)
        }
    }

    private static func run(
        _ name: String, _ check: @MainActor (InstallStore, URL) async throws -> Void
    ) async throws {
        try await run(name) { store, inbox, _ in try await check(store, inbox) }
    }

    private static func run(
        _ name: String, _ check: @MainActor (InstallStore, URL, UserDefaults) async throws -> Void
    ) async throws {
        let files = FileManager.default
        let suite = "PoppyChanging\(name)Tests-\(UUID())"
        let root = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(suite, isDirectory: true)
        let inbox = root.appendingPathComponent("Downloads", isDirectory: true)
        try files.createDirectory(at: inbox, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(inbox.path, forKey: "watchedFolderPath")
        defaults.set(root.appendingPathComponent("Apps").path, forKey: "installFolderPath")
        defaults.set(false, forKey: AutoInstallDetectedApplications.storageKey)
        defaults.set(false, forKey: DeleteAfterInstall.storageKey)
        let installer = InstallService(diskImages: DiskImageService(temporaryDirectory: root) { _, _ in
            throw Failure(description: "A stale approval reached the disk image service")
        }, runningAppURLs: { [] })
        let store = InstallStore(defaults: defaults, modelContext: nil, installer: installer, trashInstaller: { _ in
            throw Failure(description: "Unexpected Trash operation")
        })
        defer { _ = store.cancelForTermination() }
        try await check(store, inbox, defaults)
        guard store.records.allSatisfy({ $0.result == .cancelled }), store.installingItems.isEmpty else {
            throw Failure(description: "A changed version inherited an approval")
        }
    }

    private static func wait(_ message: String, until ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while !ready() {
            guard .now < deadline else { throw Failure(description: message) }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private static func prompt(
        _ store: InstallStore, for url: URL, replacing prior: InstallJob? = nil
    ) async throws -> InstallJob {
        let snapshot = InstallerFileSnapshot.read(at: url)
        try await wait("Missing fresh prompt for \(url.lastPathComponent)") {
            guard let job = store.currentJob else { return false }
            return job.id != prior?.id && job.sourceURL.lastPathComponent == url.lastPathComponent
                && job.sourceVersion?.file == snapshot
        }
        guard let job = store.currentJob, job.state == .awaitingApproval, job.approvalBehavior == .manual,
              prior == nil || job.sourceIdentity == prior?.sourceIdentity else {
            throw Failure(description: "Incorrect prompt for an in-place change")
        }
        return job
    }

    private static func checkGrowing(_ store: InstallStore, _ inbox: URL) async throws {
        let old = inbox.appendingPathComponent("Existing.dmg")
        let fresh = inbox.appendingPathComponent("Growing.dmg")
        try Data([1]).write(to: old)
        store.start()
        try Data([2]).write(to: fresh)
        let first = try await prompt(store, for: fresh)
        // Keep the writer open. There may be no directory event to invalidate this prompt.
        let writer = try FileHandle(forWritingTo: fresh)
        defer { try? writer.close() }
        try writer.seekToEnd()
        try writer.write(contentsOf: Data([3]))
        let updated = try await prompt(store, for: fresh, replacing: first)
        store.performNotificationAction(for: first) { $0.approveCurrentInstall() }
        guard store.currentJob == updated else { throw Failure(description: "The old prompt approved the new version") }
        // A user may act before the next background check. This must trigger a fresh decision.
        try writer.write(contentsOf: Data([4]))
        store.approveCurrentInstall()
        guard store.currentJob == nil else { throw Failure(description: "A stale approval survived a write") }
        _ = try await prompt(store, for: fresh, replacing: updated)
        store.cancelCurrentInstall()

        try Data([5, 6]).write(to: old)
        try writer.write(contentsOf: Data([7]))
        store.reconcileWatcherAfterWake()
        try await wait("The list did not refresh declined and existing files") {
            store.readyItems.contains { $0.url.lastPathComponent == "Existing.dmg" && $0.snapshot.size == 2 }
        }
        let other = inbox.appendingPathComponent("Another.dmg")
        try Data([8]).write(to: other)
        _ = try await prompt(store, for: other)
        store.cancelCurrentInstall()
        let counts = store.diagnosticLogEntries.filter { $0.message.hasPrefix("Detected installer:") }.count
        guard store.currentJob == nil, counts == 4 else {
            throw Failure(description: "An existing or declined installer prompted again")
        }
    }

    private static func checkInterruptedTimers() async throws {
        enum Case: CaseIterable { case archive, bundle, declined, optedOut, edited }
        for scenario in Case.allCases {
            try await run("Timer") { store, inbox, defaults in
                defaults.set(true, forKey: AutoInstallDetectedApplications.storageKey)
                let files = FileManager.default
                let url: URL
                if scenario == .archive {
                    url = inbox.appendingPathComponent("Archive.dmg")
                    try Data([1]).write(to: url)
                } else {
                    url = try makeApp(in: inbox)
                }
                store.start()
                await store.folderScan?.value
                guard let item = store.readyItems.first else { throw Failure(description: "Missing timer fixture") }
                store.didDetectInstaller(item.url, inspected: item.snapshot, contents: item.bundleFingerprint)
                guard let job = store.currentJob, case .autoInstall(let seconds) = job.approvalBehavior else {
                    throw Failure(description: "Missing automatic prompt")
                }

                if scenario == .archive {
                    try files.setAttributes([.posixPermissions: 0o400], ofItemAtPath: inbox.path)
                } else {
                    store.stop()
                    if scenario == .edited { try Data([2]).write(to: url.appendingPathComponent("Contents/Edit")) }
                    store.start()
                }
                defer { try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: inbox.path) }
                // Expire the timer before the first inventory can verify the app,
                // or while access to the watched archive is denied.
                store.approveCurrentInstall(automatically: true)
                guard store.currentJob == job else { throw Failure(description: "An unverified timer installed") }
                if scenario == .declined { store.cancelCurrentInstall() }
                if scenario == .optedOut { defaults.set(false, forKey: AutoInstallDetectedApplications.storageKey) }
                try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: inbox.path)
                store.reconcileWatcherAfterWake()
                await store.folderScan?.value
                switch scenario {
                case .edited, .declined:
                    guard store.currentJob == nil else { throw Failure(description: "Revived a discarded timer") }
                case .optedOut:
                    guard store.currentJob == job else { throw Failure(description: "Restarted after opting out") }
                case .archive, .bundle:
                    try await wait("Spent timer never recovered for \(scenario)") { store.currentJob?.id != job.id }
                    guard let next = store.currentJob, next.state == .awaitingApproval,
                          next.sourceVersion == job.sourceVersion, next.monitorsSourceChanges,
                          next.approvalBehavior == .autoInstall(afterSeconds: seconds) else {
                        throw Failure(description: "Recovery skipped the full countdown")
                    }
                    store.performNotificationAction(for: job) { $0.approveCurrentInstall(automatically: true) }
                    store.setWatchedFolder(inbox)
                    await store.folderScan?.value
                    guard store.currentJob == next else { throw Failure(description: "Repeated or replayed a timer") }
                }
            }
        }
    }

    private static func checkQueue(_ store: InstallStore, _ inbox: URL) async throws {
        let first = inbox.appendingPathComponent("First.dmg")
        let second = inbox.appendingPathComponent("Second.dmg")
        store.start()
        try Data([1]).write(to: first)
        _ = try await prompt(store, for: first)
        try Data([2]).write(to: second)
        try await wait("Missing queued prompt") {
            store.diagnosticLogEntries.contains { $0.message == "Queuing detected installer: Second.dmg" }
        }
        let original = InstallerFileSnapshot.read(at: second)
        try Data([3, 4]).write(to: second)
        store.cancelCurrentInstall()
        guard store.currentJob == nil else { throw Failure(description: "An old queued prompt was promoted") }
        let next = try await prompt(store, for: second)
        guard next.sourceIdentity == original?.identity else { throw Failure(description: "Invalid queue fixture") }
    }

    private static func checkResumed(_ store: InstallStore, _ inbox: URL) async throws {
        let first = inbox.appendingPathComponent("First.dmg")
        let second = inbox.appendingPathComponent("Second.dmg")
        store.start()
        try Data([1]).write(to: first)
        let original = try await prompt(store, for: first)
        try Data([2]).write(to: second)
        try await wait("Missing prompt before pause") {
            store.diagnosticLogEntries.contains { $0.message == "Queuing detected installer: Second.dmg" }
        }
        for _ in 0..<3 {
            store.stop()
            store.start()
        }
        guard store.currentJob == original else { throw Failure(description: "Restart replaced an unchanged prompt") }
        try Data([2, 3]).write(to: second)
        store.cancelCurrentInstall()
        guard store.currentJob == nil else { throw Failure(description: "Restart promoted an outdated queued job") }
        let promoted = try await prompt(store, for: second)
        store.stop()
        store.start()
        try Data([2, 3, 4]).write(to: second)
        _ = try await prompt(store, for: second, replacing: promoted)

        // Switching folders while paused must not carry over the old pending decision.
        let other = inbox.deletingLastPathComponent().appendingPathComponent("Other", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
        let preexisting = other.appendingPathComponent("Second.dmg")
        try Data([5]).write(to: preexisting)
        store.stop()
        store.setWatchedFolder(other)
        store.start()
        guard store.currentJob == nil else { throw Failure(description: "A prompt followed the folder switch") }
        for url in [second, preexisting] { try Data([6, 7]).write(to: url) }
        let third = other.appendingPathComponent("Third.dmg")
        try Data([8]).write(to: third)
        _ = try await prompt(store, for: third)
        store.cancelCurrentInstall()
        let detected = store.diagnosticLogEntries.filter { $0.message.hasPrefix("Detected installer:") }
        guard store.currentJob == nil && detected.count == 5 else {
            throw Failure(description: "Restart restored a duplicate or unrelated prompt")
        }
    }

    private static func checkPaused(_ store: InstallStore, _ inbox: URL) async throws {
        let existing = inbox.appendingPathComponent("Existing.dmg")
        let manual = inbox.appendingPathComponent("Manual.dmg")
        let declined = inbox.appendingPathComponent("Declined.dmg")
        let changed = inbox.appendingPathComponent("Changed.dmg")
        let added = inbox.appendingPathComponent("Added.dmg")
        for url in [existing, manual] { try Data([1]).write(to: url) }
        store.start()
        try Data([1]).write(to: declined)
        _ = try await prompt(store, for: declined)
        store.cancelCurrentInstall()
        try Data([1]).write(to: changed)
        let old = try await prompt(store, for: changed)
        store.stop()
        for url in [changed, added] { try Data([2, 3]).write(to: url) }
        store.reconcileWatcherAfterWake()
        guard store.currentJob == old else { throw Failure(description: "A paused watch changed a prompt") }
        store.start()
        guard store.currentJob == nil else { throw Failure(description: "Restart kept a stale approval") }

        store.handleDetectedInstallable(manual)
        let selected = try await prompt(store, for: manual)
        store.stop()
        store.start()
        guard store.currentJob == selected else { throw Failure(description: "Restart replaced a manual choice") }
        for url in [existing, manual, declined, changed, added] { try Data([4, 5, 6]).write(to: url) }
        store.reconcileWatcherAfterWake()
        let next = inbox.appendingPathComponent("New.dmg")
        try Data([7]).write(to: next)
        _ = try await prompt(store, for: next)
        store.cancelCurrentInstall()
        let detected = store.diagnosticLogEntries.filter { $0.message.hasPrefix("Detected installer:") }
        guard store.currentJob == nil && detected.count == 3 else {
            throw Failure(description: "Restart re-prompted for an unmonitored download")
        }
    }

    private static func checkRestrictedResume(_ store: InstallStore, _ inbox: URL) async throws {
        let files = FileManager.default
        let first = inbox.appendingPathComponent("First.dmg")
        let second = inbox.appendingPathComponent("Second.dmg")
        store.start()
        try Data([1]).write(to: first)
        let original = try await prompt(store, for: first)
        let writer = try FileHandle(forWritingTo: first)
        defer { try? writer.close() }
        try Data([2]).write(to: second)
        try await wait("Missing queued prompt before access loss") {
            store.diagnosticLogEntries.contains { $0.message == "Queuing detected installer: Second.dmg" }
        }

        defer { try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: inbox.path) }
        for permissions in [0o400, 0] {
            // First deny metadata lookups, then make the directory itself unreadable.
            store.stop()
            try files.setAttributes([.posixPermissions: permissions], ofItemAtPath: inbox.path)
            do {
                _ = try InstallerFileSnapshot.readIfPresent(at: first)
                throw Failure(description: "Expected a denied file lookup")
            } catch let error as POSIXError where error.code == .EACCES || error.code == .EPERM {}
            store.start()
            store.approveCurrentInstall()
            try await Task.sleep(for: .milliseconds(250))
            guard store.currentJob == original, store.records.isEmpty else {
                throw Failure(description: "A denied lookup discarded or approved a pending download")
            }
            if permissions == 0 {
                try writer.write(contentsOf: Data([3, 4]))
            }
            let scans = store.diagnosticLogEntries.filter { $0.message.hasPrefix("Scanned 2 ") }.count
            try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: inbox.path)
            store.reconcileWatcherAfterWake()
            try await wait("Missing baseline after restoring access") {
                store.diagnosticLogEntries.filter { $0.message.hasPrefix("Scanned 2 ") }.count > scans
            }
            if permissions != 0, store.currentJob != original {
                throw Failure(description: "An unchanged prompt was lost after restoring access")
            }
        }

        let promoted = try await prompt(store, for: second)
        try Data([2, 3]).write(to: second)
        _ = try await prompt(store, for: second, replacing: promoted)
        store.cancelCurrentInstall()
        let detections = store.diagnosticLogEntries.filter { $0.message.hasPrefix("Detected installer:") }
        guard store.currentJob == nil && detections.count == 3 else {
            throw Failure(description: "A file changed during access loss was offered as a new download")
        }
    }

    private static func checkRestrictedActiveWatch(_ store: InstallStore, _ inbox: URL) async throws {
        let files = FileManager.default
        let url = inbox.appendingPathComponent("Active.dmg")
        store.start()
        try Data([1]).write(to: url)
        var previous = try await prompt(store, for: url)
        defer { try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: inbox.path) }
        for replacement in [false, true] {
            let writer = try FileHandle(forWritingTo: url)
            defer { try? writer.close() }
            try files.setAttributes([.posixPermissions: 0o400], ofItemAtPath: inbox.path)
            store.approveCurrentInstall()
            guard store.currentJob == previous, store.records.isEmpty else {
                throw Failure(description: "An unreadable active prompt was lost or approved")
            }
            if !replacement { try writer.write(contentsOf: Data([2, 3])) }
            try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: inbox.path)
            if replacement { try Data([4, 5]).write(to: url, options: .atomic) }
            store.reconcileWatcherAfterWake()
            let next = try await prompt(store, for: url)
            guard previous.id != next.id, (previous.sourceIdentity != next.sourceIdentity) == replacement else {
                throw Failure(description: "A changed or replaced installer inherited its previous approval")
            }
            previous = next
        }
    }

    private static func checkReconnect(_ store: InstallStore, _ inbox: URL) async throws {
        let files = FileManager.default
        let moved = inbox.deletingLastPathComponent().appendingPathComponent("Offline", isDirectory: true)
        let url = inbox.appendingPathComponent("Resume.dmg")
        store.start()
        try Data([1]).write(to: url)
        let first = try await prompt(store, for: url)
        let unchanged = inbox.appendingPathComponent("Unchanged.dmg")
        try Data([2]).write(to: unchanged)
        try await wait("Missing second prompt before disconnect") {
            store.diagnosticLogEntries.contains { $0.message == "Queuing detected installer: Unchanged.dmg" }
        }
        try files.moveItem(at: inbox, to: moved)
        try await wait("Missing folder did not clear pending approval") { store.currentJob == nil }
        try Data([1, 2]).write(to: moved.appendingPathComponent("Resume.dmg"))
        try files.moveItem(at: moved, to: inbox)
        store.reconcileWatcherAfterWake()
        _ = try await prompt(store, for: url, replacing: first)
        store.cancelCurrentInstall()
        // The other version returned unchanged. Its prompt was discarded during the outage,
        // so later edits to that file must not trigger a new decision.
        try Data([2, 3]).write(to: unchanged)
        let new = inbox.appendingPathComponent("After.dmg")
        try Data([3]).write(to: new)
        _ = try await prompt(store, for: new)
    }

    private static func checkArchive(_ store: InstallStore, _ inbox: URL) async throws {
        let source = inbox.deletingLastPathComponent().appendingPathComponent("ZIP source")
        let manifest = source.appendingPathComponent("App.app/Contents/Info.plist")
        try FileManager.default.createDirectory(at: manifest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1]).write(to: manifest)
        let zip = inbox.appendingPathComponent("Candidate.zip")
        store.start()
        let result = try await Shell.run("/usr/bin/ditto", arguments: ["-c", "-k", source.path, zip.path])
        guard result.status == 0 else { throw Failure(description: result.error) }
        let first = try await prompt(store, for: zip)
        // A valid empty ZIP must no longer qualify. Never reuse the prior positive inspection.
        try (Data([0x50, 0x4b, 0x05, 0x06]) + Data(repeating: 0, count: 18)).write(to: zip)
        guard first.hasCurrentSource else { throw Failure(description: "Invalid ZIP fixture") }
        store.reconcileWatcherAfterWake()
        try await wait("Changed ZIP was not inspected again") {
            store.diagnosticLogEntries.contains { $0.message == "Zip ignored because no app was found: Candidate.zip" }
        }
        guard store.currentJob == nil else { throw Failure(description: "A ZIP without an app prompted") }
    }

    private static func makeApp(in inbox: URL, named name: String = "Bundle") throws -> URL {
        let app = inbox.appendingPathComponent(name + ".app", isDirectory: true)
        let executable = app.appendingPathComponent("Contents/MacOS/Bundle")
        try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        let info = ["CFBundlePackageType": "APPL", "CFBundleExecutable": "Bundle"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)
            .write(to: app.appendingPathComponent("Contents/Info.plist"))
        try Data("test fixture".utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        return app
    }

    private static func checkUnreadableApp(_ store: InstallStore, _ inbox: URL) async throws {
        let files = FileManager.default
        store.start()
        let app = try makeApp(in: inbox)
        let nested = app.appendingPathComponent("Contents/Assets", isDirectory: true)
        try files.createDirectory(at: nested, withIntermediateDirectories: false)
        let original = try await prompt(store, for: app)
        for directory in [inbox, nested] {
            store.stop()
            let rootBlocked = directory == inbox
            try files.setAttributes([.posixPermissions: rootBlocked ? 0o400 : 0o000], ofItemAtPath: directory.path)
            defer { try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path) }
            guard original.hasCurrentVersion != rootBlocked, (try? AppBundleFingerprint.read(at: app)) == nil else {
                throw Failure(description: "Expected an inaccessible app or nested folder")
            }
            store.start()
            await store.folderScan?.value
            guard store.currentJob == original else {
                throw Failure(description: "A failed inventory dropped the pending app")
            }
            store.approveCurrentInstall()
            guard store.currentJob == original else {
                throw Failure(description: "Allowed approval before the bundle could be verified")
            }
            try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            if rootBlocked {
                store.reconcileWatcherAfterWake()
                try await wait("The pending app did not recover access") { store.readyItems.count == 1 }
                guard store.currentJob == original else {
                    throw Failure(description: "An unchanged restored app received another approval")
                }
            } else {
                try Data([3]).write(to: nested.appendingPathComponent("New"))
            }
        }

        // The nested edit came after access returned, before the first verifiable
        // baseline. Restore the row without prompting for a new download.
        try await wait("The changed original was not retired after access returned") {
            store.currentJob == nil && store.readyItems.count == 1
        }
        let next = inbox.appendingPathComponent("Next.dmg")
        try Data([1]).write(to: next)
        _ = try await prompt(store, for: next)
        store.cancelCurrentInstall()
        let detections = store.diagnosticLogEntries.filter { $0.message.hasPrefix("Detected installer:") }
        guard store.currentJob == nil && detections.count == 2 else {
            throw Failure(description: "A changed app prompted after losing access during resume")
        }
    }

    private static func checkResumedApps(_ store: InstallStore, _ inbox: URL) async throws {
        store.start()
        let app = try makeApp(in: inbox)
        let first = try await prompt(store, for: app)
        let queued = try makeApp(in: inbox, named: "Queued")
        try await wait("Missing queued app before pause") {
            store.diagnosticLogEntries.contains { $0.message == "Queuing detected installer: Queued.app" }
        }
        store.stop()
        try Data([1]).write(to: app.appendingPathComponent("Contents/Asset"))
        guard first.hasCurrentVersion else { throw Failure(description: "The app root changed while paused") }
        store.start()
        // A held action can arrive before the background inventory gets a turn.
        store.approveCurrentInstall()
        guard store.currentJob == first, store.records.isEmpty else {
            throw Failure(description: "Approved an app before verifying the resumed inventory")
        }
        await store.folderScan?.value
        guard let promoted = store.currentJob, promoted.sourceURL.lastPathComponent == "Queued.app" else {
            throw Failure(description: "Restart kept the old prompt for a nested change made while paused")
        }

        try Data([2]).write(to: queued.appendingPathComponent("Contents/Asset"))
        _ = try await prompt(store, for: queued, replacing: promoted)
        store.cancelCurrentInstall()
        let detections = store.diagnosticLogEntries.filter { $0.message.hasPrefix("Detected installer:") }
        guard store.currentJob == nil, detections.count == 3 else {
            throw Failure(description: "A nested edit made while paused prompted after resume")
        }
    }

    private static func checkNestedApp(_ store: InstallStore, _ inbox: URL) async throws {
        store.start()
        let app = try makeApp(in: inbox)
        let resource = app.appendingPathComponent("Contents/Asset")
        try Data([1]).write(to: resource)
        let first = try await prompt(store, for: app)
        try Data([2]).write(to: resource)
        let changed = try AppBundleFingerprint.read(at: app)
        guard first.hasCurrentVersion, first.sourceVersion?.contents != changed else {
            throw Failure(description: "Expected only the nested resource to change")
        }
        store.reconcileWatcherAfterWake()
        let second = try await prompt(store, for: app, replacing: first)
        guard second.sourceVersion?.contents == changed else {
            throw Failure(description: "A nested edit inherited the old approval")
        }

        // An incomplete app cannot block other installers, even if its root still matches.
        let next = inbox.appendingPathComponent("Next.dmg")
        try Data([1]).write(to: next)
        try await wait("Missing the queued installer") {
            store.diagnosticLogEntries.contains { $0.message == "Queuing detected installer: Next.dmg" }
        }
        let executable = app.appendingPathComponent("Contents/MacOS/Bundle")
        try FileManager.default.removeItem(at: executable)
        _ = try await prompt(store, for: next)
        try await wait("An incomplete app remained installable") {
            !store.readyItems.contains { $0.kind == .appBundle }
        }
        try Data("restored".utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        let restored = try AppBundleFingerprint.read(at: app)
        store.cancelCurrentInstall()
        let third = try await prompt(store, for: app, replacing: second)
        guard third.sourceVersion?.contents == restored else {
            throw Failure(description: "Restored executable did not get its own approval")
        }
    }

    private static func checkApp(_ store: InstallStore, _ inbox: URL) async throws {
        store.start()
        let app = try makeApp(in: inbox)
        let first = try await prompt(store, for: app)
        // Adding an immediate child updates the app directory the watcher samples.
        try Data([3]).write(to: app.appendingPathComponent("Added"))
        guard let original = first.sourceVersion?.file, let changed = InstallerFileSnapshot.read(at: app),
              changed.identity == original.identity, changed != original else {
            throw Failure(description: "Expected a changed app root with the same identity")
        }
        store.reconcileWatcherAfterWake()
        let second = try await prompt(store, for: app, replacing: first)
        guard first.sourceVersion?.contents != second.sourceVersion?.contents else {
            throw Failure(description: "The changed app reused an old fingerprint")
        }
    }
}
