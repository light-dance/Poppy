import Foundation

@main
@MainActor
struct DownloadsWatcherTests {
    static func main() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }

        let folder = root.appendingPathComponent("Watch", isDirectory: true)
        var detected: [String] = []
        var changes = 0
        var log: [String] = []
        let watcher = DownloadsWatcher(
            downloadsURL: folder,
            onDetected: { url, _ in detected.append(url.lastPathComponent) },
            onChanged: { changes += 1 },
            onLog: { log.append($0) }
        )
        defer { watcher.stop() }

        try checkFileSnapshots(in: root)
        checkStalledSchedule(in: root)
        checkPendingBundleSchedule()
        async let startup: Void = checkStartupGrowth(in: root)
        async let freshDownload: Void = checkNewStall(in: root)
        async let wake: Void = checkWakeReconciliation(in: root)
        async let inaccessible: Void = checkUnreadableReconnect(in: root)
        async let restrictedSeed: Void = checkInaccessibleSeed(in: root)
        async let partial: Void = checkPartialRead(in: root)
        async let linked: Void = checkLinkedWatchFolder(in: root)
        try await checkStartupAndBatch(in: root)
        try await checkLinkedExecutable(in: root)
        try await checkReadiness(in: root)
        try await checkNestedBundleCopy(in: root)
        try await startup
        try await freshDownload
        try await wake
        try await inaccessible
        try await restrictedSeed
        try await partial
        try await linked

        // A disconnected drive can be missing when Poppy starts.
        watcher.start()
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data([1]).write(to: folder.appendingPathComponent("Existing.dmg"))
        try await eventually("Folder did not reconnect") { changes > 0 }
        precondition(detected.isEmpty, "Initial contents should not trigger install prompts")

        // Cancellation of the old event source must not close the new descriptor.
        watcher.start()
        watcher.start()
        try await Task.sleep(for: .milliseconds(100))
        try Data([2]).write(to: folder.appendingPathComponent("New.dmg"))
        try await eventually("Watcher stopped responding after a restart") { detected == ["New.dmg"] }

        let previousChanges = changes
        try files.moveItem(at: folder, to: root.appendingPathComponent("Old", isDirectory: true))
        try await eventually("Watcher did not notice a moved folder") { changes > previousChanges }
        let afterMove = changes
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data([3]).write(to: folder.appendingPathComponent("During outage.dmg"))
        try await eventually("Watcher missed a file created before reconnecting") {
            changes > afterMove && detected == ["New.dmg", "During outage.dmg"]
        }
        try Data([3]).write(to: folder.appendingPathComponent("After move.dmg"))
        try await eventually("Installer missed after folder recreation") {
            detected == ["New.dmg", "During outage.dmg", "After move.dmg"]
        }

        // When the original directory is restored, a manual retry must not re-prompt for
        // existing files. Only additions made while it was away should produce new prompts.
        let saved = root.appendingPathComponent("Saved", isDirectory: true)
        let beforeRetry = changes
        try files.moveItem(at: folder, to: saved)
        try await eventually("Watcher did not notice the second outage") { changes > beforeRetry }
        try Data([7]).write(to: saved.appendingPathComponent("During retry.dmg"))
        try files.moveItem(at: saved, to: folder)
        watcher.retryIfDisconnected()
        try await eventually("Explicit retry lost a new file or re-prompted for an old one") {
            detected == ["New.dmg", "During outage.dmg", "After move.dmg", "During retry.dmg"]
        }

        try files.createDirectory(at: folder.appendingPathComponent("Folder.dmg"), withIntermediateDirectories: false)
        try Data([6]).write(to: folder.appendingPathComponent("File.app"))
        try files.createSymbolicLink(
            at: folder.appendingPathComponent("Link.dmg"),
            withDestinationURL: folder.appendingPathComponent("After move.dmg")
        )

        // Leave a failed ZIP read waiting to retry, then switch away from this watcher.
        try Data([4]).write(to: folder.appendingPathComponent("Incomplete.zip"))
        try await eventually("ZIP inspection did not run") {
            log.contains { $0.contains("Zip inspection failed") }
        }
        watcher.stop()
        let stoppedCount = log.count
        try Data([5]).write(to: folder.appendingPathComponent("Ignored.dmg"))
        try await Task.sleep(for: .milliseconds(1_200))
        precondition(log.count == stoppedCount, "A stopped watcher retried a stale ZIP")
        precondition(detected == ["New.dmg", "During outage.dmg", "After move.dmg", "During retry.dmg"])
    }

    private static func checkPendingBundleSchedule() {
        var schedule = DownloadsWatcher.PendingBundleSchedule()
        var now = ContinuousClock.now
        precondition(schedule.isDue(at: now))
        for delay in [4, 8, 15, 30, 60, 120, 120] {
            schedule.confirmed(at: now)
            // Frequent unrelated file arrivals can keep the shared timer short.
            for seconds in 1..<delay {
                precondition(!schedule.isDue(at: now.advanced(by: .seconds(seconds))))
            }
            precondition(DownloadsWatcher.PendingBundleSchedule().isDue(at: now))
            now = now.advanced(by: .seconds(delay))
            precondition(schedule.isDue(at: now), "A long-lived prompt stopped checking for edits")
        }
    }

    private static func checkStalledSchedule(in root: URL) {
        var files = DownloadsWatcher.StalledSchedule()
        var mixed = DownloadsWatcher.StalledSchedule()
        // Pending apps should not force expensive checks on unrelated, idle archives.
        for _ in 0..<8 {
            var elapsed = 0
            while true {
                precondition((1...2).contains(mixed.delay), "A delayed executable inherited the file backoff")
                elapsed += mixed.delay
                let checksFiles = mixed.beginCheck().allFiles
                mixed.advance(needsScan: false, pendingApps: true)
                if checksFiles { break }
            }
            precondition(elapsed == files.delay, "A pending app changed the archive retry interval")
            let checksFiles = files.beginCheck().allFiles
            precondition(checksFiles)
            files.advance(needsScan: false, pendingApps: false)
        }

        // Check the actual time left, not the original interval, before restarting a sleep.
        let prompt = DownloadsWatcher.StalledSchedule.prompt
        let incoming = root.appendingPathComponent("Recent.dmg")
        let now = ContinuousClock.now
        let deadline = files.beginSleep(at: now)
        var almostDue = files
        let tooLate = almostDue.shouldRestartForArrival(incoming, at: deadline.advanced(by: .seconds(-1)))
        precondition(!tooLate && almostDue.delay == files.delay)
        let restart = files.shouldRestartForArrival(incoming, at: now)
        let restartAgain = files.shouldRestartForArrival(incoming, at: now)
        precondition(restart && !restartAgain && files.delay == prompt)

        // A download joining after the snapshot gets a prompt check without resetting older files.
        var duringCheck = DownloadsWatcher.StalledSchedule()
        let first = duringCheck.beginCheck()
        let cancelActive = duringCheck.shouldRestartForArrival(incoming)
        duringCheck.advance(needsScan: false, pendingApps: false)
        precondition(first.allFiles && !cancelActive && duringCheck.delay == prompt)
        let followUp = duringCheck.beginCheck()
        precondition(!followUp.allFiles && followUp.arrivals == [incoming])

        // A regular download joining an app-only sleep does not force a full archive scan.
        _ = files.beginCheck()
        files.advance(needsScan: false, pendingApps: true)
        _ = files.beginSleep(at: now)
        let restartShortSleep = files.shouldRestartForArrival(incoming, at: now)
        let brief = files.beginCheck()
        precondition(!restartShortSleep && !brief.allFiles && brief.arrivals == [incoming])
        files.advance(needsScan: false, pendingApps: true)
        let due = files.beginCheck()
        precondition(due.allFiles && due.arrivals.isEmpty)
    }

    private static func checkNewStall(in root: URL) async throws {
        let folder = root.appendingPathComponent("Backoff", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let prompt = Duration.seconds(DownloadsWatcher.StalledSchedule.prompt)
        var sleeping = false
        var restarted = false
        var detected: [String] = []
        let watcher = DownloadsWatcher(
            downloadsURL: folder,
            stalledSleep: { deadline in
                let remaining = ContinuousClock.now.duration(to: deadline)
                // Skip the initial short waits. Once the older download has backed off, use
                // real sleeps so only cancellation by a new arrival can prompt an early check.
                if !sleeping && remaining <= prompt * 2 { return }
                if sleeping && remaining <= prompt { restarted = true }
                sleeping = true
                try await Task.sleep(until: deadline)
            },
            onDetected: { url, _ in detected.append(url.lastPathComponent) }
        )
        watcher.start()
        defer { watcher.stop() }

        try Data().write(to: folder.appendingPathComponent("Old.dmg"))
        try await eventually("Old download never reached the long retry") { sleeping }
        let recent = folder.appendingPathComponent("Recent.dmg")
        try Data().write(to: recent)
        try await eventually("A new stall did not restart the long retry") { restarted }
        let writer = try FileHandle(forWritingTo: recent)
        try writer.write(contentsOf: Data([1]))
        try writer.close()
        try await eventually("The recent download was missed") { detected == ["Recent.dmg"] }
    }

    private static func checkWakeReconciliation(in root: URL) async throws {
        let files = FileManager.default
        let first = root.appendingPathComponent("Volume one", isDirectory: true)
        let second = root.appendingPathComponent("Volume two", isDirectory: true)
        let original = first.appendingPathComponent("Downloads", isDirectory: true)
        let replacement = second.appendingPathComponent("Downloads", isDirectory: true)
        try files.createDirectory(at: original, withIntermediateDirectories: true)
        try files.createDirectory(at: replacement, withIntermediateDirectories: true)
        let link = root.appendingPathComponent("Mounted", isDirectory: false)
        try files.createSymbolicLink(at: link, withDestinationURL: first)
        var detected: [String] = []
        var log: [String] = []
        let watcher = DownloadsWatcher(
            downloadsURL: link.appendingPathComponent("Downloads", isDirectory: true),
            onDetected: { url, _ in detected.append(url.lastPathComponent) },
            onLog: { log.append($0) }
        )
        watcher.start()
        defer { watcher.stop() }

        let handled = original.appendingPathComponent("Handled.dmg")
        try Data([1]).write(to: handled)
        try await eventually("No initial detection") { detected == ["Handled.dmg"] }

        // Swap an ancestor without renaming or deleting the directory the source is watching.
        // Retain a handled inode in both folders to catch duplicate prompts on reconnection.
        try files.linkItem(at: handled, to: replacement.appendingPathComponent("Handled.dmg"))
        try Data([2]).write(to: replacement.appendingPathComponent("During sleep.dmg"))
        try files.removeItem(at: link)
        try files.createSymbolicLink(at: link, withDestinationURL: second)
        watcher.reconcileAfterWake()
        watcher.reconcileAfterWake()
        try await eventually("Missed the replacement folder or prompted twice") {
            detected == ["Handled.dmg", "During sleep.dmg"]
        }
        try Data([3]).write(to: replacement.appendingPathComponent("After wake.dmg"))
        try await eventually("The watcher was still attached to the old directory") {
            detected == ["Handled.dmg", "During sleep.dmg", "After wake.dmg"]
        }

        try files.removeItem(at: link)
        watcher.reconcileAfterWake()
        try await eventually("Missing folder was not scheduled for retry") {
            log.contains { $0.contains("Waiting for watcher folder") }
        }
        try Data([4]).write(to: replacement.appendingPathComponent("Remounted.dmg"))
        try files.createSymbolicLink(at: link, withDestinationURL: second)
        watcher.reconcileAfterWake()
        try await eventually("Wake did not recover from a missing mount") {
            detected == ["Handled.dmg", "During sleep.dmg", "After wake.dmg", "Remounted.dmg"]
        }

        // A late wake callback must never reactivate a stopped watcher.
        watcher.reconcileAfterWake()
        watcher.stop()
        let count = log.count
        watcher.reconcileAfterWake()
        try Data([5]).write(to: replacement.appendingPathComponent("Stopped.dmg"))
        try await Task.sleep(for: .milliseconds(200))
        precondition(log.count == count && detected.count == 4)
    }

    private static func checkUnreadableReconnect(in root: URL) async throws {
        let files = FileManager.default
        let folder = root.appendingPathComponent("Read failure", isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
        let handled = folder.appendingPathComponent("Handled.dmg")
        var detected: [String] = []
        var changes = 0
        var waiting = 0
        let watcher = DownloadsWatcher(
            downloadsURL: folder,
            onDetected: { url, _ in detected.append(url.lastPathComponent) },
            onChanged: { changes += 1 },
            onLog: { if $0.contains("Waiting for watcher folder") { waiting += 1 } }
        )
        watcher.start()
        defer { watcher.stop() }
        try Data([1]).write(to: handled)
        try await eventually("No first detection") { detected == ["Handled.dmg"] }

        let unfinished = folder.appendingPathComponent("Pending.dmg")
        try Data().write(to: unfinished)
        try await eventually("The pending download was not seen") { changes >= 2 }
        let notifications = changes
        // A directory can still open for events when its contents cannot be listed.
        try files.setAttributes([.posixPermissions: 0o100], ofItemAtPath: folder.path)
        watcher.reconcileAfterWake()
        try await eventually("Failed folder read did not enter backoff") { waiting == 1 }
        try await Task.sleep(for: .milliseconds(350))
        precondition(changes == notifications && waiting == 1, "An unreadable folder was treated as empty")

        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        try Data([2]).write(to: unfinished)
        try Data([3]).write(to: folder.appendingPathComponent("While away.dmg"))
        try await eventually("Recovery lost a download or repeated the old prompt") {
            detected.sorted() == ["Handled.dmg", "Pending.dmg", "While away.dmg"]
        }
    }

    private static func checkInaccessibleSeed(in root: URL) async throws {
        let files = FileManager.default
        let folder = root.appendingPathComponent("Restricted", isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
        let old = folder.appendingPathComponent("Preexisting.dmg")
        let fresh = folder.appendingPathComponent("Immediate.dmg")
        try Data([1]).write(to: old)
        var detected: [String] = []
        var snapshots: [InstallerFileSnapshot] = []
        let watcher = DownloadsWatcher(
            downloadsURL: folder,
            onDetected: { url, version in
                detected.append(url.lastPathComponent)
                snapshots.append(version.file)
            }
        )
        defer { watcher.stop() }

        // The directory allows listing file names, but denies metadata lookups.
        try files.setAttributes([.posixPermissions: 0o400], ofItemAtPath: folder.path)
        do {
            _ = try InstallerFileSnapshot.readIfPresent(at: old)
            throw NSError(domain: "Expected a metadata access failure", code: 1)
        } catch let error as POSIXError {
            precondition(error.code == .EACCES || error.code == .EPERM)
        }
        watcher.start()
        // Restore access before the first registration scan. The unknown item is old, but
        // a different file created immediately after start must still produce a prompt.
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        let missing = try InstallerFileSnapshot.readIfPresent(at: fresh)
        precondition(missing == nil)
        try Data([2]).write(to: fresh)
        try await eventually("A restricted startup missed the immediate download") { detected.contains("Immediate.dmg") }

        // The unresolved marker applies only until the first readable snapshot.
        try Data([3]).write(to: old, options: .atomic)
        let replacement = InstallerFileSnapshot.read(at: old)
        try await eventually("A later replacement was not detected") { snapshots.last == replacement }
        precondition(detected == ["Immediate.dmg", "Preexisting.dmg"])
    }

    private static func checkPartialRead(in root: URL) async throws {
        let files = FileManager.default
        let folder = root.appendingPathComponent("Partial", isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        let denied = root.appendingPathComponent("Access blocked")
        let existing = folder.appendingPathComponent("Existing.dmg")
        let delayed = folder.appendingPathComponent("Delayed.dmg")
        let available = folder.appendingPathComponent("Readable.dmg")
        let restricted = [existing.lastPathComponent, delayed.lastPathComponent]
        try Data([1]).write(to: existing)
        try Data().write(to: denied)
        var detected: [String] = []
        var changes = 0
        var reconnects = 0
        let watcher = DownloadsWatcher(
            downloadsURL: folder,
            readEntry: { url in
                if restricted.contains(url.lastPathComponent), FileManager.default.fileExists(atPath: denied.path) {
                    throw POSIXError(.EACCES)
                }
                return try InstallerFileSnapshot.readIfPresent(at: url)
            },
            onDetected: { url, _ in detected.append(url.lastPathComponent) },
            onChanged: { changes += 1 },
            onLog: { if $0.contains("Reconnected") || $0.contains("Waiting for watcher") { reconnects += 1 } }
        )
        watcher.start()
        defer { watcher.stop() }
        try Data([2]).write(to: delayed)
        try Data([3]).write(to: available)
        try await eventually("One unreadable entry blocked unrelated downloads") { detected == ["Readable.dmg"] }
        precondition(changes > 0 && reconnects == 0)
        let previousChanges = changes

        // The marker is outside the watched directory. Only the targeted retry can observe
        // restored access. The startup identity must stay suppressed while the new file resumes.
        try files.removeItem(at: denied)
        try await eventually("Restoring access did not deliver the new item or repeated an old prompt") {
            detected == ["Readable.dmg", "Delayed.dmg"] && changes > previousChanges
        }
        // Once handled, both entries can lose access again without prompting twice.
        try Data().write(to: denied)
        try Data([4]).write(to: folder.appendingPathComponent("Other.dmg"))
        try await eventually("A later metadata failure blocked a live folder") {
            detected == ["Readable.dmg", "Delayed.dmg", "Other.dmg"]
        }
        let partialChanges = changes
        try files.removeItem(at: denied)
        try await eventually("Recovered files did not refresh the list") { changes > partialChanges }
        try Data([5]).write(to: existing, options: .atomic)
        try await eventually("A recovered file prompted twice or missed its replacement") {
            detected == ["Readable.dmg", "Delayed.dmg", "Other.dmg", "Existing.dmg"]
        }

        // A read failure during active monitoring must preserve the last known
        // version so a same-name replacement can receive its own decision.
        guard let pending = InstallerFileSnapshot.read(at: delayed) else {
            preconditionFailure("Missing active approval fixture")
        }
        watcher.monitorPendingApproval(at: delayed, version: InstallerVersion(file: pending, contents: nil))
        let beforeDenial = changes
        try Data().write(to: denied)
        watcher.reconcileAfterWake()
        try await eventually("Missing unreadable scan of a pending approval") { changes > beforeDenial }
        try Data([6]).write(to: delayed, options: .atomic)
        try files.removeItem(at: denied)
        watcher.reconcileAfterWake()
        try await eventually("A temporary read failure suppressed a replacement") {
            detected == ["Readable.dmg", "Delayed.dmg", "Other.dmg", "Existing.dmg", "Delayed.dmg"]
        }
        precondition(reconnects == 0)
    }

    private static func checkLinkedWatchFolder(in root: URL) async throws {
        let files = FileManager.default
        let target = root.appendingPathComponent("Target", isDirectory: true)
        let nested = target.appendingPathComponent("Nested", isDirectory: true)
        let link = root.appendingPathComponent("Selected % folder", isDirectory: true)
        try files.createDirectory(at: nested, withIntermediateDirectories: true)
        try files.createSymbolicLink(at: link, withDestinationURL: target)
        try Data([1]).write(to: target.appendingPathComponent("Existing.dmg"))
        try Data([2]).write(to: target.appendingPathComponent(".Hidden.zip"))
        try files.createSymbolicLink(
            at: target.appendingPathComponent("Alias.dmg"),
            withDestinationURL: target.appendingPathComponent("Existing.dmg")
        )

        let names = try InstallerFileSnapshot.contentsOfDirectory(at: link, includingPropertiesForKeys: [.fileSizeKey])
        precondition(names.map(\.lastPathComponent).sorted() == ["Alias.dmg", "Existing.dmg", "Nested"])
        precondition(names.allSatisfy { $0.deletingLastPathComponent().path == link.path })
        precondition(names.first { $0.lastPathComponent == "Nested" }?.hasDirectoryPath == true)
        let existing = names.first { $0.lastPathComponent == "Existing.dmg" }
        let metadata = try existing?.resourceValues(forKeys: [.fileSizeKey])
        precondition(metadata?.fileSize == 1)
        precondition(InstallableKind.recognized(at: link.appendingPathComponent("Alias.dmg")) == nil)
        let nestedLink = link.appendingPathComponent("Nested", isDirectory: true)
        try Data([3]).write(to: nested.appendingPathComponent("Inside.dmg"))
        let children = try InstallerFileSnapshot.contentsOfDirectory(at: nestedLink)
        precondition(children.first?.path == nestedLink.appendingPathComponent("Inside.dmg").path)

        var detected: [String] = []
        let watcher = DownloadsWatcher(
            downloadsURL: link, onDetected: { url, _ in detected.append(url.path) }
        )
        watcher.start()
        defer { watcher.stop() }
        let name = "Résumé [1] #25%.DMG"
        try Data([4]).write(to: target.appendingPathComponent(name))
        try await eventually("A new file in a linked watch folder was missed or lost its selected path") {
            detected == [link.appendingPathComponent(name).path]
        }
        try Data([5]).write(to: target.appendingPathComponent("Second.dmg"))
        try await eventually("The linked folder stopped receiving events") {
            detected == [link.appendingPathComponent(name).path, link.appendingPathComponent("Second.dmg").path]
        }
    }

    private static func checkFileSnapshots(in root: URL) throws {
        let files = FileManager.default
        let disk = root.appendingPathComponent("Sample.DMG")
        let archive = root.appendingPathComponent("Sample.zip")
        let app = root.appendingPathComponent("Sample.app", isDirectory: true)
        try files.createDirectory(at: app, withIntermediateDirectories: false)
        try Data([1]).write(to: archive)
        try Data([2]).write(to: disk)
        precondition(InstallableKind.recognized(at: disk) == .diskImage)
        precondition(InstallableKind.recognized(at: archive) == .zipArchive)
        precondition(InstallableKind.recognized(at: app) == .appBundle)

        let link = root.appendingPathComponent("Shortcut.app", isDirectory: true)
        try files.createSymbolicLink(at: link, withDestinationURL: app)
        for url in [link, URL(fileURLWithPath: link.path + "/"), URL(fileURLWithPath: link.path + "//")] {
            precondition(InstallerFileSnapshot.read(at: url)?.isDirectory == false)
            precondition(InstallableKind.recognized(at: url) == nil)
        }

        // Keep the same URL with prefetched metadata through a write and an atomic replacement.
        let cached = try files.contentsOfDirectory(at: root, includingPropertiesForKeys: [.fileSizeKey])
            .first { $0.lastPathComponent == disk.lastPathComponent }!
        let original = InstallerFileSnapshot.read(at: cached)!
        let handle = try FileHandle(forWritingTo: disk)
        try handle.write(contentsOf: Data([1, 2, 3]))
        try handle.close()
        let written = InstallerFileSnapshot.read(at: cached)!
        precondition(original.size == 1 && written.size == 3 && original.identity == written.identity)
        try Data([4, 5, 6]).write(to: disk, options: .atomic)
        let replaced = InstallerFileSnapshot.read(at: cached)!
        precondition(written.identity != replaced.identity && written.size == replaced.size)
    }

    private static func checkStartupGrowth(in root: URL) async throws {
        let folder = root.appendingPathComponent("Startup growth", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let empty = folder.appendingPathComponent("Empty.dmg")
        let partial = folder.appendingPathComponent("Partial.dmg")
        try Data().write(to: empty)
        try Data([1]).write(to: partial)
        var detected: [String] = []
        var changes = 0
        let watcher = DownloadsWatcher(
            downloadsURL: folder,
            onDetected: { url, _ in detected.append(url.lastPathComponent) },
            onChanged: { changes += 1 }
        )
        watcher.start()
        defer { watcher.stop() }

        // Do not yield before both writes. They are part of the first registered scan.
        for url in [empty, partial] {
            let original = InstallerFileSnapshot.read(at: url)!
            try Data([1, 2, 3]).write(to: url)
            precondition(InstallerFileSnapshot.read(at: url)?.identity == original.identity)
        }
        try await eventually("Growth before watcher registration left stale list metadata") { changes == 1 }
        watcher.reconcileAfterWake()
        try Data([4]).write(to: folder.appendingPathComponent("New.dmg"))
        try await eventually("Missed a later download after a startup refresh") { detected.contains("New.dmg") }
        precondition(detected == ["New.dmg"] && changes == 2, "Startup growth caused a prompt or redundant refresh")
    }

    private static func checkStartupAndBatch(in root: URL) async throws {
        let files = FileManager.default
        let folder = root.appendingPathComponent("Startup", isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        let existing = folder.appendingPathComponent("Déjà vu.DMG")
        let replacement = folder.appendingPathComponent("Replaced.dmg")
        let reused = folder.appendingPathComponent("Reused.dmg")
        try Data([1]).write(to: existing)
        try Data([2]).write(to: replacement)
        try Data([3]).write(to: reused)
        let originalIdentity = InstallerFileSnapshot.read(at: reused)!.identity

        let document = root.appendingPathComponent("Document.txt")
        let archive = root.appendingPathComponent("Document.zip")
        try Data("fixture".utf8).write(to: document)
        let result = try await Shell.run("/usr/bin/ditto", arguments: ["-c", "-k", document.path, archive.path])
        precondition(result.status == 0)
        var detected: [String] = []
        var changes = 0
        var ignored = 0
        let watcher = DownloadsWatcher(
            downloadsURL: folder,
            onDetected: { url, _ in detected.append(url.lastPathComponent) },
            onChanged: { changes += 1 },
            onLog: { if $0.contains("Zip ignored") { ignored += 1 } }
        )
        watcher.start()
        defer { watcher.stop() }

        // Do not yield after start: these files precede the first dispatch source callback.
        try Data([3]).write(to: replacement, options: .atomic)
        try Data([4]).write(to: folder.appendingPathComponent("Immediate.dmg"))
        // Simulate a reused inode deterministically by changing only the birth time.
        try files.setAttributes([.creationDate: Date(timeIntervalSince1970: 1_700_000_000)], ofItemAtPath: reused.path)
        let newIdentity = InstallerFileSnapshot.read(at: reused)!.identity
        precondition(newIdentity.inode == originalIdentity.inode && newIdentity != originalIdentity)
        for index in 0..<12 {
            try files.copyItem(at: archive, to: folder.appendingPathComponent("Document-\(index).zip"))
        }
        try await eventually("Missed files added immediately at startup or detected a preexisting item") {
            detected.sorted() == ["Immediate.dmg", "Replaced.dmg", "Reused.dmg"] && ignored == 12
        }
        // Allow a registration scan plus one coalesced event batch. Each ignored ZIP must stay quiet.
        precondition((1...2).contains(changes), "The startup batch caused excessive list refreshes")
    }

    private static func checkLinkedExecutable(in root: URL) async throws {
        let files = FileManager.default
        let app = root.appendingPathComponent("Linked.app", isDirectory: true)
        let binaries = app.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try files.createDirectory(at: binaries, withIntermediateDirectories: true)
        let info = ["CFBundleExecutable": "Link", "CFBundlePackageType": "APPL"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: app.appendingPathComponent("Contents/Info.plist"))
        let link = binaries.appendingPathComponent("Link")
        let target = binaries.appendingPathComponent("Actual")
        try files.createSymbolicLink(atPath: link.path, withDestinationPath: target.lastPathComponent)
        let dangling = await DownloadsWatcher.PendingComponent.observe(in: app)
        try Data().write(to: target)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: target.path)
        precondition(dangling.contains { $0.changed(in: app) })

        let pending = await DownloadsWatcher.PendingComponent.observe(in: app)
        let originalLink = InstallerFileSnapshot.read(at: link)
        precondition(!pending.contains { $0.changed(in: app) } && AppBundleMetadata.executableURL(in: app) == nil)
        let writer = try FileHandle(forWritingTo: target)
        try writer.write(contentsOf: Data([1]))
        try writer.close()
        precondition(InstallerFileSnapshot.read(at: link) == originalLink)
        precondition(pending.contains { $0.changed(in: app) }, "A write through an executable link was missed")
        precondition(AppBundleMetadata.executableURL(in: app) == target.resolvingSymlinksInPath())

        // An external target must neither resume the download nor make the bundle installable.
        let external = root.appendingPathComponent("External")
        let complete = await DownloadsWatcher.PendingComponent.observe(in: app)
        try files.removeItem(at: link)
        try files.createSymbolicLink(at: link, withDestinationURL: external)
        precondition(complete.contains { $0.changed(in: app) })
        let outside = await DownloadsWatcher.PendingComponent.observe(in: app)
        try files.copyItem(at: target, to: external)
        try Data([2, 3]).write(to: external)
        precondition(!outside.contains { $0.changed(in: app) } && AppBundleMetadata.executableURL(in: app) == nil)
    }

    private static func checkReadiness(in root: URL) async throws {
        let files = FileManager.default
        let folder = root.appendingPathComponent("Readiness", isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        var detected: [String] = []
        var failedReads = 0
        let watcher = DownloadsWatcher(
            downloadsURL: folder,
            onDetected: { url, _ in detected.append(url.lastPathComponent) },
            onLog: { if $0.contains("Zip inspection failed") { failedReads += 1 } }
        )
        watcher.start()
        defer { watcher.stop() }

        let disk = folder.appendingPathComponent("Growing.dmg")
        let archive = folder.appendingPathComponent("Growing.zip")
        let app = folder.appendingPathComponent("Growing.app", isDirectory: true)
        try Data().write(to: disk)
        try Data([1]).write(to: archive)
        let contents = app.appendingPathComponent("Contents", isDirectory: true)
        let binaries = contents.appendingPathComponent("MacOS", isDirectory: true)
        try files.createDirectory(at: binaries, withIntermediateDirectories: true)
        let info = ["CFBundleExecutable": "Fixture", "CFBundlePackageType": "APPL"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        let executable = binaries.appendingPathComponent("Fixture")
        try Data().write(to: executable)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        let originalApp = InstallerFileSnapshot.read(at: app)
        let originalBinaries = InstallerFileSnapshot.read(at: binaries)
        try await eventually("No failed read of incomplete ZIP") { failedReads > 0 }
        precondition(detected.isEmpty, "Empty, incomplete or unreadable files should not trigger prompts")

        // File writes are not directory events. The watcher must check fresh sizes until they settle.
        let writer = try FileHandle(forWritingTo: disk)
        for _ in 0..<6 {
            try writer.write(contentsOf: Data([2]))
            try await Task.sleep(for: .milliseconds(220))
        }
        try writer.close()
        precondition(detected.isEmpty, "Detected a growing download")
        try await eventually("Missed the completed download") { detected == ["Growing.dmg"] }
        try Data(repeating: 3, count: 6).write(to: disk, options: .atomic)
        // Replace it again during the first observation window. Only the final file can be detected.
        try await Task.sleep(for: .milliseconds(250))
        try Data(repeating: 4, count: 6).write(to: disk, options: .atomic)
        try await eventually("Missed an equal-size replacement") {
            detected == ["Growing.dmg", "Growing.dmg"]
        }

        // The executable can stay empty until long after the parent directories are copied.
        // Resuming it in place triggers no directory event and must still produce one prompt.
        let executableWriter = try FileHandle(forWritingTo: executable)
        try executableWriter.write(contentsOf: Data([1]))
        try executableWriter.close()
        precondition(InstallerFileSnapshot.read(at: app) == originalApp)
        precondition(InstallerFileSnapshot.read(at: binaries) == originalBinaries)
        let fixture = root.appendingPathComponent("Fixture.zip")
        let result = try await Shell.run(
            "/usr/bin/ditto",
            arguments: ["-c", "-k", "--keepParent", app.path, fixture.path]
        )
        precondition(result.status == 0)
        precondition(failedReads == 2, "Unchanged ZIP data was repeatedly inspected")
        let zipWriter = try FileHandle(forWritingTo: archive)
        try zipWriter.write(contentsOf: Data(contentsOf: fixture))
        try zipWriter.close()
        try await eventually("Missed a finished app bundle or repaired ZIP") {
            detected.sorted() == ["Growing.app", "Growing.dmg", "Growing.dmg", "Growing.zip"]
        }

        // An in-place repair can preserve both size and modification date.
        let paused = folder.appendingPathComponent("Paused.zip")
        let valid = try Data(contentsOf: fixture)
        try Data(repeating: 0, count: valid.count).write(to: paused)
        let originalDate = InstallerFileSnapshot.read(at: paused)!.modificationDate
        try await eventually("ZIP did not enter stalled monitoring") { failedReads == 4 }
        let pausedWriter = try FileHandle(forWritingTo: paused)
        try pausedWriter.write(contentsOf: valid)
        try pausedWriter.close()
        try files.setAttributes([.modificationDate: originalDate], ofItemAtPath: paused.path)
        try await eventually("Missed an in-place ZIP repair") { detected.last == "Paused.zip" }

        // A file that disappears before the stability check must never trigger an install.
        let transient = folder.appendingPathComponent("Transient.dmg")
        try Data([1]).write(to: transient)
        try await Task.sleep(for: .milliseconds(250))
        try files.removeItem(at: transient)
        try await Task.sleep(for: .seconds(1))
        precondition(detected.count == 5, "Stale or duplicate prompt")
    }

    private static func checkNestedBundleCopy(in root: URL) async throws {
        let files = FileManager.default
        let folder = root.appendingPathComponent("Bundle copy", isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        var detected: [String] = []
        let watcher = DownloadsWatcher(downloadsURL: folder, onDetected: { url, _ in detected.append(url.lastPathComponent) })
        watcher.start()
        defer { watcher.stop() }

        // The executable and shallow directory structure can be complete long before the resources.
        let contents = folder.appendingPathComponent("Copy.app/Contents", isDirectory: true)
        let executable = contents.appendingPathComponent("MacOS/Copy")
        let data = contents.appendingPathComponent("Frameworks/Plugin.framework/Versions/A/Resources/Asset")
        try files.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        try files.createDirectory(at: data.deletingLastPathComponent(), withIntermediateDirectories: true)
        let info = ["CFBundleExecutable": "Copy", "CFBundlePackageType": "APPL"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        try Data([1]).write(to: executable)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        try Data().write(to: data)
        let writer = try FileHandle(forWritingTo: data)
        for _ in 0..<8 {
            try writer.write(contentsOf: Data([2]))
            try await Task.sleep(for: .milliseconds(200))
        }
        try writer.close()
        precondition(detected.isEmpty, "Prompted while a framework resource was still being copied")
        try await eventually("Did not detect the completed app") { detected == ["Copy.app"] }

        // The root, executable and shallow directories can all look complete while a deep
        // directory is temporarily unreadable. Two failed walks do not prove the app is stable.
        let second = folder.appendingPathComponent("Retry.app", isDirectory: true)
        try files.copyItem(at: contents.deletingLastPathComponent(), to: second)
        let blocked = second.appendingPathComponent("Contents/Frameworks/Plugin.framework/Versions/A/Resources")
        try files.setAttributes([.posixPermissions: 0], ofItemAtPath: blocked.path)
        defer { try? files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: blocked.path) }
        try await Task.sleep(for: .milliseconds(1_300))
        precondition(detected == ["Copy.app"], "Prompted for an unreadable app")

        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: blocked.path)
        let lateFile = blocked.appendingPathComponent("Asset")
        let shallow = InstallerFileSnapshot.read(at: second)
        let lateWriter = try FileHandle(forWritingTo: lateFile)
        for _ in 0..<7 {
            try lateWriter.write(contentsOf: Data([3]))
            try await Task.sleep(for: .milliseconds(180))
        }
        try lateWriter.close()
        precondition(InstallerFileSnapshot.read(at: second) == shallow)
        precondition(detected == ["Copy.app"], "A late write to a deep resource was missed")
        try await eventually("A readable, completed app never recovered") { detected == ["Copy.app", "Retry.app"] }
    }

    private static func eventually(_ message: String, until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !condition() {
            guard ContinuousClock.now < deadline else {
                throw NSError(domain: "DownloadsWatcherTests", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
            }
            try await Task.sleep(for: .milliseconds(25))
        }
    }
}
