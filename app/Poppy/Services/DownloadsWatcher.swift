import Foundation

@MainActor
final class DownloadsWatcher {
    private let downloadsURL: URL
    private let onDetected: @MainActor (URL) -> Void
    private let onChanged: @MainActor () -> Void
    private let onLog: @MainActor (String) -> Void
    private let maxZipInspectionStableFailures = 5
    private var knownInstallables = Set<URL>()
    private var zipInspectionTasks = [URL: Task<Void, Never>]()
    private var zipRetryStates = [URL: ZipRetryState]()
    private var source: DispatchSourceFileSystemObject?
    private var observationID = UUID()
    private var reconnectTask: Task<Void, Never>?

    init(
        downloadsURL: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads"),
        onDetected: @escaping @MainActor (URL) -> Void,
        onChanged: @escaping @MainActor () -> Void = {},
        onLog: @escaping @MainActor (String) -> Void = { _ in }
    ) {
        self.downloadsURL = downloadsURL
        self.onDetected = onDetected
        self.onChanged = onChanged
        self.onLog = onLog
    }

    func retryIfDisconnected() {
        if reconnectTask != nil { start() }
    }

    func start() {
        stop()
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
        for task in zipInspectionTasks.values {
            task.cancel()
        }
        zipInspectionTasks.removeAll()
        zipRetryStates.removeAll()
        knownInstallables.removeAll()
    }

    private func startDirectoryEvents() -> Bool {
        let descriptor = open(downloadsURL.path, O_EVTONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else { return false }

        let invalidationEvents: DispatchSource.FileSystemEvent = [.delete, .rename, .revoke]
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor,
            eventMask: invalidationEvents.union([.write, .extend, .attrib]),
            queue: .main
        )
        let id = UUID()
        observationID = id
        source.setEventHandler { [weak self] in
            guard let self, self.observationID == id, let source = self.source else { return }
            if !source.data.isDisjoint(with: invalidationEvents) {
                self.reconnect()
                return
            }
            self.onLog("Filesystem event received")
            self.scanForReadyInstallables()
        }
        // Dispatch may still use the descriptor until this handler runs. A restart has its own descriptor.
        source.setCancelHandler { close(descriptor) }
        self.source = source
        source.resume()

        guard let existing = currentInstallables() else {
            source.cancel()
            self.source = nil
            return false
        }
        knownInstallables = Set(existing)
        onLog("Seeded \(knownInstallables.count) existing installable file(s)")
        return true
    }

    private func reconnect() {
        stop()
        if !startDirectoryEvents() {
            scheduleReconnect()
        }
        onChanged()
    }

    private func scheduleReconnect() {
        onLog("Waiting for watcher folder: \(downloadsURL.path)")
        reconnectTask = Task { [weak self] in
            var delay = 1
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(delay))
                } catch {
                    return
                }
                guard let self else { return }
                if self.startDirectoryEvents() {
                    self.reconnectTask = nil
                    self.onChanged()
                    return
                }
                delay = min(delay * 2, 30)
            }
        }
    }

    private func scanForReadyInstallables() {
        guard let currentInstallables = currentInstallables() else {
            reconnect()
            return
        }
        let currentInstallableSet = Set(currentInstallables)
        onLog("Scanned \(currentInstallables.count) installable-looking file(s)")

        knownInstallables.formIntersection(currentInstallableSet)
        for (url, task) in zipInspectionTasks where !currentInstallableSet.contains(url) {
            task.cancel()
            zipInspectionTasks.removeValue(forKey: url)
        }
        zipRetryStates = zipRetryStates.filter { currentInstallableSet.contains($0.key) }

        onChanged()

        for url in currentInstallables where !knownInstallables.contains(url) {
            if InstallableKind(url: url) == .zipArchive {
                onLog("Inspecting zip before detection: \(url.lastPathComponent)")
                inspectZipInstallable(url)
                continue
            }
            knownInstallables.insert(url)
            onLog("Detected installer: \(url.lastPathComponent)")
            onDetected(url)
        }
    }

    private func inspectZipInstallable(_ url: URL, retry: Bool = false) {
        guard zipInspectionTasks[url] == nil else { return }
        zipInspectionTasks[url] = Task { [weak self] in
            if retry {
                do {
                    try await Task.sleep(for: .seconds(1))
                } catch {
                    return
                }
                guard let self else { return }
                guard FileManager.default.fileExists(atPath: url.path) else {
                    self.zipInspectionTasks.removeValue(forKey: url)
                    return
                }
                self.onLog("Retrying zip inspection: \(url.lastPathComponent)")
            }

            let result: Result<String?, Error>
            do {
                result = .success(try await ZipArchiveInspector.findAppEntry(in: url))
            } catch {
                result = .failure(error)
            }

            guard let self, !Task.isCancelled else { return }
            self.zipInspectionTasks.removeValue(forKey: url)
            switch result {
            case .success(.some):
                self.zipRetryStates.removeValue(forKey: url)
                self.knownInstallables.insert(url)
                self.onLog("Zip contains an app: \(url.lastPathComponent)")
                self.onDetected(url)
            case .success(.none):
                self.zipRetryStates.removeValue(forKey: url)
                self.knownInstallables.insert(url)
                self.onLog("Zip ignored because no app was found: \(url.lastPathComponent)")
                self.onChanged()
            case .failure(let error):
                self.onLog("Zip inspection failed for \(url.lastPathComponent): \(error.localizedDescription)")
                self.scheduleZipInspectionRetry(for: url)
            }
        }
    }

    private func scheduleZipInspectionRetry(for url: URL) {
        let currentSize = fileSize(for: url)
        let state = zipRetryStates[url] ?? ZipRetryState(lastObservedSize: currentSize, stableFailureCount: 0)
        let nextStableFailureCount = state.lastObservedSize == currentSize ? state.stableFailureCount + 1 : 0

        guard nextStableFailureCount <= maxZipInspectionStableFailures else {
            zipRetryStates.removeValue(forKey: url)
            knownInstallables.insert(url)
            onLog("Stopped retrying zip inspection after stable failures: \(url.lastPathComponent)")
            onChanged()
            return
        }

        zipRetryStates[url] = ZipRetryState(
            lastObservedSize: currentSize,
            stableFailureCount: nextStableFailureCount
        )
        inspectZipInstallable(url, retry: true)
    }

    private func currentInstallables() -> [URL]? {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: downloadsURL,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }

        return urls.filter { url in
            InstallableKind(url: url) != nil
                && !url.lastPathComponent.hasSuffix(".download")
                && !url.lastPathComponent.hasSuffix(".crdownload")
        }
    }

    private func fileSize(for url: URL) -> Int? {
        (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize)
    }
}

private struct ZipRetryState {
    let lastObservedSize: Int?
    let stableFailureCount: Int
}
