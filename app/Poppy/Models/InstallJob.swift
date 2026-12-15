import Foundation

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
    let sourceIdentity: InstallerFileSnapshot.Identity?
    let kind: InstallableKind
    var appName: String?
    var installedBundleIdentifier: String?
    var state: State
    var approvalBehavior: ApprovalBehavior
    var startedAt: Date?

    init(
        sourceURL: URL,
        sourceIdentity: InstallerFileSnapshot.Identity?,
        kind: InstallableKind? = nil,
        appName: String?,
        state: State,
        approvalBehavior: ApprovalBehavior = .manual,
        startedAt: Date? = nil
    ) {
        self.sourceURL = sourceURL
        self.sourceIdentity = sourceIdentity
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
}
