import Foundation
import Synchronization

@main
struct ArchiveDeletionTests {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    private nonisolated enum Scenario: CaseIterable, Sendable {
        case diskImage, zip, retry, manual, installNow, optOut, nextPrompt, redisplayed
        case switchFolder, changed, rewritten, replaced, declined, held
        case destinationAuto, destinationManual, roundTrip, linked, linkedAuto, cancelledBeforeRoundTrip
        case replacementHide, replacedHidden, deleteHidden, superseded, hiddenAgain
        case deleteAfterTimer, deleteAfterManual, deleteViaLink

        var replacesSource: Bool { self == .replacementHide || self == .replacedHidden || changesCheck }
        var startsHidden: Bool { self == .replacedHidden || self == .deleteHidden || changesCheck }
        var changesCheck: Bool { self == .superseded || self == .hiddenAgain }
    }

    static func main() async {
        do {
            let suite = "PoppyArchiveDeletion-\(UUID())"
            let files = FileManager.default
            let root = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(suite, isDirectory: true)
            try files.createDirectory(at: root, withIntermediateDirectories: false)
            defer { try? files.removeItem(at: root) }
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set(root.appendingPathComponent("Install").path, forKey: "installFolderPath")
            defaults.set(false, forKey: DeleteAfterInstall.storageKey)
            for scenario in Scenario.allCases {
                try await run(scenario, in: root, defaults: defaults)
            }
        } catch {
            print(error)
            exit(1)
        }
    }

    private static func run(_ scenario: Scenario, in root: URL, defaults: UserDefaults) async throws {
        let files = FileManager.default
        let folder = root.appendingPathComponent("\(scenario)", isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        let other = folder.appendingPathComponent("Other.dmg")
        try Data([1]).write(to: other)
        let target = folder.appendingPathComponent(scenario == .zip ? "Test.zip" : "Test.dmg")
        if scenario == .zip {
            let bundle = root.appendingPathComponent("Sample.app", isDirectory: true)
            let metadata = bundle.appendingPathComponent("Contents/Info.plist")
            try files.createDirectory(at: metadata.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("inert".utf8).write(to: metadata)
            let zip = try await Shell.run("/usr/bin/ditto", arguments: ["-ck", "--keepParent", bundle.path, target.path])
            guard zip.status == 0 else { throw Failure(description: "Failed to build private ZIP") }
        } else {
            try Data([2]).write(to: target)
        }
        defaults.set(folder.path, forKey: "watchedFolderPath")
        defaults.set(true, forKey: AutoInstallDetectedApplications.storageKey)
        let release = DispatchSemaphore(value: 0)
        let attempts = Mutex<[URL]>([])
        let blocked = Mutex(false)
        let reads = Mutex(0)
        let images = DiskImageService(temporaryDirectory: root) { _, _ in
            reads.withLock { $0 += 1 }
            throw InstallServiceError.missingFile(target)
        }
        let installer = InstallService(diskImages: images, runningAppURLs: { [] })
        let moved = root.appendingPathComponent("Removed-\(scenario)")
        let store = InstallStore(defaults: defaults, modelContext: nil, installer: installer) { url in
            if scenario.replacesSource { try FileManager.default.moveItem(at: url, to: moved) }
            let count = attempts.withLock {
                $0.append(url)
                return $0.count
            }
            // A manual action can cancel verification, so another Delete may be a fresh request.
            guard count == 1 else { throw CocoaError(.fileWriteNoPermission) }
            // Only the main actor can release the move. A synchronous Trash times out.
            guard release.wait(timeout: .now() + 6) == .success else {
                blocked.withLock { $0 = true }
                throw CocoaError(.fileWriteUnknown)
            }
            switch scenario {
            case .diskImage, .zip, .destinationAuto, .destinationManual, .roundTrip, .linked, .linkedAuto, .deleteHidden:
                try FileManager.default.moveItem(at: url, to: moved)
            case .replacementHide, .replacedHidden, .superseded, .hiddenAgain: break
            default: throw CocoaError(.fileWriteNoPermission)
            }
        }
        defer {
            release.signal()
            _ = store.cancelForTermination()
        }
        store.setWatchedFolder(folder)
        try await wait("Missing Ready \(scenario) archive") { store.readyItems.count == 2 }
        guard let item = store.readyItems.first(where: { $0.url.lastPathComponent == target.lastPathComponent }),
              let second = store.readyItems.first(where: { $0.url.lastPathComponent == other.lastPathComponent }) else {
            throw Failure(description: "Missing fixture for \(scenario)")
        }
        if scenario == .held {
            try await checkCoordination(store, item: item)
            guard attempts.withLock({ $0.isEmpty }) else { throw Failure(description: "Deleted a busy archive") }
            return
        }
        if scenario.startsHidden {
            store.hide(item)
            await store.folderScan?.value
        }
        guard let deletion = store.cleanup(item), store.cleanup(item) == deletion else {
            throw Failure(description: "Delete blocked or submitted duplicate work for \(scenario)")
        }
        if scenario == .changed {
            // The worker cannot start until after this actor yields.
            try Data([2, 3]).write(to: target)
            await deletion.value
            await store.folderScan?.value
            guard attempts.withLock({ $0.isEmpty }), store.records.isEmpty,
                  store.readyItems.contains(where: { $0.id == item.id && $0.snapshot != item.snapshot }) else {
                throw Failure(description: "In-place changes escaped verification")
            }
            return
        }
        try await wait("The \(scenario) worker did not reach Trash") { !attempts.withLock { $0.isEmpty } }
        guard !blocked.withLock({ $0 }), attempts.withLock({ $0 }) == [item.url] else {
            throw Failure(description: "Delete stalled the main actor or ran twice for \(scenario)")
        }
        switch scenario {
        case .destinationAuto, .destinationManual, .roundTrip, .linked, .linkedAuto:
            try await actAfterFolderChange(scenario, store: store, item: item, folder: folder, root: root)
            release.signal()
            await deletion.value
            guard store.currentJob == nil, reads.withLock({ $0 }) == 0, store.records.first?.result == .success else {
                throw Failure(description: "An old approval outlived deletion for \(scenario)")
            }
            return
        case .superseded, .hiddenAgain:
            // The old hidden item has moved, but its success has not reached the store.
            try Data([5]).write(to: target)
            store.setWatchedFolder(folder)
            await store.folderScan?.value
            guard let new = store.hiddenInstallableItems.first(where: { $0.url == item.url }), new.id != item.id else {
                throw Failure(description: "Missing replacement with an inherited hide")
            }
            if scenario == .superseded {
                guard let next = store.cleanup(new), next != deletion else {
                    throw Failure(description: "A new Delete did not supersede the old check")
                }
                next.cancel()
                release.signal()
                await next.value
            } else {
                store.unhide(new)
                await store.folderScan?.value
                store.handleDetectedInstallable(new.url, inspected: new.snapshot)
                store.hide(new)
                release.signal()
            }
            await deletion.value
            store.setWatchedFolder(folder)
            await store.folderScan?.value
            let rows = scenario == .hiddenAgain ? store.hiddenInstallableItems : store.readyItems
            guard deletion.isCancelled, store.records.first?.result == .success, rows.contains(new) else {
                throw Failure(description: "An old move lost the correct Hide state for \(scenario)")
            }
            return
        case .replacementHide, .replacedHidden, .deleteHidden:
            if scenario.replacesSource {
                // An intervening read may already have pruned the original hide.
                if scenario.startsHidden {
                    store.setWatchedFolder(folder)
                    await store.folderScan?.value
                }
                try Data([3]).write(to: target)
                store.setWatchedFolder(folder)
                await store.folderScan?.value
                guard let new = store.readyItems.first(where: { $0.url == item.url }), new.id != item.id else {
                    throw Failure(description: "Missing same-name replacement")
                }
                store.hide(new)
            }
            store.setWatchedFolder(root)
            release.signal()
            await deletion.value
            if scenario == .deleteHidden { try Data([4]).write(to: target) }
            store.setWatchedFolder(folder)
            await store.folderScan?.value
            let rows = scenario.replacesSource ? store.hiddenInstallableItems : store.readyItems
            guard rows.contains(where: { $0.url == item.url && $0.id != item.id }) else {
                throw Failure(description: "Old deletion changed the replacement visibility for \(scenario)")
            }
            return
        default: break
        }
        let selected: InstallableItem
        if scenario == .deleteViaLink {
            let link = root.appendingPathComponent("Delete alias", isDirectory: true)
            try files.createSymbolicLink(at: link, withDestinationURL: folder)
            store.setWatchedFolder(link)
            await store.folderScan?.value
            guard let linked = store.readyItems.first(where: { $0.snapshot == item.snapshot }) else {
                throw Failure(description: "Missing linked row")
            }
            selected = linked
        } else {
            selected = item
        }
        // A delayed watcher detection may arrive after Delete was clicked.
        store.handleDetectedInstallable(
            selected.url, inspected: item.snapshot, approvalBehavior: .autoInstall(afterSeconds: 1)
        )
        guard let original = store.currentJob, deletion.isCancelled == (scenario == .deleteViaLink) else {
            throw Failure(description: "A late detection cancelled deletion or lost the prompt")
        }
        if scenario == .deleteAfterTimer || scenario == .deleteAfterManual || scenario == .deleteViaLink {
            store.approveCurrentInstall(automatically: scenario != .deleteAfterManual)
            guard let next = store.cleanup(selected) else { throw Failure(description: "Second Delete was rejected") }
            release.signal()
            await deletion.value
            await next.value
            guard store.currentJob == original, reads.withLock({ $0 }) == 0, store.records.first?.result == .failed else {
                throw Failure(description: "A failed Delete replayed the earlier approval for \(scenario)")
            }
            return
        }
        let fromRow = scenario == .installNow || scenario == .declined || scenario == .cancelledBeforeRoundTrip
        if fromRow {
            store.installNow(item)
        } else {
            store.approveCurrentInstall(automatically: scenario != .manual)
        }
        guard store.currentJob == original, deletion.isCancelled == (scenario == .manual || fromRow) else {
            throw Failure(description: "Install raced an in-progress move for \(scenario)")
        }
        switch scenario {
        case .declined:
            store.cancelCurrentInstall()
        case .optOut:
            defaults.set(false, forKey: AutoInstallDetectedApplications.storageKey)
        case .nextPrompt:
            store.handleDetectedInstallable(second.url)
            guard store.cleanup(second) == nil else { throw Failure(description: "Deleted a queued approval") }
            store.cancelCurrentInstall()
        case .redisplayed:
            store.installNow(second)
            try await wait("The unrelated installer never reached its test reader") {
                if case .failed = store.currentJob?.state { return true }
                return false
            }
            store.dismissCurrentJob()
            guard store.currentJob == original else { throw Failure(description: "Prompt did not return") }
        case .rewritten, .replaced:
            try Data([2, 3]).write(to: target, options: scenario == .replaced ? .atomic : [])
        case .switchFolder, .cancelledBeforeRoundTrip:
            store.setWatchedFolder(root)
            if scenario == .cancelledBeforeRoundTrip {
                store.setWatchedFolder(folder)
                await store.folderScan?.value
            }
        default:
            break
        }
        release.signal()
        await deletion.value
        switch scenario {
        case .diskImage, .zip:
            guard store.currentJob == nil, store.records.count == 1, store.records.first?.result == .success,
                  files.fileExists(atPath: moved.path), !files.fileExists(atPath: target.path),
                  !store.readyItems.contains(item), attempts.withLock({ $0.count }) == 1 else {
                throw Failure(description: "Lost or duplicated a successful deletion for \(scenario)")
            }
        case .manual, .installNow, .retry:
            try await wait("A failed move swallowed the \(scenario) action") {
                if case .failed = store.currentJob?.state { return true }
                return false
            }
            guard reads.withLock({ $0 }) == 1 else { throw Failure(description: "Incorrect install count") }
            return
        case .optOut, .redisplayed:
            guard store.currentJob == original else { throw Failure(description: "Replayed a stale countdown") }
        case .nextPrompt:
            guard store.currentJob?.sourceURL == second.url, store.currentJob?.state == .awaitingApproval else {
                throw Failure(description: "Applied a stale countdown to the next prompt")
            }
        case .declined:
            guard store.currentJob == nil else { throw Failure(description: "A declined deferred Install started again") }
        case .rewritten, .replaced:
            guard store.currentJob == nil else { throw Failure(description: "Transferred a delayed approval") }
        case .switchFolder, .cancelledBeforeRoundTrip:
            guard store.currentJob == nil, deletion.isCancelled else { throw Failure(description: "Folder switch lost") }
        default:
            break
        }
        guard reads.withLock({ $0 }) == (scenario == .redisplayed ? 1 : 0) else {
            throw Failure(description: "Unexpected install attempt for \(scenario)")
        }
    }

    private static func actAfterFolderChange(
        _ scenario: Scenario, store: InstallStore, item: InstallableItem, folder: URL, root: URL
    ) async throws {
        let fromDestination = scenario == .destinationAuto || scenario == .destinationManual
        if fromDestination {
            store.handleDetectedInstallable(item.url, approvalBehavior: .autoInstall(afterSeconds: 1))
            store.setInstallFolder(root.appendingPathComponent("New destination", isDirectory: true))
        } else if scenario == .roundTrip {
            store.setWatchedFolder(root)
            store.setWatchedFolder(folder)
        } else {
            let link = root.appendingPathComponent("Alias-\(scenario)", isDirectory: true)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder)
            store.setWatchedFolder(link)
        }
        await store.folderScan?.value
        guard let row = store.readyItems.first(where: { $0.snapshot == item.snapshot }) else {
            throw Failure(description: "The selected folder lost the original file")
        }
        if scenario == .linkedAuto {
            store.handleDetectedInstallable(row.url, approvalBehavior: .autoInstall(afterSeconds: 1))
        }
        let prompt = store.currentJob
        if fromDestination || scenario == .linkedAuto {
            guard prompt?.state == .awaitingApproval else { throw Failure(description: "Missing prompt") }
            store.approveCurrentInstall(automatically: scenario != .destinationManual)
        } else {
            store.installNow(row)
        }
        guard store.currentJob == prompt else {
            throw Failure(description: "A folder switch let Install race a move for \(scenario)")
        }
    }

    private static func checkCoordination(_ store: InstallStore, item: InstallableItem) async throws {
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let held = Mutex(false)
        let setHeld: @Sendable (Bool) -> Void = { value in held.withLock { $0 = value } }
        DispatchQueue.global().async {
            let reader = NSFileCoordinator(filePresenter: nil)
            reader.coordinate(readingItemAt: item.url, options: [], error: nil) { _ in
                setHeld(true)
                _ = release.wait(timeout: .now() + 12)
                setHeld(false)
            }
        }
        try await wait("The test reader was not granted access") { held.withLock { $0 } }
        guard let cancelled = store.cleanup(item) else { throw Failure(description: "No pending deletion") }
        store.hide(item)
        await cancelled.value
        await store.folderScan?.value
        guard cancelled.isCancelled, store.hiddenInstallableItems.contains(item), store.records.isEmpty else {
            throw Failure(description: "Hide did not supersede a pending deletion")
        }
        store.unhide(item)
        await store.folderScan?.value
        guard let deletion = store.cleanup(item) else { throw Failure(description: "No second deletion") }
        store.handleDetectedInstallable(item.url, approvalBehavior: .autoInstall(afterSeconds: 1))
        let pending = store.currentJob
        store.approveCurrentInstall(automatically: true)
        guard store.cleanup(item) == deletion else { throw Failure(description: "A repeated Delete ran twice") }
        await deletion.value
        guard pending?.state == .awaitingApproval, store.currentJob == pending else {
            throw Failure(description: "A busy timeout replayed the countdown preceding a second Delete")
        }
        guard held.withLock({ $0 }), store.records.first?.result == .failed,
              store.records.first?.detail.contains("busy") == true, store.readyItems.contains(item) else {
            throw Failure(description: "Busy-file timeout deleted the archive or removed its row")
        }
    }

    private static func wait(_ message: String, until done: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !done() {
            guard .now < deadline else { throw Failure(description: message) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
