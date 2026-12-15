import Darwin
import Foundation

nonisolated struct DiskImageService: Sendable {
    struct Attachment: Sendable {
        let mountPoints: [URL]
        fileprivate let privateRoot: URL
    }

    private struct Image: Sendable {
        let mountPoints: [URL]
        let device: String?

        init(_ info: [String: Any]) {
            let entities = info["system-entities"] as? [[String: Any]] ?? []
            mountPoints = entities.compactMap { entity in
                guard let path = entity["mount-point"] as? String, path.hasPrefix("/"), path != "/" else { return nil }
                return URL(fileURLWithPath: path, isDirectory: true)
            }
            // The whole disk may be listed after its partitions.
            device = entities.compactMap { $0["dev-entry"] as? String }
                .first { $0.range(of: #"^/dev/disk[0-9]+$"#, options: .regularExpression) != nil }
        }
    }

    // Two recovery checks, two detach attempts, retry delays and termination
    // grace periods need to fit within 30 seconds at shutdown.
    private static let recoveryTimeout: Duration = .seconds(4)
    private static let detachTimeout: Duration = .seconds(7)

    let temporaryDirectory: URL
    private let run: @Sendable ([String], Duration) async throws -> ShellResult

    init(
        temporaryDirectory: URL = FileManager.default.temporaryDirectory,
        run: @Sendable @escaping ([String], Duration) async throws -> ShellResult = { arguments, timeout in
            try await Shell.run("/usr/bin/hdiutil", arguments: arguments, timeout: timeout, queue: .diskImage)
        }
    ) {
        self.temporaryDirectory = temporaryDirectory
        self.run = run
    }

    /// hdiutil retains the path it originally mounted even after another
    /// download replaces that path. It does not report the backing file ID.
    func requiresPrivateCopy(of imageURL: URL) async throws -> Bool {
        try Task.checkCancellation()
        // Even a device without mounted volumes can occupy this path.
        return try await attachedImage(at: imageURL, timeout: .seconds(15)) != nil
    }

    /// A successful command can reuse a user's mount, even after a clean
    /// inventory check. Return nil instead of exposing those volumes to callers.
    func attach(_ imageURL: URL) async throws -> Attachment? {
        try Task.checkCancellation()
        let root = temporaryDirectory.appendingPathComponent("Poppy-Mount-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )
        // rmdir only removes an empty folder. Never recursively delete a mount tree.
        defer { _ = rmdir(root.path) }

        // Give an in-flight mount a chance to report its volumes before stopping
        // an unresponsive tool. Cancellation must still run the recovery path.
        let command = Task {
            try await run([
                "attach", "-plist", "-nobrowse", "-noautoopen", "-readonly",
                "-mountrandom", root.path, imageURL.path
            ], .seconds(5 * 60))
        }
        let outcome = await withTaskCancellationHandler {
            await command.result
        } onCancel: {
            Task {
                try? await Task.sleep(for: .seconds(1))
                command.cancel()
            }
        }
        let result = try? outcome.get()
        let reported = result.flatMap { Self.plist($0.output) }.map(Image.init)

        // If hdiutil returned an incomplete response, recover only the matching
        // image. A failed or cancelled attach may still have created a mount.
        let observed: Image?
        if result?.status == 0, let reported, !reported.mountPoints.isEmpty {
            observed = reported
        } else {
            observed = await recoverImage(at: imageURL, interrupted: result?.status != 0)
        }
        if result?.status == 0, let observed, !observed.mountPoints.isEmpty {
            if let attachment = Self.attachment(observed.mountPoints, root: root) { return attachment }
            if let warning = Self.removeEmptyFolders(at: root) {
                throw InstallCleanupFailure(cause: InstallServiceError.unverifiedMount, warning: warning)
            }
            return nil
        }
        var points = (reported?.mountPoints ?? []) + (observed?.mountPoints ?? [])
        if points.isEmpty {
            let children = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isVolumeKey])
            points = (children ?? []).filter { (try? $0.resourceValues(forKeys: [.isVolumeKey]).isVolume) == true }
        }
        var warning: String?
        if !points.isEmpty {
            if let attachment = Self.attachment(points, root: root) {
                warning = await detach(attachment)
            }
        } else if let device = reported?.device, observed?.device == device {
            // A disk attached without a mount point. Check the device against the
            // current image record and never retry a potentially recycled device.
            warning = await detachIgnoringCancellation(device, root: root, attempts: 1)
        }
        let failure: any Error
        switch outcome {
        case .failure(let error): failure = error
        case .success(let result) where result.status != 0: failure = InstallServiceError.attachFailed(Self.message(result))
        case .success: failure = InstallServiceError.noMountPoint
        }
        if let warning { throw InstallCleanupFailure(cause: failure, warning: warning) }
        if let warning = Self.removeEmptyFolders(at: root) {
            throw InstallCleanupFailure(cause: failure, warning: warning)
        }
        try Task.checkCancellation()
        throw failure
    }

    private func recoverImage(at url: URL, interrupted: Bool) async -> Image? {
        await Task {
            let initial = try? await attachedImage(at: url, timeout: Self.recoveryTimeout)
            guard interrupted, initial?.mountPoints.isEmpty ?? true else { return initial }
            // Disk Arbitration may finish mounting just after hdiutil exits.
            // A failed first inventory check also needs this second chance.
            try? await Task.sleep(for: .milliseconds(500))
            return (try? await attachedImage(at: url, timeout: Self.recoveryTimeout)) ?? initial
        }.value
    }

    @discardableResult
    func detach(_ attachment: Attachment) async -> String? {
        guard let point = attachment.mountPoints.first else { return nil }
        return await detachIgnoringCancellation(point.path, root: attachment.privateRoot)
    }

    private func detachIgnoringCancellation(_ target: String, root: URL, attempts: Int = 2) async -> String? {
        await Task {
            var lastError = ""
            for attempt in 0..<attempts {
                if attempt > 0 { try? await Task.sleep(for: .seconds(1)) }
                do {
                    let result = try await run(["detach", target], Self.detachTimeout)
                    if result.status == 0 {
                        return Self.removeEmptyFolders(at: root)
                    }
                    lastError = Self.message(result)
                } catch {
                    lastError = error.localizedDescription
                }
            }
            return "The disk image at \(target) could not be unmounted. \(lastError)"
        }.value
    }

    private static func removeEmptyFolders(at root: URL) -> String? {
        // Interrupted attaches and successful detaches can leave empty mount folders.
        if InstallerFileSnapshot.read(at: root)?.isDirectory == true {
            let children = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            for child in children ?? [] { _ = rmdir(child.path) }
        }
        if rmdir(root.path) == 0 || errno == ENOENT { return nil }
        return "Could not confirm that the disk image at \(root.path) was unmounted."
    }

    private func attachedImage(at url: URL, timeout: Duration) async throws -> Image? {
        let result = try await run(["info", "-plist"], timeout)
        guard result.status == 0, let info = Self.plist(result.output) else {
            throw InstallServiceError.attachFailed("Could not check whether the image is already mounted.")
        }
        // Only inspect the requested image. Never log the system's image inventory.
        var paths: Set<String> = [url.path, url.resolvingSymlinksInPath().path]
        if let canonical = try? url.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath {
            paths.insert(canonical)
        }
        let images = info["images"] as? [[String: Any]] ?? []
        return images.first {
            guard let path = $0["image-path"] as? String else { return false }
            return paths.contains(path)
        }.map(Image.init)
    }

    private static func attachment(_ points: [URL], root: URL) -> Attachment? {
        let directory = root.resolvingSymlinksInPath().path
        guard points.allSatisfy({
            $0.deletingLastPathComponent().resolvingSymlinksInPath().path == directory
                && InstallerFileSnapshot.read(at: $0)?.isDirectory == true
        }) else { return nil }
        return Attachment(mountPoints: points, privateRoot: root)
    }

    private static func plist(_ string: String) -> [String: Any]? {
        try? PropertyListSerialization.propertyList(from: Data(string.utf8), options: [], format: nil) as? [String: Any]
    }

    private static func message(_ result: ShellResult) -> String {
        let error = result.error.trimmingCharacters(in: .whitespacesAndNewlines)
        return error.isEmpty ? "hdiutil exited with status \(result.status)." : error
    }
}
