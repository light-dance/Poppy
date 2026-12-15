import Darwin
import Foundation

nonisolated struct DiskImageService: Sendable {
    struct Attachment: Sendable {
        let mountPoints: [URL]
        fileprivate let privateRoot: URL?

        var isOwned: Bool { privateRoot != nil }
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

    private let temporaryDirectory: URL
    private let run: @Sendable ([String]) async throws -> ShellResult

    init(
        temporaryDirectory: URL = FileManager.default.temporaryDirectory,
        run: @Sendable @escaping ([String]) async throws -> ShellResult = {
            try await Shell.run("/usr/bin/hdiutil", arguments: $0)
        }
    ) {
        self.temporaryDirectory = temporaryDirectory
        self.run = run
    }

    func attach(_ imageURL: URL) async throws -> Attachment {
        // Reattaching an image can either reuse the user's mount or fail with
        // "Resource busy". Neither case gives Poppy permission to eject it.
        if let existing = try await attachedImage(at: imageURL) {
            guard !existing.mountPoints.isEmpty else { throw InstallServiceError.noMountPoint }
            return Attachment(mountPoints: existing.mountPoints, privateRoot: nil)
        }

        try Task.checkCancellation()
        let root = temporaryDirectory.appendingPathComponent("Poppy-Mount-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )
        // rmdir only removes an empty folder. Never recursively delete a mount tree.
        defer { _ = rmdir(root.path) }

        // Let an in-flight attach finish so a cancelled install can still release it.
        let result = try await Task {
            try await run([
                "attach", "-plist", "-nobrowse", "-noautoopen", "-readonly",
                "-mountrandom", root.path, imageURL.path
            ])
        }.value
        let reported = Self.plist(result.output).map(Image.init)
        if result.status == 0, let reported, !reported.mountPoints.isEmpty {
            return Self.attachment(reported.mountPoints, root: root)
        }

        // If hdiutil returned an incomplete response, recover only the matching
        // image. A failed or cancelled attach may still have created a mount.
        let observed = await Task { try? await attachedImage(at: imageURL) }.value
        if result.status == 0, let observed, !observed.mountPoints.isEmpty {
            return Self.attachment(observed.mountPoints, root: root)
        }
        var points = (reported?.mountPoints ?? []) + (observed?.mountPoints ?? [])
        if points.isEmpty {
            let children = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isVolumeKey])
            points = (children ?? []).filter { (try? $0.resourceValues(forKeys: [.isVolumeKey]).isVolume) == true }
        }
        var warning: String?
        if !points.isEmpty {
            warning = await detach(Self.attachment(points, root: root))
        } else if let device = reported?.device, observed?.device == device {
            // A disk attached without a mount point. Check the device against the
            // current image record and never retry a potentially recycled device.
            warning = await detachIgnoringCancellation(device, root: root, attempts: 1)
        }
        try Task.checkCancellation()
        if let warning { throw InstallServiceError.attachFailed(warning) }
        guard result.status == 0 else { throw InstallServiceError.attachFailed(Self.message(result)) }
        throw InstallServiceError.noMountPoint
    }

    @discardableResult
    func detach(_ attachment: Attachment) async -> String? {
        guard let root = attachment.privateRoot, let point = attachment.mountPoints.first else { return nil }
        return await detachIgnoringCancellation(point.path, root: root)
    }

    private func detachIgnoringCancellation(_ target: String, root: URL, attempts: Int = 2) async -> String? {
        await Task {
            var lastError = ""
            for attempt in 0..<attempts {
                if attempt > 0 { try? await Task.sleep(for: .seconds(1)) }
                do {
                    let result = try await run(["detach", target])
                    if result.status == 0 {
                        // Some filesystems leave an empty mount folder after detach.
                        let children = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
                        for child in children ?? [] { _ = rmdir(child.path) }
                        _ = rmdir(root.path)
                        return nil
                    }
                    lastError = Self.message(result)
                } catch {
                    lastError = error.localizedDescription
                }
            }
            return "The disk image at \(target) could not be unmounted. \(lastError)"
        }.value
    }

    private func attachedImage(at url: URL) async throws -> Image? {
        let result = try await run(["info", "-plist"])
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

    private static func attachment(_ points: [URL], root: URL) -> Attachment {
        let directory = root.resolvingSymlinksInPath().path
        let owned = points.allSatisfy { $0.deletingLastPathComponent().resolvingSymlinksInPath().path == directory }
        return Attachment(mountPoints: points, privateRoot: owned ? root : nil)
    }

    private static func plist(_ string: String) -> [String: Any]? {
        try? PropertyListSerialization.propertyList(from: Data(string.utf8), options: [], format: nil) as? [String: Any]
    }

    private static func message(_ result: ShellResult) -> String {
        let error = result.error.trimmingCharacters(in: .whitespacesAndNewlines)
        return error.isEmpty ? "hdiutil exited with status \(result.status)." : error
    }
}
