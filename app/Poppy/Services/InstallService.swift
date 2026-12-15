import AppKit
import Darwin
import Foundation

nonisolated enum InstallServiceError: LocalizedError {
    case missingFile(URL)
    case cancelled
    case attachFailed(String)
    case archiveReadFailed(String)
    case archiveExtractFailed(String)
    case noMountPoint
    case noAppFound
    case installFolderNotWritable(URL)
    case appRunning(String)
    case replaceFailed(appName: String, message: String)
    case copyFailed(String)

    var errorDescription: String? {
        switch self {
        case .missingFile(let url):
            "The installer is no longer at \(url.path). Leave it in the watched folder until install completes."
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
    let appURL: URL
    /// Non-fatal cleanup problems that happened after the app was installed.
    let warnings: [String]
}

nonisolated final class InstallService: Sendable {
    private let fileManagerOverride: (FileManager & Sendable)?
    private var fileManager: FileManager { fileManagerOverride ?? .default }
    private let runningAppURLs: @MainActor @Sendable () -> [URL]

    init(
        fileManager: (FileManager & Sendable)? = nil,
        runningAppURLs: @MainActor @Sendable @escaping () -> [URL] = {
            NSWorkspace.shared.runningApplications.compactMap(\.bundleURL)
        }
    ) {
        fileManagerOverride = fileManager
        self.runningAppURLs = runningAppURLs
    }

    @concurrent
    func install(
        sourceURL: URL,
        kind: InstallableKind,
        installDirectory: URL,
        deleteAfterInstall: Bool,
        progress: @MainActor @Sendable @escaping (String) -> Void
    ) async throws -> InstallResult {
        try checkCancellation()
        guard fileManager.fileExists(atPath: sourceURL.path) else {
            throw InstallServiceError.missingFile(sourceURL)
        }
        if case .appBundle = kind {
            guard isApplicationBundle(sourceURL) else { throw InstallServiceError.noAppFound }
            // A symlink, case variation or /private prefix can give the same folder two URLs.
            if relationship(of: sourceURL.deletingLastPathComponent(), to: installDirectory) == .same {
                return InstallResult(appURL: sourceURL, warnings: [])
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

        switch kind {
        case .diskImage:
            return try await installDiskImage(
                sourceURL,
                installDirectory: installDirectory,
                deleteAfterInstall: deleteAfterInstall,
                progress: progress
            )
        case .appBundle:
            return try await installAppBundle(
                sourceURL,
                installDirectory: installDirectory,
                deleteAfterInstall: deleteAfterInstall,
                progress: progress
            )
        case .zipArchive:
            return try await installZipArchive(
                sourceURL,
                installDirectory: installDirectory,
                deleteAfterInstall: deleteAfterInstall,
                progress: progress
            )
        }
    }

    private func installAppBundle(
        _ appURL: URL,
        installDirectory: URL,
        deleteAfterInstall: Bool,
        progress: @MainActor @Sendable @escaping (String) -> Void
    ) async throws -> InstallResult {
        try checkCancellation()
        await progress("Copying \(appURL.deletingPathExtension().lastPathComponent)")
        let result = try await placeApp(appURL, from: appURL, in: installDirectory, moveSource: false)

        var warnings = result.warnings
        if deleteAfterInstall, appURL.standardizedFileURL != result.appURL.standardizedFileURL {
            await progress("Cleaning up download")
            if let warning = trashSourceInstaller(appURL) {
                warnings.append(warning)
            }
        }

        return InstallResult(appURL: result.appURL, warnings: warnings)
    }

    private func installDiskImage(
        _ dmgURL: URL,
        installDirectory: URL,
        deleteAfterInstall: Bool,
        progress: @MainActor @Sendable @escaping (String) -> Void
    ) async throws -> InstallResult {
        try checkCancellation()
        await progress("Mounting disk image")
        let mountPoint = try await attach(dmgURL: dmgURL)

        let result: InstallResult
        do {
            try checkCancellation()
            await progress("Finding app bundle")
            let sourceApp = try findApp(in: mountPoint)

            try checkCancellation()
            await progress("Copying \(sourceApp.deletingPathExtension().lastPathComponent)")
            result = try await placeApp(sourceApp, from: dmgURL, in: installDirectory, moveSource: false)
        } catch {
            await detachIgnoringCancellation(mountPoint: mountPoint)
            throw error
        }

        // The app is installed at this point, so cleanup problems are reported as warnings.
        var warnings = result.warnings
        await progress("Unmounting disk image")
        if let warning = await detachIgnoringCancellation(mountPoint: mountPoint) {
            warnings.append(warning)
        }

        if deleteAfterInstall {
            await progress("Cleaning up download")
            if let warning = trashSourceInstaller(dmgURL) {
                warnings.append(warning)
            }
        }

        return InstallResult(appURL: result.appURL, warnings: warnings)
    }

    private func installZipArchive(
        _ zipURL: URL,
        installDirectory: URL,
        deleteAfterInstall: Bool,
        progress: @MainActor @Sendable @escaping (String) -> Void
    ) async throws -> InstallResult {
        try checkCancellation()
        await progress("Inspecting ZIP archive")
        let appEntry: String?
        do {
            appEntry = try await ZipArchiveInspector.findAppEntry(in: zipURL)
        } catch is CancellationError {
            throw InstallServiceError.cancelled
        }
        guard let appEntry else {
            throw InstallServiceError.noAppFound
        }
        try checkCancellation()

        let extractionDirectory = fileManager.temporaryDirectory
            .appendingPathComponent("Poppy-\(UUID().uuidString)", isDirectory: true)
            .standardizedFileURL
        defer {
            try? fileManager.removeItem(at: extractionDirectory)
        }

        await progress("Extracting \(URL(fileURLWithPath: appEntry).deletingPathExtension().lastPathComponent)")
        try fileManager.createDirectory(at: extractionDirectory, withIntermediateDirectories: true)
        try await extractArchive(zipURL, to: extractionDirectory)

        let sourceApp = extractionDirectory.appendingPathComponent(appEntry, isDirectory: true).standardizedFileURL
        guard relationship(of: extractionDirectory, to: sourceApp) == .contains else {
            throw InstallServiceError.archiveExtractFailed("The ZIP archive did not contain the expected app bundle.")
        }
        guard isApplicationBundle(sourceApp) else { throw InstallServiceError.noAppFound }

        try checkCancellation()
        await progress("Copying \(sourceApp.deletingPathExtension().lastPathComponent)")
        let result = try await placeApp(sourceApp, from: zipURL, in: installDirectory, moveSource: true)

        var warnings = result.warnings
        if deleteAfterInstall {
            await progress("Cleaning up download")
            if let warning = trashSourceInstaller(zipURL) {
                warnings.append(warning)
            }
        }

        return InstallResult(appURL: result.appURL, warnings: warnings)
    }

    /// Stage on the destination volume so the final move never needs a second copy.
    private func placeApp(
        _ sourceApp: URL,
        from installer: URL,
        in installDirectory: URL,
        moveSource: Bool
    ) async throws -> InstallResult {
        let appName = sourceApp.deletingPathExtension().lastPathComponent
        let destinationApp = installDirectory.appendingPathComponent(sourceApp.lastPathComponent, isDirectory: true)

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
        var removeStaging = true
        defer {
            if removeStaging { try? fileManager.removeItem(at: stagingDirectory) }
        }

        do {
            // Moving an extracted ZIP across volumes would perform another
            // uninterruptible copy. Leave its removal to the extraction cleanup.
            if moveSource, let device = InstallerFileSnapshot.read(at: sourceApp)?.identity.device,
               InstallerFileSnapshot.read(at: stagingDirectory)?.identity.device == device {
                try fileManager.moveItem(at: sourceApp, to: stagedApp)
            } else {
                try Self.copyBundle(at: sourceApp, to: stagedApp)
            }
        } catch is CancellationError {
            throw InstallServiceError.cancelled
        } catch {
            throw InstallServiceError.copyFailed(error.localizedDescription)
        }

        // Check the actual copy before touching an existing installation. A source can
        // change during the copy or contain links that no longer work after the move.
        guard isApplicationBundle(stagedApp) else {
            throw InstallServiceError.copyFailed("The copied app bundle is incomplete or invalid.")
        }
        try checkCancellation()
        guard fileManager.fileExists(atPath: destinationApp.path) else {
            do {
                try fileManager.moveItem(at: stagedApp, to: destinationApp)
                return InstallResult(appURL: destinationApp, warnings: [])
            } catch {
                throw InstallServiceError.copyFailed(error.localizedDescription)
            }
        }

        guard AppBundleMetadata.applicationInfo(in: destinationApp) != nil else {
            throw InstallServiceError.replaceFailed(appName: appName, message: "The destination is not an app bundle.")
        }
        guard relationship(of: destinationApp, to: installer) == .other else {
            throw InstallServiceError.copyFailed("The existing app contains the installer.")
        }
        if await isRunning(destinationApp) {
            throw InstallServiceError.appRunning(appName)
        }
        try checkCancellation()

        // Keep the original in place until Foundation commits the replacement. The
        // previous version stays recoverable even if moving it to the Trash fails.
        let suffix = " (Previous \(UUID().uuidString)).app"
        let backupName = (appName.utf8.count + suffix.utf8.count <= NAME_MAX ? appName : "Application") + suffix
        let backup = installDirectory.appendingPathComponent(backupName, isDirectory: true)
        let installedApp: URL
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

        do {
            try fileManager.trashItem(at: backup, resultingItemURL: nil)
            return InstallResult(appURL: installedApp, warnings: [])
        } catch {
            return InstallResult(appURL: installedApp, warnings: ["The previous version was kept at \(backup.path)."])
        }
    }

    /// Copy into a fresh staging path. The caller owns removal of a partial copy.
    static func copyBundle(at source: URL, to destination: URL, didCopyFile: (@Sendable () -> Void)? = nil) throws {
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
        let flags = copyfile_flags_t(COPYFILE_ALL | COPYFILE_RECURSIVE | COPYFILE_CLONE | COPYFILE_NOFOLLOW | COPYFILE_EXCL)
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

    /// Returns a warning message if the installer could not be moved to the Trash.
    private func trashSourceInstaller(_ sourceURL: URL) -> String? {
        do {
            try fileManager.trashItem(at: sourceURL, resultingItemURL: nil)
            return nil
        } catch {
            return "The installer could not be moved to the Trash. \(error.localizedDescription)"
        }
    }

    private func checkCancellation() throws {
        if Task.isCancelled {
            throw InstallServiceError.cancelled
        }
    }

    private func runTool(_ executable: String, arguments: [String]) async throws -> ShellResult {
        do {
            let result = try await Shell.run(executable, arguments: arguments)
            try checkCancellation()
            return result
        } catch is CancellationError {
            throw InstallServiceError.cancelled
        }
    }

    private func attach(dmgURL: URL) async throws -> URL {
        // Not cancellable: killing hdiutil mid-attach can leave an orphaned mount that finishes after it exits.
        // Instead the mount completes and is detached below if the install was cancelled meanwhile.
        let result = try await Task {
            try await Shell.run("/usr/bin/hdiutil", arguments: [
                "attach",
                "-plist",
                "-nobrowse",
                "-noautoopen",
                "-readonly",
                dmgURL.path
            ])
        }.value

        guard result.status == 0 else {
            try checkCancellation()
            throw InstallServiceError.attachFailed(combinedMessage(result))
        }

        guard
            let data = result.output.data(using: .utf8),
            let plist = try PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
            let entities = plist["system-entities"] as? [[String: Any]]
        else {
            throw InstallServiceError.noMountPoint
        }

        guard let mountPath = entities.lazy.compactMap({ $0["mount-point"] as? String }).first else {
            throw InstallServiceError.noMountPoint
        }

        let mountPoint = URL(fileURLWithPath: mountPath, isDirectory: true)
        // hdiutil can finish mounting before a cancel terminates it; don't leave the volume behind.
        if Task.isCancelled {
            await detachIgnoringCancellation(mountPoint: mountPoint)
            throw InstallServiceError.cancelled
        }
        return mountPoint
    }

    /// Unmounts even if the install task was cancelled, retrying once if the volume is briefly busy.
    /// Never forces: the image may also be mounted and in use by the user. Returns a warning if it stays mounted.
    @discardableResult
    private func detachIgnoringCancellation(mountPoint: URL) async -> String? {
        await Task {
            var lastError = ""
            for _ in 0..<2 {
                do {
                    let result = try await Shell.run("/usr/bin/hdiutil", arguments: ["detach", mountPoint.path])
                    if result.status == 0 {
                        return nil
                    }
                    lastError = combinedMessage(result)
                } catch {
                    lastError = error.localizedDescription
                }
                try? await Task.sleep(for: .seconds(1))
            }
            return "The disk image could not be unmounted. \(lastError)"
        }.value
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

    /// Picks the shallowest valid app, skipping uninstallers unless nothing else is available.
    private func findApp(in mountPoint: URL) throws -> URL {
        guard let enumerator = fileManager.enumerator(
            at: mountPoint,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else {
            throw InstallServiceError.noAppFound
        }

        var apps: [(url: URL, depth: Int)] = []
        for case let url as URL in enumerator where isApplicationBundle(url) {
            apps.append((url, enumerator.level))
        }

        let installableApps = apps.filter { !$0.url.lastPathComponent.localizedCaseInsensitiveContains("uninstall") }
        let candidates = installableApps.isEmpty ? apps : installableApps
        let app = candidates.min {
            if $0.depth != $1.depth {
                return $0.depth < $1.depth
            }
            return $0.url.lastPathComponent.localizedStandardCompare($1.url.lastPathComponent) == .orderedAscending
        }

        guard let app else {
            throw InstallServiceError.noAppFound
        }
        return app.url
    }
}
