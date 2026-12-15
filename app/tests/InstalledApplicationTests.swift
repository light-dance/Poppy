import Foundation

@main
struct InstalledApplicationTests {
    private static let files = FileManager.default

    static func main() async throws {
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        let downloads = root.appendingPathComponent("Downloads", isDirectory: true)
        let destination = root.appendingPathComponent("Apps", isDirectory: true)
        try files.createDirectory(at: downloads, withIntermediateDirectories: false)
        let first = try makeApp("First", in: destination)
        let second = try makeApp("Second", in: destination)
        let other = try makeApp("Other", in: destination)
        let redirect = root.appendingPathComponent("Redirect", isDirectory: false)
        try files.createSymbolicLink(at: redirect, withDestinationURL: destination)
        let alternate = redirect.appendingPathComponent("First.app", isDirectory: true)
        let linked = root.appendingPathComponent("Linked.app", isDirectory: false)
        try files.createSymbolicLink(at: linked, withDestinationURL: other)
        let malformed = try makeApp("Broken", in: destination)
        try files.removeItem(at: malformed.appendingPathComponent("Contents/MacOS/Broken"))
        let missing = destination.appendingPathComponent("Missing.app", isDirectory: true)

        let downloadsA = downloads.appendingPathComponent("Shared.dmg")
        let downloadsB = downloads.appendingPathComponent("Earlier.dmg")
        try Data([1]).write(to: downloadsA)
        try Data([2]).write(to: downloadsB)
        func record(
            _ app: URL?, _ date: TimeInterval, source: URL? = nil, result: InstallRecord.Result = .success
        ) -> InstallRecord {
            InstallRecord(
                appName: app?.deletingPathExtension().lastPathComponent ?? "Cleanup",
                sourceName: source?.lastPathComponent ?? "Shared.dmg",
                sourceKey: source.flatMap { InstallerFileSnapshot.read(at: $0)?.historyKey(for: .diskImage) },
                appURL: app, date: Date(timeIntervalSince1970: date), result: result, detail: ""
            )
        }

        let firstNew = record(alternate, 7, source: downloadsB)
        let secondNew = record(second, 6)
        let records = [
            record(first, 1, source: downloadsA), record(second, 2), record(linked, 3),
            record(malformed, 4), record(missing, 5), secondNew, firstNew,
            record(other, 8, result: .failed), record(nil, 9)
        ]
        let store = InstallStore(defaults: FixtureDefaults(downloads, destination), modelContext: nil)
        store.records = records

        func refresh() async {
            store.setWatchedFolder(downloads)
            await store.folderScan?.value
            await store.applicationScan?.value
        }

        await refresh()
        precondition(!store.isWatching)
        precondition(store.installedItems.count == 2, "Keep both cleanup actions for one destination")
        precondition(store.installedRecordItems == [AppItem(installRecord: secondNew)],
                     "The same source name can install a different app")

        // A missing Downloads volume does not invalidate the installed copies.
        try files.moveItem(at: downloads, to: root.appendingPathComponent("Offline"))
        await refresh()
        precondition(store.installedItems.isEmpty)
        precondition(Set(store.installedRecordItems.map(\.id)) ==
                     Set([firstNew, secondNew].map { AppItem(installRecord: $0).id }))

        var opened = [URL]()
        func click(_ url: URL) async {
            await store.openApp(at: url) { opened.append($0) }.value
            await store.applicationScan?.value
        }

        await click(alternate)
        precondition(opened == [first.resolvingSymlinksInPath()])
        precondition(InstallerInventory.validApplication(at: URL(string: "file://invalid" + first.path)!) == nil)
        for url in [linked, URL(fileURLWithPath: linked.path, isDirectory: true), malformed, missing] {
            await click(url)
        }

        // A new link, different app, or deletion between drawing a row and
        // selecting Open must not launch the wrong app or leave stale rows.
        try files.removeItem(at: second)
        try files.createSymbolicLink(at: second, withDestinationURL: other)
        await click(second)
        precondition(store.installedRecordItems == [AppItem(installRecord: firstNew)])
        try files.moveItem(at: first, to: root.appendingPathComponent("Previous.app"))
        _ = try makeApp("First", in: destination)
        await click(alternate)
        try files.removeItem(at: first)
        await click(alternate)
        precondition(opened.count == 1 && store.installedRecordItems.isEmpty)
        precondition(store.records.map(\.id) == records.map(\.id), "Filtering rows must not edit history")

        try files.moveItem(at: root.appendingPathComponent("Offline"), to: downloads)
        _ = try makeApp("First", in: destination)
        await refresh()
        precondition(store.installedItems.count == 2)
        try files.removeItem(at: first)
        store.refreshInstalledApplications()
        let obsolete = store.applicationScan
        store.refreshInstalledApplications()
        await obsolete?.value
        await store.applicationScan?.value
        precondition(obsolete?.isCancelled == true)
        precondition(store.readyItems.count == 2 && store.installedItems.isEmpty && !store.isWatching)
        print("Installed application tests passed")
    }

    private static func makeApp(_ name: String, in folder: URL) throws -> URL {
        let app = folder.appendingPathComponent(name + ".app", isDirectory: true)
        let contents = app.appendingPathComponent("Contents", isDirectory: true)
        let executable = contents.appendingPathComponent("MacOS/" + name)
        try files.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        let info = ["CFBundlePackageType": "APPL", "CFBundleExecutable": name]
        try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        try Data("inert".utf8).write(to: executable)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        return app
    }
}

private nonisolated final class FixtureDefaults: UserDefaults, @unchecked Sendable {
    let paths: [String: String]

    init(_ watched: URL, _ destination: URL) {
        paths = ["watchedFolderPath": watched.path, "installFolderPath": destination.path]
        super.init(suiteName: UUID().uuidString)!
    }

    override func string(forKey key: String) -> String? { paths[key] }
    override func stringArray(forKey key: String) -> [String]? { nil }
    override func set(_ value: Any?, forKey key: String) { preconditionFailure("Unexpected preference write") }
}
