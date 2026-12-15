import AppKit
import Combine
import Foundation
import SwiftData
import Synchronization

@MainActor
final class InstallStore: ObservableObject {
    private static let watchedFolderPathKey = "watchedFolderPath"
    private static let installFolderPathKey = "installFolderPath"
    private static let hiddenInstallablePathsKey = "hiddenInstallablePaths"
    private static let configuredHiddenPathsKey = "hiddenPathsUseConfiguredFolder"
    private static let pendingHiddenPathsKey = "pendingHiddenPathMigration"

    private enum CleanupAction {
        case approve(UUID, automatically: Bool)
        case install(InstallableItem), hide(InstallableItem), unhide(InstallableItem)
    }

    private struct CleanupCheck {
        let id: UUID
        let item: InstallableItem
        let task: Task<Void, Never>
    }

    @Published private(set) var currentJob: InstallJob? {
        didSet {
            if simulatedJob != nil { simulatedJob = nil }
            if oldValue?.id != currentJob?.id || currentJob?.state != .awaitingApproval {
                interruptedCountdownID = nil
            }
            // Returning to a queued prompt starts a fresh countdown.
            if let oldValue, oldValue.id != currentJob?.id,
               let source = oldValue.sourceVersion?.file, case .approve? = cleanupRetries[source]?.action {
                cleanupRetries[source] = nil
            }
        }
    }
    @Published private(set) var simulatedJob: InstallJob?
    @Published private(set) var installableItems: [InstallableItem] = []
    @Published private(set) var hiddenInstallableItems: [InstallableItem] = []
    @Published private(set) var installedRecordItems: [AppItem] = []
    @Published private(set) var debugAppItems: [AppItem] = []
    @Published private(set) var diagnosticLogEntries: [DiagnosticLogEntry] = []
    @Published var records: [InstallRecord] = []
    @Published var isWatching = false
    @Published private(set) var watchedFolderURL: URL
    @Published private(set) var installFolderURL: URL

    private var isTerminating = false
    private var queuedJobs: [InstallJob] = []
    private var activeInstallTask: Task<Void, Never>?
    private var activeInstallJobID: UUID?
    private var watcher: DownloadsWatcher?
    private var resumingBundleApprovals = Set<UUID>()
    private var interruptedCountdownID: UUID?
    private var manualSelections = [URL: InstallerFileSnapshot.Identity]()
    private var hiddenInstallablePaths: Set<String>
    private var legacyHiddenPaths: (folder: URL, paths: [String])?
    private var zipInstallableCache = [URL: ZipInstallableCacheEntry]()
    private var zipInspections = [URL: ZipInspection]()
    private var metadataRefreshTask: Task<Void, Never>?
    private(set) var folderScan: Task<Void, Never>?
    private(set) var applicationScan: Task<Void, Never>?
    private var applicationIdentities = [InstallerInventory.Destination: InstallerFileSnapshot.Identity]()
    private var needsFolderScan = false
    private let cleanupVerifier = CleanupVerifier()
    private var cleanupChecks = [URL: CleanupCheck]()
    private var cleanupRetries = [InstallerFileSnapshot: (id: UUID, action: CleanupAction)]()
    // A committed move can outlive the current check at a reused path.
    private var cleanupHiddenPaths = [UUID: String]()
    private var discardCurrentRead = false
    private let maxInstallReadinessStableRetries = 5
    private let readinessClock: any Clock<Duration>
    private let modelContext: ModelContext?
    private let defaults: UserDefaults
    private let installer: InstallService
    private let trashInstaller: @Sendable (URL) throws -> Void

    private var detectedInstallApprovalBehavior: InstallJob.ApprovalBehavior {
        if defaults.bool(forKey: AutoInstallDetectedApplications.storageKey) {
            return .autoInstall(afterSeconds: AutoInstallDetectedApplications.delaySeconds)
        }

        return .manual
    }

    static var defaultWatchedFolderURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true)
    }

    static var defaultInstallFolderURL: URL {
        URL(fileURLWithPath: "/Applications", isDirectory: true)
    }

    var defaultWatchedFolderURL: URL { Self.defaultWatchedFolderURL }
    var defaultInstallFolderURL: URL { Self.defaultInstallFolderURL }

    convenience init() {
        self.init(defaults: .standard, modelContext: Self.makeModelContext())
    }

    init(
        defaults: UserDefaults,
        modelContext: ModelContext?,
        installer: InstallService = InstallService(),
        readinessClock: any Clock<Duration> = ContinuousClock(),
        trashInstaller: @escaping @Sendable (URL) throws -> Void = {
            try FileManager.default.trashItem(at: $0, resultingItemURL: nil)
        }
    ) {
        self.defaults = defaults
        self.modelContext = modelContext
        self.installer = installer
        self.readinessClock = readinessClock
        self.trashInstaller = trashInstaller

        if let storedPath = defaults.string(forKey: Self.watchedFolderPathKey), !storedPath.isEmpty {
            watchedFolderURL = URL(fileURLWithPath: storedPath, isDirectory: true)
        } else {
            watchedFolderURL = Self.defaultWatchedFolderURL
        }

        if let storedPath = defaults.string(forKey: Self.installFolderPathKey), !storedPath.isEmpty {
            installFolderURL = URL(fileURLWithPath: storedPath, isDirectory: true)
        } else {
            installFolderURL = Self.defaultInstallFolderURL
        }

        hiddenInstallablePaths = Set(defaults.stringArray(forKey: Self.hiddenInstallablePathsKey) ?? [])
        if !defaults.bool(forKey: Self.configuredHiddenPathsKey) {
            if let pending = defaults.dictionary(forKey: Self.pendingHiddenPathsKey),
               let path = pending["folder"] as? String, path.hasPrefix("/"),
               let paths = pending["paths"] as? [String] {
                legacyHiddenPaths = (URL(fileURLWithPath: path, isDirectory: true), paths)
            } else if !hiddenInstallablePaths.isEmpty {
                legacyHiddenPaths = (watchedFolderURL, hiddenInstallablePaths.sorted())
            }
        }
        records = Self.loadRecords(from: modelContext)
    }

    func start(atLaunch: Bool = false) {
        guard !isTerminating, watcher == nil else { return }
        scanWatchedFolder()
        watcher = DownloadsWatcher(
            downloadsURL: watchedFolderURL,
            onDetected: { [weak self] sourceURL, version in
                self?.didDetectInstaller(sourceURL, inspected: version.file, contents: version.contents)
            },
            onPendingBundleChange: { [weak self] url, version in
                self?.invalidatePendingBundle(at: url, version: version)
            },
            onChanged: { [weak self] in
                self?.removeJobsForMissingInstallers()
                self?.scanWatchedFolder(afterFileEvent: true)
            },
            onLog: { [weak self] message in
                self?.addDiagnosticLog(message)
            }
        )
        watcher?.start(preparingInBackground: atLaunch)
        // A pending download otherwise looks like an ordinary startup file.
        removeJobsForMissingInstallers(resuming: true)
        isWatching = true
    }

    private func monitorPendingApproval(_ job: InstallJob, resuming: Bool = false, waitingForAccess: Bool = false) {
        guard job.monitorsSourceChanges, job.state == .awaitingApproval, let version = job.sourceVersion else { return }
        if resuming && job.kind == .appBundle {
            // The root alone cannot tell us if the bundle changed while paused.
            // Use the first inventory already in flight to establish the baseline.
            resumingBundleApprovals.insert(job.id)
            return
        }
        watcher?.monitorPendingApproval(at: job.sourceURL, version: version, waitingForAccess: waitingForAccess)
    }

    private func resumeBundleApprovals(using inventory: InstallerInventory) {
        guard !resumingBundleApprovals.isEmpty else { return }
        defer { resumingBundleApprovals.removeAll() }
        var versions = [URL: InstallerVersion]()
        for item in inventory.items where item.kind == .appBundle {
            versions[item.url] = InstallerVersion(file: item.snapshot, contents: item.bundleFingerprint)
        }
        func stale(_ job: InstallJob) -> Bool {
            guard resumingBundleApprovals.contains(job.id), job.state == .awaitingApproval else { return false }
            guard let version = versions[job.sourceURL] else {
                // An unreadable nested directory can omit a bundle from the inventory.
                // Recheck just this app until its version can be confirmed.
                monitorPendingApproval(job, waitingForAccess: true)
                return false
            }
            guard version == job.sourceVersion else { return true }
            monitorPendingApproval(job)
            return false
        }
        queuedJobs.removeAll { stale($0) }
        if let currentJob, stale(currentJob) { advanceToNextJob() }
    }

    func reconcileWatcherAfterWake() {
        watcher?.reconcileAfterWake()
    }

    func stop() {
        addDiagnosticLog("Stopping watcher")
        watcher?.stop()
        watcher = nil
        resumingBundleApprovals.removeAll()
        manualSelections.removeAll()
        isWatching = false
    }

    /// Drop pending approvals before cancelling so a finishing install cannot
    /// advance to another queued app while AppKit waits for cleanup.
    func cancelForTermination() -> Task<Void, Never>? {
        guard !isTerminating else { return activeInstallTask }
        isTerminating = true
        stop()
        queuedJobs.removeAll()
        currentJob = nil
        cancelFolderScan()
        cancelCleanupChecks()
        discardMissingZipInspections(keeping: [])
        activeInstallTask?.cancel()
        return activeInstallTask
    }

    func chooseWatchedFolder() {
        let panel = NSOpenPanel()
        panel.title = "Choose Watch Folder"
        panel.message = "Poppy will watch this folder for app installers."
        panel.prompt = "Use Folder"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = watchedFolderURL

        presentFolderPanel(panel) { [weak self] response in
            guard response == .OK, let folderURL = panel.url else {
                return
            }

            Task { @MainActor in
                self?.setWatchedFolder(folderURL)
            }
        }
    }

    func setWatchedFolder(_ folderURL: URL) {
        guard watchedFolderURL.standardizedFileURL != folderURL.standardizedFileURL else {
            // Retry an unavailable folder immediately without interrupting a healthy watcher.
            watcher?.retryIfDisconnected()
            removeJobsForMissingInstallers()
            scanWatchedFolder()
            return
        }
        // The original folder may be offline or its first scan unfinished.
        // Retain the old names separately from future hides in other folders.
        if let pending = legacyHiddenPaths, pending.folder == watchedFolderURL {
            defaults.set(
                ["folder": pending.folder.path, "paths": pending.paths],
                forKey: Self.pendingHiddenPathsKey
            )
        }
        let wasWatching = isWatching
        stop()
        cancelFolderScan()
        cancelCleanupChecks()
        discardMissingZipInspections(keeping: [])
        installableItems = []
        hiddenInstallableItems = []
        watchedFolderURL = folderURL
        defaults.set(folderURL.path, forKey: Self.watchedFolderPathKey)
        queuedJobs.removeAll()
        currentJob = nil
        // The cancelled task clears the active install when it actually stops, so nothing overlaps with it.
        activeInstallTask?.cancel()
        if wasWatching {
            start()
        } else {
            scanWatchedFolder()
        }
    }

    func chooseInstallFolder() {
        let panel = NSOpenPanel()
        panel.title = "Choose Install Folder"
        panel.message = "Installed apps will be copied into this folder."
        panel.prompt = "Use Folder"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = installFolderURL

        presentFolderPanel(panel) { [weak self] response in
            guard response == .OK, let folderURL = panel.url else {
                return
            }

            Task { @MainActor in
                self?.setInstallFolder(folderURL)
            }
        }
    }

    func setInstallFolder(_ folderURL: URL) {
        cancelFolderScan()
        cancelCleanupChecks()
        installFolderURL = folderURL
        defaults.set(folderURL.path, forKey: Self.installFolderPathKey)
        if watchesInstallFolder {
            for job in queuedJobs where job.kind == .appBundle {
                watcher?.stopMonitoringApproval(at: job.sourceURL)
            }
            queuedJobs.removeAll { $0.kind == .appBundle }
            if let currentJob, currentJob.kind == .appBundle, currentJob.state == .awaitingApproval {
                watcher?.stopMonitoringApproval(at: currentJob.sourceURL)
                advanceToNextJob()
            }
        }
        scanWatchedFolder()
    }

    private var watchesInstallFolder: Bool {
        InstallerInventory.sameDirectory(watchedFolderURL, installFolderURL)
    }

    func resetWatchedFolder() {
        setWatchedFolder(defaultWatchedFolderURL)
    }

    func resetInstallFolder() {
        setInstallFolder(defaultInstallFolderURL)
    }

    func openWatchedFolder() {
        NSWorkspace.shared.open(watchedFolderURL)
    }

    func openInstallFolder() {
        NSWorkspace.shared.open(installFolderURL)
    }

    private func presentFolderPanel(_ panel: NSOpenPanel, completion: @escaping (NSApplication.ModalResponse) -> Void) {
        NSApp.activate(ignoringOtherApps: true)
        panel.begin(completionHandler: completion)
    }

    func promptForLatestInstallableInWatchedFolder() {
        guard !isTerminating else { return }
        guard
            let urls = try? InstallerFileSnapshot.contentsOfDirectory(
                at: watchedFolderURL, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey]
            )
        else {
            return
        }

        let includeAppBundles = !watchesInstallFolder
        let latestInstallable = urls
            .filter { shouldShowInstallable($0, includeAppBundles: includeAppBundles) && !isHiddenInstallable($0) }
            .sorted {
                let lhsDate = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let rhsDate = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return lhsDate > rhsDate
            }
            .first

        if let latestInstallable {
            scanWatchedFolder()
            handleDetectedInstallable(latestInstallable)
        }
    }

    func approveCurrentInstall(automatically: Bool = false) {
        guard let job = currentJob, job.state == .awaitingApproval, activeInstallJobID == nil else { return }
        if automatically {
            guard case .autoInstall = job.approvalBehavior,
                  defaults.bool(forKey: AutoInstallDetectedApplications.storageKey) else { return }
        }
        if deferDuringCleanup(
            at: job.sourceURL, matching: job.sourceVersion?.file, then: .approve(job.id, automatically: automatically)
        ) { return }
        switch pendingVersion(of: job) {
        case .unavailable:
            // The panel's one-shot timer has finished. Never replay an approval
            // after access returns. A verified download gets a new countdown.
            if automatically {
                interruptedCountdownID = job.id
                scanWatchedFolder()
            }
            return
        case .stale:
            advanceToNextJob()
            scanWatchedFolder()
            return
        case .current:
            watcher?.stopMonitoringApproval(at: job.sourceURL)
            install(job: job)
        }
    }

    private func restartInterruptedCountdown(using inventory: InstallerInventory) {
        guard let id = interruptedCountdownID, let job = currentJob, job.id == id,
              let version = job.sourceVersion, job.state == .awaitingApproval else { return }
        guard defaults.bool(forKey: AutoInstallDetectedApplications.storageKey) else {
            interruptedCountdownID = nil
            return
        }
        guard watcher != nil, pendingVersion(of: job) == .current,
              inventory.items.contains(where: {
                  $0.url == job.sourceURL && $0.snapshot == version.file && $0.bundleFingerprint == version.contents
              }) else { return }
        // Give the panel a fresh identity so delayed actions from the old timer
        // cannot bypass the new cancellation window.
        currentJob = InstallJob(
            sourceURL: job.sourceURL, sourceVersion: version, kind: job.kind,
            appName: job.appName, state: .awaitingApproval, approvalBehavior: job.approvalBehavior,
            monitorsSourceChanges: job.monitorsSourceChanges
        )
    }

    func installNow(_ item: InstallableItem) {
        let sourceURL = item.url
        guard isCurrentItem(item) else { return }
        removeJobsForMissingInstallers()
        guard !(isInstalling(sourceURL) && currentJob?.sourceIdentity == item.snapshot.identity),
              !isQueuedToInstall(item) else { return }
        if deferDuringCleanup(at: sourceURL, matching: item.snapshot, then: .install(item)) { return }
        watcher?.stopMonitoringApproval(at: sourceURL)
        if watcher != nil { manualSelections[sourceURL] = item.snapshot.identity }
        if isHiddenInstallable(sourceURL) {
            removeHiddenInstallable(sourceURL)
            scheduleMetadataRefresh()
        }
        queuedJobs.removeAll { $0.sourceURL == sourceURL }
        let job = InstallJob(
            sourceURL: sourceURL,
            sourceVersion: InstallerVersion(file: item.snapshot, contents: item.bundleFingerprint),
            appName: nil,
            state: .awaitingApproval,
            approvalBehavior: .startImmediately
        )

        if activeInstallJobID != nil {
            // Wait for the running install instead of cancelling it.
            let insertIndex = queuedJobs.firstIndex { $0.approvalBehavior != .startImmediately } ?? queuedJobs.endIndex
            queuedJobs.insert(job, at: insertIndex)
            addDiagnosticLog("Queued install for \(sourceURL.lastPathComponent)")
            showProgress(for: job, step: "Waiting to install")
            return
        }

        if let currentJob, currentJob.state == .awaitingApproval, currentJob.sourceURL != sourceURL {
            // Show the pending approval again once this install finishes.
            queuedJobs.insert(currentJob, at: 0)
        }
        install(job: job)
    }

    @discardableResult
    func cleanup(_ item: InstallableItem) -> Task<Void, Never>? {
        guard isCurrentItem(item), !isInstalling(item.url),
              !queuedJobs.contains(where: {
                  $0.sourceURL == item.url && $0.sourceIdentity == item.snapshot.identity
              }) else { return nil }
        guard item.kind != .appBundle || item.bundleFingerprint != nil else { return nil }
        if case .installed(let appURL, _) = item.status {
            // Open can follow updates with the same bundle ID. Cleanup must
            // still match the exact directory verified for the selected row.
            guard let current = InstallerFileSnapshot.read(at: appURL), current.isDirectory,
                  current.identity != item.snapshot.identity, current.identity == item.installedIdentity else {
                scanWatchedFolder()
                return nil
            }
        }

        // A later Delete supersedes any action waiting on this file, even via a folder alias.
        cleanupRetries[item.snapshot] = nil
        if let check = cleanupChecks[item.url] {
            if check.item == item, !check.task.isCancelled { return check.task }
            check.task.cancel()
        }
        // Compare and move within one coordinated write, without a trip
        // back through the main actor between those two operations.
        let id = UUID()
        // Standardizing the URL after the move can give a different path.
        if isHiddenInstallable(item.url) { cleanupHiddenPaths[id] = item.url.standardizedFileURL.path }
        let check = Task { [weak self, cleanupVerifier, trashInstaller] in
            let result = await cleanupVerifier.remove(item, using: trashInstaller)
            guard let self else { return }
            // A cancellation may race a completed move. Record the actual
            // outcome without clearing a newer check for the same path.
            let current = self.cleanupChecks[item.url]?.id == id
            if current { self.cleanupChecks[item.url] = nil }
            let retry = self.cleanupRetries[item.snapshot]?.id == id
                ? self.cleanupRetries.removeValue(forKey: item.snapshot)?.action : nil
            let hiddenPath = self.cleanupHiddenPaths.removeValue(forKey: id)
            if let result {
                self.finishCleanup(item, hiddenPath: hiddenPath, result: result)
                if case .success = result { return }
            } else if !Task.isCancelled {
                self.addDiagnosticLog("Skipped cleanup after the installer or installed app changed: \(item.url.lastPathComponent)")
                self.scanWatchedFolder()
            }
            guard current else { return }
            switch retry {
            case .approve(let id, let automatically):
                if self.currentJob?.id == id { self.approveCurrentInstall(automatically: automatically) }
            case .install(let item): self.installNow(item)
            case .hide(let item): self.hide(item)
            case .unhide(let item): self.unhide(item)
            case nil: break
            }
        }
        cleanupChecks[item.url] = CleanupCheck(id: id, item: item, task: check)
        return check
    }

    // The folder can be reselected through a symlink during a move.
    private func cleanupCheck(at url: URL, matching snapshot: InstallerFileSnapshot?) -> CleanupCheck? {
        guard !cleanupChecks.isEmpty, let snapshot else { return nil }
        if let check = cleanupChecks[url], check.item.snapshot == snapshot { return check }
        return cleanupChecks.values.first { $0.item.snapshot == snapshot }
    }

    // Cancellation stops a pending verification but cannot undo a move once
    // granted. Revalidate the latest action only after that worker has stopped.
    private func deferDuringCleanup(
        at url: URL, matching snapshot: InstallerFileSnapshot?, then action: CleanupAction
    ) -> Bool {
        guard let check = cleanupCheck(at: url, matching: snapshot) else { return false }
        let source = check.item.snapshot
        // A countdown must not cancel an explicit Delete or override a later choice.
        if case .approve(_, true) = action {
            if cleanupRetries[source] == nil { cleanupRetries[source] = (check.id, action) }
        } else {
            cleanupRetries[source] = (check.id, action)
            check.task.cancel()
        }
        return true
    }

    private func cancelCleanupChecks() {
        // Discard old actions immediately. A granted move cannot be interrupted,
        // so keep its file protected until the worker reports the outcome.
        cleanupRetries.removeAll()
        for check in cleanupChecks.values { check.task.cancel() }
    }

    private func finishCleanup(_ item: InstallableItem, hiddenPath: String?, result: Result<Void, Error>) {
        switch result {
        case .success:
            discardCurrentRead = true
            if let hiddenPath, hiddenInstallablePaths.remove(hiddenPath) != nil { saveHiddenInstallablePaths() }
            removePendingJobs(for: item)
            // A new prompt may refer to the same download through another folder URL.
            if currentJob?.sourceVersion?.file == item.snapshot { removeJobsForMissingInstallers() }
            installableItems.removeAll { $0.id == item.id }
            hiddenInstallableItems.removeAll { $0.id == item.id }
            addRecord(
                appName: item.displayName,
                sourceName: item.url.lastPathComponent,
                result: .success,
                detail: "Moved installer to Trash"
            )
            scheduleMetadataRefresh()
        case .failure(let error):
            addRecord(
                appName: item.displayName,
                sourceName: item.url.lastPathComponent,
                result: .failed,
                detail: error.localizedDescription
            )
        }
    }

    func hide(_ item: InstallableItem) {
        guard isCurrentItem(item), !isInstalling(item.url), !isQueuedToInstall(item) else { return }
        if deferDuringCleanup(at: item.url, matching: item.snapshot, then: .hide(item)) { return }
        insertHiddenInstallable(item.url)
        removePendingJobs(for: item)
        scanWatchedFolder()
    }

    func unhide(_ item: InstallableItem) {
        guard isCurrentItem(item) else { return }
        if deferDuringCleanup(at: item.url, matching: item.snapshot, then: .unhide(item)) { return }
        removeHiddenInstallable(item.url)
        scanWatchedFolder()
    }

    func openApp(_ item: InstallableItem) {
        guard case .installed(let appURL, _) = item.status else { return }
        openApp(at: appURL, expectedBundleIdentifier: item.installedBundleIdentifier)
    }

    private static func launchApplication(_ url: URL) async throws {
        _ = try await NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }

    @discardableResult
    func openApp(
        at url: URL, expectedBundleIdentifier: String? = nil,
        launch: @escaping @MainActor (URL) async throws -> Void = InstallStore.launchApplication
    ) -> Task<Void, Never> {
        let identifier = expectedBundleIdentifier ?? records.first {
            $0.result == .success && $0.appURLString == url.path
        }?.bundleIdentifier
        let expected = applicationIdentities[.init(path: url.path, bundleIdentifier: identifier)]
        return Task { [weak self] in
            let app = await InstallerInventory.openableApplication(
                at: url, matching: expected, expectedBundleIdentifier: identifier
            )
            guard let self, !self.isTerminating, !Task.isCancelled else { return }
            do {
                if let app {
                    try await launch(app)
                    return
                }
                self.addDiagnosticLog("Installed app is no longer available: \(url.lastPathComponent)")
            } catch {
                self.addDiagnosticLog("Could not open \(url.lastPathComponent): \(error.localizedDescription)")
            }
            self.refreshInstalledApplications()
        }
    }

    func simulateNotification(_ state: InstallJob.State) {
        guard !isTerminating, currentJob == nil, activeInstallJobID == nil else { return }
        simulatedJob = InstallJob(
            sourceURL: watchedFolderURL.appendingPathComponent("ExampleApp-2.4.1.dmg"),
            sourceVersion: nil,
            appName: simulatedAppName(for: state),
            state: state
        )
    }

    func dismissSimulatedNotification() {
        simulatedJob = nil
    }

    func performNotificationAction(for job: InstallJob, _ action: (InstallStore) -> Void) {
        // A sample may have the same filename as a real installer. Never act on its path.
        if simulatedJob == job {
            dismissSimulatedNotification()
        } else if currentJob == job {
            action(self)
        }
    }

    func populateDebugAppItems() {
        debugAppItems = AppItem.debugSamples(
            watchedFolderURL: watchedFolderURL,
            installFolderURL: installFolderURL
        )
    }

    func clearDebugAppItems() {
        debugAppItems = []
    }

    var installingItems: [InstallableItem] {
        installableItems.filter {
            if case .installing = $0.status { return true }
            return false
        }
    }

    var readyItems: [InstallableItem] {
        installableItems.filter { $0.status == .ready }
    }

    var installedItems: [InstallableItem] {
        installableItems.filter {
            if case .installed = $0.status { return true }
            return false
        }
    }

    private func install(job: InstallJob) {
        cleanupChecks.removeValue(forKey: job.sourceURL)?.task.cancel()
        var installingJob = job
        installingJob.state = .installing("Preparing")
        installingJob.startedAt = Date()
        currentJob = installingJob
        let jobID = job.id
        activeInstallJobID = jobID
        let installDirectory = installFolderURL
        let deleteAfterInstall = DeleteAfterInstall.isEnabled(in: defaults)
        addDiagnosticLog("Starting install for \(job.sourceURL.lastPathComponent)")
        showProgress(for: installingJob, step: "Preparing")

        activeInstallTask?.cancel()
        activeInstallTask = Task {
            var shouldAdvance = false
            var didFail = false
            do {
                let result = try await installWithReadinessRetries(
                    job: installingJob,
                    installDirectory: installDirectory,
                    deleteAfterInstall: deleteAfterInstall,
                    clock: readinessClock
                )
                // A successful update replaces the destination directory we last inspected.
                applicationIdentities[.init(path: result.appURL.path, bundleIdentifier: result.bundleIdentifier)] = nil
                let appName = result.appURL.deletingPathExtension().lastPathComponent
                addDiagnosticLog("Installed \(appName)")
                for warning in result.warnings {
                    addDiagnosticLog("Install warning for \(appName): \(warning)")
                }
                updateJob(
                    jobID, appName: appName, bundleIdentifier: result.bundleIdentifier,
                    state: .installed(appURL: result.appURL, cleanup: result.sourceCleanup)
                )
                finishProgress(for: job, result: result)
                addRecord(
                    appName: appName,
                    sourceName: job.sourceURL.lastPathComponent,
                    sourceKey: result.sourceKey,
                    bundleIdentifier: result.bundleIdentifier,
                    appURL: result.appURL,
                    result: .success,
                    detail: (["Installed into \(installDirectory.path)"] + result.warnings).joined(separator: " ")
                )
                refreshInstalledApplications()
            } catch where Self.isCancellation(error) {
                finishProgress(for: job)
                addDiagnosticLog("Install cancelled for \(job.sourceURL.lastPathComponent)")
                let warning = (error as? InstallCleanupFailure)?.warning
                if let warning {
                    addDiagnosticLog("Install cleanup warning for \(job.sourceURL.lastPathComponent): \(warning)")
                }
                addRecord(
                    appName: job.displayName,
                    sourceName: job.sourceURL.lastPathComponent,
                    result: .cancelled,
                    detail: warning.map { "Install cancelled. \($0)" } ?? "Install cancelled"
                )
                shouldAdvance = currentJob?.id == jobID
            } catch {
                finishProgress(for: job)
                addDiagnosticLog("Install failed for \(job.sourceURL.lastPathComponent): \(error.localizedDescription)")
                let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                updateJob(jobID, state: .failed(notificationFailureDescription(for: error)))
                didFail = true
                addRecord(
                    appName: job.displayName,
                    sourceName: job.sourceURL.lastPathComponent,
                    result: .failed,
                    detail: message
                )
            }

            // A newer install (or a folder change) may have taken over; leave its state alone.
            guard activeInstallJobID == jobID else { return }
            activeInstallTask = nil
            activeInstallJobID = nil
            if shouldAdvance || currentJob == nil {
                advanceToNextJob()
            } else if !didFail {
                // Keep failures on screen; queued installs start once the failure is dismissed.
                startNextApprovedJobIfNeeded()
            }
            scanWatchedFolder()
        }
    }

    private func startNextApprovedJobIfNeeded() {
        discardStaleQueueHead()
        guard activeInstallJobID == nil, queuedJobs.first?.approvalBehavior == .startImmediately else { return }
        install(job: queuedJobs.removeFirst())
    }

    private static func isCancellation(_ error: Error) -> Bool {
        let cause = (error as? InstallCleanupFailure)?.cause ?? error
        if cause is CancellationError {
            return true
        }
        if case .cancelled = cause as? InstallServiceError {
            return true
        }
        return false
    }

    private func installWithReadinessRetries<C: Clock<Duration>>(
        job: InstallJob,
        installDirectory: URL,
        deleteAfterInstall: Bool,
        clock: C
    ) async throws -> InstallResult {
        // Bound the start of another attempt, never an install already in progress.
        // The first attempt counts toward the window, including time spent mounting.
        let retryDeadline = clock.now.advanced(by: .seconds(60))
        var retriesRemaining = maxInstallReadinessStableRetries
        var expectedVersion = job.sourceVersion

        func checkDeadline(_ instant: C.Instant, cause: Error) throws {
            if instant >= retryDeadline {
                addDiagnosticLog("Install retry window expired for \(job.sourceURL.lastPathComponent)")
                throw cause
            }
        }

        while true {
            do {
                try checkCancellation()
                _ = try currentSnapshot(for: job)
                return try await installer.install(
                    sourceURL: job.sourceURL,
                    kind: job.kind,
                    installDirectory: installDirectory,
                    deleteAfterInstall: deleteAfterInstall,
                    expectedSourceIdentity: job.sourceIdentity,
                    expectedVersion: expectedVersion
                ) { [weak self] message in
                    guard !Task.isCancelled else { return }
                    self?.updateJob(job.id, state: .installing(message))
                }
            } catch {
                guard shouldRetryInstallReadinessError(error) else {
                    throw error
                }

                // After a real read attempt an incomplete download can grow.
                // Every subsequent attempt must still have the original identity.
                try checkCancellation()
                guard retriesRemaining > 0 else {
                    addDiagnosticLog("Install retry limit reached for \(job.sourceURL.lastPathComponent)")
                    throw error
                }
                try checkDeadline(clock.now, cause: error)
                var unreadable = 0
                func sample() throws -> InstallerFileSnapshot? {
                    do {
                        let snapshot = try currentSnapshot(for: job)
                        unreadable = 0
                        return snapshot
                    } catch let issue as POSIXError {
                        // A permissions or I/O error cannot establish that the file went away.
                        unreadable += 1
                        guard unreadable <= maxInstallReadinessStableRetries else { throw issue }
                        addDiagnosticLog("Cannot read \(job.sourceURL.lastPathComponent): \(issue.localizedDescription)")
                        return nil
                    }
                }
                var previous = try sample()
                addDiagnosticLog("Install read failed for \(job.sourceURL.lastPathComponent): \(error.localizedDescription)")
                updateJob(job.id, state: .installing("Installer may still be downloading. Retrying in 1s"))

                // Poll metadata until the same download has settled. Changes must
                // neither trigger an expensive mount nor replenish the retry budget.
                var reportedChange = false
                while true {
                    let wake = clock.now.advanced(by: .seconds(1))
                    try checkDeadline(wake, cause: error)
                    try await clock.sleep(until: wake, tolerance: nil)
                    try checkCancellation()
                    try checkDeadline(clock.now, cause: error)
                    guard let current = try sample() else {
                        previous = nil
                        continue
                    }
                    if current == previous {
                        expectedVersion = InstallerVersion(file: current, contents: nil)
                        break
                    }
                    previous = current
                    if !reportedChange {
                        reportedChange = true
                        addDiagnosticLog("Waiting for the download to settle: \(job.sourceURL.lastPathComponent)")
                        updateJob(job.id, state: .installing("Download is still changing. Retrying install"))
                    }
                }
                retriesRemaining -= 1
            }
        }
    }

    func cancelCurrentInstall() {
        guard let job = currentJob else { return }
        if case .installing = job.state {
            activeInstallTask?.cancel()
            updateCurrentJobState(.installing("Cancelling"))
            return
        }

        // A row Install can be waiting behind an already committed move.
        // A subsequent decline of that same source takes precedence.
        if let source = job.sourceVersion?.file, case .install? = cleanupRetries[source]?.action {
            cleanupRetries[source] = nil
        }
        watcher?.stopMonitoringApproval(at: job.sourceURL)
        addRecord(
            appName: job.displayName,
            sourceName: job.sourceURL.lastPathComponent,
            result: .cancelled,
            detail: "User declined install"
        )
        advanceToNextJob()
    }

    func dismissCurrentJob() {
        guard let job = currentJob, job.state != .awaitingApproval, !isInstalling(job.sourceURL) else { return }
        advanceToNextJob()
    }

    @discardableResult
    func openInstalledApp(
        launch: @escaping @MainActor (URL) async throws -> Void = InstallStore.launchApplication
    ) -> Task<Void, Never>? {
        guard let job = currentJob, case .installed(let appURL, _) = job.state else { return nil }
        let task = openApp(at: appURL, expectedBundleIdentifier: job.installedBundleIdentifier, launch: launch)
        advanceToNextJob()
        return task
    }

    func didDetectInstaller(
        _ sourceURL: URL, inspected: InstallerFileSnapshot? = nil, contents: AppBundleFingerprint? = nil
    ) {
        guard watcher != nil else { return }
        // A quick manual install can finish and be dismissed before the watcher
        // confirms readiness. Consume only the event for that exact download.
        if let selected = manualSelections[sourceURL] {
            let current = InstallerFileSnapshot.read(at: sourceURL)
            guard inspected == nil || current == inspected else { return }
            manualSelections.removeValue(forKey: sourceURL)
            if current?.identity == selected { return }
        }
        handleDetectedInstallable(
            sourceURL, inspected: inspected, contents: contents, approvalBehavior: detectedInstallApprovalBehavior,
            monitorChanges: inspected != nil
        )
    }

    func handleDetectedInstallable(
        _ sourceURL: URL,
        inspected: InstallerFileSnapshot? = nil,
        contents: AppBundleFingerprint? = nil,
        approvalBehavior: InstallJob.ApprovalBehavior = .manual,
        monitorChanges: Bool = false
    ) {
        guard !isHiddenInstallable(sourceURL),
              let kind = InstallableKind(url: sourceURL),
              kind != .appBundle || !watchesInstallFolder,
              let snapshot = InstallerFileSnapshot.read(at: sourceURL), kind.accepts(snapshot),
              inspected == nil || inspected == snapshot else { return }
        if kind == .zipArchive, let inspected {
            // The watcher has already inspected the current archive. Its successful
            // detection also supersedes a negative list result from an incomplete download.
            zipInspections.removeValue(forKey: sourceURL)?.task.cancel()
            zipInstallableCache[sourceURL] = ZipInstallableCacheEntry(fingerprint: inspected, containsApp: true)
        } else if kind == .zipArchive {
            guard let cached = zipInstallableCache[sourceURL], cached.fingerprint == snapshot, cached.containsApp else { return }
        }
        // A nested write or an empty file filling up may not change the parent directory.
        if kind == .appBundle || !installableItems.contains(where: { $0.url == sourceURL && $0.snapshot == snapshot }) {
            scheduleMetadataRefresh()
        }
        // The watcher supplies a settled tree. Other prompt requests may use
        // the matching background inventory, never just the app directory.
        var bundle = contents
        if kind == .appBundle, bundle == nil {
            bundle = installableItems.first { $0.url == sourceURL && $0.snapshot == snapshot }?.bundleFingerprint
            guard bundle != nil else { return }
        }
        let version = InstallerVersion(file: snapshot, contents: bundle)
        queuedJobs.removeAll { $0.sourceURL == sourceURL && $0.sourceVersion != version }
        if let currentJob, currentJob.state == .awaitingApproval, currentJob.sourceURL == sourceURL,
           currentJob.sourceVersion != version {
            advanceToNextJob()
        }
        guard !isPendingOrInstalling(sourceURL, identity: snapshot.identity) else {
            addDiagnosticLog("Ignoring duplicate detection: \(sourceURL.lastPathComponent)")
            return
        }
        // A late detection of the same download must not interrupt deletion.
        if let check = cleanupChecks[sourceURL],
           check.item.snapshot != snapshot || check.item.bundleFingerprint != bundle {
            cleanupChecks.removeValue(forKey: sourceURL)?.task.cancel()
        }
        addDiagnosticLog("Queuing detected installer: \(sourceURL.lastPathComponent)")
        let job = InstallJob(
            sourceURL: sourceURL,
            sourceVersion: version,
            appName: nil,
            state: .awaitingApproval,
            approvalBehavior: approvalBehavior,
            monitorsSourceChanges: monitorChanges
        )
        if monitorChanges {
            monitorPendingApproval(job)
        } else {
            watcher?.stopMonitoringApproval(at: sourceURL)
        }
        // A folder switch clears the old prompt immediately, but its cancelled task
        // can still own the install slot. Wait until approval can actually proceed.
        if currentJob == nil && activeInstallJobID == nil {
            currentJob = job
        } else {
            queuedJobs.append(job)
        }
    }

    private func advanceToNextJob() {
        discardStaleQueueHead()
        guard !queuedJobs.isEmpty else {
            currentJob = nil
            return
        }

        let nextJob = queuedJobs.removeFirst()
        if nextJob.approvalBehavior == .startImmediately, activeInstallJobID == nil {
            install(job: nextJob)
        } else {
            currentJob = nextJob
        }
    }

    private func isPendingOrInstalling(_ sourceURL: URL, identity: InstallerFileSnapshot.Identity) -> Bool {
        if queuedJobs.contains(where: { $0.sourceURL == sourceURL && $0.sourceIdentity == identity }) {
            return true
        }
        guard let currentJob, currentJob.sourceURL == sourceURL, currentJob.sourceIdentity == identity else { return false }
        return currentJob.state == .awaitingApproval || isInstalling(sourceURL)
    }

    private func isQueuedToInstall(_ item: InstallableItem) -> Bool {
        queuedJobs.contains {
            $0.sourceURL == item.url && $0.sourceIdentity == item.snapshot.identity && $0.approvalBehavior == .startImmediately
        }
    }

    // The menu bar can keep tracking a Ready item while the main window
    // hides it, installs it, or refreshes the download in place.
    func performReadyMenuAction(for item: InstallableItem, _ action: (InstallableItem) -> Void) {
        guard item.status == .ready, installableItems.contains(item),
              !isHiddenInstallable(item.url), isCurrentItem(item) else { return }
        action(item)
    }

    private func isCurrentItem(_ item: InstallableItem) -> Bool {
        guard !isTerminating else { return false }
        guard item.kind != .appBundle || !watchesInstallFolder,
              item.url.deletingLastPathComponent().resolvingSymlinksInPath() == watchedFolderURL.resolvingSymlinksInPath(),
              InstallerFileSnapshot.read(at: item.url) == item.snapshot else {
            removeJobsForMissingInstallers()
            scanWatchedFolder()
            return false
        }
        return true
    }

    private func invalidatePendingBundle(at url: URL, version: InstallerVersion) {
        func stale(_ job: InstallJob) -> Bool {
            job.state == .awaitingApproval && job.sourceURL == url && job.sourceVersion == version
        }
        queuedJobs.removeAll { stale($0) }
        if let currentJob, stale(currentJob) { advanceToNextJob() }
        scheduleMetadataRefresh()
    }

    private enum PendingVersion { case current, stale, unavailable }

    private func pendingVersion(of job: InstallJob) -> PendingVersion {
        do {
            if let version = job.sourceVersion, try InstallerFileSnapshot.readIfPresent(at: job.sourceURL) == version.file {
                if resumingBundleApprovals.contains(job.id)
                    || watcher?.isVerifyingBundle(at: job.sourceURL, version: version) == true {
                    return .unavailable
                }
                return .current
            }
        } catch {
            // A failed lookup cannot authorize an install or prove an approval obsolete.
            if job.monitorsSourceChanges { return .unavailable }
        }
        if job.approvalBehavior == .startImmediately {
            // Queued manual installs show progress, but have no pending prompt to monitor.
            // An in-place edit may produce no folder event, even with watching enabled.
            scanWatchedFolder()
        } else {
            // A stale notification can be acted on before the next watcher check.
            watcher?.refreshPendingApproval(at: job.sourceURL)
        }
        return .stale
    }

    private func discardStaleQueueHead() {
        while let next = queuedJobs.first, pendingVersion(of: next) == .stale {
            queuedJobs.removeFirst()
        }
    }

    /// A replacement at the same path needs its own approval, even when its size is unchanged.
    private func removeJobsForMissingInstallers(resuming: Bool = false) {
        func stale(_ job: InstallJob) -> Bool {
            let version = pendingVersion(of: job)
            if resuming && version != .stale {
                monitorPendingApproval(job, resuming: version == .current, waitingForAccess: version == .unavailable)
            }
            return version == .stale
        }
        queuedJobs.removeAll { stale($0) }
        if let currentJob,
           currentJob.state == .awaitingApproval,
           stale(currentJob) {
            addDiagnosticLog("Installer moved or replaced before approval: \(currentJob.sourceURL.lastPathComponent)")
            advanceToNextJob()
        }
    }

    private func removePendingJobs(for item: InstallableItem) {
        // A completed move can be reported after a new download takes over this path.
        watcher?.stopMonitoringApproval(at: item.url, matching: item.snapshot.identity)
        queuedJobs.removeAll { $0.sourceURL == item.url && $0.sourceIdentity == item.snapshot.identity }

        guard currentJob?.sourceURL == item.url, currentJob?.sourceIdentity == item.snapshot.identity else { return }
        if case .installing = currentJob?.state {
            return
        }

        advanceToNextJob()
    }

    private func updateCurrentJobState(_ state: InstallJob.State) {
        guard let job = currentJob else { return }
        updateJob(job.id, state: state)
    }

    private func updateJob(_ jobID: UUID, state: InstallJob.State) {
        guard var job = currentJob, job.id == jobID, job.state != state else { return }
        job.state = state
        currentJob = job
        if case .installing(let step) = state {
            showProgress(for: job, step: step)
        }
    }

    private func showProgress(for job: InstallJob, step: String) {
        // The source and its metadata were already read by the folder scan. Do
        // not enumerate Downloads again for each progress callback or queued job.
        if let index = installableItems.firstIndex(where: {
            $0.url == job.sourceURL && $0.snapshot.identity == job.sourceIdentity
        }) {
            installableItems[index].status = .installing(step, startedAt: job.startedAt)
        }
    }

    private func finishProgress(for job: InstallJob, result: InstallResult? = nil) {
        // A slow folder refresh must not leave a completed row spinning.
        guard currentJob?.id == job.id, let index = installableItems.firstIndex(where: {
            $0.url == job.sourceURL && $0.snapshot.identity == job.sourceIdentity
        }) else { return }
        if result?.sourceCleanup == .trashed {
            installableItems.remove(at: index)
            return
        }
        var item = installableItems[index]
        // Read-only mounting can update an image's ctime. Only adopt the
        // version verified by the installer, never a later file at its path.
        if let result, let current = InstallerFileSnapshot.read(at: item.url),
           current.identity == item.snapshot.identity,
           result.sourceKey == current.historyKey(for: item.kind, contents: item.bundleFingerprint) {
            item.snapshot = current
            item.status = .installed(appURL: result.appURL, installedAt: Date())
            item.installedBundleIdentifier = result.bundleIdentifier
            item.installedIdentity = result.installedIdentity
        } else {
            item.status = .ready
        }
        installableItems[index] = item
    }

    private func notificationFailureDescription(for error: Error) -> String {
        let cause = (error as? InstallCleanupFailure)?.cause ?? error
        guard let installError = cause as? InstallServiceError else {
            return "Install could not finish."
        }

        switch installError {
        case .missingFile:
            return "Installer changed or moved."
        case .cancelled:
            return "Install cancelled."
        case .attachFailed, .archiveReadFailed, .archiveExtractFailed:
            return "Could not read the installer."
        case .noMountPoint, .unverifiedMount:
            return "Could not open the disk image."
        case .noAppFound:
            return "No app was found."
        case .installFolderNotWritable:
            return "Check install folder permissions."
        case .appRunning:
            return "Quit the app and try again."
        case .replaceFailed:
            return "Could not replace the existing app."
        case .copyFailed:
            return "Could not copy the app."
        }
    }

    private func shouldRetryInstallReadinessError(_ error: Error) -> Bool {
        // Don't unwrap a cleanup failure here. A retry could leave more
        // partial extractions or mounts while the first one is still present.
        guard let installError = error as? InstallServiceError else {
            return false
        }

        switch installError {
        case .attachFailed, .archiveReadFailed, .archiveExtractFailed, .noMountPoint:
            return true
        case .missingFile, .cancelled, .unverifiedMount, .noAppFound, .installFolderNotWritable,
             .appRunning, .replaceFailed, .copyFailed:
            return false
        }
    }

    private func currentSnapshot(for job: InstallJob) throws -> InstallerFileSnapshot {
        guard let file = try InstallerFileSnapshot.readIfPresent(at: job.sourceURL),
              file.identity == job.sourceIdentity, job.kind.accepts(file) else {
            throw InstallServiceError.missingFile(job.sourceURL)
        }
        return file
    }

    private func checkCancellation() throws {
        if Task.isCancelled {
            throw InstallServiceError.cancelled
        }
    }

    private func updateJob(
        _ jobID: UUID, appName: String, bundleIdentifier: String? = nil, state: InstallJob.State
    ) {
        guard var job = currentJob, job.id == jobID else { return }
        job.appName = appName
        job.installedBundleIdentifier = bundleIdentifier
        job.state = state
        currentJob = job
    }

    private func addRecord(
        appName: String, sourceName: String, sourceKey: String? = nil, bundleIdentifier: String? = nil,
        appURL: URL? = nil, result: InstallRecord.Result, detail: String
    ) {
        let record = InstallRecord(
            appName: appName,
            sourceName: sourceName,
            sourceKey: sourceKey,
            bundleIdentifier: bundleIdentifier,
            appURL: appURL,
            date: Date(),
            result: result,
            detail: detail
        )
        modelContext?.insert(record)
        do {
            try modelContext?.save()
        } catch {
            addDiagnosticLog("Could not save install record: \(error.localizedDescription)")
        }
        records.insert(record, at: 0)
    }

    func clearDiagnosticLog() {
        diagnosticLogEntries.removeAll()
    }

    private func addDiagnosticLog(_ message: String) {
        diagnosticLogEntries.insert(DiagnosticLogEntry(date: Date(), message: message), at: 0)
        if diagnosticLogEntries.count > 250 {
            diagnosticLogEntries.removeLast(diagnosticLogEntries.count - 250)
        }
    }

    private static func makeModelContext() -> ModelContext? {
        do {
            let container = try ModelContainer(for: InstallRecord.self)
            return ModelContext(container)
        } catch {
            return nil
        }
    }

    private static func loadRecords(from modelContext: ModelContext?) -> [InstallRecord] {
        guard let modelContext else {
            return []
        }

        do {
            var descriptor = FetchDescriptor<InstallRecord>(
                sortBy: [SortDescriptor(\.date, order: .reverse)]
            )
            descriptor.fetchLimit = 250
            return try modelContext.fetch(descriptor)
        } catch {
            return []
        }
    }

    /// Older directory listings resolved ancestor links. Import only immediate
    /// children of the folder selected at upgrade, once it becomes available.
    /// Keep independent settings for the physical folder and other aliases.
    private func restoreLegacyHiddenPaths() {
        guard let pending = legacyHiddenPaths, pending.folder == watchedFolderURL,
              let snapshot = InstallerFileSnapshot.read(at: watchedFolderURL) else { return }
        let folder = pending.folder
        legacyHiddenPaths = nil
        if snapshot.isDirectory {
            let selected = folder.standardizedFileURL.path
            let original = folder.deletingLastPathComponent().resolvingSymlinksInPath()
                .appendingPathComponent(folder.lastPathComponent, isDirectory: true).standardizedFileURL.path
            if original != selected {
                let additions = pending.paths.compactMap { path -> String? in
                    let old = path as NSString
                    guard old.deletingLastPathComponent == original else { return nil }
                    // Treat the child as a name only. Never resolve a link to another download.
                    return (selected as NSString).appendingPathComponent(old.lastPathComponent)
                }
                hiddenInstallablePaths.formUnion(additions)
            }
        }
        saveHiddenInstallablePaths()
    }

    private func insertHiddenInstallable(_ url: URL) {
        let path = url.standardizedFileURL.path
        // A replacement can be hidden before an earlier move reports success.
        for (id, hiddenPath) in cleanupHiddenPaths where hiddenPath == path {
            cleanupHiddenPaths[id] = nil
        }
        if hiddenInstallablePaths.insert(path).inserted {
            saveHiddenInstallablePaths()
        }
    }

    private func removeHiddenInstallable(_ url: URL) {
        if hiddenInstallablePaths.remove(url.standardizedFileURL.path) != nil {
            saveHiddenInstallablePaths()
        }
    }

    private func isHiddenInstallable(_ url: URL) -> Bool {
        // A manual prompt can beat the first background inventory.
        restoreLegacyHiddenPaths()
        return !hiddenInstallablePaths.isEmpty && hiddenInstallablePaths.contains(url.standardizedFileURL.path)
    }

    private func saveHiddenInstallablePaths() {
        defaults.set(hiddenInstallablePaths.sorted(), forKey: Self.hiddenInstallablePathsKey)
        guard legacyHiddenPaths == nil, !defaults.bool(forKey: Self.configuredHiddenPathsKey) else { return }
        // Unhiding an imported name must survive a restart.
        defaults.set(true, forKey: Self.configuredHiddenPathsKey)
        defaults.removeObject(forKey: Self.pendingHiddenPathsKey)
    }

    private var successfulInstallations: [InstallerInventory.Installation] {
        records.compactMap { record in
            guard record.result == .success, let path = record.appURLString else { return nil }
            return .init(
                id: record.id, name: record.sourceName, key: record.sourceKey,
                bundleIdentifier: record.bundleIdentifier, date: record.date, path: path
            )
        }
    }

    private func installedDestination(for item: InstallableItem) -> InstallerInventory.Destination? {
        guard case .installed(let url, _) = item.status else { return nil }
        return .init(path: url.path, bundleIdentifier: item.installedBundleIdentifier)
    }

    private var installedDestinations: [InstallerInventory.Destination] {
        installableItems.compactMap { installedDestination(for: $0) }
    }

    /// Applications can change independently of Downloads, including while
    /// watching is paused. This check never starts a watcher or enumerates Downloads.
    func refreshInstalledApplications() {
        guard !isTerminating else { return }
        applicationScan?.cancel()
        let history = successfulInstallations
        let watched = installedDestinations
        if history.isEmpty && watched.isEmpty {
            applicationScan = nil
            applicationIdentities.removeAll()
            if !installedRecordItems.isEmpty { installedRecordItems = [] }
            return
        }
        applicationScan = Task { [weak self] in
            let applications = await InstallerInventory.applications(installations: history, watched: watched)
            guard let self, !Task.isCancelled else { return }
            self.applicationScan = nil
            self.applicationIdentities = applications.identities
            let rows = self.records.compactMap { record -> AppItem? in
                guard applications.recordIDs.contains(record.id) else { return nil }
                return AppItem(installRecord: record)
            }
            if self.installedRecordItems != rows { self.installedRecordItems = rows }

            let missing = Set(watched.filter { applications.identities[$0] == nil })
            guard !missing.isEmpty else { return }
            var items = self.installableItems
            for index in items.indices {
                if let app = self.installedDestination(for: items[index]), missing.contains(app) {
                    items[index].status = .ready
                }
            }
            if items != self.installableItems { self.installableItems = items }
        }
    }

    private func cancelFolderScan() {
        applicationScan?.cancel()
        applicationScan = nil
        needsFolderScan = false
        folderScan?.cancel()
        folderScan = nil
        metadataRefreshTask?.cancel()
        metadataRefreshTask = nil
    }

    private func scanWatchedFolder(afterFileEvent: Bool = false) {
        guard !isTerminating else { return }
        needsFolderScan = true
        if folderScan != nil {
            // Continuous filesystem traffic must not keep a slow first read
            // off screen forever. Explicit actions can invalidate the old list.
            if !afterFileEvent { discardCurrentRead = true }
            return
        }
        folderScan = Task { [weak self] in
            while let self, self.needsFolderScan, !Task.isCancelled {
                self.needsFolderScan = false
                self.discardCurrentRead = false
                let inventory = await InstallerInventory.read(
                    folder: self.watchedFolderURL, destination: self.installFolderURL,
                    installations: self.successfulInstallations
                )
                guard !Task.isCancelled else { return }
                if !self.discardCurrentRead {
                    self.apply(inventory)
                }
            }
            if !Task.isCancelled { self?.folderScan = nil }
        }
    }

    private func apply(_ inventory: InstallerInventory?) {
        // Repeated folder changes must not starve an in-flight validation
        // pass when the visible cleanup destinations haven't changed.
        let previous = installedDestinations
        defer {
            if applicationScan == nil || previous != installedDestinations {
                refreshInstalledApplications()
            }
        }
        guard let inventory else {
            guard !needsFolderScan else { return }
            discardMissingZipInspections(keeping: [])
            if !installableItems.isEmpty { installableItems = [] }
            if !hiddenInstallableItems.isEmpty { hiddenInstallableItems = [] }
            return
        }

        resumeBundleApprovals(using: inventory)
        restartInterruptedCountdown(using: inventory)
        if !needsFolderScan {
            let urls = Set(inventory.items.map(\.url))
            discardMissingZipInspections(keeping: urls)
            manualSelections = manualSelections.filter { urls.contains($0.key) }
        }
        restoreLegacyHiddenPaths()
        if !needsFolderScan && !hiddenInstallablePaths.isEmpty {
            let watchedPath = watchedFolderURL.standardizedFileURL.path
            let stale = hiddenInstallablePaths.filter { path in
                (path as NSString).deletingLastPathComponent == watchedPath && !inventory.paths.contains(path)
            }
            if !stale.isEmpty {
                hiddenInstallablePaths.subtract(stale)
                saveHiddenInstallablePaths()
            }
        }

        var visible = [InstallableItem]()
        var hidden = [InstallableItem]()
        for var item in inventory.items {
            if item.kind == .zipArchive {
                guard let cached = zipInstallableCache[item.url], cached.fingerprint == item.snapshot else {
                    inspectZipForList(item.url, fingerprint: item.snapshot)
                    continue
                }
                guard cached.containsApp else { continue }
            }
            // Progress can advance while the background snapshot is being built.
            if let job = currentJob, job.sourceURL == item.url, job.sourceIdentity == item.snapshot.identity,
               case .installing(let step) = job.state {
                item.status = .installing(step, startedAt: job.startedAt)
            } else if isQueuedToInstall(item) {
                item.status = .installing("Waiting to install", startedAt: nil)
            }
            if isHiddenInstallable(item.url) {
                hidden.append(item)
            } else {
                visible.append(item)
            }
        }
        if installableItems != visible { installableItems = visible }
        if hiddenInstallableItems != hidden { hiddenInstallableItems = hidden }
    }

    private func shouldShowInstallable(_ url: URL, includeAppBundles: Bool) -> Bool {
        guard let kind = InstallableKind.recognized(at: url) else { return false }
        if kind == .appBundle { return includeAppBundles }
        guard kind == .zipArchive else { return true }

        guard let fingerprint = InstallerFileSnapshot.read(at: url) else { return false }
        if let cached = zipInstallableCache[url], cached.fingerprint == fingerprint {
            return cached.containsApp
        }
        inspectZipForList(url, fingerprint: fingerprint)
        return false
    }

    private func discardMissingZipInspections(keeping urls: Set<URL>) {
        zipInstallableCache = zipInstallableCache.filter { urls.contains($0.key) }
        for (url, inspection) in zipInspections where !urls.contains(url) {
            inspection.task.cancel()
            zipInspections.removeValue(forKey: url)
        }
    }

    private func inspectZipForList(_ url: URL, fingerprint: InstallerFileSnapshot) {
        if let existing = zipInspections[url] {
            guard existing.fingerprint != fingerprint else { return }
            existing.task.cancel()
        }

        // A retry delay is part of this task. Other folder events cannot bypass
        // the delay or start more than one chain of retries for the same download.
        let task = Task { [weak self, maxInstallReadinessStableRetries] in
            for attempt in 0...maxInstallReadinessStableRetries {
                if attempt > 0 {
                    do {
                        try await Task.sleep(for: .seconds(1))
                    } catch { return }
                }
                guard !Task.isCancelled else { return }
                guard InstallerFileSnapshot.read(at: url) == fingerprint else { break }

                let containsApp: Bool
                do {
                    containsApp = try await ZipArchiveInspector.findAppEntry(in: url) != nil
                } catch {
                    guard !Task.isCancelled else { return }
                    if attempt < maxInstallReadinessStableRetries {
                        self?.addDiagnosticLog("List zip inspection failed for \(url.lastPathComponent)")
                        continue
                    }
                    self?.addDiagnosticLog("List zip inspection stopped after stable failures: \(url.lastPathComponent)")
                    containsApp = false
                }
                guard let self, !Task.isCancelled else { return }
                guard InstallerFileSnapshot.read(at: url) == fingerprint else { break }
                self.zipInspections.removeValue(forKey: url)
                self.zipInstallableCache[url] = ZipInstallableCacheEntry(
                    fingerprint: fingerprint, containsApp: containsApp
                )
                if containsApp {
                    self.addDiagnosticLog("List zip contains an app: \(url.lastPathComponent)")
                    self.scheduleMetadataRefresh()
                } else {
                    self.addDiagnosticLog("List zip ignored: \(url.lastPathComponent)")
                }
                return
            }

            // The source changed during inspection. Discard the stale result and
            // schedule a new read using a fresh observation of the path.
            self?.zipInspections.removeValue(forKey: url)
            self?.scheduleMetadataRefresh()
        }
        zipInspections[url] = ZipInspection(fingerprint: fingerprint, task: task)
    }

    private func scheduleMetadataRefresh() {
        guard !isTerminating, metadataRefreshTask == nil else { return }
        metadataRefreshTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(50))
            guard let self, !Task.isCancelled else { return }
            self.metadataRefreshTask = nil
            self.scanWatchedFolder()
        }
    }

    private func isInstalling(_ sourceURL: URL) -> Bool {
        guard currentJob?.sourceURL == sourceURL else { return false }
        if case .installing = currentJob?.state {
            return true
        }
        return false
    }

    private func simulatedAppName(for state: InstallJob.State) -> String? {
        switch state {
        case .installed:
            "ExampleApp"
        default:
            nil
        }
    }
}

private struct ZipInspection {
    let fingerprint: InstallerFileSnapshot
    let task: Task<Void, Never>
}

// Bulk cleanup must not run an unbounded number of filesystem walks in parallel.
private actor CleanupVerifier {
    // Only cancel() is safe to call on a coordinator from another thread.
    // A deadline may interrupt the wait, never a granted write or the move.
    private nonisolated final class Write: @unchecked Sendable {
        enum Phase { case waiting, writing, cancelled, timedOut }
        let coordinator = NSFileCoordinator(filePresenter: nil)
        let phase = Mutex(Phase.waiting)

        func claim(_ next: Phase) -> Bool {
            phase.withLock { current in
                guard current == .waiting else { return false }
                current = next
                return true
            }
        }

        func cancel(timedOut: Bool = false) {
            if claim(timedOut ? .timedOut : .cancelled) { coordinator.cancel() }
        }
    }

    func remove(
        _ item: InstallableItem, using trash: @Sendable (URL) throws -> Void
    ) async -> Result<Void, Error>? {
        guard !Task.isCancelled else { return nil }
        let write = Write()
        return await withTaskCancellationHandler {
            let deadline = DispatchWorkItem { write.cancel(timedOut: true) }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 3, execute: deadline)
            defer { deadline.cancel() }
            var error: NSError?
            var result: Result<Void, Error>?
            func removeIfUnchanged(_ url: URL) -> Result<Void, Error>? {
                guard write.claim(.writing), !Task.isCancelled,
                      InstallerFileSnapshot.read(at: url) == item.snapshot else { return nil }
                if let fingerprint = item.bundleFingerprint {
                    guard (try? AppBundleFingerprint.read(at: url)) == fingerprint else { return nil }
                }
                if case .installed(let app, _) = item.status {
                    guard let installedIdentity = item.installedIdentity,
                          InstallerInventory.validApplication(
                              at: app, expectedBundleIdentifier: item.installedBundleIdentifier
                          ) == installedIdentity else { return nil }
                }
                guard InstallerFileSnapshot.read(at: item.url) == item.snapshot,
                      !Task.isCancelled else { return nil }
                return Result { try trash(item.url) }
            }
            if case .installed(let app, _) = item.status {
                // Cleanup depends on the installed copy still being usable.
                write.coordinator.coordinate(
                    readingItemAt: app, options: .withoutChanges,
                    writingItemAt: item.url, options: .forDeleting, error: &error
                ) { _, url in result = removeIfUnchanged(url) }
            } else {
                write.coordinator.coordinate(writingItemAt: item.url, options: .forDeleting, error: &error) { url in
                    result = removeIfUnchanged(url)
                }
            }
            if let result { return result }
            guard !Task.isCancelled else { return nil }
            if write.phase.withLock({ $0 == .timedOut }) {
                return .failure(CocoaError(.fileWriteUnknown, userInfo: [
                    NSLocalizedDescriptionKey: "The installer is busy. Try cleanup again."
                ]))
            }
            if let error { return .failure(error) }
            return nil
        } onCancel: {
            write.cancel()
        }
    }
}

private struct ZipInstallableCacheEntry {
    let fingerprint: InstallerFileSnapshot
    let containsApp: Bool
}
