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
            attempts.withLock { $0.append(url) }
            // Only the main actor can release the move. A synchronous Trash times out.
            guard release.wait(timeout: .now() + 6) == .success else {
                blocked.withLock { $0 = true }
                throw CocoaError(.fileWriteUnknown)
            }
            guard scenario == .diskImage || scenario == .zip else { throw CocoaError(.fileWriteNoPermission) }
            try FileManager.default.moveItem(at: url, to: moved)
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
        // A delayed watcher detection may arrive after Delete was clicked.
        store.handleDetectedInstallable(item.url, inspected: item.snapshot, approvalBehavior: .autoInstall(afterSeconds: 1))
        guard let original = store.currentJob, !deletion.isCancelled else {
            throw Failure(description: "A late detection cancelled deletion or lost the prompt")
        }
        let fromRow = scenario == .installNow || scenario == .declined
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
        case .switchFolder:
            store.setWatchedFolder(root)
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
        case .switchFolder:
            guard store.currentJob == nil, deletion.isCancelled else { throw Failure(description: "Folder switch lost") }
        case .held, .changed:
            break
        }
        guard reads.withLock({ $0 }) == (scenario == .redisplayed ? 1 : 0) else {
            throw Failure(description: "Unexpected install attempt for \(scenario)")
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
        await store.cleanup(item)?.value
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
