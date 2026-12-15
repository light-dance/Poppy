import Foundation
import ServiceManagement

nonisolated protocol LoginItemService {
    var status: SMAppService.Status { get }
    func register() throws
    func unregister() throws
}

// Resolve ServiceManagement on the login actor, including on SDKs that infer
// main-actor isolation for a default argument using the imported service.
private nonisolated struct MainAppLoginItem: LoginItemService {
    var status: SMAppService.Status { SMAppService.mainApp.status }

    func register() throws {
        try SMAppService.mainApp.register()
    }

    func unregister() throws {
        try SMAppService.mainApp.unregister()
    }
}

// ServiceManagement calls are synchronous. Keep them serialized and off the main actor.
actor LoginItemController {
    static let launchAtLoginKey = "launchAtLogin"
    private let service: any LoginItemService

    init() {
        service = MainAppLoginItem()
    }

    init(service: sending any LoginItemService) {
        self.service = service
    }

    var isRegistered: Bool {
        service.status == .enabled
    }

    func configureLaunchAtLogin(_ isEnabled: Bool) throws {
        let status = service.status
        if isEnabled {
            guard status != .enabled else { return }
            // A service requiring approval is already registered. Only System Settings
            // can grant it permission to start.
            if status != .requiresApproval {
                try service.register()
            }
            if service.status == .requiresApproval {
                throw LoginItemError.requiresApproval
            }
        } else if status == .enabled || status == .requiresApproval {
            try service.unregister()
        }
    }
}

private nonisolated enum LoginItemError: LocalizedError {
    case requiresApproval

    var errorDescription: String? {
        "Allow Poppy to open at login in System Settings under General → Login Items & Extensions."
    }
}

@MainActor
final class LoginItemSettings {
    private let controller: LoginItemController
    private let savePreference: (Bool) -> Void
    private var pending: Task<Void, Never>?

    init(
        controller: LoginItemController = LoginItemController(),
        savePreference: @escaping (Bool) -> Void = {
            UserDefaults.standard.set($0, forKey: LoginItemController.launchAtLoginKey)
        }
    ) {
        self.controller = controller
        self.savePreference = savePreference
    }

    // Serialize activation refreshes with settings requests, including publishing
    // the effective macOS status after each registration attempt.
    @discardableResult
    func update(
        _ requested: Bool? = nil,
        fromSettings: Bool = false,
        completion: @escaping (Bool, Error?) -> Void
    ) -> Task<Void, Never> {
        let task = Task { [previous = pending, controller, savePreference] in
            await previous?.value
            var failure: Error?
            if let requested {
                do {
                    try await controller.configureLaunchAtLogin(requested)
                } catch {
                    failure = error
                }
                // Waiting for approval is a successful opt-in. Retaining a previous
                // opt-out would unregister the service on the next launch.
                if fromSettings && (failure == nil || failure as? LoginItemError == .requiresApproval) {
                    savePreference(requested)
                }
            }
            completion(await controller.isRegistered, failure)
        }
        pending = task
        return task
    }
}
