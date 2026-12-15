import Foundation

struct AppItem: Identifiable, Equatable {
    enum State: Equatable {
        case hidden
        case ready
        case installing(String)
        case installedCleanedUp(appURL: URL?)
        case installedNeedsCleanup(appURL: URL)
    }

    let id: String
    let name: String
    let fileName: String
    let fileURL: URL?
    let appURL: URL?
    let installedBundleIdentifier: String?
    let kind: InstallableKind
    let state: State
    let createdDate: Date?
    let installStartedDate: Date?
    let sizeBytes: Int64?
    let isDebugSample: Bool
    private var installer: InstallableItem?

    init(
        id: String,
        name: String,
        fileName: String,
        fileURL: URL?,
        appURL: URL?,
        installedBundleIdentifier: String? = nil,
        kind: InstallableKind,
        state: State,
        createdDate: Date?,
        installStartedDate: Date? = nil,
        sizeBytes: Int64?,
        isDebugSample: Bool = false
    ) {
        self.id = id
        self.name = name
        self.fileName = fileName
        self.fileURL = fileURL
        self.appURL = appURL
        self.installedBundleIdentifier = installedBundleIdentifier
        self.kind = kind
        self.state = state
        self.createdDate = createdDate
        self.installStartedDate = installStartedDate
        self.sizeBytes = sizeBytes
        self.isDebugSample = isDebugSample
    }

    init(installableItem item: InstallableItem, isHidden: Bool = false) {
        let state: State
        let appURL: URL?
        let createdDate: Date?
        let installStartedDate: Date?

        if isHidden {
            state = .hidden
            appURL = nil
            createdDate = item.metadataDate
            installStartedDate = nil
        } else {
            switch item.status {
            case .ready:
                state = .ready
                appURL = nil
                createdDate = item.metadataDate
                installStartedDate = nil
            case .installing(let step, let startedAt):
                state = .installing(step)
                appURL = nil
                createdDate = item.metadataDate
                installStartedDate = startedAt
            case .installed(let installedAppURL, let installedAt):
                state = .installedNeedsCleanup(appURL: installedAppURL)
                appURL = installedAppURL
                createdDate = installedAt ?? item.metadataDate
                installStartedDate = nil
            }
        }

        // Available and Hidden share a lazy stack. Reusing the row across
        // their two ForEach blocks also reuses the previous menu and buttons.
        self.init(
            id: isHidden ? "hidden-\(item.id)" : item.id,
            name: item.displayName,
            fileName: item.url.lastPathComponent,
            fileURL: item.url,
            appURL: appURL,
            installedBundleIdentifier: item.installedBundleIdentifier,
            kind: item.kind,
            state: state,
            createdDate: createdDate,
            installStartedDate: installStartedDate,
            sizeBytes: item.sizeBytes,
            isDebugSample: false
        )
        self.installer = item
    }

    // A menu can outlive a list refresh. A stable row ID alone cannot distinguish
    // an in-place rewrite or a cleanup item that has since become Ready.
    func matchingInstaller(visible: [InstallableItem], hidden: [InstallableItem]) -> InstallableItem? {
        guard let installer else { return nil }
        let items = state == .hidden ? hidden : visible
        return items.contains(installer) ? installer : nil
    }

    init(installRecord record: InstallRecord) {
        let kind = InstallableKind(pathExtension: (record.sourceName as NSString).pathExtension)

        self.init(
            id: "install-record-\(record.id.uuidString)",
            name: record.appName,
            fileName: record.sourceName,
            fileURL: nil,
            appURL: record.appURL,
            installedBundleIdentifier: record.bundleIdentifier,
            kind: kind ?? .diskImage,
            state: .installedCleanedUp(appURL: record.appURL),
            createdDate: record.date,
            sizeBytes: nil,
            isDebugSample: false
        )
    }

    static func debugSamples(watchedFolderURL: URL, installFolderURL: URL) -> [AppItem] {
        let now = Date()
        let readyURL = watchedFolderURL.appendingPathComponent("ReadySample-1.0.dmg")
        let hiddenURL = watchedFolderURL.appendingPathComponent("HiddenSample-1.0.zip")
        let installingURL = watchedFolderURL.appendingPathComponent("InstallingSample-2.0.dmg")
        let cleanupURL = watchedFolderURL.appendingPathComponent("NeedsCleanupSample-3.0.dmg")
        let cleanedAppURL = installFolderURL.appendingPathComponent("CleanedUpSample.app", isDirectory: true)
        let cleanupAppURL = installFolderURL.appendingPathComponent("NeedsCleanupSample.app", isDirectory: true)

        return [
            AppItem(
                id: "debug-hidden",
                name: "Hidden Sample",
                fileName: hiddenURL.lastPathComponent,
                fileURL: hiddenURL,
                appURL: nil,
                kind: .zipArchive,
                state: .hidden,
                createdDate: now.addingTimeInterval(-86_400 * 4),
                sizeBytes: 42_500_000,
                isDebugSample: true
            ),
            AppItem(
                id: "debug-ready",
                name: "Ready Sample",
                fileName: readyURL.lastPathComponent,
                fileURL: readyURL,
                appURL: nil,
                kind: .diskImage,
                state: .ready,
                createdDate: now.addingTimeInterval(-86_400 * 3),
                sizeBytes: 128_000_000,
                isDebugSample: true
            ),
            AppItem(
                id: "debug-installing",
                name: "Installing Sample",
                fileName: installingURL.lastPathComponent,
                fileURL: installingURL,
                appURL: nil,
                kind: .diskImage,
                state: .installing("Copying app bundle"),
                createdDate: now.addingTimeInterval(-86_400 * 2),
                installStartedDate: now.addingTimeInterval(-600),
                sizeBytes: 215_000_000,
                isDebugSample: true
            ),
            AppItem(
                id: "debug-installed-cleaned",
                name: "Cleaned Up Sample",
                fileName: "CleanedUpSample-1.0.dmg",
                fileURL: nil,
                appURL: cleanedAppURL,
                kind: .diskImage,
                state: .installedCleanedUp(appURL: cleanedAppURL),
                createdDate: now.addingTimeInterval(-86_400),
                sizeBytes: nil,
                isDebugSample: true
            ),
            AppItem(
                id: "debug-installed-needs-cleanup",
                name: "Needs Cleanup Sample",
                fileName: cleanupURL.lastPathComponent,
                fileURL: cleanupURL,
                appURL: cleanupAppURL,
                kind: .diskImage,
                state: .installedNeedsCleanup(appURL: cleanupAppURL),
                createdDate: now.addingTimeInterval(-3_600),
                sizeBytes: 188_000_000,
                isDebugSample: true
            )
        ]
    }
}
