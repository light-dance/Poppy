import Combine
import Foundation

private nonisolated enum Scenario: CaseIterable, Sendable {
    case interrupted, lateMount, interruptedReuse, stalled, cleanupFailure, incompleteDetach
    case lateFailedAttach, failedRecoveryCheck
    case cancelledCheck
    case fresh, existing, reused, unmounted, noVolume, staleDevice, malformed, failedAttach, noApp, cancelled, changed, busy
    case multiVolume, nested, uninstallerOnly
    case rewriteWhileAttaching, rewriteBeforeCleanup
    case existingCancelled, existingReplaced, privateCopyReplaced
    case recoveredReuse, reusedTwice, replacedDuringReuse
    case privateBusy, privateCleanupFailure, privateIncompleteDetach, privateInterrupted

    var alreadyMounted: Bool {
        [.existing, .existingCancelled, .existingReplaced, .privateCopyReplaced,
         .privateBusy, .privateCleanupFailure, .privateIncompleteDetach, .privateInterrupted].contains(self)
    }
    var reusesMount: Bool { [.reused, .recoveredReuse, .reusedTwice, .replacedDuringReuse].contains(self) }
}

private nonisolated struct Failure: LocalizedError, CustomStringConvertible {
    let description: String
    var errorDescription: String? { description }
}

private nonisolated final class TestFiles: FileManager, @unchecked Sendable {
    override func trashItem(at url: URL, resultingItemURL: AutoreleasingUnsafeMutablePointer<NSURL?>?) throws {
        try moveItem(at: url, to: url.appendingPathExtension("test-trash"))
    }
}

// Simulate hdiutil with folders and plist output. No real mounts or device operations.
private actor ImageTool {
    let scenario: Scenario
    let image: URL
    let fixture: URL
    private let device = "/dev/disk999999"
    private var point: URL?
    private var secondVolume: URL?
    private(set) var privateImage: URL?
    private(set) var commands: [String] = []

    init(scenario: Scenario, image: URL, fixture: URL) {
        self.scenario = scenario
        self.image = image
        self.fixture = fixture
    }

    func run(_ arguments: [String], timeout: Duration) async throws -> ShellResult {
        let files = FileManager.default
        guard let command = arguments.first else { throw Failure(description: "Missing image command") }
        commands.append(command)
        switch command {
        case "info":
            let expected: Duration = commands.count == 1 ? .seconds(15) : .seconds(4)
            guard timeout == expected else { throw Failure(description: "Unexpected inventory timeout \(timeout)") }
            if scenario == .cancelledCheck {
                withUnsafeCurrentTask { $0?.cancel() }
                try Task.checkCancellation()
            }
            var images = [["image-path": "unrelated.dmg", "system-entities": entities(at: fixture)] as [String: Any]]
            if commands == ["info", "attach", "info"] {
                if scenario == .failedRecoveryCheck { throw Shell.Failure.timedOut("hdiutil") }
                if [.lateMount, .lateFailedAttach].contains(scenario) { return try plist(["images": images]) }
            }
            if scenario.alreadyMounted || scenario == .unmounted || commands.contains("attach") {
                let mount = scenario.alreadyMounted ? fixture : point
                let entries = scenario == .staleDevice ? [["dev-entry": "/dev/disk999998"]] : entities(at: mount)
                images.append(["image-path": image.path, "system-entities": entries])
            }
            if let privateImage {
                images.append(["image-path": privateImage.path, "system-entities": entities(at: point)])
            }
            return try plist(["images": images])
        case "attach":
            guard timeout == .seconds(5 * 60), let path = arguments.last,
                  arguments.contains("-readonly"),
                  let index = arguments.firstIndex(of: "-mountrandom"), index + 1 < arguments.count else {
                throw Failure(description: "Expected a read-only private mount of \(image.path), got \(arguments) with timeout \(timeout)")
            }
            let input = URL(fileURLWithPath: path)
            let privateCopy = scenario.alreadyMounted || scenario == .unmounted
                || (scenario.reusesMount && commands.filter { $0 == "attach" }.count == 2)
            if privateCopy {
                guard input.deletingLastPathComponent().lastPathComponent.hasPrefix("Poppy-Image-"),
                      InstallerFileSnapshot.read(at: input)?.identity != InstallerFileSnapshot.read(at: image)?.identity,
                      try Data(contentsOf: input) == Data(contentsOf: image) else {
                    throw Failure(description: "Reused a stale mount or the original backing file")
                }
                privateImage = input
            } else if input.resolvingSymlinksInPath() != image.resolvingSymlinksInPath() {
                throw Failure(description: "Mounted a different image")
            }
            let root = URL(fileURLWithPath: arguments[index + 1], isDirectory: true)
            let mount = root.appendingPathComponent("dmg.random", isDirectory: true)
            if [.cleanupFailure, .privateCleanupFailure].contains(scenario) {
                point = mount
                try files.createDirectory(at: mount, withIntermediateDirectories: false)
            } else if scenario == .interruptedReuse || scenario == .reusedTwice || (scenario.reusesMount && !privateCopy) {
                point = fixture
                // A reused mount can still leave an empty mount folder behind.
                if scenario == .reused { try files.createDirectory(at: mount, withIntermediateDirectories: false) }
            } else if scenario != .noVolume, scenario != .staleDevice {
                point = mount
                if scenario == .noApp {
                    try files.createDirectory(at: mount, withIntermediateDirectories: false)
                } else if [.multiVolume, .nested, .uninstallerOnly].contains(scenario) {
                    let sample = fixture.appendingPathComponent("Sample.app")
                    let extras = mount.appendingPathComponent("Extras", isDirectory: true)
                    try files.createDirectory(at: extras, withIntermediateDirectories: true)
                    try files.copyItem(at: sample, to: mount.appendingPathComponent("Uninstall.app"))
                    try files.createSymbolicLink(at: mount.appendingPathComponent("Applications"), withDestinationURL: fixture)
                    try files.createSymbolicLink(at: mount.appendingPathComponent("Alias.app"), withDestinationURL: sample)
                    if scenario != .uninstallerOnly {
                        try files.copyItem(at: sample, to: extras.appendingPathComponent("Nested.app"))
                    }
                    if scenario == .multiVolume {
                        let other = root.appendingPathComponent("dmg.other", isDirectory: true)
                        try files.copyItem(at: fixture, to: other)
                        secondVolume = other
                    }
                } else {
                    try files.copyItem(at: fixture, to: mount)
                    if privateCopy {
                        // The image now at the reported path contains a different app.
                        try files.moveItem(at: mount.appendingPathComponent("Sample.app"),
                                           to: mount.appendingPathComponent("Current.app"))
                    }
                }
            }
            // macOS can update the image's change date without changing its content.
            try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: input.path)
            if [.existingReplaced, .replacedDuringReuse].contains(scenario) {
                try Data("another".utf8).write(to: image, options: .atomic)
            }
            if scenario == .privateCopyReplaced { try Data("another".utf8).write(to: input, options: .atomic) }
            if [.interrupted, .lateMount, .interruptedReuse, .incompleteDetach,
                .privateInterrupted, .privateIncompleteDetach].contains(scenario) {
                throw Shell.Failure.timedOut("hdiutil")
            }
            if scenario == .stalled { try await Task.sleep(for: .seconds(5)) }
            if scenario == .changed { try Data("a new download".utf8).write(to: image) }
            if scenario == .rewriteWhileAttaching { try rewriteImage() }
            if scenario == .malformed || (scenario == .recoveredReuse && !privateCopy) {
                return ShellResult(status: 0, output: "invalid plist", error: "")
            }
            if [.failedAttach, .lateFailedAttach, .failedRecoveryCheck].contains(scenario) {
                return ShellResult(status: 1, output: "", error: "attach failed")
            }
            return try plist(["system-entities": entities(at: point)])
        case "detach":
            guard timeout == .seconds(7), arguments == ["detach", point?.path ?? device],
                  point != fixture, !Task.isCancelled else {
                throw Failure(description: "Unexpected, forced or cancelled detach")
            }
            if [.cleanupFailure, .privateCleanupFailure].contains(scenario) { throw Shell.Failure.timedOut("hdiutil") }
            if [.incompleteDetach, .privateIncompleteDetach].contains(scenario) {
                return ShellResult(status: 0, output: "", error: "")
            }
            if [.busy, .privateBusy].contains(scenario) { return ShellResult(status: 1, output: "", error: "busy") }
            if scenario == .rewriteBeforeCleanup { try rewriteImage() }
            if let point { try files.removeItem(at: point) }
            if let secondVolume { try files.removeItem(at: secondVolume) }
            return ShellResult(status: 0, output: "", error: "")
        default:
            throw Failure(description: "Unexpected image command \(command)")
        }
    }

    private func rewriteImage() throws {
        try Data("updated".utf8).write(to: image)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)], ofItemAtPath: image.path)
    }

    private func entities(at mount: URL?) -> [[String: String]] {
        var entries = [["dev-entry": device]]
        if let mount { entries.append(["dev-entry": "\(device)s1", "mount-point": mount.path]) }
        if let secondVolume { entries.append(["dev-entry": "\(device)s2", "mount-point": secondVolume.path]) }
        return entries
    }

    private func plist(_ value: [String: Any]) throws -> ShellResult {
        let data = try PropertyListSerialization.data(fromPropertyList: value, format: .xml, options: 0)
        return ShellResult(status: 0, output: String(decoding: data, as: UTF8.self), error: "")
    }
}

@main
struct DiskImageTests {
    static func main() async {
        do {
            for scenario in Scenario.allCases { try await test(scenario) }
        } catch {
            print(error)
            exit(1)
        }
    }

    private static func checkRetainedRow(_ service: InstallService, in root: URL) async throws {
        let domain = "PoppyTests.\(UUID())"
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        defaults.set(false, forKey: DeleteAfterInstall.storageKey)
        defaults.set(root.appendingPathComponent("Keep").path, forKey: "installFolderPath")
        let store = InstallStore(defaults: defaults, modelContext: nil, installer: service)
        store.setWatchedFolder(root)
        await store.folderScan?.value
        guard let item = store.readyItems.first else { throw Failure(description: "Missing disk image") }
        var installed: InstallableItem?
        let observation = store.$records.dropFirst().sink { _ in installed = store.installedItems.first }
        defer { observation.cancel() }
        store.installNow(item)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while store.records.isEmpty, .now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        await store.folderScan?.value
        guard let installed, installed.snapshot == InstallerFileSnapshot.read(at: item.url),
              installed.snapshot.changeDate != item.snapshot.changeDate else {
            throw Failure(description: "Missing post-attach metadata. \(store.records.first?.detail ?? "No result")")
        }
    }

    private static func test(_ scenario: Scenario) async throws {
        let files = TestFiles()
        let root = files.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("PoppyImageTests-\(UUID().uuidString)", isDirectory: true)
        let volume = root.appendingPathComponent("Volume", isDirectory: true)
        let app = volume.appendingPathComponent("Sample.app/Contents", isDirectory: true)
        let bin = app.appendingPathComponent("MacOS", isDirectory: true)
        try files.createDirectory(at: bin, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let executable = bin.appendingPathComponent("Sample")
        try Data("inert test fixture".utf8).write(to: executable)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        let info = ["CFBundleExecutable": "Sample", "CFBundlePackageType": "APPL"]
        let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try data.write(to: app.appendingPathComponent("Info.plist"))
        let image = root.appendingPathComponent("Installer.dmg")
        try Data("fixture".utf8).write(to: image)
        try files.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)], ofItemAtPath: image.path)
        let tool = ImageTool(scenario: scenario, image: image, fixture: volume)
        let service = InstallService(
            fileManager: files,
            diskImages: DiskImageService(temporaryDirectory: root) { try await tool.run($0, timeout: $1) },
            runningAppURLs: { [] }
        )
        if scenario == .fresh {
            let retained = ImageTool(scenario: .fresh, image: image, fixture: volume)
            try await checkRetainedRow(InstallService(
                fileManager: files,
                diskImages: DiskImageService(temporaryDirectory: root) { try await retained.run($0, timeout: $1) },
                runningAppURLs: { [] }
            ), in: root)
        }

        let task = Task {
            try await service.install(
                sourceURL: image, kind: .diskImage,
                installDirectory: root.appendingPathComponent("Install", isDirectory: true),
                deleteAfterInstall: true
            ) { step in
                if [.cancelled, .existingCancelled].contains(scenario), step == "Finding app bundle" {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            }
        }
        let shouldTrash = [Scenario.fresh, .malformed, .multiVolume, .nested, .uninstallerOnly].contains(scenario)
        var cleanupWarning = ""
        do {
            if scenario == .stalled {
                let deadline = ContinuousClock.now.advanced(by: .seconds(3))
                while !(await tool.commands.contains("attach")) {
                    guard .now < deadline else { throw Failure(description: "Attach command never started") }
                    try await Task.sleep(for: .milliseconds(10))
                }
                task.cancel()
                _ = await task.result
                guard .now < deadline else { throw Failure(description: "Stalled mount ignored cancellation") }
            }
            let result = try await task.value
            let expectedName: String
            switch scenario {
            case .nested: expectedName = "Nested.app"
            case .uninstallerOnly: expectedName = "Uninstall.app"
            case .existing, .unmounted, .reused, .recoveredReuse, .privateBusy: expectedName = "Current.app"
            default: expectedName = "Sample.app"
            }
            let rewritten = scenario == .rewriteBeforeCleanup
            let busy = scenario == .busy || scenario == .privateBusy
            cleanupWarning = result.warnings.joined(separator: " ")
            let expectedCleanup: InstallResult.SourceCleanup = rewritten ? .failed : (shouldTrash ? .trashed : .kept)
            guard shouldTrash || busy || rewritten || [.existing, .unmounted, .reused, .recoveredReuse].contains(scenario),
                  result.sourceKey != nil,
                  result.sourceCleanup == expectedCleanup,
                  result.warnings.isEmpty == (!busy && !rewritten),
                  result.appURL.lastPathComponent == expectedName,
                  files.fileExists(atPath: result.appURL.path) else {
                throw Failure(description: "Unexpected install result for \(scenario)")
            }
            if !shouldTrash {
                let current = InstallerFileSnapshot.read(at: image)?.historyKey(for: .diskImage)
                guard (current == result.sourceKey) == !rewritten else {
                    throw Failure(description: "History matched the wrong version of the disk image")
                }
            }
        } catch InstallServiceError.unverifiedMount where scenario == .reusedTwice {
        } catch InstallServiceError.noMountPoint where [.noVolume, .staleDevice].contains(scenario) {
        } catch InstallServiceError.attachFailed(let message)
            where [.failedAttach, .lateFailedAttach, .failedRecoveryCheck].contains(scenario) {
            guard message == "attach failed" else { throw Failure(description: "Lost original attach error") }
        } catch InstallServiceError.noAppFound where scenario == .noApp {
        } catch InstallServiceError.cancelled where [.cancelledCheck, .cancelled, .existingCancelled, .stalled].contains(scenario) {
        } catch Shell.Failure.timedOut where [.interrupted, .lateMount, .interruptedReuse, .privateInterrupted].contains(scenario) {
        } catch let error as InstallCleanupFailure
            where [.cleanupFailure, .incompleteDetach, .privateCleanupFailure, .privateIncompleteDetach].contains(scenario) {
            cleanupWarning = error.warning
            let expected = [Scenario.cleanupFailure, .privateCleanupFailure].contains(scenario)
                ? InstallServiceError.noAppFound.localizedDescription
                : Shell.Failure.timedOut("hdiutil").localizedDescription
            guard error.localizedDescription.contains("Poppy-Mount-"), error.localizedDescription.contains(expected) else {
                throw Failure(description: "Discarded the cause or failed mount cleanup details")
            }
        } catch InstallServiceError.missingFile
            where [.changed, .rewriteWhileAttaching, .existingReplaced, .privateCopyReplaced, .replacedDuringReuse].contains(scenario) {
        }

        let commands = await tool.commands
        if [.lateMount, .lateFailedAttach, .failedRecoveryCheck].contains(scenario),
           commands != ["info", "attach", "info", "info", "detach"] {
            throw Failure(description: "Did not release a late mount for \(scenario), commands \(commands)")
        }
        let detachCount = commands.filter { $0 == "detach" }.count
        let expected: Int
        switch scenario {
        case .cancelledCheck:
            guard commands == ["info"], files.fileExists(atPath: image.path) else {
                throw Failure(description: "Continued after cancelled mount check")
            }
            return
        case .reusedTwice, .replacedDuringReuse, .staleDevice, .interruptedReuse: expected = 0
        case .busy, .cleanupFailure, .privateBusy, .privateCleanupFailure: expected = 2
        default: expected = 1
        }
        let expectedAttaches = [Scenario.reused, .recoveredReuse, .reusedTwice].contains(scenario) ? 2 : 1
        guard detachCount == expected,
              commands.filter({ $0 == "attach" }).count == expectedAttaches,
              files.fileExists(atPath: image.path) == !shouldTrash,
              files.fileExists(atPath: executable.path) else {
            throw Failure(description: "Wrong cleanup for \(scenario), commands \(commands)")
        }
        if [.reusedTwice, .replacedDuringReuse, .existingReplaced, .privateCopyReplaced, .existingCancelled].contains(scenario) {
            let installed = try files.contentsOfDirectory(atPath: root.appendingPathComponent("Install").path)
            guard installed.isEmpty else { throw Failure(description: "Installed an unverified app for \(scenario)") }
        }
        let leftovers = try files.contentsOfDirectory(atPath: root.path).filter {
            $0.hasPrefix("Poppy-Mount-") || $0.hasPrefix("Poppy-Image-")
        }
        let keepBackingFile = [Scenario.privateBusy, .privateCleanupFailure, .privateIncompleteDetach].contains(scenario)
        let keepMount = keepBackingFile || [.busy, .cleanupFailure, .incompleteDetach].contains(scenario)
        guard leftovers.filter({ $0.hasPrefix("Poppy-Mount-") }).count == (keepMount ? 1 : 0),
              leftovers.filter({ $0.hasPrefix("Poppy-Image-") }).count == (keepBackingFile ? 1 : 0) else {
            throw Failure(description: "Unexpected mount root state for \(scenario)")
        }
        if keepBackingFile {
            guard let copy = await tool.privateImage, cleanupWarning.contains(copy.path),
                  cleanupWarning.contains("Poppy-Mount-"), try Data(contentsOf: copy) == Data(contentsOf: image) else {
                throw Failure(description: "Lost the private backing file or recovery path for \(scenario)")
            }
        }
    }
}
