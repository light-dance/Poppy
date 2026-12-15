import AppKit
import Combine

@MainActor
protocol WindowApplication: AnyObject {
    var isHidden: Bool { get }
    func activationPolicy() -> NSApplication.ActivationPolicy
    @discardableResult func setActivationPolicy(_ policy: NSApplication.ActivationPolicy) -> Bool
    func unhideWithoutActivation()
    func activate(ignoringOtherApps: Bool)
}

extension NSApplication: WindowApplication {}

@MainActor
protocol WindowVisibility {
    var isVisible: Bool { get }
    var isMiniaturized: Bool { get }
}

extension NSWindow: WindowVisibility {}

@MainActor
final class AppLifecycleController: NSObject, ObservableObject, NSWindowDelegate {
    static let hideInDockKey = "hideInDock"
    static let hideInMenuBarKey = "hideInMenuBar"
    private static let mainWindowFrameAutosaveName = "PoppyMainWindowFrame"

    @Published private(set) var hideInDock: Bool
    @Published private(set) var hideInMenuBar: Bool

    private lazy var application: any WindowApplication = NSApp
    private let secondaryWindows = NSHashTable<NSWindow>.weakObjects()
    private weak var mainWindow: NSWindow?
    private weak var settingsWindow: NSWindow?
    private var shouldBringMainWindowForward = false
    private var openMainWindow: (() -> Void)?

    init(userDefaults: UserDefaults = .standard, application: (any WindowApplication)? = nil) {
        hideInDock = userDefaults.object(forKey: Self.hideInDockKey) as? Bool ?? true
        hideInMenuBar = userDefaults.bool(forKey: Self.hideInMenuBarKey)
        super.init()
        if let application { self.application = application }

        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(trackedWindowWillClose), name: NSWindow.willCloseNotification, object: nil)
        center.addObserver(self, selector: #selector(trackedWindowDidBecomeKey), name: NSWindow.didBecomeKeyNotification, object: nil)
    }

    func applicationDidFinishLaunching() {
        // AppKit decides whether a launch should activate the app. A background
        // login launch must not take focus just to start the watcher.
        if application.isHidden {
            updateActivationPolicy()
        }
    }

    static func observeWakeAndActivation(
        workspace: NotificationCenter,
        application: NotificationCenter,
        perform: @escaping @MainActor () -> Void
    ) -> AnyCancellable {
        // Waking, unlocking and activating Poppy can all describe a single return.
        workspace.publisher(for: NSWorkspace.didWakeNotification)
            .merge(
                with: workspace.publisher(for: NSWorkspace.screensDidWakeNotification),
                workspace.publisher(for: NSWorkspace.sessionDidBecomeActiveNotification),
                application.publisher(for: NSApplication.didBecomeActiveNotification)
            )
            .debounce(for: .milliseconds(150), scheduler: DispatchQueue.main)
            .sink { _ in perform() }
    }

    func setHideInDock(_ isHidden: Bool) {
        hideInDock = isHidden
        updateActivationPolicy()
    }

    func setHideInMenuBar(_ isHidden: Bool) {
        hideInMenuBar = isHidden
    }

    func setMainWindowOpener(_ open: @escaping () -> Void) {
        let wasWaitingForOpener = openMainWindow == nil && shouldBringMainWindowForward
        openMainWindow = open
        if wasWaitingForOpener {
            open()
        }
    }

    func showMainWindow(openMainWindow: (() -> Void)? = nil) {
        if let openMainWindow {
            self.openMainWindow = openMainWindow
        }
        activateForWindowRequest()

        if let mainWindow {
            bringMainWindowForward(mainWindow)
            return
        }

        shouldBringMainWindowForward = true
        self.openMainWindow?()
    }

    func showSettings(openSettings: () -> Void) {
        shouldBringMainWindowForward = false
        activateForWindowRequest()
        if let settingsWindow, settingsWindow.isVisible || settingsWindow.isMiniaturized {
            bringForward(settingsWindow)
        } else {
            openSettings()
        }
    }

    private func activateForWindowRequest() {
        setActivationPolicy(.regular)
        if application.isHidden {
            application.unhideWithoutActivation()
        }
        application.activate(ignoringOtherApps: true)
    }

    func applicationShouldHandleReopen(hasVisibleWindows: Bool) -> Bool {
        // Default reopen can focus Logs or Settings. Only defer to it before SwiftUI
        // provides an opener and when there are no other windows to intercept the request.
        guard mainWindow != nil || openMainWindow != nil || hasVisibleWindows else {
            activateForWindowRequest()
            return true
        }
        showMainWindow()
        return false
    }

    func observeMainWindow(_ window: NSWindow) {
        if let mainWindow, mainWindow !== window {
            bringMainWindowForward(mainWindow)
            window.close()
            return
        }

        if mainWindow === window {
            window.delegate = self
            if shouldBringMainWindowForward {
                bringMainWindowForward(window)
            }
            return
        }

        mainWindow = window
        window.delegate = self
        configureMainWindow(window)
        if !application.isHidden {
            setActivationPolicy(.regular)
        }

        if shouldBringMainWindowForward {
            bringMainWindowForward(window)
        }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard sender === mainWindow else {
            return true
        }

        sender.orderOut(nil)
        updateActivationPolicy()
        return false
    }

    func observeSettingsWindow(_ window: NSWindow) {
        guard settingsWindow !== window else { return }

        settingsWindow = window
        configureSettingsWindow(window)
        observeSecondaryWindow(window)
    }

    func observeSecondaryWindow(_ window: NSWindow) {
        guard !secondaryWindows.contains(window) else { return }
        secondaryWindows.add(window)
        if window.isVisible || window.isMiniaturized {
            setActivationPolicy(.regular)
        }
    }

    @objc private func trackedWindowDidBecomeKey(_ notification: Notification) {
        // SwiftUI can show an existing Settings window directly through Command-comma.
        guard let window = notification.object as? NSWindow,
              window === mainWindow || secondaryWindows.contains(window) else { return }
        setActivationPolicy(.regular)
    }

    @objc private func trackedWindowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        if window === mainWindow {
            mainWindow = nil
        } else if !secondaryWindows.contains(window) {
            return
        }

        // willClose fires before isVisible changes. SwiftUI may reuse a closed window.
        DispatchQueue.main.async { [weak self] in
            self?.updateActivationPolicy()
        }
    }

    private func updateActivationPolicy() {
        setActivationPolicy(activationPolicy(main: mainWindow, secondary: secondaryWindows.allObjects))
    }

    // Only normal app windows count. A minimized window needs its Dock entry for
    // restoration, independent of whether the menu bar icon is shown.
    func activationPolicy<Window: WindowVisibility>(
        main: Window?, secondary: [Window]
    ) -> NSApplication.ActivationPolicy {
        let hasWindow = main?.isVisible == true || main?.isMiniaturized == true
            || secondary.contains { $0.isVisible || $0.isMiniaturized }
        return hideInDock && !hasWindow ? .accessory : .regular
    }

    private func setActivationPolicy(_ policy: NSApplication.ActivationPolicy) {
        if application.activationPolicy() != policy {
            application.setActivationPolicy(policy)
        }
    }

    private func configureSettingsWindow(_ window: NSWindow) {
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .visible
        window.toolbarStyle = .unified
        window.isMovableByWindowBackground = false
    }

    private func configureMainWindow(_ window: NSWindow) {
        window.setFrameAutosaveName(Self.mainWindowFrameAutosaveName)
        window.setFrameUsingName(Self.mainWindowFrameAutosaveName)
    }

    private func bringMainWindowForward(_ window: NSWindow) {
        shouldBringMainWindowForward = false
        bringForward(window)
    }

    private func bringForward(_ window: NSWindow) {
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        window.makeKeyAndOrderFront(nil)
    }
}

/// Handle only Poppy's exact key equivalents. Returning true also swallows
/// repeats so AppKit cannot use a held shortcut for a different menu command.
enum AppShortcut {
    case toggleWatching
    case toggleDebugMenu

    static func handle(
        unmodifiedKey: String?, modifiers: NSEvent.ModifierFlags, isRepeat: Bool,
        inDialog: Bool, perform: (Self) -> Void
    ) -> Bool {
        guard !inDialog else { return false }
        let flags = modifiers.intersection([.command, .shift, .control, .option, .function])
        let shortcut: Self
        switch unmodifiedKey?.lowercased() {
        case "w" where flags == [.command, .option]:
            shortcut = .toggleWatching
        case "." where flags == [.command, .shift]:
            shortcut = .toggleDebugMenu
        default:
            return false
        }
        if !isRepeat { perform(shortcut) }
        return true
    }
}
