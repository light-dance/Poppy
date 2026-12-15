import Foundation

nonisolated enum InstallableKind: Equatable, Sendable {
    case diskImage
    case appBundle
    case zipArchive

    /// History can use the extension alone. A live installer must also have the right filesystem type.
    static func recognized(at url: URL) -> Self? {
        guard let kind = Self(url: url), let snapshot = InstallerFileSnapshot.read(at: url) else { return nil }
        return kind.accepts(snapshot) ? kind : nil
    }

    func accepts(_ snapshot: InstallerFileSnapshot) -> Bool {
        switch self {
        case .appBundle:
            snapshot.isDirectory
        case .diskImage, .zipArchive:
            snapshot.isRegularFile
        }
    }

    init?(url: URL) {
        self.init(pathExtension: url.pathExtension)
    }

    init?(pathExtension: String) {
        switch pathExtension.lowercased() {
        case "dmg":
            self = .diskImage
        case "app":
            self = .appBundle
        case "zip":
            self = .zipArchive
        default:
            return nil
        }
    }
}

nonisolated struct InstallableItem: Identifiable, Equatable, Sendable {
    enum Status: Equatable, Sendable {
        case ready
        case installing(String, startedAt: Date?)
        case installed(appURL: URL, installedAt: Date?)
    }

    // A menu opened for a previous file must not resolve to its same-name replacement.
    var id: String {
        let file = snapshot.identity
        return "\(file.device):\(file.inode):\(file.creationDate.timeIntervalSinceReferenceDate.bitPattern):\(url.path)"
    }
    let url: URL
    var snapshot: InstallerFileSnapshot
    let bundleFingerprint: AppBundleFingerprint?
    let kind: InstallableKind
    var status: Status {
        didSet {
            if case .installed = status { return }
            installedBundleIdentifier = nil
            installedIdentity = nil
        }
    }
    let metadataDate: Date?
    let sizeBytes: Int64?
    var installedBundleIdentifier: String? = nil
    var installedIdentity: InstallerFileSnapshot.Identity? = nil

    var displayName: String {
        url.deletingPathExtension().lastPathComponent
    }
}
