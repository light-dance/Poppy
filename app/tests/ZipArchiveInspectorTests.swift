import Foundation

@main
struct ZipArchiveInspectorTests {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    private static let files = FileManager.default

    static func main() async throws {
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }

        // zipinfo normally treats [1] in a filename as matching another archive named "1".
        let literal = try await archive("Test [1].zip", in: root, entries: ["Actual.app/Contents/Info.plist"])
        _ = try await archive("Test 1.zip", in: root, entries: ["Other.app/Contents/Info.plist"])
        try await expectEntry("Actual.app", in: literal, root: root)

        let unicode = try await archive("Ångström.zip", in: root, entries: ["Apps/Ångström 飛行 🚀.app/Contents/Info.plist"])
        try await expectEntry("Apps/Ångström 飛行 🚀.app", in: unicode, root: root)

        // The zero-width joiner in this name can split a UTF-8 sequence in bsdtar's listing.
        let joined = try await archive("Joined.zip", in: root, entries: ["Design 👩‍💻.app/Contents/Info.plist"])
        try await expectEntry("Design 👩‍💻.app", in: joined, root: root)
        let escapedName = "Tab\tNewline\nLiteral^J\\123.app"
        let escaped = try await archive("Escaped.zip", in: root, entries: ["\(escapedName)/Contents/Info.plist"])
        try await expectEntry(escapedName, in: escaped, root: root)

        // Probe actual lookup behavior independently of the inspector's volume query.
        let ignoresCase = files.fileExists(atPath: root.appendingPathComponent("test [1].zip").path)
        let layouts = ["Contents/iNfO.PLisT", "Info.plist", "Resources/Info.plist", "Support Files/Info.plist"]
        for (index, location) in layouts.enumerated() {
            let name = index == 0 ? "Mixed 👩‍💻.app" : "Legacy.app"
            let layout = try await archive("Layout-\(index).zip", in: root, entries: ["\(name)/\(location)"])
            let expected = index == 0 && !ignoresCase ? nil : name
            try await expectEntry(expected, in: layout, root: root, metadataPath: location)
        }

        // Rejecting a noncanonical path must still allow a later, installable candidate to win.
        let alternate = try await archive("Case.zip", in: root, entries: [
            "First.app/contents/Info.plist", "Second.app/Contents/Info.plist"
        ])
        try await expectEntry(ignoresCase ? "First.app" : "Second.app", in: alternate, root: root)

        let mixed = try await archive("Mixed.zip", in: root, entries: [
            "Uninstall.app/Contents/Info.plist",
            "Download/Main.app/Contents/Info.plist",
            "Download/Main.app/Contents/Helpers/Helper.app/Contents/Info.plist",
            "Download/Extras/Extra.app/Contents/Info.plist",
            "__MACOSX/Resource.app/Contents/Info.plist",
            "Plain.app"
        ])
        try await expectEntry("Download/Main.app", in: mixed, root: root)
        let candidates = try await ZipArchiveInspector.appEntries(in: mixed)
        guard candidates == ["Download/Main.app", "Download/Extras/Extra.app"] else {
            throw Failure(description: "Unexpected ZIP installation candidates \(candidates)")
        }
        let uninstaller = try await archive("Only.zip", in: root, entries: ["Uninstall.app/Contents/Info.plist"])
        try await expectEntry("Uninstall.app", in: uninstaller, root: root)

        let documents = try await archive("Documents.zip", in: root, entries: ["Plain.app", "Readme.txt"])
        try await expectEntry(nil, in: documents, root: root)
        let metadata = try await archive("Metadata.zip", in: root, entries: [
            "__MACOSX/Resource.app/Contents/Info.plist",
            "Folder.app/Contents/Helpers/Helper.app/Contents/Info.plist",
            "Folder.app/Notes.txt",
            "Documents.app/Readme/Info.plist"
        ])
        try await expectEntry(nil, in: metadata, root: root)

        // Exclude resource-fork directories at every depth, including in the Unicode fallback.
        let resources = try await archive("Resources.zip", in: root, entries: [
            "__macosx/Resource.app/Contents/Info.plist", "Nested/__MaCoSx/Other.app/Contents/Info.plist"
        ])
        try await expectEntry(nil, in: resources, root: root)
        let bundled = try await archive("Bundled.zip", in: root, entries: [
            "__MaCoSx/Resource 👩‍💻.app/Contents/Info.plist", "Download/Apps/Main.app/Contents/Info.plist"
        ])
        try await expectEntry("Download/Apps/Main.app", in: bundled, root: root)

        let empty = root.appendingPathComponent("Empty.zip")
        // A ZIP with an empty central directory contains only a 22-byte end record.
        try (Data([0x50, 0x4b, 0x05, 0x06]) + Data(repeating: 0, count: 18)).write(to: empty)
        try await expectEntry(nil, in: empty, root: root)

        // FAT can preserve every stat field when a preallocated archive is filled in place.
        // Verify the fallback against the original snapshot, without relying on a timestamp.
        let paused = root.appendingPathComponent("Paused.zip")
        let complete = try Data(contentsOf: literal)
        try Data(repeating: 0, count: complete.count).write(to: paused)
        let original = InstallerFileSnapshot.read(at: paused)!
        let before = await ZipArchiveInspector.footer(at: paused, matching: original)
        let writer = try FileHandle(forWritingTo: paused)
        try writer.write(contentsOf: complete)
        try writer.close()
        let after = await ZipArchiveInspector.footer(at: paused, matching: original)
        guard let before, let after, before != after, after == complete.suffix(512) else {
            throw Failure(description: "Missed resumed ZIP content with unchanged size and identity")
        }
        let link = root.appendingPathComponent("Link.zip")
        try files.createSymbolicLink(at: link, withDestinationURL: paused)
        guard await ZipArchiveInspector.footer(at: link, matching: original) == nil else {
            throw Failure(description: "Followed a symlink while checking a stalled ZIP")
        }

        // A partial download with complete local entries still lacks a valid central directory.
        let truncated = root.appendingPathComponent("Partial.zip")
        try Data(contentsOf: literal).dropLast(12).write(to: truncated)
        do {
            _ = try await ZipArchiveInspector.findAppEntry(in: truncated)
            throw Failure(description: "Incomplete archive was accepted")
        } catch InstallServiceError.archiveReadFailed {
            // Expected a retryable read failure.
        }
    }

    private static func archive(_ name: String, in root: URL, entries: [String]) async throws -> URL {
        let source = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        for entry in entries {
            let file = source.appendingPathComponent(entry)
            try files.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("fixture".utf8).write(to: file)
        }
        let archive = root.appendingPathComponent(name)
        let result = try await Shell.run("/usr/bin/ditto", arguments: ["-c", "-k", source.path, archive.path])
        guard result.status == 0 else { throw Failure(description: result.error) }
        return archive
    }

    private static func expectEntry(
        _ expected: String?, in archive: URL, root: URL, metadataPath: String = "Contents/Info.plist"
    ) async throws {
        let actual = try await ZipArchiveInspector.findAppEntry(in: archive)
        guard actual == expected else {
            throw Failure(description: "\(archive.lastPathComponent): expected \(expected ?? "no app"), got \(actual ?? "no app")")
        }
        guard let actual else { return }

        // The listing must match the path ditto will create, including Unicode normalization.
        let output = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let result = try await Shell.run("/usr/bin/ditto", arguments: ["-x", "-k", archive.path, output.path])
        let metadata = output.appendingPathComponent(actual).appendingPathComponent(metadataPath)
        guard result.status == 0, files.fileExists(atPath: metadata.path) else {
            throw Failure(description: "Missing extracted app at \(actual)")
        }
    }
}
