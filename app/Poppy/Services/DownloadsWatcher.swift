import Darwin
import Foundation

@MainActor
final class DownloadsWatcher {
    typealias EntryReader = @Sendable (URL) throws -> InstallerFileSnapshot?

    private let downloadsURL: URL
    private let readEntry: EntryReader
    private let stalledSleep: @MainActor (ContinuousClock.Instant) async throws -> Void
    private let onDetected: @MainActor (URL, InstallerVersion) -> Void
    private let onPendingBundleChange: @MainActor (URL, InstallerVersion) -> Void
    private let onChanged: @MainActor () -> Void
    private let onLog: @MainActor (String) -> Void

    private enum InitialIdentity: Equatable {
        case known(InstallerFileSnapshot.Identity)
        case unreadable
    }

    private nonisolated struct DirectoryScan: Sendable {
        var files = [URL: InstallerFileSnapshot]()
        var unreadable = Set<URL>()
    }

    private var initialIdentities: [String: InitialIdentity]?
    private var unreadableFiles = Set<URL>()
    private var readRetry: Task<Void, Never>?
    private var knownInstallables = [URL: InstallerFileSnapshot]()
    private var readinessTasks = [URL: Task<Void, Never>]()
    private var stalledDownloads = [URL: StalledDownload]()
    private var bundleChecks = [URL: Task<Void, Never>]()
    private var stalledSchedule = StalledSchedule()
    private var stalledCheck: Task<Void, Never>?
    private var scanTask: Task<Void, Never>?
    private var needsRescan = false
    private var source: DispatchSourceFileSystemObject?
    private var observationID = UUID()
    private var reconnectTask: Task<Void, Never>?
    private var openingDirectory = false
    private var nextRetryDelay = 1
    private var refreshAfterReconnect = false
    private var reconcileTask: Task<Void, Never>?
    private var needsReconciliation = false

    init(
        downloadsURL: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads"),
        readEntry: @escaping EntryReader = InstallerFileSnapshot.readIfPresent(at:),
        stalledSleep: @escaping @MainActor (ContinuousClock.Instant) async throws -> Void = {
            try await Task.sleep(until: $0, tolerance: .milliseconds(250))
        },
        onDetected: @escaping @MainActor (URL, InstallerVersion) -> Void,
        onPendingBundleChange: @escaping @MainActor (URL, InstallerVersion) -> Void = { _, _ in },
        onChanged: @escaping @MainActor () -> Void = {},
        onLog: @escaping @MainActor (String) -> Void = { _ in }
    ) {
        self.downloadsURL = downloadsURL
        self.readEntry = readEntry
        self.stalledSleep = stalledSleep
        self.onDetected = onDetected
        self.onPendingBundleChange = onPendingBundleChange
        self.onChanged = onChanged
        self.onLog = onLog
    }

    func retryIfDisconnected() {
        guard let reconnectTask, !openingDirectory else { return }
        reconnectTask.cancel()
        self.reconnectTask = nil
        nextRetryDelay = 1
        if initialIdentities != nil {
            scheduleReconnect(immediately: true)
        } else if !startDirectoryEvents() {
            scheduleReconnect()
        }
    }

    /// A mount or symlink above the watched folder may change without invalidating the
    /// old descriptor. Reconcile missed arrivals even when the folder itself is unchanged.
    func reconcileAfterWake() {
        guard let source else {
            guard reconnectTask != nil else { return } // Intentionally stopped.
            retryIfDisconnected()
            if self.source != nil { onChanged() }
            return
        }
        // A second wake can arrive after the first lookup sampled the previous mount.
        needsReconciliation = true
        guard reconcileTask == nil else { return }
        needsReconciliation = false

        // The source's cancel handler may close and reuse its descriptor during a slow
        // filesystem lookup. Give the background check its own short-lived reference.
        guard let active = Int32(exactly: source.handle) else {
            reconnect()
            return
        }
        let descriptor = fcntl(active, F_DUPFD_CLOEXEC, 0)
        guard descriptor >= 0 else {
            reconnect()
            return
        }
        let id = observationID
        reconcileTask = Task { [weak self, downloadsURL] in
            let sameFolder = await Self.matchesDirectory(downloadsURL, descriptor: descriptor)
            guard !Task.isCancelled, let self, self.observationID == id else { return }
            self.reconcileTask = nil
            if !sameFolder {
                self.reconnect()
            } else if self.needsReconciliation {
                self.reconcileAfterWake()
            } else {
                self.scheduleScan()
            }
        }
    }

    @concurrent
    private nonisolated static func matchesDirectory(_ url: URL, descriptor: Int32) async -> Bool {
        defer { close(descriptor) }
        var current = stat()
        var watched = stat()
        // Follow folder symlinks, just as open(O_DIRECTORY) does when creating the source.
        return !Task.isCancelled && fstatat(AT_FDCWD, url.path, &current, 0) == 0 &&
            current.st_mode & S_IFMT == S_IFDIR && fstat(descriptor, &watched) == 0 &&
            current.st_dev == watched.st_dev && current.st_ino == watched.st_ino
    }

    func start() {
        stop()
        nextRetryDelay = 1
        onLog("Starting watcher for \(downloadsURL.path)")
        if !startDirectoryEvents() {
            scheduleReconnect()
        }
    }

    func stop() {
        observationID = UUID()
        source?.cancel()
        source = nil
        reconnectTask?.cancel()
        reconnectTask = nil
        openingDirectory = false
        refreshAfterReconnect = false
        reconcileTask?.cancel()
        reconcileTask = nil
        needsReconciliation = false
        scanTask?.cancel()
        scanTask = nil
        needsRescan = false
        readRetry?.cancel()
        readRetry = nil
        unreadableFiles.removeAll()
        for task in readinessTasks.values {
            task.cancel()
        }
        readinessTasks.removeAll()
        stalledCheck?.cancel()
        stalledCheck = nil
        for task in bundleChecks.values { task.cancel() }
        bundleChecks.removeAll()
        stalledDownloads.removeAll()
        stalledSchedule = StalledSchedule()
        initialIdentities = nil
        knownInstallables.removeAll()
    }

    private func startDirectoryEvents(using opened: Int32? = nil) -> Bool {
        let descriptor = opened ?? open(downloadsURL.path, O_EVTONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else { return false }

        let invalidationEvents: DispatchSource.FileSystemEvent = [.delete, .rename, .revoke]
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor,
            eventMask: invalidationEvents.union([.write, .extend, .attrib]),
            queue: .main
        )
        let id = UUID()
        observationID = id
        source.setRegistrationHandler { [weak self] in
            // Close the registration window even if a file arrived before the first event.
            guard let self, self.observationID == id, self.source != nil else { return }
            self.scheduleScan()
        }
        source.setEventHandler { [weak self] in
            guard let self, self.observationID == id, let source = self.source else { return }
            if !source.data.isDisjoint(with: invalidationEvents) {
                self.reconnect()
                return
            }
            self.scheduleScan()
        }
        // Dispatch may still use the descriptor until this handler runs. A restart has its own descriptor.
        source.setCancelHandler { close(descriptor) }
        self.source = source
        source.resume()

        // A reconnect already has a handled baseline. The registration scan checks the
        // directory off the main actor and confirms it is readable before refreshing jobs.
        if initialIdentities != nil {
            refreshAfterReconnect = true
            return true
        }
        guard let existing = initialInstallerIdentities() else {
            source.cancel()
            self.source = nil
            return false
        }
        initialIdentities = existing
        onLog("Seeded \(existing.count) existing installable file(s)")
        return true
    }

    /// Establish the startup boundary before returning from start(). Only read metadata for
    /// installer names. A replacement can reuse the inode of a file removed just after startup.
    private func initialInstallerIdentities() -> [String: InitialIdentity]? {
        guard let directory = opendir(downloadsURL.path) else { return nil }
        defer { closedir(directory) }
        let descriptor = dirfd(directory)
        var result = [String: InitialIdentity]()
        while true {
            errno = 0
            guard let entry = readdir(directory) else { return errno == 0 ? result : nil }
            let length = Int(entry.pointee.d_namlen)
            guard length > 0 else { continue }
            let name = withUnsafePointer(to: &entry.pointee.d_name) { pointer in
                String(decoding: UnsafeRawBufferPointer(start: pointer, count: length), as: UTF8.self)
            }
            guard !name.hasPrefix("."), let dot = name.lastIndex(of: "."),
                  let kind = InstallableKind(pathExtension: String(name[name.index(after: dot)...])) else { continue }
            let type = entry.pointee.d_type
            guard type == DT_UNKNOWN || type == (kind == .appBundle ? DT_DIR : DT_REG) else { continue }
            do {
                guard let file = try InstallerFileSnapshot.readIfPresent(name, relativeTo: descriptor),
                      kind.accepts(file) else { continue }
                result[name] = .known(file.identity)
            } catch {
                // Without an identity, even a same-name replacement before the first successful
                // scan is ambiguous. Never auto-install a name we already saw at startup.
                result[name] = .unreadable
            }
        }
    }

    private func reconnect(afterReadFailure: Bool = false) {
        // A temporary outage is different from the first observation of a folder. Keep only
        // entries already handled, so arrivals during the gap and unfinished downloads are checked.
        let pending = stalledDownloads.filter { $0.value.reason != .unfinished }
        var handled = initialIdentities ?? [:]
        for (url, file) in knownInstallables where !isUnfinished(url) {
            handled[url.lastPathComponent] = .known(file.identity)
        }
        stop()
        initialIdentities = handled
        // Keep pending versions, but do not poll a disconnected folder.
        stalledDownloads = pending
        scheduleReconnect(immediately: !afterReadFailure)
    }

    @concurrent
    private nonisolated static func reopen(_ folder: URL) async -> (descriptor: Int32, missing: Bool) {
        let descriptor = open(folder.path, O_EVTONLY | O_DIRECTORY | O_CLOEXEC)
        return (descriptor, descriptor < 0 && (errno == ENOENT || errno == ENOTDIR))
    }

    private func scheduleReconnect(immediately: Bool = false) {
        if !immediately && nextRetryDelay == 1 {
            onLog("Waiting for watcher folder: \(downloadsURL.path)")
        }
        reconnectTask = Task { [weak self, downloadsURL] in
            var immediate = immediately
            var reportedMissing = false
            while !Task.isCancelled {
                if !immediate {
                    guard let delay = self?.nextRetryDelay else { return }
                    try? await Task.sleep(for: .seconds(delay))
                    guard !Task.isCancelled else { return }
                    self?.nextRetryDelay = min(delay * 2, 30)
                }
                self?.openingDirectory = true
                let attempt = await Self.reopen(downloadsURL)
                guard !Task.isCancelled, let self else {
                    if attempt.descriptor >= 0 { close(attempt.descriptor) }
                    return
                }
                self.openingDirectory = false
                if attempt.descriptor >= 0, self.startDirectoryEvents(using: attempt.descriptor) {
                    self.reconnectTask = nil
                    if !self.refreshAfterReconnect { self.onChanged() }
                    return
                }
                if immediate {
                    immediate = false
                    self.onLog("Waiting for watcher folder: \(downloadsURL.path)")
                }
                if attempt.missing, !reportedMissing, self.initialIdentities != nil {
                    reportedMissing = true
                    self.onChanged()
                }
            }
        }
    }

    private func scheduleScan() {
        // A single operation such as renaming a browser download can emit several directory events.
        needsRescan = true
        guard scanTask == nil else { return }
        scanTask = Task { [weak self, downloadsURL, readEntry] in
            while self?.needsRescan == true {
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled else { return }
                self?.needsRescan = false
                let current = await Task.detached(priority: .utility) {
                    Self.currentInstallables(in: downloadsURL, using: readEntry)
                }.value
                guard let self, !Task.isCancelled else { return }
                guard let current else {
                    self.reconnect(afterReadFailure: true)
                    return
                }
                self.scanForReadyInstallables(current)
            }
            if !Task.isCancelled {
                self?.scanTask = nil
            }
        }
    }

    /// A failed entry lookup must not reconnect a healthy folder or keep other files out
    /// of the list. Poll only those names until a lookup succeeds or confirms deletion.
    private func retryUnreadable(_ urls: Set<URL>) {
        guard urls != unreadableFiles || (!urls.isEmpty && readRetry == nil) else { return }
        unreadableFiles = urls
        readRetry?.cancel()
        readRetry = nil
        guard !urls.isEmpty else { return }
        readRetry = Task { [weak self, readEntry] in
            var delay = 1
            while self != nil, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(delay))
                guard self != nil, !Task.isCancelled else { return }
                let changed = await Self.readAccessChanged(urls, using: readEntry)
                guard !Task.isCancelled else { return }
                if changed {
                    self?.readRetry = nil
                    self?.scheduleScan()
                    return
                }
                delay = min(delay * 2, 30)
            }
        }
    }

    @concurrent
    private nonisolated static func readAccessChanged(_ urls: Set<URL>, using read: EntryReader) async -> Bool {
        for url in urls {
            guard !Task.isCancelled else { break }
            do {
                _ = try read(url)
                return true
            } catch { continue }
        }
        return false
    }

    private func scanForReadyInstallables(_ scan: DirectoryScan) {
        // Opening an event descriptor does not prove the directory is readable.
        // Reset the retry delay only after a successful listing.
        nextRetryDelay = 1
        let reconnected = refreshAfterReconnect
        refreshAfterReconnect = false
        if reconnected { onLog("Reconnected watcher for \(downloadsURL.path)") }
        let current = scan.files
        var previous = knownInstallables
        knownInstallables = current

        // Carry old identities only for unreadable entries. New and unfinished items must
        // still enter readiness when they become accessible, without a directory event.
        let accessChanged = unreadableFiles != scan.unreadable
        retryUnreadable(scan.unreadable)
        let baseline = initialIdentities ?? [:]
        var retained = [String: InitialIdentity]()
        for url in scan.unreadable {
            let name = url.lastPathComponent
            if let original = baseline[name] {
                retained[name] = original
            } else if let known = previous[url], !isUnfinished(url) {
                retained[name] = .known(known.identity)
            }
        }
        initialIdentities = retained.isEmpty ? nil : retained

        let firstComparison = previous.isEmpty
        var matched = 0
        if !baseline.isEmpty {
            for (url, file) in current {
                guard let original = baseline[url.lastPathComponent] else { continue }
                if original == .unreadable || original == .known(file.identity) {
                    previous[url] = file
                    matched += 1
                }
            }
        }
        let changed = firstComparison ? matched != current.count : current != previous
        var resumed = false
        for (url, stalled) in stalledDownloads {
            if stalled.reason == .pendingApproval || stalled.reason == .waitingForAccess {
                if scan.unreadable.contains(url) {
                    stalledDownloads[url]?.reason = .waitingForAccess
                    continue
                }
                if stalled.reason == .waitingForAccess {
                    // Use the first readable version as the baseline. Keep monitoring
                    // unchanged prompts and let the store discard stale decisions.
                    previous[url] = current[url]
                    if current[url] == stalled.file {
                        // A readable app root does not establish that its contents are unchanged.
                        guard stalled.version.contents == nil else { continue }
                        stalledDownloads[url]?.reason = .pendingApproval
                    } else {
                        removeStalledDownload(at: url)
                    }
                    resumed = true
                    continue
                }
            }
            if current[url] != stalled.file {
                // A read already in flight when a prompt arrived may contain an older sample.
                if stalled.reason == .pendingApproval && needsRescan { continue }
                removeStalledDownload(at: url)
                // A resumed download usually keeps the same inode. Check readiness again.
                previous.removeValue(forKey: url)
                resumed = true
            } else if stalled.reason == .invalidated && !needsRescan {
                // A temporary outage may discard a prompt even if the original file returns.
                // An unchanged file with no pending decision needs no further checks.
                removeStalledDownload(at: url)
            }
        }
        updateStalledChecks()
        guard reconnected || accessChanged || changed || resumed || matched + retained.count != baseline.count else { return }
        onLog("Scanned \(current.count) installable-looking file(s)")

        for (url, task) in readinessTasks where previous[url]?.identity != current[url]?.identity {
            task.cancel()
            readinessTasks.removeValue(forKey: url)
        }
        let id = observationID
        onChanged()
        guard id == observationID else { return }

        for (url, file) in current where previous[url]?.identity != file.identity {
            waitUntilReady(url, identity: file.identity)
        }
    }

    /// Only inspect the manifest and expected executable between full checks. Keep both the
    /// link and its in-bundle target so retargeting and writes through the link are visible.
    nonisolated struct PendingComponent: Equatable, Sendable {
        private let url: URL
        private let file: InstallerFileSnapshot?
        private let linkedFile: InstallerFileSnapshot?

        private init(_ url: URL, in app: URL) {
            self.url = url
            file = InstallerFileSnapshot.read(at: url)
            if file?.isSymbolicLink == true,
               let target = AppBundleMetadata.resolvedFileURL(url, in: app),
               let snapshot = InstallerFileSnapshot.read(at: target), snapshot.isRegularFile {
                linkedFile = snapshot
            } else {
                linkedFile = nil
            }
        }

        func changed(in app: URL) -> Bool { self != Self(url, in: app) }

        @concurrent
        static func observe(in app: URL) async -> [Self] {
            let paths = ["Contents/Info.plist", "Info.plist", "Resources/Info.plist", "Support Files/Info.plist"]
            var urls = paths.map { app.appendingPathComponent($0, isDirectory: false) }
            if let executable = AppBundleMetadata.expectedExecutableURL(in: app) {
                urls.append(executable)
            }
            return urls.map { Self($0, in: app) }
        }
    }

    /// File checks back off together. Incomplete apps and new arrivals can
    /// use an earlier check without resetting the schedule of unrelated downloads.
    struct StalledSchedule {
        static let prompt = 2
        private(set) var delay = Self.prompt
        private var fileInterval = Self.prompt
        private var remaining = Self.prompt
        private var deadline: ContinuousClock.Instant?
        private var arrivals = Set<URL>()

        struct Check: Sendable {
            let allFiles: Bool
            let arrivals: Set<URL>
        }

        mutating func beginSleep(at now: ContinuousClock.Instant = .now) -> ContinuousClock.Instant {
            let wake = now.advanced(by: .seconds(delay))
            deadline = wake
            return wake
        }

        mutating func shouldRestartForArrival(_ url: URL, at now: ContinuousClock.Instant = .now) -> Bool {
            if let deadline, now.duration(to: deadline) > .seconds(Self.prompt) {
                self = Self()
                return true
            }
            // Share an imminent check. If its snapshot is already taken, request a prompt
            // follow-up instead of cancelling the background work and losing its results.
            arrivals.insert(url)
            return false
        }

        mutating func beginCheck() -> Check {
            deadline = nil
            let check = Check(allFiles: delay >= remaining, arrivals: arrivals)
            arrivals.removeAll()
            return check
        }

        mutating func advance(needsScan: Bool, pendingApps: Bool) {
            if needsScan {
                self = Self()
                return
            }
            remaining -= delay
            if remaining <= 0 {
                fileInterval = min(fileInterval * 2, 15)
                remaining = fileInterval
            }
            delay = pendingApps || !arrivals.isEmpty ? min(remaining, Self.prompt) : remaining
        }
    }

    /// New downloads can restart the shared polling timer. A long-lived approval
    /// should not cause another full tree walk each time an unrelated file arrives.
    nonisolated struct PendingBundleSchedule: Equatable, Sendable {
        private var interval = 2
        private var nextCheck: ContinuousClock.Instant?

        func isDue(at now: ContinuousClock.Instant) -> Bool {
            nextCheck.map { now >= $0 } ?? true
        }

        mutating func confirmed(at start: ContinuousClock.Instant) {
            // Stay aligned with the file checks at first, then back off to two minutes.
            interval = min(interval * 2, interval < 15 ? 15 : 120)
            nextCheck = start.advanced(by: .seconds(interval))
        }
    }

    private nonisolated struct StalledDownload: Equatable, Sendable {
        let version: InstallerVersion
        var file: InstallerFileSnapshot { version.file }
        let components: [PendingComponent]
        let archiveFooter: Data?
        enum Reason { case unfinished, pendingApproval, waitingForAccess, invalidated }
        var reason: Reason
        var bundleSchedule = PendingBundleSchedule()

        var incompleteApp: Bool { file.isDirectory && reason == .unfinished }
    }

    private func isUnfinished(_ url: URL) -> Bool {
        readinessTasks[url] != nil || stalledDownloads[url]?.reason == .unfinished
    }

    // A paused write can look complete until after the prompt appears. Check only the
    // specific version awaiting a decision, never a startup file or a declined installer.
    func monitorPendingApproval(at url: URL, version: InstallerVersion, waitingForAccess: Bool = false) {
        watchForResume(
            url, version: version, components: [], archiveFooter: nil,
            reason: waitingForAccess ? .waitingForAccess : .pendingApproval
        )
    }

    func isVerifyingBundle(at url: URL, version: InstallerVersion) -> Bool {
        guard version.contents != nil, let stalled = stalledDownloads[url] else { return false }
        return stalled.reason == .waitingForAccess && stalled.version == version
    }

    @discardableResult
    private func removeStalledDownload(at url: URL) -> StalledDownload? {
        bundleChecks.removeValue(forKey: url)?.cancel()
        return stalledDownloads.removeValue(forKey: url)
    }

    func stopMonitoringApproval(at url: URL, matching identity: InstallerFileSnapshot.Identity? = nil) {
        guard let stalled = stalledDownloads[url], stalled.reason != .unfinished,
              identity == nil || stalled.file.identity == identity else { return }
        removeStalledDownload(at: url)
        updateStalledChecks()
    }

    func refreshPendingApproval(at url: URL) {
        guard stalledDownloads[url]?.reason == .pendingApproval else { return }
        stalledDownloads[url]?.reason = .invalidated
        if source != nil { scheduleScan() }
    }

    private func watchForResume(
        _ url: URL, version: InstallerVersion, components: [PendingComponent], archiveFooter: Data?,
        reason: StalledDownload.Reason = .unfinished
    ) {
        bundleChecks.removeValue(forKey: url)?.cancel()
        stalledDownloads[url] = StalledDownload(
            version: version, components: components, archiveFooter: archiveFooter, reason: reason
        )
        updateStalledChecks(arrival: url)
    }

    private func updateStalledChecks(arrival: URL? = nil) {
        guard !stalledDownloads.isEmpty else {
            stalledCheck?.cancel()
            stalledCheck = nil
            stalledSchedule = StalledSchedule()
            return
        }
        guard source != nil else { return }
        if stalledCheck != nil {
            guard let arrival, stalledSchedule.shouldRestartForArrival(arrival) else { return }
        }
        stalledCheck?.cancel()
        stalledCheck = Task { [weak self, stalledSleep] in
            while !Task.isCancelled, let deadline = self?.stalledSchedule.beginSleep() {
                try? await stalledSleep(deadline)
                guard !Task.isCancelled, let files = self?.stalledDownloads, !files.isEmpty,
                      let check = self?.stalledSchedule.beginCheck() else { return }
                let updates = await Self.stalledFileUpdates(files, check: check)
                guard !Task.isCancelled, let self else { return }
                if updates.needsScan {
                    self.scheduleScan()
                }
                for url in updates.bundles {
                    guard let stalled = files[url], self.stalledDownloads[url] == stalled else { continue }
                    self.checkPendingBundle(at: url, matching: stalled)
                }
                // A completed executable or archive can leave the outer file metadata unchanged.
                for url in updates.resumed where self.stalledDownloads[url] == files[url] {
                    guard let stalled = self.removeStalledDownload(at: url) else { continue }
                    self.waitUntilReady(url, identity: stalled.file.identity)
                }
                if self.stalledDownloads.isEmpty {
                    self.stalledCheck = nil
                    self.stalledSchedule = StalledSchedule()
                    return
                }
                self.stalledSchedule.advance(
                    needsScan: updates.needsScan,
                    pendingApps: self.stalledDownloads.values.contains { $0.incompleteApp }
                )
            }
        }
    }

    private func checkPendingBundle(at url: URL, matching stalled: StalledDownload) {
        let start = ContinuousClock.now
        guard let expected = stalled.version.contents, bundleChecks[url] == nil,
              stalled.reason == .waitingForAccess || stalled.bundleSchedule.isDue(at: start) else { return }

        // Keep the shared metadata timer responsive while the serialized reader
        // walks a large app. A pause or decline cancels even a queued walk.
        bundleChecks[url] = Task(priority: .utility) { [weak self] in
            let current = await AppBundleActivity.shared.fingerprint(at: url)
            guard !Task.isCancelled, let self else { return }
            self.bundleChecks.removeValue(forKey: url)
            guard let current, self.stalledDownloads[url] == stalled else { return }
            if current == expected {
                self.stalledDownloads[url]?.bundleSchedule.confirmed(at: start)
                if stalled.reason == .waitingForAccess {
                    self.stalledDownloads[url]?.reason = .pendingApproval
                    self.onChanged()
                }
                return
            }
            // An incomplete app can remain unusable indefinitely. Retire its old
            // prompt now. A change discovered on resume is not a new arrival.
            self.removeStalledDownload(at: url)
            self.updateStalledChecks()
            let id = self.observationID
            self.onPendingBundleChange(url, stalled.version)
            guard id == self.observationID, stalled.reason == .pendingApproval else { return }
            self.waitUntilReady(url, identity: stalled.file.identity)
        }
    }

    @concurrent
    private nonisolated static func stalledFileUpdates(
        _ files: [URL: StalledDownload], check: StalledSchedule.Check
    ) async -> (needsScan: Bool, resumed: [URL], bundles: [URL]) {
        var needsScan = false
        var resumed: [URL] = []
        var bundles: [URL] = []
        for (url, stalled) in files {
            guard !Task.isCancelled else { break }
            guard check.allFiles || stalled.incompleteApp || check.arrivals.contains(url) else { continue }
            if stalled.reason == .waitingForAccess {
                do {
                    let file = try InstallerFileSnapshot.readIfPresent(at: url)
                    if file == stalled.file, stalled.version.contents != nil {
                        bundles.append(url)
                    } else {
                        needsScan = true
                    }
                } catch { continue }
            } else if InstallerFileSnapshot.read(at: url) != stalled.file {
                needsScan = true
            } else if stalled.reason == .pendingApproval, stalled.version.contents != nil {
                bundles.append(url)
            } else if stalled.incompleteApp,
                      stalled.components.contains(where: { $0.changed(in: url) }) ||
                      (check.allFiles && AppBundleMetadata.executableURL(in: url) != nil) {
                resumed.append(url)
            } else if let old = stalled.archiveFooter,
                      let latest = await ZipArchiveInspector.footer(at: url, matching: stalled.file), old != latest {
                resumed.append(url)
            }
        }
        return (needsScan, resumed, bundles)
    }

    private func waitUntilReady(_ url: URL, identity: InstallerFileSnapshot.Identity) {
        guard let kind = InstallableKind(url: url) else { return }
        readinessTasks[url] = Task { [weak self] in
            defer {
                // Cancellation removed this task already. Another file may now occupy the same path.
                if !Task.isCancelled {
                    self?.readinessTasks.removeValue(forKey: url)
                }
            }

            var failures = 0
            var archiveFooter: Data?
            var previous = await InstallerSample.read(at: url, kind: kind)
            var previousContents: AppBundleFingerprint?
            if !Task.isCancelled, kind == .appBundle, previous?.isReady == true {
                previousContents = await AppBundleActivity.shared.fingerprint(at: url)
            }
            while self != nil, !Task.isCancelled {
                if failures >= 2, let sample = previous, sample.file.isRegularFile || !sample.isReady {
                    let components = sample.file.isDirectory ? await PendingComponent.observe(in: url) : []
                    guard !Task.isCancelled else { return }
                    self?.watchForResume(
                        url, version: InstallerVersion(file: sample.file, contents: nil),
                        components: components, archiveFooter: archiveFooter
                    )
                    return
                }
                let delay: Duration = failures == 0 ? .milliseconds(750) : .seconds(min(failures, 2))
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }
                let latest = await InstallerSample.read(at: url, kind: kind)
                guard !Task.isCancelled else { return }
                guard let sample = latest, sample.file.identity == identity else {
                    // An unfinished read cannot become a handled baseline on the next scan.
                    if self?.knownInstallables[url]?.identity == identity {
                        self?.knownInstallables.removeValue(forKey: url)
                    }
                    self?.scheduleScan()
                    return
                }

                if sample != previous {
                    previous = sample
                    archiveFooter = nil
                    previousContents = nil
                    failures = 0
                    continue
                }
                guard sample.isReady else {
                    failures += 1
                    continue
                }

                if kind == .appBundle {
                    // A write can start in a previously visited directory while a walk is still
                    // running. Require two complete matching walks separated by the settling delay.
                    let contents = await AppBundleActivity.shared.fingerprint(at: url)
                    guard !Task.isCancelled else { return }
                    guard let contents, contents == previousContents else {
                        previousContents = contents
                        failures = min(failures + 1, 2)
                        continue
                    }
                    // A large tree walk may have overlapped another copy or a replacement.
                    guard await InstallerSample.read(at: url, kind: kind) == sample else { continue }
                    guard !Task.isCancelled else { return }
                }

                var shouldDetect = true
                if kind == .zipArchive {
                    if failures == 1 {
                        archiveFooter = await ZipArchiveInspector.stalledFooterIfNeeded(at: url, matching: sample.file)
                        guard !Task.isCancelled else { return }
                    }
                    do {
                        shouldDetect = try await ZipArchiveInspector.findAppEntry(in: url) != nil
                    } catch {
                        guard !Task.isCancelled else { return }
                        self?.onLog("Zip inspection failed for \(url.lastPathComponent): \(error.localizedDescription)")
                        failures += 1
                        continue
                    }
                }

                guard let self, !Task.isCancelled else { return }
                // The file may have changed during ZIP inspection. Never enqueue its stale result.
                guard InstallerFileSnapshot.read(at: url) == sample.file else { continue }
                // The initial directory scan already refreshed the list. Only request another
                // coalesced scan if this file continued changing after that observation.
                if self.knownInstallables[url] != sample.file {
                    self.scheduleScan()
                }
                if shouldDetect {
                    self.onLog("Detected installer: \(url.lastPathComponent)")
                    self.onDetected(url, InstallerVersion(file: sample.file, contents: previousContents))
                } else {
                    self.onLog("Zip ignored because no app was found: \(url.lastPathComponent)")
                }
                return
            }
        }
    }

    private nonisolated static func currentInstallables(
        in downloadsURL: URL, using read: EntryReader
    ) -> DirectoryScan? {
        guard let urls = try? InstallerFileSnapshot.contentsOfDirectory(at: downloadsURL) else { return nil }

        var result = DirectoryScan()
        for url in urls {
            guard let kind = InstallableKind(url: url) else { continue }
            do {
                guard let file = try read(url), kind.accepts(file) else { continue }
                result.files[url] = file
            } catch {
                result.unreadable.insert(url)
            }
        }
        return result
    }
}

private nonisolated struct InstallerSample: Equatable, Sendable {
    let file: InstallerFileSnapshot
    let executable: InstallerFileSnapshot?
    let bundleContents: [InstallerFileSnapshot?]

    var isReady: Bool {
        if file.isRegularFile { return file.size > 0 }
        guard let executable else { return false }
        return executable.isRegularFile && executable.size > 0
    }

    @concurrent
    static func read(at url: URL, kind: InstallableKind) async -> Self? {
        guard !Task.isCancelled, let file = InstallerFileSnapshot.read(at: url), kind.accepts(file) else { return nil }
        // A package's root can be unchanged while Finder is still copying its executable or resources.
        guard kind == .appBundle else {
            return Self(file: file, executable: nil, bundleContents: [])
        }
        // Check common package directories without repeatedly walking the entire app.
        let contents = url.appendingPathComponent("Contents", isDirectory: true)
        let paths = ["Info.plist", "MacOS", "Frameworks", "Resources", "PlugIns", "_CodeSignature"]
        return Self(
            file: file,
            executable: AppBundleMetadata.executableURL(in: url).flatMap(InstallerFileSnapshot.read),
            bundleContents: paths.map { InstallerFileSnapshot.read(at: contents.appendingPathComponent($0)) }
        )
    }
}

/// Serialize tree checks so a batch of copied apps cannot launch many simultaneous disk walks.
private actor AppBundleActivity {
    static let shared = AppBundleActivity()

    // Unreadable subtrees and transient failures must never count as a stable bundle.
    func fingerprint(at url: URL) -> AppBundleFingerprint? {
        try? AppBundleFingerprint.read(at: url)
    }
}
