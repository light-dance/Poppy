import Foundation

enum DeleteAfterInstall {
    static let storageKey = "deleteAfterInstall"

    static func isEnabled(in defaults: UserDefaults) -> Bool {
        guard defaults.object(forKey: storageKey) != nil else {
            return true
        }

        return defaults.bool(forKey: storageKey)
    }
}
