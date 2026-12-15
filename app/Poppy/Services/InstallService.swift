import AppKit
import Darwin
import Foundation

/// Preserve the underlying error, including cancellation, even if more than
/// one cleanup step failed. A partially cleaned install must not be retried.
nonisolated struct InstallCleanupFailure: LocalizedError {
    let cause: any Error
    let warning: String

    init(cause: any Error, warning: String) {
        if let prior = cause as? Self {
            self.cause = prior.cause
            self.warning = "\(prior.warning) \(warning)"
        } else {
            self.cause = cause
            self.warning = warning
        }
    }

    var errorDescription: String? { "\(cause.localizedDescription) \(warning)" }
}

nonisolated enum InstallServiceError: LocalizedError {
    case missingFile(URL)
    case cancelled
    case attachFailed(String)
    case archiveReadFailed(String)
    case archiveExtractFailed(String)
    case noMountPoint
    case unverifiedMount
    case noAppFound
    case installFolderNotWritable(URL)
    case appRunning(String)
    case replaceFailed(appName: String, message: String)
    case copyFailed(String)

    var errorDescription: String? {
        switch self {
        case .missingFile(let url):
            "The installer at \(url.path) changed or moved. Check the current download and try again."
        case .cancelled:
            "Install cancelled."
        case .attachFailed(let message):
            "Could not mount the disk image. \(message)"
        case .archiveReadFailed(let message):
            "Could not inspect the ZIP archive. \(message)"
        case .archiveExtractFailed(let message):
            "Could not extract the app from the ZIP archive. \(message)"
        case .noMountPoint:
            "The disk image mounted, but macOS did not report a mount point."
        case .unverifiedMount:
            "Could not verify a private mount of the disk image. Eject other copies and try again."
        case .noAppFound:
            "No .app bundle was found."
        case .installFolderNotWritable(let url):
            "Poppy does not have permission to write to \(url.path)."
        case .appRunning(let appName):
            "\(appName) is currently running. Quit it and try again."
        case .replaceFailed(let appName, let message):
            "Could not replace the existing \(appName). \(message)"
        case .copyFailed(let message):
            "Could not copy the app into the install folder. \(message)"
        }
    }
}

nonisolated struct InstallResult: Sendable {
    /// Staging and placement use a same-volume rename. The directory's change
    /// time can change on rename, but the directory and executable must survive.
    fileprivate struct InstalledCopy: Equatable, Sendable {
        let identity: InstallerFileSnapshot.Identity
        let executable: InstallerFileSnapshot
        let bundleIdentifier: String?

        init?(at url: URL) {
            guard let app = InstallerFileSnapshot.read(at: url), app.isDirectory,
                  let metadata = AppBundleMetadata.validatedApplication(in: url),
                  let executable = InstallerFileSnapshot.read(at: metadata.executable),
                  executable.isRegularFile else { return nil }
            identity = app.identity
            self.executable = executable
            bundleIdentifier = metadata.bundleIdentifier
        }
    }

    fileprivate struct PreviousVersion: Sendable {
        let url: URL
        let identity: InstallerFileSnapshot.Identity

        var isCurrent: Bool { InstallerFileSnapshot.read(at: url)?.identity == identity }

        var recoveryMessage: String {
            isCurrent
                ? "The previous version was kept at \(url.path)."
                : "The previous version changed or could not be verified at \(url.path)."
        }
    }

    enum SourceCleanup: Sendable, Equatable {
        /// Cleanup was disabled, unnecessary, cancelled or skipped to preserve a mounted image.
        case kept
        case trashed
        /// Requested cleanup could not finish, including when the original changed
        /// or moved and it was no longer safe to attempt a Trash operation.
        case failed
    }

    let appURL: URL
    /// Non-fatal cleanup problems that happened after the app was installed.
    var warnings: [String]
    var sourceCleanup: SourceCleanup = .kept
    var sourceKey: String?
    var bundleIdentifier: String? { installedCopy?.bundleIdentifier }
    var installedIdentity: InstallerFileSnapshot.Identity? { installedCopy?.identity }
    fileprivate var installedCopy: InstalledCopy?
    fileprivate var installedContents: AppBundleFingerprint?
    fileprivate var previousVersion: PreviousVersion?
}

nonisolated final class InstallService: Sendable {
    /// Cleanup runs on every exit. Only remove the directory allocated to this
    /// install, never another folder that happens to have taken its place.
    private struct TemporaryDirectory {
        let url: URL
        let identity: InstallerFileSnapshot.Identity

        init(_ url: URL) throws {
            guard let entry = InstallerFileSnapshot.read(at: url), entry.isDirectory else {
                throw InstallServiceError.copyFailed("Could not verify the temporary folder at \(url.path).")
            }
            self.url = url
            identity = entry.identity
        }

        func remove(using clear: (Int32) throws -> Void, warnings: inout [String]) {
            // Foundation can grant access to a replacement folder without
            // granting access to its parent. Open just the folder we allocated.
            let owned = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard owned >= 0 else {
                guard errno != ENOENT else { return }
                let cause = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                warnings.append("Could not open the temporary folder at \(url.path). \(cause.localizedDescription)")
                return
            }
            defer { close(owned) }
            do {
                guard try InstallerFileSnapshot.readIfPresent(".", relativeTo: owned)?.identity == identity else {
                    warnings.append("Could not verify the temporary folder at \(url.path). Check this location for remaining files.")
                    return
                }
                try clear(owned)
                // Recheck before removing the empty root. rmdir cannot remove
                // a replacement file, symlink or nonempty folder.
                guard InstallerFileSnapshot.read(at: url)?.identity == identity else {
                    warnings.append("The temporary folder moved during cleanup. Check \(location(of: owned)).")
                    return
                }
                guard rmdir(url.path) == 0 || errno == ENOENT else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            } catch {
                warnings.append("Could not remove the temporary folder at \(location(of: owned)). \(error.localizedDescription)")
            }
        }

        // Resolve a moved folder for diagnostics only, never for deletion.
        private func location(of descriptor: Int32) -> String {
            if InstallerFileSnapshot.read(at: url)?.identity == identity { return url.path }
            var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            guard fcntl(descriptor, F_GETPATH, &path) == 0 else { return url.path }
            return path.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        }
    }

    /// Even removefileat(fd, ".", REMOVEFILE_RECURSIVE) can follow a reused
    /// pathname midway through traversal. Resolve every entry from its open
    /// parent instead. Never follow links or descend into another mount.
    static func removeTemporaryContents(_ directory: Int32, beforeUnlink: (() throws -> Void)? = nil) throws {
        guard directory >= 0, let root = try InstallerFileSnapshot.readIfPresent(".", relativeTo: directory) else {
            throw POSIXError(.EBADF)
        }

        func clear(_ name: String, in parent: Int32, expected: InstallerFileSnapshot.Identity) throws {
            let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            guard let entries = fdopendir(fd) else {
                let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                close(fd)
                throw error
            }
            defer { closedir(entries) }
            let folder = dirfd(entries)
            guard try InstallerFileSnapshot.readIfPresent(".", relativeTo: folder)?.identity == expected else {
                throw POSIXError(.ESTALE)
            }
            while true {
                errno = 0
                guard let entry = readdir(entries) else {
                    guard errno == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                    return
                }
                let child = withUnsafePointer(to: &entry.pointee.d_name) { pointer in
                    String(validatingCString: UnsafeRawPointer(pointer).assumingMemoryBound(to: CChar.self))
                }
                guard let child else { throw POSIXError(.EILSEQ) }
                if child == "." || child == ".." { continue }
                guard let file = try InstallerFileSnapshot.readIfPresent(child, relativeTo: folder) else {
                    throw POSIXError(.ESTALE)
                }
                guard file.identity.device == root.identity.device else { throw POSIXError(.EXDEV) }
                if file.isDirectory {
                    try clear(child, in: folder, expected: file.identity)
                }
                try beforeUnlink?()
                guard try InstallerFileSnapshot.readIfPresent(child, relativeTo: folder)?.identity == file.identity else {
                    throw POSIXError(.ESTALE)
                }
                guard unlinkat(folder, child, file.isDirectory ? AT_REMOVEDIR : 0) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
        }
        try clear(".", in: directory, expected: root.identity)
    }

    private struct Source: Sendable {
        let url: URL
        let kind: InstallableKind
        let cleanupRequested: Bool
        private(set) var snapshot: InstallerFileSnapshot
        let appContents: AppBundleFingerprint?

        init(url: URL, kind: InstallableKind, cleanupRequested: Bool, expectedIdentity: InstallerFileSnapshot.Identity?) throws {
            guard let snapshot = InstallerFileSnapshot.read(at: url),
                  expectedIdentity == nil || snapshot.identity == expectedIdentity else {
                throw InstallServiceError.missingFile(url)
            }
            guard kind.accepts(snapshot) else {
                throw kind == .appBundle ? InstallServiceError.noAppFound : InstallServiceError.missingFile(url)
            }
            self.url = url
            self.kind = kind
            self.cleanupRequested = cleanupRequested
            self.snapshot = snapshot
            if kind == .appBundle {
                guard AppBundleMetadata.executableURL(in: url) != nil else { throw InstallServiceError.noAppFound }
                appContents = try AppBundleFingerprint.read(at: url)
            } else {
                appContents = nil
            }
        }

        private var isUnchanged: Bool {
            InstallerFileSnapshot.read(at: url) == snapshot
        }

        mutating func recordMount(observation: ImageWriteObservation?) throws {
            guard let current = InstallerFileSnapshot.read(at: url), current.isRegularFile,
                  current.identity == snapshot.identity, current.modificationDate == snapshot.modificationDate,
                  current.size == snapshot.size, observation?.wasUnmodified ?? (current == snapshot) else {
                throw InstallServiceError.missingFile(url)
            }
            // The first read-only attach can set an attribute. Only permit that
            // change across the attach itself, then verify and persist the new ctime.
            snapshot = current
        }

        func verify(includingContents: Bool = false) throws {
            if Task.isCancelled { throw InstallServiceError.cancelled }
            guard isUnchanged else { throw InstallServiceError.missingFile(url) }
            if includingContents, let appContents {
                // The path itself can be replaced while a large bundle is being checked.
                guard try AppBundleFingerprint.read(at: url) == appContents, isUnchanged else {
                    throw InstallServiceError.missingFile(url)
                }
            }
        }
    }

    /// Observe writes while hdiutil is allowed to update file attributes. A
    /// synchronous poll also catches a same-length write with its mtime restored.
    private final class ImageWriteObservation {
        private let descriptor: Int32
        private let queue: Int32

        init?(_ url: URL) {
            let file = open(url.path, O_EVTONLY | O_CLOEXEC | O_NOFOLLOW)
            guard file >= 0 else { return nil }
            let events = kqueue()
            guard events >= 0 else {
                close(file)
                return nil
            }
            var change = kevent(
                ident: UInt(file), filter: Int16(EVFILT_VNODE), flags: UInt16(EV_ADD | EV_CLEAR),
                fflags: UInt32(NOTE_WRITE | NOTE_EXTEND | NOTE_DELETE | NOTE_RENAME | NOTE_REVOKE),
                data: 0, udata: nil
            )
            guard fcntl(events, F_SETFD, FD_CLOEXEC) != -1,
                  kevent(events, &change, 1, nil, 0, nil) == 0 else {
                close(events)
                close(file)
                return nil
            }
            descriptor = file
            queue = events
        }

        var wasUnmodified: Bool {
            var event = kevent()
            var immediate = timespec()
            return kevent(queue, nil, 0, &event, 1, &immediate) == 0
        }

        deinit {
            close(queue)
            close(descriptor)
        }
    }

    private let fileManagerOverride: (FileManager & Sendable)?
    private var fileManager: FileManager { fileManagerOverride ?? .default }
    private let diskImages: DiskImageService
    private let clearTemporaryDirectory: @Sendable (Int32) throws -> Void
    private let runningAppURLs: @MainActor @Sendable () -> [URL]

    init(
        fileManager: (FileManager & Sendable)? = nil,
        diskImages: DiskImageService = DiskImageService(),
        runningAppURLs: @MainActor @Sendable @escaping () -> [URL] = {
            NSWorkspace.shared.runningApplications.compactMap(\.bundleURL)
        },
        clearTemporaryDirectory: @Sendable @escaping (Int32) throws -> Void = { try InstallService.removeTemporaryContents($0) }
    ) {
        fileManagerOverride = fileManager
        self.diskImages = diskImages
        self.clearTemporaryDirectory = clearTemporaryDirectory
        self.runningAppURLs = runningAppURLs
    }

    @concurrent
    func install(
        sourceURL: URL,
        kind: InstallableKind,
        installDirectory: URL,
        deleteAfterInstall: Bool,
        expectedSourceIdentity: InstallerFileSnapshot.Identity? = nil,
        expectedVersion: InstallerVersion? = nil,
        progress: @MainActor @Sendable @escaping (String) -> Void
    ) async throws -> InstallResult {
        try checkCancellation()
        var source = try Source(
            url: sourceURL, kind: kind, cleanupRequested: deleteAfterInstall, expectedIdentity: expectedSourceIdentity
        )
        if let expectedVersion {
            guard expectedVersion.file == source.snapshot,
                  expectedVersion.contents == source.appContents else {
                throw InstallServiceError.missingFile(sourceURL)
            }
        }
        if case .appBundle = kind {
            // A symlink, case variation or /private prefix can give the same folder two URLs.
            if relationship(of: sourceURL.deletingLastPathComponent(), to: installDirectory) == .same {
                guard let copy = InstallResult.InstalledCopy(at: sourceURL), copy.identity == source.snapshot.identity else {
                    throw InstallServiceError.missingFile(sourceURL)
                }
                return InstallResult(
                    appURL: sourceURL, warnings: [],
                    sourceKey: source.snapshot.historyKey(for: kind, contents: source.appContents),
                    installedCopy: copy
                )
            }

            // Check the nearest existing parent before ensureWritable creates anything
            // inside the bundle that would later be moved to the Trash.
            var parent = installDirectory
            while !fileManager.fileExists(atPath: parent.path), parent.pathComponents.count > 1 {
                parent.deleteLastPathComponent()
            }
            guard relationship(of: sourceURL, to: parent) == .other else {
                throw InstallServiceError.copyFailed("Choose an install folder outside the downloaded app.")
            }
        }
        try ensureWritable(installDirectory)

        var result: InstallResult
        var shouldCleanUp = deleteAfterInstall
        var cleanupWarnings: [String] = []
        do {
            switch kind {
            case .diskImage:
                let image = try await installDiskImage(
                    &source, installDirectory: installDirectory, cleanupWarnings: &cleanupWarnings, progress: progress
                )
                // Never move the file behind a user's mount or one that is still in use.
                shouldCleanUp = shouldCleanUp && image.detached
                result = image.result
            case .appBundle:
                await progress("Copying \(sourceURL.deletingPathExtension().lastPathComponent)")
                result = try await placeApp(
                    sourceURL, from: source, in: installDirectory, moveSource: false, cleanupWarnings: &cleanupWarnings
                )
            case .zipArchive:
                result = try await installZipArchive(
                    source, installDirectory: installDirectory, cleanupWarnings: &cleanupWarnings, progress: progress
                )
            }
        } catch {
            guard !cleanupWarnings.isEmpty else { throw error }
            throw InstallCleanupFailure(cause: error, warning: cleanupWarnings.joined(separator: " "))
        }

        result.warnings.append(contentsOf: cleanupWarnings)
        result.sourceKey = source.snapshot.historyKey(for: kind, contents: source.appContents)
        if shouldCleanUp, !Task.isCancelled { await progress("Cleaning up download") }
        if shouldCleanUp || result.previousVersion != nil {
            finishCleanup(&result, source: source, removeDownload: shouldCleanUp)
        }
        return result
    }

    private func finishCleanup(_ result: inout InstallResult, source: Source, removeDownload: Bool) {
        // Cancellation or a failure after placement must leave a recovery path.
        defer {
            if let previous = result.previousVersion { result.warnings.append(previous.recoveryMessage) }
        }
        guard !Task.isCancelled else { return }
        do {
            if removeDownload { try source.verify(includingContents: true) }
            // A mounted image may take several seconds to detach. Recheck nested
            // files as well as the main executable before discarding either copy.
            guard let copy = result.installedCopy, let contents = result.installedContents,
                  (try? AppBundleFingerprint.read(at: result.appURL)) == contents,
                  InstallResult.InstalledCopy(at: result.appURL) == copy else {
                guard !Task.isCancelled else { return }
                if removeDownload { result.sourceCleanup = .failed }
                // This record must not authorize later cleanup of the download.
                result.sourceKey = nil
                result.warnings.append(
                    "Kept the download because the installed app at \(result.appURL.path) changed or could not be verified."
                )
                return
            }
            if removeDownload { try source.verify() }
        } catch {
            guard !Task.isCancelled else { return }
            result.sourceCleanup = .failed
            result.warnings.append("Skipped cleanup because the original download changed or could not be verified.")
            return
        }
        if removeDownload, !Task.isCancelled {
            do {
                try fileManager.trashItem(at: source.url, resultingItemURL: nil)
                result.sourceCleanup = .trashed
            } catch {
                result.sourceCleanup = .failed
                result.warnings.append("The installer could not be moved to the Trash. \(error.localizedDescription)")
            }
        }
        guard let previous = result.previousVersion, !Task.isCancelled,
              InstallResult.InstalledCopy(at: result.appURL) == result.installedCopy,
              previous.isCurrent else { return }
        do {
            try fileManager.trashItem(at: previous.url, resultingItemURL: nil)
            result.previousVersion = nil
        } catch {
            // The defer above reports where to find the previous version.
        }
    }

    private func installDiskImage(
        _ source: inout Source,
        installDirectory: URL,
        cleanupWarnings: inout [String],
        progress: @MainActor @Sendable @escaping (String) -> Void
    ) async throws -> (result: InstallResult, detached: Bool) {
        try checkCancellation()
        await progress("Mounting disk image")
        var observation = ImageWriteObservation(source.url)
        try source.verify()
        var mountedSource = source
        var privateCopy: TemporaryDirectory?
        var unmountUnconfirmed = false
        defer {
            if unmountUnconfirmed, privateCopy != nil {
                // An attached volume still needs its backing file, even if the
                // original attach command failed and recovery found the mount.
                cleanupWarnings.append(
                    "Kept the private disk image at \(mountedSource.url.path). Eject the image before removing this copy."
                )
            } else {
                privateCopy?.remove(using: clearTemporaryDirectory, warnings: &cleanupWarnings)
            }
        }
        let attachment: DiskImageService.Attachment
        do {
            let pathAlreadyMounted = try await diskImages.requiresPrivateCopy(of: source.url)
            try source.verify()
            if !pathAlreadyMounted, let direct = try await diskImages.attach(source.url) {
                attachment = direct
            } else {
                // An existing mount can refer to an older download with this name.
                // If attach unexpectedly reused it, recheck the file before
                // making one independent copy. Never use or detach that mount.
                if !pathAlreadyMounted {
                    try source.recordMount(observation: observation)
                    try source.verify()
                }
                let folder = diskImages.temporaryDirectory
                    .appendingPathComponent("Poppy-Image-\(UUID())", isDirectory: true)
                try fileManager.createDirectory(
                    at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
                )
                privateCopy = try TemporaryDirectory(folder)
                let imageURL = folder.appendingPathComponent("Installer.dmg", isDirectory: false)
                try source.verify()
                try Self.copyItem(at: source.url, to: imageURL, recursive: false)
                try source.verify()
                observation = ImageWriteObservation(imageURL)
                mountedSource = try Source(
                    url: imageURL, kind: .diskImage, cleanupRequested: false, expectedIdentity: nil
                )
                guard mountedSource.snapshot.size == source.snapshot.size,
                      mountedSource.snapshot.identity != source.snapshot.identity else {
                    throw InstallServiceError.missingFile(source.url)
                }
                guard let isolated = try await diskImages.attach(imageURL) else {
                    throw InstallServiceError.unverifiedMount
                }
                attachment = isolated
            }
        } catch let failure as InstallCleanupFailure {
            unmountUnconfirmed = true
            throw failure
        } catch {
            if error is CancellationError || Task.isCancelled { throw InstallServiceError.cancelled }
            throw error
        }

        var result: InstallResult
        do {
            try mountedSource.recordMount(observation: observation)
            if privateCopy == nil { source = mountedSource }
            try source.verify()
            await progress("Finding app bundle")
            let sourceApp = try findApp(in: attachment.mountPoints)

            try checkCancellation()
            await progress("Copying \(sourceApp.deletingPathExtension().lastPathComponent)")
            result = try await placeApp(
                sourceApp, from: source, in: installDirectory, moveSource: false, cleanupWarnings: &cleanupWarnings
            )
        } catch {
            if let warning = await diskImages.detach(attachment) {
                unmountUnconfirmed = true
                throw InstallCleanupFailure(cause: error, warning: warning)
            }
            throw error
        }

        // The app is installed at this point, so cleanup problems are reported as warnings.
        await progress("Unmounting disk image")
        if let warning = await diskImages.detach(attachment) {
            unmountUnconfirmed = true
            result.warnings.append(warning)
            return (result, false)
        }
        return (result, privateCopy == nil)
    }

    private func installZipArchive(
        _ source: Source,
        installDirectory: URL,
        cleanupWarnings: inout [String],
        progress: @MainActor @Sendable @escaping (String) -> Void
    ) async throws -> InstallResult {
        try checkCancellation()
        await progress("Inspecting ZIP archive")
        try source.verify()
        let appEntries: [String]
        do {
            appEntries = try await ZipArchiveInspector.appEntries(
                in: source.url, extractingTo: fileManager.temporaryDirectory
            )
        } catch is CancellationError {
            throw InstallServiceError.cancelled
        }
        guard let first = appEntries.first else {
            throw InstallServiceError.noAppFound
        }
        try checkCancellation()

        let extractionDirectory = fileManager.temporaryDirectory
            .appendingPathComponent("Poppy-\(UUID().uuidString)", isDirectory: true)
            .standardizedFileURL

        let extracting = appEntries.count == 1 ? URL(fileURLWithPath: first) : source.url
        await progress("Extracting \(extracting.deletingPathExtension().lastPathComponent)")
        try source.verify()
        try fileManager.createDirectory(
            at: extractionDirectory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )
        let extraction = try TemporaryDirectory(extractionDirectory)
        defer { extraction.remove(using: clearTemporaryDirectory, warnings: &cleanupWarnings) }
        try await extractArchive(source.url, to: extractionDirectory)

        // Only consider outer apps listed in the approved archive. Do not
        // recursively search the extracted files for helpers or resources.
        var selected: URL?
        for entry in appEntries {
            try checkCancellation()
            let candidate = extractionDirectory.appendingPathComponent(entry, isDirectory: true).standardizedFileURL
            guard relationship(of: extractionDirectory, to: candidate) == .contains else {
                throw InstallServiceError.archiveExtractFailed("The ZIP archive did not contain the expected app bundle.")
            }
            if isApplicationBundle(candidate) {
                selected = candidate
                break
            }
        }
        guard let sourceApp = selected else { throw InstallServiceError.noAppFound }

        try checkCancellation()
        await progress("Copying \(sourceApp.deletingPathExtension().lastPathComponent)")
        return try await placeApp(
            sourceApp, from: source, in: installDirectory, moveSource: true, cleanupWarnings: &cleanupWarnings
        )
    }

    /// Stage on the destination volume so the final move never needs a second copy.
    private func placeApp(
        _ sourceApp: URL,
        from installer: Source,
        in installDirectory: URL,
        moveSource: Bool,
        cleanupWarnings: inout [String]
    ) async throws -> InstallResult {
        try installer.verify(includingContents: true)
        let appName = sourceApp.deletingPathExtension().lastPathComponent
        let destinationApp = installDirectory.appendingPathComponent(sourceApp.lastPathComponent, isDirectory: true)
        let original = InstallerFileSnapshot.read(at: destinationApp)
        let originalContents = try original.map { entry in
            guard entry.isDirectory, AppBundleMetadata.applicationInfo(in: destinationApp) != nil else {
                throw InstallServiceError.replaceFailed(appName: appName, message: "The destination is not an app bundle.")
            }
            return try AppBundleFingerprint.read(at: destinationApp)
        }

        // Let macOS allocate an independent temporary folder for this install. A filename
        // prefix alone cannot establish ownership of leftovers, especially across processes.
        let stagingDirectory: URL
        do {
            stagingDirectory = try fileManager.url(
                for: .itemReplacementDirectory,
                in: .userDomainMask,
                // Foundation's adjacent-folder fallback can create a missing directory
                // passed here. Use the existing folder, never the new .app path.
                appropriateFor: installDirectory,
                create: true
            )
        } catch {
            throw InstallServiceError.copyFailed(error.localizedDescription)
        }
        let stagedApp = stagingDirectory.appendingPathComponent(sourceApp.lastPathComponent, isDirectory: true)
        let staging = try TemporaryDirectory(stagingDirectory)
        var removeStaging = true
        defer {
            if removeStaging { staging.remove(using: clearTemporaryDirectory, warnings: &cleanupWarnings) }
        }

        do {
            // Moving an extracted ZIP across volumes would perform another
            // uninterruptible copy. Leave its removal to the extraction cleanup.
            if moveSource, let device = InstallerFileSnapshot.read(at: sourceApp)?.identity.device,
               InstallerFileSnapshot.read(at: stagingDirectory)?.identity.device == device {
                try fileManager.moveItem(at: sourceApp, to: stagedApp)
            } else {
                try Self.copyItem(at: sourceApp, to: stagedApp, recursive: true)
            }
        } catch is CancellationError {
            throw InstallServiceError.cancelled
        } catch {
            throw InstallServiceError.copyFailed(error.localizedDescription)
        }

        // Check the actual copy before touching an existing installation. A source can
        // change during the copy or contain links that no longer work after the move.
        guard let copy = InstallResult.InstalledCopy(at: stagedApp) else {
            throw InstallServiceError.copyFailed("The copied app bundle is incomplete or invalid.")
        }
        guard let original else {
            try installer.verify(includingContents: true)
            do {
                try fileManager.moveItem(at: stagedApp, to: destinationApp)
                return placedApp(at: destinationApp, copy: copy, installer: installer)
            } catch {
                throw InstallServiceError.copyFailed(error.localizedDescription)
            }
        }

        if await isRunning(destinationApp) {
            throw InstallServiceError.appRunning(appName)
        }
        try installer.verify()
        guard let existing = AppBundleMetadata.applicationInfo(in: destinationApp) else {
            throw InstallServiceError.replaceFailed(appName: appName, message: "The destination is not an app bundle.")
        }
        // The filename alone is not an application identity. Preserve compatibility
        // with older bundles that do not declare an identifier.
        if let oldID = AppBundleMetadata.bundleIdentifier(in: existing),
           let newID = copy.bundleIdentifier,
           oldID.caseInsensitiveCompare(newID) != .orderedSame {
            throw InstallServiceError.replaceFailed(
                appName: appName,
                message: "The apps have different bundle identifiers. Choose another install folder or move the existing app first."
            )
        }
        guard relationship(of: destinationApp, to: installer.url) == .other else {
            throw InstallServiceError.copyFailed("The existing app contains the installer.")
        }

        // Keep the original in place until Foundation commits the replacement. The
        // previous version stays recoverable even if moving it to the Trash fails.
        let suffix = " (Previous \(UUID().uuidString)).app"
        let backupName = (appName.utf8.count + suffix.utf8.count <= NAME_MAX ? appName : "Application") + suffix
        let backup = installDirectory.appendingPathComponent(backupName, isDirectory: true)
        let installedApp: URL
        try installer.verify(includingContents: true)
        guard try AppBundleFingerprint.read(at: destinationApp) == originalContents,
              InstallerFileSnapshot.read(at: destinationApp) == original else {
            throw InstallServiceError.replaceFailed(appName: appName, message: "The destination changed. Try again.")
        }
        guard InstallResult.InstalledCopy(at: stagedApp) == copy else {
            throw InstallServiceError.copyFailed("The staged app changed. Try again.")
        }
        try installer.verify()
        do {
            installedApp = try fileManager.replaceItemAt(
                destinationApp,
                withItemAt: stagedApp,
                backupItemName: backupName,
                options: [.usingNewMetadataOnly, .withoutDeletingBackupItem]
            ) ?? destinationApp
        } catch {
            var detail = error.localizedDescription
            let previous = (error as NSError).userInfo["NSFileOriginalItemLocationKey"] as? URL ?? backup
            if fileManager.fileExists(atPath: previous.path), relationship(of: destinationApp, to: previous) != .same {
                if !fileManager.fileExists(atPath: destinationApp.path) {
                    try? fileManager.moveItem(at: previous, to: destinationApp)
                }
                if fileManager.fileExists(atPath: previous.path) {
                    removeStaging = relationship(of: stagingDirectory, to: previous) == .other
                    detail += " The previous version is at \(previous.path)."
                }
            }
            throw InstallServiceError.replaceFailed(appName: appName, message: detail)
        }

        let previous = InstallResult.PreviousVersion(url: backup, identity: original.identity)
        guard InstallResult.InstalledCopy(at: installedApp) == copy else {
            throw InstallServiceError.replaceFailed(
                appName: appName,
                message: "Could not verify the replacement at \(installedApp.path). \(previous.recoveryMessage)"
            )
        }
        return placedApp(at: installedApp, copy: copy, installer: installer, previous: previous)
    }

    private func placedApp(
        at url: URL, copy: InstallResult.InstalledCopy, installer: Source,
        previous: InstallResult.PreviousVersion? = nil
    ) -> InstallResult {
        var result = InstallResult(appURL: url, warnings: [], installedCopy: copy, previousVersion: previous)
        // A rename changes the root metadata. Capture the full tree at its final
        // path, before unmount or progress callbacks. A failed scan prevents cleanup.
        if installer.cleanupRequested || previous != nil {
            result.installedContents = try? AppBundleFingerprint.read(at: url)
        }
        return result
    }

    /// Copy into a fresh staging path. The caller owns removal of a partial copy.
    static func copyItem(
        at source: URL, to destination: URL, recursive: Bool, didCopyFile: (@Sendable () -> Void)? = nil
    ) throws {
        guard let state = copyfile_state_alloc() else { throw POSIXError(.ENOMEM) }
        defer { copyfile_state_free(state) }

        // copyfile calls back synchronously for each entry and for writes when
        // cloning isn't possible. Continuing after a write error would retry it.
        let callback: copyfile_callback_t = { kind, stage, _, _, _, context in
            if kind == COPYFILE_RECURSE_FILE, stage == COPYFILE_FINISH, let context {
                context.assumingMemoryBound(to: (@Sendable () -> Void).self).pointee()
            }
            return stage == COPYFILE_ERR || Task.isCancelled ? COPYFILE_QUIT : COPYFILE_CONTINUE
        }
        let pointer = unsafeBitCast(callback, to: UnsafeRawPointer.self)
        guard copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB), pointer) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }

        // Preserve permissions, ACLs and extended attributes (including quarantine).
        // Copy symlinks themselves and use APFS clones when available.
        var flags = copyfile_flags_t(COPYFILE_ALL | COPYFILE_CLONE | COPYFILE_NOFOLLOW | COPYFILE_EXCL)
        if recursive { flags |= copyfile_flags_t(COPYFILE_RECURSIVE) }
        let result: Int32
        if let didCopyFile {
            // The synchronous copy is the only place that can use the borrowed callback.
            result = try withUnsafePointer(to: didCopyFile) { context in
                guard copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX), context) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                return copyfile(source.path, destination.path, state, flags)
            }
        } else {
            result = copyfile(source.path, destination.path, state, flags)
        }
        let failure = errno
        try Task.checkCancellation()
        guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: failure) ?? .EIO) }
    }

    private func relationship(of directory: URL, to item: URL) -> FileManager.URLRelationship? {
        var relationship: FileManager.URLRelationship = .other
        do {
            try fileManager.getRelationship(
                &relationship,
                ofDirectoryAt: directory.resolvingSymlinksInPath(),
                toItemAt: item.resolvingSymlinksInPath()
            )
            return relationship
        } catch {
            return nil
        }
    }

    private func isApplicationBundle(_ url: URL) -> Bool {
        AppBundleMetadata.executableURL(in: url) != nil
    }

    private func ensureWritable(_ installDirectory: URL) throws {
        do {
            try fileManager.createDirectory(at: installDirectory, withIntermediateDirectories: true)
        } catch {
            throw InstallServiceError.installFolderNotWritable(installDirectory)
        }

        guard fileManager.isWritableFile(atPath: installDirectory.path) else {
            throw InstallServiceError.installFolderNotWritable(installDirectory)
        }
    }

    private func isRunning(_ appURL: URL) async -> Bool {
        let running = await runningAppURLs()
        var destination = stat()
        guard stat(appURL.path, &destination) == 0 else { return false }
        return running.contains { url in
            // stat follows links through both the install folder and the bundle.
            var candidate = stat()
            return stat(url.path, &candidate) == 0
                && candidate.st_dev == destination.st_dev && candidate.st_ino == destination.st_ino
        }
    }

    private func checkCancellation() throws {
        if Task.isCancelled {
            throw InstallServiceError.cancelled
        }
    }

    private func runTool(_ executable: String, arguments: [String]) async throws -> ShellResult {
        do {
            // Extracting a large app can take much longer than reading metadata.
            let result = try await Shell.run(executable, arguments: arguments, timeout: .seconds(30 * 60))
            try checkCancellation()
            return result
        } catch is CancellationError {
            throw InstallServiceError.cancelled
        }
    }

    private func extractArchive(_ zipURL: URL, to destinationDirectory: URL) async throws {
        // ditto restores AppleDouble metadata (code signature xattrs) and propagates quarantine, unlike unzip.
        let result = try await runTool("/usr/bin/ditto", arguments: [
            "-x",
            "-k",
            zipURL.path,
            destinationDirectory.path
        ])

        guard result.status == 0 else {
            throw InstallServiceError.archiveExtractFailed(combinedMessage(result))
        }
    }

    private func combinedMessage(_ result: ShellResult) -> String {
        [result.error, result.output]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    /// Search all volumes at the same depth before inspecting nested folders. Most
    /// images have an app at the root, so their documentation never needs a walk.
    private func findApp(in mountPoints: [URL]) throws -> URL {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .isPackageKey]
        var directories = mountPoints
        var fallback: URL?
        while !directories.isEmpty {
            var nested: [URL] = []
            var apps: [URL] = []
            var uninstallers: [URL] = []
            for directory in directories {
                try checkCancellation()
                guard let entries = try? fileManager.contentsOfDirectory(
                    at: directory, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]
                ) else { continue }
                for entry in entries {
                    try checkCancellation()
                    if entry.pathExtension.lowercased() == "app" {
                        guard isApplicationBundle(entry) else { continue }
                        if entry.lastPathComponent.localizedCaseInsensitiveContains("uninstall") {
                            uninstallers.append(entry)
                        } else {
                            apps.append(entry)
                        }
                    } else if apps.isEmpty,
                              let values = try? entry.resourceValues(forKeys: keys),
                              values.isDirectory == true, values.isSymbolicLink == false, values.isPackage != true {
                        nested.append(entry)
                    }
                }
            }
            if let app = apps.min(by: orderedByName) { return app }
            fallback = fallback ?? uninstallers.min(by: orderedByName)
            directories = nested
        }
        guard let fallback else { throw InstallServiceError.noAppFound }
        return fallback
    }

    private func orderedByName(_ lhs: URL, _ rhs: URL) -> Bool {
        lhs.lastPathComponent.localizedStandardCompare(rhs.lastPathComponent) == .orderedAscending
    }
}
