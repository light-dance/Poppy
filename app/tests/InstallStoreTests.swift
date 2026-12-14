import Foundation

@main
struct InstallStoreTests {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    private static let files = FileManager.default

    static func main() async {
        do {
            try run()
        } catch {
            print(error)
            exit(1)
        }
    }

    private static func run() throws {
        let suite = "PoppyTests-\(UUID().uuidString)"
        let root = files.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        guard let defaults = UserDefaults(suiteName: suite) else {
            throw Failure(description: "Could not create isolated preferences")
        }
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(root.appendingPathComponent("Install").path, forKey: "installFolderPath")
        defaults.set(false, forKey: DeleteAfterInstall.storageKey)

        try testHidesAcrossFolders(in: root, defaults: defaults)
    }

    private static func testHidesAcrossFolders(in root: URL, defaults: UserDefaults) throws {
        let nested = root.appendingPathComponent("Nested", isDirectory: true)
        try files.createDirectory(at: nested, withIntermediateDirectories: false)
        let first = root.appendingPathComponent("Example.dmg")
        let second = nested.appendingPathComponent("Example.dmg")
        try Data([1]).write(to: first)
        try Data([2]).write(to: second)

        let store = InstallStore(defaults: defaults, modelContext: nil)
        store.setWatchedFolder(nested)
        guard let nestedItem = store.readyItems.first else { throw Failure(description: "Missing nested installer") }
        store.hide(nestedItem)
        store.setWatchedFolder(root)
        guard let otherItem = store.readyItems.first else { throw Failure(description: "Hides leaked across folders") }
        store.hide(otherItem)
        store.setWatchedFolder(nested)
        try expect(store.hiddenInstallableItems.map(\.url.standardizedFileURL) == [second.standardizedFileURL],
                   "Lost nested hide after changing folders")

        let reopened = InstallStore(defaults: defaults, modelContext: nil)
        reopened.setWatchedFolder(root)
        try expect(reopened.hiddenInstallableItems.map(\.url.standardizedFileURL) == [first.standardizedFileURL],
                   "Lost hide after relaunch")
        try files.removeItem(at: first)
        reopened.setInstallFolder(reopened.installFolderURL)
        try expect(defaults.stringArray(forKey: "hiddenInstallablePaths") == [second.standardizedFileURL.path],
                   "Only the deleted item in the scanned folder should be forgotten")
        reopened.setWatchedFolder(nested)
        reopened.unhide(nestedItem)
        try expect(reopened.readyItems.map(\.url.standardizedFileURL) == [second.standardizedFileURL],
                   "Unhide did not restore installer")
    }

    private static func expect(_ condition: Bool, _ message: String) throws {
        guard condition else { throw Failure(description: message) }
    }
}
