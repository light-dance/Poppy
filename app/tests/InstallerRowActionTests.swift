import Foundation

@main
struct InstallerRowActionTests {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    static func main() async {
        do {
            try run()
        } catch {
            print(error)
            exit(1)
        }
    }

    private static func run() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("PoppyRowTests-\(UUID())", isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        let image = root.appendingPathComponent("Installer.dmg")
        let destination = root.appendingPathComponent("Installed.app", isDirectory: true)
        let fixed = Date(timeIntervalSince1970: 1_700_000_000)
        func rewrite(_ byte: UInt8) throws -> InstallableItem {
            try Data([byte]).write(to: image)
            try files.setAttributes([.modificationDate: fixed], ofItemAtPath: image.path)
            return try item(at: image, kind: .diskImage)
        }

        let first = try rewrite(1)
        let original = AppItem(installableItem: first)
        let second = try rewrite(2)
        guard first.id == second.id, first.snapshot != second.snapshot,
              first.snapshot.modificationDate == second.snapshot.modificationDate else {
            throw Failure(description: "Invalid in-place rewrite fixture")
        }
        try expect(original, visible: [second], result: nil, "An old action targeted a rewritten download")
        let ready = AppItem(installableItem: second)
        try expect(ready, visible: [second], result: second, "Unchanged Ready action failed")

        var installing = second
        installing.status = .installing("Preparing", startedAt: fixed)
        try expect(ready, visible: [installing], result: nil, "Stale Delete targeted an active install")

        var installed = second
        installed.status = .installed(appURL: destination, installedAt: fixed)
        installed.installedBundleIdentifier = "test.original"
        let cleanup = AppItem(installableItem: installed)
        try expect(cleanup, visible: [installed], result: installed, "Unchanged cleanup failed")
        try expect(cleanup, visible: [second], result: nil, "Stale cleanup targeted a Ready download")
        try expect(ready, visible: [installed], result: nil, "Stale Install targeted an installed item")
        installed.installedBundleIdentifier = "test.replacement"
        try expect(cleanup, visible: [installed], result: nil, "Cleanup crossed application identities")

        let hidden = AppItem(installableItem: second, isHidden: true)
        guard ready.id != hidden.id,
              hidden.id == AppItem(installableItem: second, isHidden: true).id else {
            throw Failure(description: "Available and Hidden must have distinct, stable row identities in one lazy stack")
        }
        try expect(ready, hidden: [second], result: nil, "Stale Hide targeted a hidden item")
        try expect(hidden, visible: [second], result: nil, "Stale Unhide targeted a visible item")
        try expect(hidden, hidden: [second], result: second, "Unchanged Unhide failed")
        try expect(hidden, hidden: [installed], result: nil, "A hidden status transition was ignored")

        let history = AppItem(installRecord: InstallRecord(
            appName: "Installed", sourceName: image.lastPathComponent, appURL: destination,
            date: fixed, result: .success, detail: "Fixture"
        ))
        try expect(history, visible: [installed], result: nil, "A history entry acquired an installer action")

        // A nested write can preserve the app's root snapshot and total size.
        let app = root.appendingPathComponent("Sample.app", isDirectory: true)
        let resource = app.appendingPathComponent("Contents/Resource")
        try files.createDirectory(at: resource.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([3]).write(to: resource)
        let before = try item(at: app, kind: .appBundle)
        let bundle = AppItem(installableItem: before)
        try Data([4]).write(to: resource)
        try files.setAttributes([.modificationDate: fixed], ofItemAtPath: resource.path)
        let after = try item(at: app, kind: .appBundle)
        guard before.snapshot == after.snapshot, before.bundleFingerprint != after.bundleFingerprint else {
            throw Failure(description: "Invalid nested bundle rewrite fixture")
        }
        try expect(bundle, visible: [second, after], result: nil, "A nested rewrite inherited the old action")
        try expect(bundle, visible: [second, before], result: before, "A reordered list blocked an unchanged action")
    }

    private static func item(at url: URL, kind: InstallableKind) throws -> InstallableItem {
        guard let snapshot = InstallerFileSnapshot.read(at: url) else { throw Failure(description: "Missing fixture") }
        let contents = kind == .appBundle ? try AppBundleFingerprint.read(at: url) : nil
        return InstallableItem(
            url: url, snapshot: snapshot, bundleFingerprint: contents, kind: kind, status: .ready,
            metadataDate: snapshot.identity.creationDate, sizeBytes: contents?.sizeBytes ?? snapshot.size
        )
    }

    private static func expect(
        _ row: AppItem, visible: [InstallableItem] = [], hidden: [InstallableItem] = [],
        result: InstallableItem?, _ message: String
    ) throws {
        guard row.matchingInstaller(visible: visible, hidden: hidden) == result else {
            throw Failure(description: message)
        }
    }
}
