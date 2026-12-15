import Darwin
import Foundation

@MainActor
final class DownloadsWatcher {
    typealias EntryReader = @Sendable (URL) throws -> InstallerFileSnapshot?
    typealias InitialEntryReader = @Sendable (String, Int32) throws -> InstallerFileSnapshot?

    private let downloadsURL: URL
    private let readEntry: EntryReader
    private let readInitialEntry: InitialEntryReader
    private let stalledSleep: @MainActor (ContinuousClock.Instant) async throws -> Void
    private let onDetected: @MainActor (URL, InstallerVersion) -> Void
    private let onPendingBundleChange: @MainActor (URL, InstallerVersion) -> Void
    private let onChanged: @MainActor () -> Void
    private let onLog: @MainActor (String) -> Void

    private nonisolated enum InitialIdentity: Equatable, Sendable {
        case known(InstallerFileSnapshot)
        case unreadable
    }

    private nonisolated struct DirectoryScan: Sendable {
        var files = [URL: InstallerFileSnapshot]()
        var unreadable = Set<URL>()
    }

    // A fresh seed is provisional through the first registered scan. A reconnect
    // already has a baseline from a previously confirmed directory.
    private enum Registration { case manual, background, reconnect }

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
    private var registration: Registration?
    private var nextRetryDelay = 1
    private var reconcileTask: Task<Void, Never>?
    private var needsReconciliation = false

    init(
        downloadsURL: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads"),
        readEntry: @escaping EntryReader = InstallerFileSnapshot.readIfPresent(at:),
        readInitialEntry: @escaping InitialEntryReader = InstallerFileSnapshot.readIfPresent(_:relativeTo:),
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
        self.readInitialEntry = readInitialEntry
        self.stalledSleep = stalledSleep
        self.onDetected = onDetected
        self.onPendingBundleChange = onPendingBundleChange
        self.onChanged = onChanged
        self.onLog = onLog
    }

    func retryIfDisconnected(afterWake: Bool = false) {
        guard let reconnectTask, registration == nil else { return }
        reconnectTask.cancel()
        self.reconnectTask = nil
        nextRetryDelay = 1
        // Reselecting a never-connected folder explicitly establishes the same immediate
        // boundary as start(). A wake can retry a slow or missing volume in the background.
        if afterWake || initialIdentities != nil {
            scheduleReconnect(immediately: true)
        } else if !startDirectoryEvents() {
            scheduleReconnect()
        }
    }

    /// A mount or symlink above the watched folder may change without invalidating the
    /// old descriptor. Reconcile missed arrivals even when the folder itself is unchanged.
    func reconcileAfterWake() {
        guard source != nil else {
            retryIfDisconnected(afterWake: true)
            return
        }
        // A second wake can arrive after the first lookup sampled the previous mount.
        needsReconciliation = true
        guard reconcileTask == nil else { return }
        needsReconciliation = false

        guard let descriptor = copyDirectoryDescriptor() else {
            // Opening the source can consume the last available descriptor.
            // Back off instead of repeatedly opening and cancelling it.
            reconnect(afterReadFailure: true)
            return
        }
        let id = observationID
        reconcileTask = Task { [weak self, downloadsURL] in
            let sameFolder = await Self.matchesDirectory(downloadsURL, descriptor: descriptor)
            guard !Task.isCancelled, let self, self.observationID == id else { return }
            self.reconcileTask = nil
            if !sameFolder {
                self.reconnect(afterReadFailure: self.registration != nil)
            } else if self.needsReconciliation {
                self.reconcileAfterWake()
            } else {
                self.scheduleScan()
            }
        }
    }

    // The source's cancel handler may close and reuse its descriptor during a slow
    // filesystem lookup. Give the background check its own short-lived reference.
    private func copyDirectoryDescriptor() -> Int32? {
        guard let source, let active = Int32(exactly: source.handle) else { return nil }
        let descriptor = fcntl(active, F_DUPFD_CLOEXEC, 0)
        return descriptor >= 0 ? descriptor : nil
    }

    @concurrent
    private nonisolated static func matchesDirectory(_ url: URL, descriptor: Int32) async -> Bool {
        defer { close(descriptor) }
        return !Task.isCancelled && sameDirectory(url, watched: descriptor)
    }

    private nonisolated static func sameDirectory(_ url: URL, watched: Int32, listing: Int32? = nil) -> Bool {
        var current = stat()
        // Follow folder symlinks, just as open(O_DIRECTORY) does when creating the source.
        guard fstatat(AT_FDCWD, url.path, &current, 0) == 0, current.st_mode & S_IFMT == S_IFDIR else { return false }
        func matches(_ descriptor: Int32) -> Bool {
            var file = stat()
            return fstat(descriptor, &file) == 0 && current.st_dev == file.st_dev && current.st_ino == file.st_ino
        }
        return matches(watched) && (listing.map(matches) ?? true)
    }

    func start(preparingInBackground: Bool = false) {
        stop()
        nextRetryDelay = 1
        onLog("Starting watcher for \(downloadsURL.path)")
        if preparingInBackground {
            // The login volume may still be coming online. Reuse the first
            // connection worker so opening a window never waits on a directory read.
            scheduleReconnect(immediately: true)
        } else if !startDirectoryEvents() {
            scheduleReconnect()
        }
    }

    func stop() {
        observationID = UUID()
        source?.cancel()
        source = nil
        reconnectTask?.cancel()
        reconnectTask = nil
        registration = nil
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

    private func startDirectoryEvents(
        using opened: Int32? = nil, prepared: [String: InitialIdentity]? = nil
    ) -> Bool {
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
        if registration == .reconnect { return true }
        guard let existing = prepared ?? Self.initialInstallerIdentities(in: downloadsURL, read: readInitialEntry) else {
            source.cancel()
            self.source = nil
            return false
        }
        if registration == nil { registration = .manual }
        initialIdentities = existing
        onLog("Seeded \(existing.count) existing installable file(s)")
        return true
    }

    /// Manual restarts take this snapshot before returning. Automatic launch and
    /// retries before the first connection take it on a worker. Later reconnects
    /// reuse the retained baseline so files added during an outage are detected.
    private nonisolated static func initialInstallerIdentities(
        in downloadsURL: URL, read: InitialEntryReader, matching watched: Int32? = nil
    ) -> [String: InitialIdentity]? {
        guard let directory = opendir(downloadsURL.path) else { return nil }
        defer { closedir(directory) }
        let descriptor = dirfd(directory)
        var result = [String: InitialIdentity]()
        while true {
            if watched != nil, Task.isCancelled { return nil }
            errno = 0
            guard let entry = readdir(directory) else {
                guard errno == 0 else { return nil }
                // A slow first reconnect can span a remount or a symlink retarget.
                // Never apply names from one directory to another one's event source.
                if let watched, !sameDirectory(downloadsURL, watched: watched, listing: descriptor) { return nil }
                return result
            }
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
                guard let file = try read(name, descriptor),
                      kind.accepts(file) else { continue }
                result[name] = .known(file)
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
        let unverifiedSeed = registration == .manual || registration == .background
        var handled = initialIdentities ?? [:]
        for (url, file) in knownInstallables where !isUnfinished(url) {
            handled[url.lastPathComponent] = .known(file)
        }
        stop()
        // Do not carry an unconfirmed first snapshot to a different directory.
        if !unverifiedSeed { initialIdentities = handled }
        // Keep pending versions, but do not poll a disconnected folder.
        stalledDownloads = pending
        scheduleReconnect(immediately: !afterReadFailure)
    }

    @concurrent
    private nonisolated static func reopen(
        _ folder: URL, seedWith read: InitialEntryReader?
    ) async -> (descriptor: Int32, missing: Bool, prepared: [String: InitialIdentity]?) {
        let descriptor = open(folder.path, O_EVTONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else { return (-1, errno == ENOENT || errno == ENOTDIR, nil) }
        // Only the first successful connection needs a baseline. The registration
        // scan will pick up arrivals between this read and activation on the main actor.
        guard let read else { return (descriptor, false, nil) }
        guard !Task.isCancelled, let existing = initialInstallerIdentities(in: folder, read: read, matching: descriptor) else {
            close(descriptor)
            return (-1, false, nil)
        }
        return (descriptor, false, existing)
    }

    private func scheduleReconnect(immediately: Bool = false) {
        if !immediately && nextRetryDelay == 1 {
            onLog("Waiting for watcher folder: \(downloadsURL.path)")
        }
        reconnectTask = Task { [weak self, downloadsURL, readInitialEntry] in
            var immediate = immediately
            var reportedMissing = false
            while !Task.isCancelled {
                if !immediate {
                    guard let delay = self?.nextRetryDelay else { return }
                    try? await Task.sleep(for: .seconds(delay))
                    guard !Task.isCancelled else { return }
                    self?.nextRetryDelay = min(delay * 2, 30)
                }
                let needsSeed = self?.initialIdentities == nil
                self?.registration = needsSeed ? .background : .reconnect
                let attempt = await Self.reopen(downloadsURL, seedWith: needsSeed ? readInitialEntry : nil)
                guard !Task.isCancelled, let self else {
                    if attempt.descriptor >= 0 { close(attempt.descriptor) }
                    return
                }
                if attempt.descriptor >= 0, self.startDirectoryEvents(using: attempt.descriptor, prepared: attempt.prepared) {
                    self.reconnectTask = nil
                    return
                }
                self.registration = nil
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
        guard source != nil else { return }
        // A single operation such as renaming a browser download can emit several directory events.
        needsRescan = true
        guard scanTask == nil else { return }
        let id = observationID
        scanTask = Task(priority: .utility) { [weak self, downloadsURL, readEntry] in
            while self?.needsRescan == true {
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled, self?.observationID == id else { return }
                self?.needsRescan = false
                var watched: Int32?
                if self?.registration != nil {
                    guard let descriptor = self?.copyDirectoryDescriptor() else {
                        self?.reconnect(afterReadFailure: true)
                        return
                    }
                    watched = descriptor
                }
                let current = await Self.currentInstallables(in: downloadsURL, using: readEntry, matching: watched)
                guard let self, !Task.isCancelled, self.observationID == id else { return }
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
        let refreshAfterRegistration = registration == .background || registration == .reconnect
        if registration == .reconnect { onLog("Reconnected watcher for \(downloadsURL.path)") }
        registration = nil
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
                retained[name] = .known(known)
            }
        }
        initialIdentities = retained.isEmpty ? nil : retained

        let firstComparison = previous.isEmpty
        var unchanged = 0
        if !baseline.isEmpty {
            for (url, file) in current {
                guard let original = baseline[url.lastPathComponent] else { continue }
                if case .known(let initial) = original, initial.identity != file.identity { continue }
                // Same-file writes between startup and registration must refresh the list.
                // Only a new identity is eligible for an install prompt.
                previous[url] = file
                if original == .known(file) { unchanged += 1 }
            }
        }
        let changed = firstComparison ? unchanged != current.count : current != previous
        var resumed = false
        for (url, stalled) in stalledDownloads {
            // A live watch already knows which version triggered the prompt.
            // Keep that comparison across temporary lookup failures.
            if scan.unreadable.contains(url), stalled.reason != .unfinished { continue }
            if stalled.reason == .waitingForAccess {
                // Only an unreadable restart needs a new baseline.
                previous[url] = current[url]
                if current[url] == stalled.file {
                    // An accessible root does not prove the app's contents survived unchanged.
                    guard stalled.version.contents == nil else { continue }
                    stalledDownloads[url]?.reason = .pendingApproval
                } else {
                    removeStalledDownload(at: url)
                }
                resumed = true
                continue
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
        guard refreshAfterRegistration || accessChanged || changed || resumed
            || unchanged + retained.count != baseline.count else { return }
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
            let current: InstallerFileSnapshot?
            do { current = try InstallerFileSnapshot.readIfPresent(at: url) }
            catch { continue }
            if current != stalled.file || (stalled.reason == .waitingForAccess && stalled.version.contents == nil) {
                needsScan = true
            } else if stalled.version.contents != nil,
                      stalled.reason == .pendingApproval || stalled.reason == .waitingForAccess {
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

    @concurrent
    private nonisolated static func currentInstallables(
        in downloadsURL: URL, using read: EntryReader, matching watched: Int32?
    ) async -> DirectoryScan? {
        defer { if let watched { close(watched) } }
        guard !Task.isCancelled,
              let urls = try? InstallerFileSnapshot.contentsOfDirectory(at: downloadsURL) else { return nil }

        var result = DirectoryScan()
        for url in urls {
            guard !Task.isCancelled else { return nil }
            guard let kind = InstallableKind(url: url) else { continue }
            do {
                guard let file = try read(url), kind.accepts(file) else { continue }
                result.files[url] = file
            } catch {
                result.unreadable.insert(url)
            }
        }
        // A mount or ancestor symlink can change even during the entry lookups.
        // Only publish the scan if the path still names the registered folder.
        guard !Task.isCancelled else { return nil }
        if let watched, !sameDirectory(downloadsURL, watched: watched) { return nil }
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
