import AppKit

@main
struct AppLifecycleControllerTests {
    static func main() {
        // No NSApplication or native windows are created by these tests.
        let defaults = UserDefaults(suiteName: "PoppyTests.\(UUID())")!
        let application = TestApplication()
        let lifecycle = AppLifecycleController(userDefaults: defaults, application: application)
        lifecycle.applicationDidFinishLaunching()
        precondition(application.events.isEmpty, "A normal launch should use AppKit's activation decision")

        application.isHidden = true
        lifecycle.applicationDidFinishLaunching()
        precondition(application.events == ["accessory"])
        application.events = []
        precondition(lifecycle.applicationShouldHandleReopen(hasVisibleWindows: false))
        precondition(application.events == ["regular", "unhide", "activate"])

        // A restored secondary window can receive the first reopen before the main
        // scene has provided its opener. Replay that request once SwiftUI is ready.
        application.isHidden = true
        lifecycle.setHideInDock(true)
        application.events = []
        precondition(!lifecycle.applicationShouldHandleReopen(hasVisibleWindows: true))
        precondition(application.events == ["regular", "unhide", "activate"])
        var mainRequests = 0
        lifecycle.setMainWindowOpener { mainRequests += 1 }
        lifecycle.setMainWindowOpener { mainRequests += 1 }
        precondition(mainRequests == 1)

        application.events = []
        application.isHidden = true
        lifecycle.showSettings { application.events.append("settings") }
        precondition(application.events == ["unhide", "activate", "settings"])
        precondition(mainRequests == 1, "Opening Settings must not open the main window")

        lifecycle.setHideInDock(true)
        application.isHidden = true
        application.events = []
        precondition(!lifecycle.applicationShouldHandleReopen(hasVisibleWindows: false))
        precondition(application.events == ["regular", "unhide", "activate"])
        precondition(mainRequests == 2)
        let waiting = AppLifecycleController(userDefaults: defaults, application: application)
        precondition(!waiting.applicationShouldHandleReopen(hasVisibleWindows: true))
        waiting.showSettings {}
        waiting.setMainWindowOpener { preconditionFailure("A later Settings request supersedes pending main focus") }
        print("App lifecycle tests passed")
    }
}

private final class TestApplication: WindowApplication {
    var isHidden = false
    var events: [String] = []
    private var policy: NSApplication.ActivationPolicy = .regular

    func activationPolicy() -> NSApplication.ActivationPolicy { policy }

    func setActivationPolicy(_ policy: NSApplication.ActivationPolicy) -> Bool {
        self.policy = policy
        events.append(policy == .regular ? "regular" : "accessory")
        return true
    }

    func unhideWithoutActivation() {
        isHidden = false
        events.append("unhide")
    }

    func activate(ignoringOtherApps: Bool) {
        events.append("activate")
    }
}
