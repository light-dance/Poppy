import Foundation

/// Approving one observed version must never install a later edit at the same inode.
@main
struct InstallApprovalTests {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    static func main() async {
        do { try await run() } catch {
            print(error)
            exit(1)
        }
    }

    private static func run() async throws {
        let files = FileManager.default
        let suite = "PoppyVersionTests-\(UUID())"
        let root = files.temporaryDirectory.appendingPathComponent(suite, isDirectory: true).resolvingSymlinksInPath()
        let inbox = root.appendingPathComponent("Watched", isDirectory: true)
        let output = root.appendingPathComponent("Apps", isDirectory: true)
        try files.createDirectory(at: inbox, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(inbox.path, forKey: "watchedFolderPath")
        defaults.set(output.path, forKey: "installFolderPath")
        defaults.set(false, forKey: DeleteAfterInstall.storageKey)
        let installer = InstallService(diskImages: DiskImageService(temporaryDirectory: root) { _, _ in
            throw Failure(description: "A stale image reached the mount command")
        }, runningAppURLs: { [] })
        let store = InstallStore(defaults: defaults, modelContext: nil, installer: installer)

        let first = inbox.appendingPathComponent("First.dmg")
        let other = inbox.appendingPathComponent("Other.dmg")
        let fixed = Date(timeIntervalSince1970: 1_700_000_000)
        func write(_ byte: UInt8, to url: URL) throws {
            try Data([byte, byte]).write(to: url)
            try files.setAttributes([.modificationDate: fixed], ofItemAtPath: url.path)
        }
        try write(1, to: first)
        try write(2, to: other)
        let old = InstallerFileSnapshot.read(at: first)
        store.handleDetectedInstallable(first, inspected: old, approvalBehavior: .autoInstall(afterSeconds: 7))
        store.handleDetectedInstallable(other)
        guard store.currentJob?.sourceURL == first else { throw Failure(description: "Missing first prompt") }
        try write(3, to: first)
        let changed = InstallerFileSnapshot.read(at: first)
        guard old?.identity == changed?.identity, old?.size == changed?.size,
              old?.modificationDate == changed?.modificationDate, old != changed else {
            throw Failure(description: "Invalid in-place rewrite fixture")
        }
        store.approveCurrentInstall()
        guard store.currentJob?.sourceURL == other, store.records.isEmpty else {
            store.cancelCurrentInstall()
            throw Failure(description: "Stale approval reached the new in-place image")
        }
        store.handleDetectedInstallable(first, inspected: changed)
        try write(4, to: first)
        store.cancelCurrentInstall()
        guard store.currentJob == nil else { throw Failure(description: "A queued prompt survived a rewrite") }

        let app = inbox.appendingPathComponent("Sample.app", isDirectory: true)
        let executable = app.appendingPathComponent("Contents/MacOS/Sample")
        let resource = app.appendingPathComponent("Contents/Resource")
        let installed = output.appendingPathComponent("Sample.app")
        store.start()
        defer { store.stop() }
        try files.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        let info = ["CFBundlePackageType": "APPL", "CFBundleExecutable": "Sample"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)
            .write(to: app.appendingPathComponent("Contents/Info.plist"))
        try Data("test fixture".utf8).write(to: executable)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        try write(5, to: resource)
        let original = InstallerFileSnapshot.read(at: app)
        try await waitFor("watcher did not prompt for the app") { store.currentJob?.sourceURL.lastPathComponent == "Sample.app" }
        try write(6, to: resource)
        guard original == InstallerFileSnapshot.read(at: app) else { throw Failure(description: "App root changed") }
        store.approveCurrentInstall()
        try await waitFor("changed bundle did not settle") { store.installingItems.isEmpty && store.records.count == 2 }
        guard store.records.first?.result == .failed, !files.fileExists(atPath: installed.path), files.fileExists(atPath: resource.path) else {
            throw Failure(description: "Installed a different bundle than the one that triggered approval")
        }
        store.dismissCurrentJob()
        await store.folderScan?.value
        store.stop()
        store.promptForLatestInstallableInWatchedFolder()
        guard store.currentJob?.sourceURL.lastPathComponent == "Sample.app",
              store.currentJob?.sourceVersion?.contents != nil else {
            throw Failure(description: "The latest-app prompt did not bind its approval to a bundle version")
        }
        try write(7, to: resource)
        store.approveCurrentInstall()
        try await waitFor("changed latest app did not settle") { store.installingItems.isEmpty && store.records.count == 3 }
        guard store.records.first?.result == .failed, !files.fileExists(atPath: installed.path) else {
            throw Failure(description: "The latest-app prompt installed a later edit")
        }
        store.dismissCurrentJob()
        await store.folderScan?.value
        guard let row = store.readyItems.first(where: { $0.kind == .appBundle }) else {
            throw Failure(description: "Updated app was not available for a fresh install")
        }
        store.installNow(row)
        try await waitFor("could not install the refreshed version") { store.records.first?.result == .success }
        guard try Data(contentsOf: installed.appendingPathComponent("Contents/Resource")) == Data([7, 7]) else {
            throw Failure(description: "Fresh request used the wrong app version")
        }
    }

    private static func waitFor(_ message: String, until ready: () -> Bool) async throws {
        let limit = ContinuousClock.now.advanced(by: .seconds(7))
        while !ready() {
            guard .now < limit else { throw Failure(description: message) }
            try await Task.sleep(for: .milliseconds(15))
        }
    }
}
