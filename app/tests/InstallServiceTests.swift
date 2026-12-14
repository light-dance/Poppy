import Foundation

@main
struct InstallServiceTests {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    private static let files = FileManager.default

    static func main() async throws {
        let root = files.temporaryDirectory.appendingPathComponent("PoppyTests-\(UUID().uuidString)", isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }

        try await testStaging(in: root)
    }

    private static func testStaging(in root: URL) async throws {
        let destination = root.appendingPathComponent("Install", isDirectory: true)
        let notes = destination.appendingPathComponent(".poppy-staging-notes")
        let otherInstall = destination.appendingPathComponent(".poppy-staging-\(UUID().uuidString)", isDirectory: true)
        try files.createDirectory(at: otherInstall, withIntermediateDirectories: true)
        let sentinel = otherInstall.appendingPathComponent("in-progress")
        let data = Data("keep me".utf8)
        try data.write(to: notes)
        try data.write(to: sentinel)

        let source = try makeApp(named: "Sample", in: root)
        let result = try await InstallService().install(
            sourceURL: source,
            kind: .appBundle,
            installDirectory: destination,
            deleteAfterInstall: false
        ) { _ in }

        try expect(files.fileExists(atPath: source.path), "The source should be kept")
        try expect(files.fileExists(atPath: result.appURL.path), "The staged app should be installed")
        try expect(try Data(contentsOf: notes) == data, "Unrelated hidden file was changed")
        try expect(try Data(contentsOf: sentinel) == data, "A different install's staging folder was changed")
        let contents = try files.contentsOfDirectory(atPath: destination.path)
        try expect(contents.count == 3, "Unexpected files left in the install folder")
    }

    // An inert bundle with realistic metadata. Tests never launch it.
    private static func makeApp(named name: String, in parent: URL) throws -> URL {
        let app = parent.appendingPathComponent("\(name).app", isDirectory: true)
        let contents = app.appendingPathComponent("Contents", isDirectory: true)
        let bin = contents.appendingPathComponent("MacOS", isDirectory: true)
        try files.createDirectory(at: bin, withIntermediateDirectories: true)
        let info = ["CFBundleExecutable": name, "CFBundlePackageType": "APPL", "CFBundleIdentifier": "test.poppy.\(name)"]
        let plist = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try plist.write(to: contents.appendingPathComponent("Info.plist"))
        let executable = bin.appendingPathComponent(name)
        try Data("fixture".utf8).write(to: executable)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        return app
    }

    private static func expect(_ condition: Bool, _ message: String) throws {
        guard condition else { throw Failure(description: message) }
    }
}
