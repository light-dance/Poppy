import Foundation

/// Exactly the file the user selected or the watcher finished inspecting.
nonisolated struct InstallerVersion: Equatable, Sendable {
    let file: InstallerFileSnapshot
    let contents: AppBundleFingerprint?
}

struct InstallJob: Identifiable, Equatable {
    enum State: Equatable {
        case awaitingApproval
        case installing(String)
        case installed(appURL: URL, cleanup: InstallResult.SourceCleanup = .trashed)
        case failed(String)
    }

    enum ApprovalBehavior: Equatable {
        case manual
        case autoInstall(afterSeconds: Int)
        /// The user already chose to install; start as soon as the running install finishes.
        case startImmediately
    }

    let id = UUID()
    let sourceURL: URL
    let sourceVersion: InstallerVersion?
    let monitorsSourceChanges: Bool
    var sourceIdentity: InstallerFileSnapshot.Identity? { sourceVersion?.file.identity }
    let kind: InstallableKind
    var appName: String?
    var installedBundleIdentifier: String?
    var state: State
    var approvalBehavior: ApprovalBehavior
    var startedAt: Date?

    init(
        sourceURL: URL,
        sourceVersion: InstallerVersion?,
        kind: InstallableKind? = nil,
        appName: String?,
        state: State,
        approvalBehavior: ApprovalBehavior = .manual,
        monitorsSourceChanges: Bool = false,
        startedAt: Date? = nil
    ) {
        self.sourceURL = sourceURL
        self.sourceVersion = sourceVersion
        self.monitorsSourceChanges = monitorsSourceChanges
        self.kind = kind ?? InstallableKind(url: sourceURL) ?? .diskImage
        self.appName = appName
        self.state = state
        self.approvalBehavior = approvalBehavior
        self.startedAt = startedAt
    }

    var displayName: String {
        appName ?? sourceURL.deletingPathExtension().lastPathComponent
    }

    var hasCurrentSource: Bool {
        guard let sourceIdentity else { return false }
        return InstallerFileSnapshot.read(at: sourceURL)?.identity == sourceIdentity
    }

    // Only a metadata read on the main actor. Nested entries are compared
    // on the installer worker before it can create or replace anything.
    var hasCurrentVersion: Bool {
        guard let sourceVersion else { return false }
        return InstallerFileSnapshot.read(at: sourceURL) == sourceVersion.file
    }
}
