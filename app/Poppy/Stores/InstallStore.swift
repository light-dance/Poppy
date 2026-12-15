import AppKit
import Combine
import Foundation
import SwiftData

@MainActor
final class InstallStore: ObservableObject {
    private static let watchedFolderPathKey = "watchedFolderPath"
    private static let installFolderPathKey = "installFolderPath"
    private static let hiddenInstallablePathsKey = "hiddenInstallablePaths"

    @Published private(set) var currentJob: InstallJob? {
        didSet {
            if simulatedJob != nil { simulatedJob = nil }
        }
    }
    @Published private(set) var simulatedJob: InstallJob?
    @Published private(set) var installableItems: [InstallableItem] = []
    @Published private(set) var hiddenInstallableItems: [InstallableItem] = []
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
    private var manualSelections = [URL: InstallerFileSnapshot.Identity]()
    private var hiddenInstallablePaths: Set<String>
    private var zipInstallableCache = [URL: ZipInstallableCacheEntry]()
    private var zipInspections = [URL: ZipInspection]()
    private var metadataRefreshTask: Task<Void, Never>?
    private var appBundleSizeCache = [URL: AppBundleSizeCacheEntry]()
    private var appBundleSizeTasks = Set<URL>()
    private let maxInstallReadinessStableRetries = 5
    private let readinessClock: any Clock<Duration>
    private let modelContext: ModelContext?
    private let defaults: UserDefaults
    private let installer: InstallService
    private let trashInstaller: (URL) throws -> Void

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
        trashInstaller: @escaping (URL) throws -> Void = {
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
        records = Self.loadRecords(from: modelContext)
    }

    func start() {
        guard !isTerminating, watcher == nil else { return }
        scanWatchedFolder()
        watcher = DownloadsWatcher(
            downloadsURL: watchedFolderURL,
            onDetected: { [weak self] sourceURL, snapshot in
                self?.didDetectInstaller(sourceURL, inspected: snapshot)
            },
            onChanged: { [weak self] in
                self?.removeJobsForMissingInstallers()
                self?.scanWatchedFolder()
            },
            onLog: { [weak self] message in
                self?.addDiagnosticLog(message)
            }
        )
        watcher?.start()
        isWatching = true
    }

    func stop() {
        addDiagnosticLog("Stopping watcher")
        watcher?.stop()
        watcher = nil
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
        metadataRefreshTask?.cancel()
        metadataRefreshTask = nil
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
        let wasWatching = isWatching
        stop()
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
        installFolderURL = folderURL
        defaults.set(folderURL.path, forKey: Self.installFolderPathKey)
        if watchesInstallFolder {
            queuedJobs.removeAll { $0.kind == .appBundle }
            if currentJob?.kind == .appBundle, currentJob?.state == .awaitingApproval {
                advanceToNextJob()
            }
        }
        scanWatchedFolder()
    }

    private var watchesInstallFolder: Bool {
        let watched = watchedFolderURL.resolvingSymlinksInPath()
        let destination = installFolderURL.resolvingSymlinksInPath()
        if watched == destination { return true }
        guard let folder = InstallerFileSnapshot.read(at: watched) else { return false }
        return folder.identity == InstallerFileSnapshot.read(at: destination)?.identity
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
            let urls = try? FileManager.default.contentsOfDirectory(
                at: watchedFolderURL,
                includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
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
            handleDetectedInstallable(latestInstallable)
        }
    }

    func approveCurrentInstall() {
        guard let job = currentJob, job.state == .awaitingApproval, activeInstallJobID == nil else { return }
        guard job.hasCurrentSource else {
            advanceToNextJob()
            scanWatchedFolder()
            return
        }
        install(job: job)
    }

    func installNow(_ item: InstallableItem) {
        let sourceURL = item.url
        guard isCurrentItem(item) else { return }
        removeJobsForMissingInstallers()
        guard !(isInstalling(sourceURL) && currentJob?.sourceIdentity == item.snapshot.identity),
              !isQueuedToInstall(sourceURL) else { return }
        if watcher != nil { manualSelections[sourceURL] = item.snapshot.identity }
        removeHiddenInstallable(sourceURL)
        queuedJobs.removeAll { $0.sourceURL == sourceURL }
        let job = InstallJob(
            sourceURL: sourceURL,
            sourceIdentity: item.snapshot.identity,
            appName: nil,
            state: .awaitingApproval,
            approvalBehavior: .startImmediately
        )

        if activeInstallJobID != nil {
            // Wait for the running install instead of cancelling it.
            let insertIndex = queuedJobs.firstIndex { $0.approvalBehavior != .startImmediately } ?? queuedJobs.endIndex
            queuedJobs.insert(job, at: insertIndex)
            addDiagnosticLog("Queued install for \(sourceURL.lastPathComponent)")
            scanWatchedFolder()
            return
        }

        if let currentJob, currentJob.state == .awaitingApproval, currentJob.sourceURL != sourceURL {
            // Show the pending approval again once this install finishes.
            queuedJobs.insert(currentJob, at: 0)
        }
        install(job: job)
    }

    func cleanup(_ item: InstallableItem) {
        guard isCurrentItem(item), !isInstalling(item.url),
              !queuedJobs.contains(where: {
                  $0.sourceURL == item.url && $0.sourceIdentity == item.snapshot.identity
              }) else { return }
        // A menu may have been left open while this path was overwritten in place.
        guard InstallerFileSnapshot.read(at: item.url) == item.snapshot else {
            scanWatchedFolder()
            return
        }
        if case .installed(let appURL, _) = item.status,
           InstallerFileSnapshot.read(at: appURL)?.identity == item.snapshot.identity { return }
        do {
            try trashInstaller(item.url)
            removeHiddenInstallable(item.url)
            removePendingJobs(for: item.url)
            addRecord(
                appName: item.displayName,
                sourceName: item.url.lastPathComponent,
                result: .success,
                detail: "Moved installer to Trash"
            )
            scanWatchedFolder()
        } catch {
            addRecord(
                appName: item.displayName,
                sourceName: item.url.lastPathComponent,
                result: .failed,
                detail: error.localizedDescription
            )
        }
    }

    func hide(_ item: InstallableItem) {
        guard isCurrentItem(item), !isInstalling(item.url), !isQueuedToInstall(item.url) else { return }
        insertHiddenInstallable(item.url)
        removePendingJobs(for: item.url)
        scanWatchedFolder()
    }

    func unhide(_ item: InstallableItem) {
        guard isCurrentItem(item) else { return }
        removeHiddenInstallable(item.url)
        scanWatchedFolder()
    }

    func openApp(_ item: InstallableItem) {
        guard case .installed(let appURL, _) = item.status else { return }
        NSWorkspace.shared.open(appURL)
    }

    func simulateNotification(_ state: InstallJob.State) {
        guard !isTerminating, currentJob == nil, activeInstallJobID == nil else { return }
        simulatedJob = InstallJob(
            sourceURL: watchedFolderURL.appendingPathComponent("ExampleApp-2.4.1.dmg"),
            sourceIdentity: nil,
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
        var installingJob = job
        installingJob.state = .installing("Preparing")
        installingJob.startedAt = Date()
        currentJob = installingJob
        let jobID = job.id
        activeInstallJobID = jobID
        let installDirectory = installFolderURL
        let deleteAfterInstall = DeleteAfterInstall.isEnabled(in: defaults)
        addDiagnosticLog("Starting install for \(job.sourceURL.lastPathComponent)")
        scanWatchedFolder()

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
                let appName = result.appURL.deletingPathExtension().lastPathComponent
                addDiagnosticLog("Installed \(appName)")
                for warning in result.warnings {
                    addDiagnosticLog("Install warning for \(appName): \(warning)")
                }
                updateJob(
                    jobID, appName: appName,
                    state: .installed(appURL: result.appURL, cleanup: result.sourceCleanup)
                )
                addRecord(
                    appName: appName,
                    sourceName: job.sourceURL.lastPathComponent,
                    sourceKey: result.sourceKey,
                    appURL: result.appURL,
                    result: .success,
                    detail: (["Installed into \(installDirectory.path)"] + result.warnings).joined(separator: " ")
                )
            } catch where Self.isCancellation(error) {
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

    private func installWithReadinessRetries(
        job: InstallJob,
        installDirectory: URL,
        deleteAfterInstall: Bool,
        clock: some Clock<Duration>
    ) async throws -> InstallResult {
        // Bound the start of another attempt, never an install already in progress.
        // The first attempt counts toward the window, including time spent mounting.
        let retryDeadline = clock.now.advanced(by: .seconds(60))
        var retriesRemaining = maxInstallReadinessStableRetries

        while true {
            do {
                try checkCancellation()
                guard job.hasCurrentSource else { throw InstallServiceError.missingFile(job.sourceURL) }
                return try await installer.install(
                    sourceURL: job.sourceURL,
                    kind: job.kind,
                    installDirectory: installDirectory,
                    deleteAfterInstall: deleteAfterInstall,
                    expectedSourceIdentity: job.sourceIdentity
                ) { [weak self] message in
                    self?.updateJob(job.id, state: .installing(message))
                }
            } catch {
                guard shouldRetryInstallReadinessError(error) else {
                    throw error
                }

                try checkCancellation()
                guard retriesRemaining > 0, clock.now < retryDeadline else {
                    addDiagnosticLog("Install retry limit reached for \(job.sourceURL.lastPathComponent)")
                    throw error
                }
                var previous = try currentSnapshot(for: job)
                addDiagnosticLog("Install read failed for \(job.sourceURL.lastPathComponent): \(error.localizedDescription)")
                updateJob(job.id, state: .installing("Installer may still be downloading. Retrying in 1s"))

                // Poll metadata until the same download has settled. Changes must
                // neither trigger an expensive mount nor replenish the retry budget.
                var reportedChange = false
                while true {
                    let wake = clock.now.advanced(by: .seconds(1))
                    guard wake < retryDeadline else { throw error }
                    try await clock.sleep(until: wake, tolerance: nil)
                    try checkCancellation()
                    let current = try currentSnapshot(for: job)
                    guard clock.now < retryDeadline else { throw error }
                    if current == previous { break }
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

    func openInstalledApp() {
        guard case .installed(let appURL, _) = currentJob?.state else { return }
        NSWorkspace.shared.open(appURL)
        advanceToNextJob()
    }

    func didDetectInstaller(_ sourceURL: URL, inspected: InstallerFileSnapshot? = nil) {
        guard watcher != nil else { return }
        // A quick manual install can finish and be dismissed before the watcher
        // confirms readiness. Consume only the event for that exact download.
        if let selected = manualSelections[sourceURL] {
            let current = InstallerFileSnapshot.read(at: sourceURL)
            guard inspected == nil || current == inspected else { return }
            manualSelections.removeValue(forKey: sourceURL)
            if current?.identity == selected { return }
        }
        handleDetectedInstallable(sourceURL, inspected: inspected, approvalBehavior: detectedInstallApprovalBehavior)
    }

    func handleDetectedInstallable(
        _ sourceURL: URL,
        inspected: InstallerFileSnapshot? = nil,
        approvalBehavior: InstallJob.ApprovalBehavior = .manual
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
        queuedJobs.removeAll { $0.sourceURL == sourceURL && $0.sourceIdentity != snapshot.identity }
        if let currentJob, currentJob.state == .awaitingApproval, currentJob.sourceURL == sourceURL,
           currentJob.sourceIdentity != snapshot.identity {
            advanceToNextJob()
        }
        guard !isPendingOrInstalling(sourceURL, identity: snapshot.identity) else {
            addDiagnosticLog("Ignoring duplicate detection: \(sourceURL.lastPathComponent)")
            return
        }
        addDiagnosticLog("Queuing detected installer: \(sourceURL.lastPathComponent)")
        let job = InstallJob(
            sourceURL: sourceURL,
            sourceIdentity: snapshot.identity,
            appName: nil,
            state: .awaitingApproval,
            approvalBehavior: approvalBehavior
        )
        scanWatchedFolder()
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

    private func isQueuedToInstall(_ sourceURL: URL) -> Bool {
        queuedJobs.contains { $0.sourceURL == sourceURL && $0.approvalBehavior == .startImmediately }
    }

    private func isCurrentItem(_ item: InstallableItem) -> Bool {
        guard !isTerminating else { return false }
        guard item.kind != .appBundle || !watchesInstallFolder,
              item.url.deletingLastPathComponent().resolvingSymlinksInPath() == watchedFolderURL.resolvingSymlinksInPath(),
              InstallerFileSnapshot.read(at: item.url)?.identity == item.snapshot.identity else {
            removeJobsForMissingInstallers()
            scanWatchedFolder()
            return false
        }
        return true
    }

    private func discardStaleQueueHead() {
        while let next = queuedJobs.first, !next.hasCurrentSource {
            queuedJobs.removeFirst()
        }
    }

    /// A replacement at the same path needs its own approval, even when its size is unchanged.
    private func removeJobsForMissingInstallers() {
        queuedJobs.removeAll { !$0.hasCurrentSource }
        if let currentJob,
           currentJob.state == .awaitingApproval,
           !currentJob.hasCurrentSource {
            addDiagnosticLog("Installer moved or replaced before approval: \(currentJob.sourceURL.lastPathComponent)")
            advanceToNextJob()
        }
    }

    private func removePendingJobs(for sourceURL: URL) {
        queuedJobs.removeAll { $0.sourceURL == sourceURL }

        guard currentJob?.sourceURL == sourceURL else { return }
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
        guard var job = currentJob, job.id == jobID else { return }
        job.state = state
        currentJob = job
        scanWatchedFolder()
    }

    private func notificationFailureDescription(for error: Error) -> String {
        let cause = (error as? InstallCleanupFailure)?.cause ?? error
        guard let installError = cause as? InstallServiceError else {
            return "Install could not finish."
        }

        switch installError {
        case .missingFile:
            return "Installer moved or deleted."
        case .cancelled:
            return "Install cancelled."
        case .attachFailed, .archiveReadFailed, .archiveExtractFailed:
            return "Could not read the installer."
        case .noMountPoint:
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
        case .missingFile, .cancelled, .noAppFound, .installFolderNotWritable, .appRunning, .replaceFailed, .copyFailed:
            return false
        }
    }

    private func currentSnapshot(for job: InstallJob) throws -> InstallerFileSnapshot {
        guard let file = InstallerFileSnapshot.read(at: job.sourceURL),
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

    private func updateJob(_ jobID: UUID, appName: String, state: InstallJob.State) {
        guard var job = currentJob, job.id == jobID else { return }
        job.appName = appName
        job.state = state
        currentJob = job
        scanWatchedFolder()
    }

    private func addRecord(
        appName: String, sourceName: String, sourceKey: String? = nil, appURL: URL? = nil,
        result: InstallRecord.Result, detail: String
    ) {
        let record = InstallRecord(
            appName: appName,
            sourceName: sourceName,
            sourceKey: sourceKey,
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

    private func insertHiddenInstallable(_ url: URL) {
        if hiddenInstallablePaths.insert(url.standardizedFileURL.path).inserted {
            saveHiddenInstallablePaths()
        }
    }

    private func removeHiddenInstallable(_ url: URL) {
        if hiddenInstallablePaths.remove(url.standardizedFileURL.path) != nil {
            saveHiddenInstallablePaths()
        }
    }

    private func isHiddenInstallable(_ url: URL) -> Bool {
        !hiddenInstallablePaths.isEmpty && hiddenInstallablePaths.contains(url.standardizedFileURL.path)
    }

    private func saveHiddenInstallablePaths() {
        defaults.set(hiddenInstallablePaths.sorted(), forKey: Self.hiddenInstallablePathsKey)
    }

    private func scanWatchedFolder() {
        guard !isTerminating else { return }
        guard
            let urls = try? FileManager.default.contentsOfDirectory(
                at: watchedFolderURL,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles]
            )
        else {
            discardMissingZipInspections(keeping: [])
            installableItems = []
            hiddenInstallableItems = []
            return
        }

        let currentURLSet = Set(urls)
        manualSelections = manualSelections.filter { currentURLSet.contains($0.key) }
        if !hiddenInstallablePaths.isEmpty {
            let watchedPath = watchedFolderURL.standardizedFileURL.path
            let currentPaths = Set(urls.map { $0.standardizedFileURL.path })
            // Only this folder was scanned. Keep hides for other folders, including subfolders.
            let stale = hiddenInstallablePaths.filter { path in
                (path as NSString).deletingLastPathComponent == watchedPath && !currentPaths.contains(path)
            }
            if !stale.isEmpty {
                hiddenInstallablePaths.subtract(stale)
                saveHiddenInstallablePaths()
            }
        }
        discardMissingZipInspections(keeping: currentURLSet)
        appBundleSizeCache = appBundleSizeCache.filter { currentURLSet.contains($0.key) }
        appBundleSizeTasks.formIntersection(currentURLSet)

        let includeAppBundles = !watchesInstallFolder
        let items: [InstallableItem] = urls
            .filter { shouldShowInstallable($0, includeAppBundles: includeAppBundles) }
            .sorted {
                let lhsDate = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let rhsDate = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return lhsDate > rhsDate
            }
            .compactMap { url in
                guard let kind = InstallableKind(url: url),
                      let snapshot = InstallerFileSnapshot.read(at: url), kind.accepts(snapshot) else { return nil }
                let metadata = metadata(for: url, kind: kind)
                return InstallableItem(
                    url: url,
                    snapshot: snapshot,
                    kind: kind,
                    status: status(for: url, snapshot: snapshot, kind: kind, installerDate: metadata.date),
                    metadataDate: metadata.date,
                    sizeBytes: metadata.sizeBytes
                )
            }

        installableItems = items.filter { !isHiddenInstallable($0.url) }
        hiddenInstallableItems = items.filter { isHiddenInstallable($0.url) }
    }

    private func metadata(for url: URL, kind: InstallableKind) -> (date: Date?, sizeBytes: Int64?) {
        let values = try? url.resourceValues(forKeys: [
            .addedToDirectoryDateKey,
            .creationDateKey,
            .contentModificationDateKey,
            .fileSizeKey,
            .totalFileSizeKey,
            .totalFileAllocatedSizeKey
        ])
        let date = metadataDate(for: url, values: values)

        guard kind == .appBundle else {
            return (date, fileSize(from: values))
        }

        if let totalSize = fileSize(from: values) {
            return (date, totalSize)
        }

        guard let fingerprint = appBundleFingerprint(for: url, values: values) else {
            return (date, nil)
        }

        if let cachedEntry = appBundleSizeCache[url], cachedEntry.fingerprint == fingerprint {
            return (date, cachedEntry.sizeBytes)
        }

        loadAppBundleSize(for: url, fingerprint: fingerprint)
        return (date, nil)
    }

    private func metadataDate(for url: URL, values: URLResourceValues?) -> Date? {
        if let date = values?.addedToDirectoryDate ?? values?.creationDate ?? values?.contentModificationDate {
            return date
        }

        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else {
            return nil
        }

        return attributes[.creationDate] as? Date ?? attributes[.modificationDate] as? Date
    }

    private func fileSize(from values: URLResourceValues?) -> Int64? {
        if let totalFileSize = values?.totalFileSize {
            return Int64(totalFileSize)
        }

        if let totalFileAllocatedSize = values?.totalFileAllocatedSize {
            return Int64(totalFileAllocatedSize)
        }

        return values?.fileSize.map(Int64.init)
    }

    private func appBundleFingerprint(for url: URL, values: URLResourceValues?) -> AppBundleSizeFingerprint? {
        let contentModificationDate = values?.contentModificationDate
            ?? ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date)

        guard contentModificationDate != nil else {
            return nil
        }

        return AppBundleSizeFingerprint(contentModificationDate: contentModificationDate)
    }

    private func loadAppBundleSize(for url: URL, fingerprint: AppBundleSizeFingerprint) {
        guard !appBundleSizeTasks.contains(url) else { return }
        appBundleSizeTasks.insert(url)

        Task { [weak self] in
            let result: Result<Int64, Error>
            do {
                let shellResult = try await Shell.run("/usr/bin/du", arguments: ["-sk", url.path])
                if shellResult.status == 0,
                   let kilobytesText = shellResult.output.split(whereSeparator: \.isWhitespace).first,
                   let kilobytes = Int64(kilobytesText) {
                    result = .success(kilobytes * 1024)
                } else {
                    result = .failure(NSError(
                        domain: "Poppy.AppBundleSize",
                        code: Int(shellResult.status),
                        userInfo: [NSLocalizedDescriptionKey: shellResult.error]
                    ))
                }
            } catch {
                result = .failure(error)
            }

            await MainActor.run {
                guard let self else { return }
                self.appBundleSizeTasks.remove(url)

                guard self.appBundleFingerprint(for: url, values: nil) == fingerprint else {
                    self.appBundleSizeCache.removeValue(forKey: url)
                    self.scanWatchedFolder()
                    return
                }

                switch result {
                case .success(let sizeBytes):
                    self.appBundleSizeCache[url] = AppBundleSizeCacheEntry(
                        fingerprint: fingerprint,
                        sizeBytes: sizeBytes
                    )
                    self.scanWatchedFolder()
                case .failure(let error):
                    self.addDiagnosticLog("App bundle size lookup failed for \(url.lastPathComponent): \(error.localizedDescription)")
                }
            }
        }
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
        guard metadataRefreshTask == nil else { return }
        metadataRefreshTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(50))
            guard let self, !Task.isCancelled else { return }
            self.metadataRefreshTask = nil
            self.scanWatchedFolder()
        }
    }

    private func status(
        for sourceURL: URL, snapshot: InstallerFileSnapshot, kind: InstallableKind, installerDate: Date?
    ) -> InstallableItem.Status {
        if let currentJob, currentJob.sourceIdentity == snapshot.identity,
           currentJob.sourceURL == sourceURL, case .installing(let step) = currentJob.state {
            return .installing(step, startedAt: currentJob.startedAt)
        }

        if isQueuedToInstall(sourceURL) {
            return .installing("Waiting to install", startedAt: nil)
        }

        return installedStatus(for: sourceURL, snapshot: snapshot, kind: kind, installerDate: installerDate)
    }

    private func isInstalling(_ sourceURL: URL) -> Bool {
        guard currentJob?.sourceURL == sourceURL else { return false }
        if case .installing = currentJob?.state {
            return true
        }
        return false
    }

    private func installedStatus(
        for sourceURL: URL, snapshot: InstallerFileSnapshot, kind: InstallableKind, installerDate: Date?
    ) -> InstallableItem.Status {
        let key = snapshot.historyKey(for: kind)
        let sourceName = sourceURL.lastPathComponent
        var hasHistory = false
        for record in records where record.result == .success && record.sourceName == sourceName {
            guard let appURL = record.appURL else { continue }
            hasHistory = true
            if record.sourceKey == key, AppBundleMetadata.executableURL(in: appURL) != nil {
                return .installed(appURL: appURL, installedAt: record.date)
            }
        }
        // A filename shared with an older download is not proof this one was installed.
        // Legacy history remains visible, but must never authorize bulk cleanup.
        guard !hasHistory, let installerDate else { return .ready }

        for name in appNameCandidates(for: sourceURL, kind: kind) {
            let appURL = installFolderURL.appendingPathComponent(name).appendingPathExtension("app")
            guard let added = (try? appURL.resourceValues(forKeys: [.addedToDirectoryDateKey]))?.addedToDirectoryDate,
                  added > max(installerDate, snapshot.modificationDate),
                  AppBundleMetadata.executableURL(in: appURL) != nil else { continue }
            return .installed(appURL: appURL, installedAt: added)
        }
        return .ready
    }

    private func appNameCandidates(for sourceURL: URL, kind: InstallableKind) -> [String] {
        let baseName = sourceURL.deletingPathExtension().lastPathComponent
        var candidates = [baseName]

        if kind == .appBundle {
            return candidates
        }

        if let range = baseName.range(of: #"[-_ ]\d"#, options: .regularExpression) {
            let prefix = String(baseName[..<range.lowerBound])
            if !prefix.isEmpty {
                candidates.append(prefix)
            }
        }

        return Array(Set(candidates))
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

private struct ZipInstallableCacheEntry {
    let fingerprint: InstallerFileSnapshot
    let containsApp: Bool
}

private struct AppBundleSizeFingerprint: Equatable {
    let contentModificationDate: Date?
}

private struct AppBundleSizeCacheEntry {
    let fingerprint: AppBundleSizeFingerprint
    let sizeBytes: Int64
}
