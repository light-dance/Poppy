import Foundation
import ServiceManagement
import Synchronization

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
        await testApprovalAfterOptOut()
        try await testOverlappingRequests()
        print("Login item tests passed")
    }

    private static func testApprovalAfterOptOut() async {
        var preferred = false
        let service = FakeService(.notRegistered, afterRegister: .requiresApproval)
        let waiting = LoginItemSettings(controller: LoginItemController(service: service)) { preferred = $0 }
        await waiting.update(true, fromSettings: true) { enabled, error in
            precondition(!enabled && error?.localizedDescription.contains("System Settings") == true)
        }.value
        precondition(preferred, "An earlier opt-out must not undo approval on the next launch")

        // Simulate relaunch after the user granted access in System Settings.
        let approved = LoginItemSettings(controller: LoginItemController(service: FakeService(.enabled))) { _ in
            preconditionFailure("Startup and activation must not overwrite a preference")
        }
        await approved.update(preferred) { enabled, error in precondition(enabled && error == nil) }.value
        await approved.update { enabled, error in precondition(enabled && error == nil) }.value

        let missing = LoginItemSettings(controller: LoginItemController(service: FakeService(.notFound))) { _ in
            preconditionFailure("A registration failure must not change the preference")
        }
        await missing.update(true, fromSettings: true) { enabled, error in
            precondition(!enabled && error != nil)
        }.value
    }

    private static func testOverlappingRequests() async throws {
        let started = Mutex(false)
        let release = DispatchSemaphore(value: 0)
        let service = FakeService(.notRegistered) {
            started.withLock { $0 = true }
            precondition(release.wait(timeout: .now() + 5) == .success)
        }
        var saved = [Bool]()
        var observed = [Bool]()
        let settings = LoginItemSettings(controller: LoginItemController(service: service)) { saved.append($0) }
        let publish: (Bool, Error?) -> Void = { enabled, error in
            precondition(error == nil)
            observed.append(enabled)
        }
        settings.update(true, fromSettings: true, completion: publish)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !started.withLock({ $0 }) {
            precondition(ContinuousClock.now < deadline, "Registration never started")
            try await Task.sleep(for: .milliseconds(10))
        }
        settings.update(completion: publish)
        let last = settings.update(false, fromSettings: true, completion: publish)
        await Task.yield()
        precondition(saved.isEmpty && observed.isEmpty)
        release.signal()
        await last.value
        precondition(saved == [true, false] && observed == [true, true, false])
    }
}

private nonisolated final class FakeService: LoginItemService {
    var status: SMAppService.Status
    let afterRegister: SMAppService.Status

    private let beforeRegister: @Sendable () -> Void

    init(
        _ status: SMAppService.Status,
        afterRegister: SMAppService.Status = .enabled,
        beforeRegister: @escaping @Sendable () -> Void = {}
    ) {
        self.status = status
        self.afterRegister = afterRegister
        self.beforeRegister = beforeRegister
    }

    func register() throws {
        precondition(!Thread.isMainThread)
        if status == .notFound { throw CocoaError(.fileNoSuchFile) }
        precondition(status == .notRegistered, "Do not register an already registered service")
        beforeRegister()
        status = afterRegister
    }

    func unregister() throws {
        precondition(!Thread.isMainThread)
        precondition(status == .enabled || status == .requiresApproval)
        status = .notRegistered
    }
}
