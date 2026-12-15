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
