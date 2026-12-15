import Darwin
import Foundation

@MainActor
final class DownloadsWatcher {
    private let downloadsURL: URL
    private let onDetected: @MainActor (URL) -> Void
    private let onChanged: @MainActor () -> Void
    private let onLog: @MainActor (String) -> Void
    private var initialIdentities: [String: InstallerFileSnapshot.Identity]?
    private var knownInstallables = [URL: InstallerFileSnapshot]()
    private var readinessTasks = [URL: Task<Void, Never>]()
    private var scanTask: Task<Void, Never>?
    private var needsRescan = false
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
        scanTask?.cancel()
        scanTask = nil
        needsRescan = false
        for task in readinessTasks.values {
            task.cancel()
        }
        readinessTasks.removeAll()
        initialIdentities = nil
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
    private func initialInstallerIdentities() -> [String: InstallerFileSnapshot.Identity]? {
        guard let directory = opendir(downloadsURL.path) else { return nil }
        defer { closedir(directory) }
        let descriptor = dirfd(directory)
        var result = [String: InstallerFileSnapshot.Identity]()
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
            guard let file = InstallerFileSnapshot.read(name, relativeTo: descriptor), kind.accepts(file) else { continue }
            result[name] = file.identity
        }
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
                guard let self, !Task.isCancelled else { return }
                if self.startDirectoryEvents() {
                    self.reconnectTask = nil
                    self.onChanged()
                    return
                }
                delay = min(delay * 2, 30)
            }
        }
    }

    private func scheduleScan() {
        // A single operation such as renaming a browser download can emit several directory events.
        needsRescan = true
        guard scanTask == nil else { return }
        scanTask = Task { [weak self, downloadsURL] in
            while self?.needsRescan == true {
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled else { return }
                self?.needsRescan = false
                let current = await Task.detached(priority: .utility) {
                    Self.currentInstallables(in: downloadsURL)
                }.value
                guard let self, !Task.isCancelled else { return }
                guard let current else {
                    self.reconnect()
                    return
                }
                self.scanForReadyInstallables(current)
            }
            if !Task.isCancelled {
                self?.scanTask = nil
            }
        }
    }

    private func scanForReadyInstallables(_ current: [URL: InstallerFileSnapshot]) {
        var previous = knownInstallables
        knownInstallables = current
        if let initialIdentities {
            self.initialIdentities = nil
            previous = current.filter { url, file in
                initialIdentities[url.lastPathComponent] == file.identity
            }
            guard previous.count != current.count || previous.count != initialIdentities.count else { return }
        } else if current == previous {
            return
        }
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

    private func waitUntilReady(_ url: URL, identity: InstallerFileSnapshot.Identity) {
        guard let kind = InstallableKind(url: url) else { return }
        readinessTasks[url] = Task { [weak self] in
            defer {
                // Cancellation removed this task already. Another file may now occupy the same path.
                if !Task.isCancelled {
                    self?.readinessTasks.removeValue(forKey: url)
                }
            }

            // Directory events do not cover writes to the files inside it. Recheck only new candidates,
            // slowing down and eventually stopping if a download remains empty or unreadable.
            let delays: [Duration] = [
                .milliseconds(750), .seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(15), .seconds(30)
            ]
            var failures = 0
            var previous = await InstallerSample.read(at: url, kind: kind)
            while self != nil, !Task.isCancelled, failures < delays.count {
                try? await Task.sleep(for: delays[failures])
                guard !Task.isCancelled else { return }
                let latest = await InstallerSample.read(at: url, kind: kind)
                guard !Task.isCancelled else { return }
                guard let sample = latest, sample.file.identity == identity else {
                    self?.scheduleScan()
                    return
                }

                if sample != previous {
                    previous = sample
                    failures = 0
                    continue
                }
                // Two failed reads of unchanged bytes are enough. Later checks only sample metadata.
                guard sample.isReady, failures < 2 else {
                    failures += 1
                    continue
                }

                var shouldDetect = true
                if kind == .zipArchive {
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
                    self.onDetected(url)
                } else {
                    self.onLog("Zip ignored because no app was found: \(url.lastPathComponent)")
                }
                return
            }
        }
    }

    private nonisolated static func currentInstallables(in downloadsURL: URL) -> [URL: InstallerFileSnapshot]? {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: downloadsURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }

        var result = [URL: InstallerFileSnapshot]()
        for url in urls {
            guard let kind = InstallableKind(url: url),
                  let file = InstallerFileSnapshot.read(at: url),
                  kind.accepts(file) else { continue }
            result[url] = file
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
