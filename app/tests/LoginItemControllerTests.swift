import Foundation
import ServiceManagement

@main
struct LoginItemControllerTests {
    static func main() async throws {
        // Only the in-memory service receives registration requests.
        let controller = LoginItemController(service: FakeService(.notRegistered))
        try await controller.configureLaunchAtLogin(true)
        try await controller.configureLaunchAtLogin(true)
        let registered = await controller.isRegistered
        precondition(registered)
        try await controller.configureLaunchAtLogin(false)
        try await controller.configureLaunchAtLogin(false)
        let unregistered = await controller.isRegistered
        precondition(!unregistered)

        for initial in [SMAppService.Status.requiresApproval, .notRegistered] {
            let waiting = LoginItemController(service: FakeService(initial, afterRegister: .requiresApproval))
            do {
                try await waiting.configureLaunchAtLogin(true)
                preconditionFailure("Approval must not appear enabled")
            } catch {
                precondition(error.localizedDescription.contains("System Settings"))
            }
            let enabled = await waiting.isRegistered
            precondition(!enabled)
            try await waiting.configureLaunchAtLogin(false)
        }

        let missing = LoginItemController(service: FakeService(.notFound))
        try await missing.configureLaunchAtLogin(false)
        do {
            try await missing.configureLaunchAtLogin(true)
            preconditionFailure("Registration failures should propagate")
        } catch CocoaError.fileNoSuchFile {}
        let enabled = await missing.isRegistered
        precondition(!enabled)
        print("Login item tests passed")
    }
}

private nonisolated final class FakeService: LoginItemService {
    var status: SMAppService.Status
    let afterRegister: SMAppService.Status

    init(_ status: SMAppService.Status, afterRegister: SMAppService.Status = .enabled) {
        self.status = status
        self.afterRegister = afterRegister
    }

    func register() throws {
        precondition(!Thread.isMainThread)
        if status == .notFound { throw CocoaError(.fileNoSuchFile) }
        precondition(status == .notRegistered, "Do not register an already registered service")
        status = afterRegister
    }

    func unregister() throws {
        precondition(!Thread.isMainThread)
        precondition(status == .enabled || status == .requiresApproval)
        status = .notRegistered
    }
}
