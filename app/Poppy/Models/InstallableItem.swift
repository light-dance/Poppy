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

struct InstallableItem: Identifiable, Equatable {
    enum Status: Equatable {
        case ready
        case installing(String, startedAt: Date?)
        case installed(appURL: URL, installedAt: Date?)
    }

    var id: String { url.path }
    let url: URL
    let kind: InstallableKind
    let status: Status
    let metadataDate: Date?
    let sizeBytes: Int64?

    var displayName: String {
        url.deletingPathExtension().lastPathComponent
    }
}
