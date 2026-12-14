import AppKit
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
            "Could not move the existing \(appName) to the Trash. It may be owned by another user or installed by the system. \(message)"
        case .copyFailed(let message):
            "Could not copy the app into the install folder. \(message)"
        }
    }
}

nonisolated struct InstallResult: Sendable {
    let appURL: URL
    /// Non-fatal problems (unmount or download cleanup) that happened after the app was installed.
    let warnings: [String]
}

nonisolated final class InstallService: Sendable {
    private let fileManagerOverride: (FileManager & Sendable)?
    private var fileManager: FileManager { fileManagerOverride ?? .default }

    init(fileManager: (FileManager & Sendable)? = nil) {
        fileManagerOverride = fileManager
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
        let destinationApp = try await placeApp(appURL, from: appURL, in: installDirectory, moveSource: false)

        var warnings: [String] = []
        if deleteAfterInstall, appURL.standardizedFileURL != destinationApp.standardizedFileURL {
            await progress("Cleaning up download")
            if let warning = trashSourceInstaller(appURL) {
                warnings.append(warning)
            }
        }

        return InstallResult(appURL: destinationApp, warnings: warnings)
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

        let destinationApp: URL
        do {
            try checkCancellation()
            await progress("Finding app bundle")
            let sourceApp = try findApp(in: mountPoint)

            try checkCancellation()
            await progress("Copying \(sourceApp.deletingPathExtension().lastPathComponent)")
            destinationApp = try await placeApp(sourceApp, from: dmgURL, in: installDirectory, moveSource: false)
        } catch {
            await detachIgnoringCancellation(mountPoint: mountPoint)
            throw error
        }

        // The app is installed at this point, so cleanup problems are reported as warnings.
        var warnings: [String] = []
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

        return InstallResult(appURL: destinationApp, warnings: warnings)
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
        let destinationApp = try await placeApp(sourceApp, from: zipURL, in: installDirectory, moveSource: true)

        var warnings: [String] = []
        if deleteAfterInstall {
            await progress("Cleaning up download")
            if let warning = trashSourceInstaller(zipURL) {
                warnings.append(warning)
            }
        }

        return InstallResult(appURL: destinationApp, warnings: warnings)
    }

    /// Stage on the destination volume so the final move never needs a second copy.
    private func placeApp(
        _ sourceApp: URL,
        from installer: URL,
        in installDirectory: URL,
        moveSource: Bool
    ) async throws -> URL {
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
        defer {
            try? fileManager.removeItem(at: stagingDirectory)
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
        guard isApplicationBundle(stagedApp) else { throw InstallServiceError.noAppFound }
        if await isRunning(destinationApp) {
            throw InstallServiceError.appRunning(appName)
        }
        try checkCancellation()

        var trashedAppURL: NSURL?
        if fileManager.fileExists(atPath: destinationApp.path) {
            guard relationship(of: destinationApp, to: installer) == .other else {
                throw InstallServiceError.copyFailed("The existing app contains the installer.")
            }
            do {
                try fileManager.trashItem(at: destinationApp, resultingItemURL: &trashedAppURL)
            } catch {
                throw InstallServiceError.replaceFailed(appName: appName, message: error.localizedDescription)
            }
        }

        do {
            try fileManager.moveItem(at: stagedApp, to: destinationApp)
        } catch {
            if let trashedAppURL = trashedAppURL as URL? {
                try? fileManager.moveItem(at: trashedAppURL, to: destinationApp)
            }
            throw InstallServiceError.copyFailed(error.localizedDescription)
        }

        return destinationApp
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

    /// Check bundle structure without loading any executable code. A regular file,
    /// link or partially copied directory named *.app must never replace a working app.
    private func isApplicationBundle(_ url: URL) -> Bool {
        guard
            url.pathExtension.lowercased() == "app",
            let attributes = try? fileManager.attributesOfItem(atPath: url.path),
            attributes[.type] as? FileAttributeType == .typeDirectory,
            let bundle = Bundle(url: url),
            let info = bundle.infoDictionary, !info.isEmpty,
            info["CFBundlePackageType"] == nil || info["CFBundlePackageType"] as? String == "APPL",
            let executable = bundle.executableURL?.resolvingSymlinksInPath(),
            relationship(of: url, to: executable) == .contains,
            (try? executable.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
            fileManager.isExecutableFile(atPath: executable.path)
        else { return false }
        return true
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
        let appPath = appURL.standardizedFileURL.path
        return await MainActor.run {
            NSWorkspace.shared.runningApplications.contains {
                $0.bundleURL?.standardizedFileURL.path == appPath
            }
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
