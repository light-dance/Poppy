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
        for hideDock in [false, true] {
            for hideMenu in [false, true] {
                checkVisibility(defaults: defaults, hideDock: hideDock, hideMenu: hideMenu)
            }
        }
        print("App lifecycle tests passed")
    }

    private static func checkVisibility(defaults: UserDefaults, hideDock: Bool, hideMenu: Bool) {
        // Inject the same two preferences SwiftUI saves, without touching persistent domains.
        let domain = UserDefaults.argumentDomain
        let original = defaults.volatileDomain(forName: domain)
        defer { defaults.setVolatileDomain(original, forName: domain) }
        defaults.setVolatileDomain([
            AppLifecycleController.hideInDockKey: hideDock,
            AppLifecycleController.hideInMenuBarKey: hideMenu
        ], forName: domain)

        let app = TestApplication()
        let lifecycle = AppLifecycleController(userDefaults: defaults, application: app)
        lifecycle.applicationDidFinishLaunching()
        precondition(app.events.isEmpty && app.activationPolicy() == .regular)
        precondition(lifecycle.hideInDock == hideDock && lifecycle.hideInMenuBar == hideMenu)
        let idle: NSApplication.ActivationPolicy = hideDock ? .accessory : .regular
        func expect(_ policy: NSApplication.ActivationPolicy, main: TestWindow? = nil, secondary: [TestWindow] = []) {
            precondition(lifecycle.activationPolicy(main: main, secondary: secondary) == policy,
                         "Unexpected Dock policy for main \(String(describing: main)), secondary \(secondary)")
        }

        // Closing the main window orders it out. SwiftUI may retain closed secondary
        // windows and later show them again. A minimized window still needs the Dock.
        expect(.regular, main: .visible)
        expect(.regular, main: .minimized)
        expect(idle, main: .closed)
        expect(.regular, main: .closed, secondary: [.visible])
        expect(.regular, secondary: [.closed, .minimized])
        expect(.regular, main: .visible, secondary: [.closed])
        expect(idle, main: .closed, secondary: [.closed, .closed])
        expect(idle)

        // With every window closed, the menu preference cannot affect the Dock.
        lifecycle.setHideInDock(hideDock)
        precondition(app.activationPolicy() == idle)
        app.events = []
        lifecycle.setHideInMenuBar(!hideMenu)
        precondition(lifecycle.hideInMenuBar != hideMenu)
        lifecycle.setHideInMenuBar(hideMenu)
        precondition(app.events.isEmpty && lifecycle.hideInMenuBar == hideMenu)
        for hidden in [!hideDock, !hideDock, hideDock, hideDock] {
            lifecycle.setHideInDock(hidden)
            expect(.regular, main: .minimized)
            expect(.regular, secondary: [.visible])
            precondition(app.activationPolicy() == (hidden ? .accessory : .regular))
            precondition(lifecycle.hideInMenuBar == hideMenu)
        }
        precondition(app.events == (hideDock ? ["regular", "accessory"] : ["accessory", "regular"]))

        // A Finder or Spotlight reopen must show the main scene even when both
        // icons are hidden or Settings is the only visible window.
        for settingsFirst in [false, true] {
            let relaunched = TestApplication()
            relaunched.isHidden = true
            let restored = AppLifecycleController(userDefaults: defaults, application: relaunched)
            restored.applicationDidFinishLaunching()
            precondition(restored.hideInDock == hideDock && restored.hideInMenuBar == hideMenu)
            precondition(relaunched.isHidden && relaunched.activationPolicy() == idle)
            precondition(relaunched.events == (hideDock ? ["accessory"] : []))
            relaunched.events = []
            var requests = [String]()
            restored.setMainWindowOpener { requests.append("main") }
            let opening = hideDock ? ["regular", "unhide", "activate"] : ["unhide", "activate"]
            if settingsFirst {
                restored.showSettings { requests.append("settings") }
                precondition(requests == ["settings"] && relaunched.events == opening)
            }
            precondition(!restored.applicationShouldHandleReopen(hasVisibleWindows: settingsFirst))
            precondition(!relaunched.isHidden && relaunched.activationPolicy() == .regular)
            precondition(requests == (settingsFirst ? ["settings", "main"] : ["main"]))
            precondition(relaunched.events == (settingsFirst ? opening + ["activate"] : opening))
        }
    }
}

private enum TestWindow: WindowVisibility {
    case closed, visible, minimized

    var isVisible: Bool { self == .visible }
    var isMiniaturized: Bool { self == .minimized }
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
