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
    enum SourceCleanup: Sendable, Equatable {
        /// Cleanup was disabled, unnecessary, or cancelled after installation.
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
}

nonisolated final class InstallService: Sendable {
    // Updates can rewrite files inside an app without changing the outer directory.
    // Check the small set of launch-critical paths without walking every bundled resource.
    private struct AppContents: Equatable, Sendable {
        let contents: InstallerFileSnapshot?
        let bin: InstallerFileSnapshot?
        let info: InstallerFileSnapshot?
        let executable: InstallerFileSnapshot?

        init(in app: URL) {
            let folder = app.appendingPathComponent("Contents", isDirectory: true)
            contents = InstallerFileSnapshot.read(at: folder)
            bin = InstallerFileSnapshot.read(at: folder.appendingPathComponent("MacOS", isDirectory: true))
            info = InstallerFileSnapshot.read(at: folder.appendingPathComponent("Info.plist"))
                ?? InstallerFileSnapshot.read(at: app.appendingPathComponent("Info.plist"))
            executable = AppBundleMetadata.executableURL(in: app).flatMap { InstallerFileSnapshot.read(at: $0) }
        }
    }

    private struct Source: Sendable {
        let url: URL
        let kind: InstallableKind
        let snapshot: InstallerFileSnapshot
        let appContents: AppContents?

        init(url: URL, kind: InstallableKind, expectedIdentity: InstallerFileSnapshot.Identity?) throws {
            guard let snapshot = InstallerFileSnapshot.read(at: url),
                  expectedIdentity == nil || snapshot.identity == expectedIdentity else {
                throw InstallServiceError.missingFile(url)
            }
            guard kind.accepts(snapshot) else {
                throw kind == .appBundle ? InstallServiceError.noAppFound : InstallServiceError.missingFile(url)
            }
            self.url = url
            self.kind = kind
            self.snapshot = snapshot
            appContents = kind == .appBundle ? AppContents(in: url) : nil
            if kind == .appBundle, appContents?.executable == nil { throw InstallServiceError.noAppFound }
        }

        var isUnchanged: Bool {
            guard let current = InstallerFileSnapshot.read(at: url) else { return false }
            // Mounting even a read-only image updates its metadata change time on
            // macOS. Keep checking identity, content modification time and length.
            if kind == .diskImage {
                return current.isRegularFile && current.identity == snapshot.identity
                    && current.modificationDate == snapshot.modificationDate && current.size == snapshot.size
            }
            guard current == snapshot else { return false }
            guard let appContents else { return true }
            return AppContents(in: url) == appContents
        }

        func verify() throws {
            if Task.isCancelled { throw InstallServiceError.cancelled }
            guard isUnchanged else { throw InstallServiceError.missingFile(url) }
        }
    }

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
        expectedSourceIdentity: InstallerFileSnapshot.Identity? = nil,
        progress: @MainActor @Sendable @escaping (String) -> Void
    ) async throws -> InstallResult {
        try checkCancellation()
        let source = try Source(url: sourceURL, kind: kind, expectedIdentity: expectedSourceIdentity)
        if case .appBundle = kind {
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

        var result: InstallResult
        switch kind {
        case .diskImage:
            result = try await installDiskImage(source, installDirectory: installDirectory, progress: progress)
        case .appBundle:
            await progress("Copying \(sourceURL.deletingPathExtension().lastPathComponent)")
            result = try await placeApp(sourceURL, from: source, in: installDirectory, moveSource: false)
        case .zipArchive:
            result = try await installZipArchive(source, installDirectory: installDirectory, progress: progress)
        }

        // The app is committed. Never delete a new download that reused this path
        // during the copy, extraction, unmount or the final progress callback.
        guard deleteAfterInstall, !Task.isCancelled else { return result }
        await progress("Cleaning up download")
        guard !Task.isCancelled else { return result }
        guard source.isUnchanged else {
            result.sourceCleanup = .failed
            result.warnings.append("Skipped cleanup because the download changed or moved during installation.")
            return result
        }
        do {
            try fileManager.trashItem(at: sourceURL, resultingItemURL: nil)
            result.sourceCleanup = .trashed
        } catch {
            result.sourceCleanup = .failed
            result.warnings.append("The installer could not be moved to the Trash. \(error.localizedDescription)")
        }
        return result
    }

    private func installDiskImage(
        _ source: Source,
        installDirectory: URL,
        progress: @MainActor @Sendable @escaping (String) -> Void
    ) async throws -> InstallResult {
        try checkCancellation()
        await progress("Mounting disk image")
        try source.verify()
        let mountPoint = try await attach(dmgURL: source.url)

        var result: InstallResult
        do {
            try checkCancellation()
            await progress("Finding app bundle")
            let sourceApp = try findApp(in: mountPoint)

            try checkCancellation()
            await progress("Copying \(sourceApp.deletingPathExtension().lastPathComponent)")
            result = try await placeApp(sourceApp, from: source, in: installDirectory, moveSource: false)
        } catch {
            await detachIgnoringCancellation(mountPoint: mountPoint)
            throw error
        }

        // The app is installed at this point, so cleanup problems are reported as warnings.
        await progress("Unmounting disk image")
        if let warning = await detachIgnoringCancellation(mountPoint: mountPoint) {
            result.warnings.append(warning)
        }
        return result
    }

    private func installZipArchive(
        _ source: Source,
        installDirectory: URL,
        progress: @MainActor @Sendable @escaping (String) -> Void
    ) async throws -> InstallResult {
        try checkCancellation()
        await progress("Inspecting ZIP archive")
        try source.verify()
        let appEntry: String?
        do {
            appEntry = try await ZipArchiveInspector.findAppEntry(in: source.url)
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
        try source.verify()
        try fileManager.createDirectory(at: extractionDirectory, withIntermediateDirectories: true)
        try await extractArchive(source.url, to: extractionDirectory)

        let sourceApp = extractionDirectory.appendingPathComponent(appEntry, isDirectory: true).standardizedFileURL
        guard relationship(of: extractionDirectory, to: sourceApp) == .contains else {
            throw InstallServiceError.archiveExtractFailed("The ZIP archive did not contain the expected app bundle.")
        }
        guard isApplicationBundle(sourceApp) else { throw InstallServiceError.noAppFound }

        try checkCancellation()
        await progress("Copying \(sourceApp.deletingPathExtension().lastPathComponent)")
        return try await placeApp(sourceApp, from: source, in: installDirectory, moveSource: true)
    }

    /// Stage on the destination volume so the final move never needs a second copy.
    private func placeApp(
        _ sourceApp: URL,
        from installer: Source,
        in installDirectory: URL,
        moveSource: Bool
    ) async throws -> InstallResult {
        try installer.verify()
        let appName = sourceApp.deletingPathExtension().lastPathComponent
        let destinationApp = installDirectory.appendingPathComponent(sourceApp.lastPathComponent, isDirectory: true)
        let original = InstallerFileSnapshot.read(at: destinationApp)
        let originalContents = original.map { _ in AppContents(in: destinationApp) }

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
            if moveSource {
                try fileManager.moveItem(at: sourceApp, to: stagedApp)
            } else {
                try fileManager.copyItem(at: sourceApp, to: stagedApp)
            }
        } catch {
            throw InstallServiceError.copyFailed(error.localizedDescription)
        }

        // Check the actual copy before touching an existing installation. A source can
        // change during the copy or contain links that no longer work after the move.
        guard isApplicationBundle(stagedApp) else {
            throw InstallServiceError.copyFailed("The copied app bundle is incomplete or invalid.")
        }
        try installer.verify()
        guard let original else {
            do {
                try fileManager.moveItem(at: stagedApp, to: destinationApp)
                return InstallResult(appURL: destinationApp, warnings: [])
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
        guard let incoming = AppBundleMetadata.applicationInfo(in: stagedApp) else {
            throw InstallServiceError.noAppFound
        }
        if let oldID = bundleIdentifier(in: existing),
           let newID = bundleIdentifier(in: incoming),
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
        guard InstallerFileSnapshot.read(at: destinationApp) == original,
              AppContents(in: destinationApp) == originalContents else {
            throw InstallServiceError.replaceFailed(appName: appName, message: "The destination changed. Try again.")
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

        do {
            try fileManager.trashItem(at: backup, resultingItemURL: nil)
            return InstallResult(appURL: installedApp, warnings: [])
        } catch {
            return InstallResult(appURL: installedApp, warnings: ["The previous version was kept at \(backup.path)."])
        }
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

    private func bundleIdentifier(in info: [String: Any]) -> String? {
        guard let value = info["CFBundleIdentifier"] as? String else { return nil }
        let identifier = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return identifier.isEmpty ? nil : identifier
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
