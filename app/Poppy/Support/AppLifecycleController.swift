import AppKit
import Combine

@MainActor
final class AppLifecycleController: NSObject, ObservableObject, NSWindowDelegate {
    static let hideInDockKey = "hideInDock"
    static let hideInMenuBarKey = "hideInMenuBar"
    private static let mainWindowFrameAutosaveName = "PoppyMainWindowFrame"

    @Published private(set) var hideInDock: Bool
    @Published private(set) var hideInMenuBar: Bool

    private weak var mainWindow: NSWindow?
    private weak var settingsWindow: NSWindow?
    private var shouldBringMainWindowForward = false
    private var openMainWindow: (() -> Void)?

    init(userDefaults: UserDefaults = .standard) {
        hideInDock = userDefaults.object(forKey: Self.hideInDockKey) as? Bool ?? true
        hideInMenuBar = userDefaults.bool(forKey: Self.hideInMenuBarKey)
        super.init()
    }

    func applicationDidFinishLaunching() {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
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
            showMainWindow()
        }
    }

    func showMainWindow(openMainWindow: (() -> Void)? = nil) {
        if let openMainWindow {
            self.openMainWindow = openMainWindow
        }
        NSApp.setActivationPolicy(.regular)

        if let mainWindow {
            bringMainWindowForward(mainWindow)
            return
        }

        shouldBringMainWindowForward = true
        self.openMainWindow?()
        NSApp.activate(ignoringOtherApps: true)
    }

    func showSettings(openSettings: () -> Void) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        openSettings()

        DispatchQueue.main.async { [weak self] in
            // Use the window reported by the Settings scene. About and Logs can also be visible.
            guard let window = self?.settingsWindow, window.isVisible || window.isMiniaturized else { return }
            if window.isMiniaturized {
                window.deminiaturize(nil)
            }
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func applicationShouldHandleReopen(hasVisibleWindows: Bool) -> Bool {
        // Default reopen can focus Logs or Settings. Only defer to it before SwiftUI
        // provides an opener and when there are no other windows to intercept the request.
        guard mainWindow != nil || openMainWindow != nil || hasVisibleWindows else { return true }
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
        NSApp.setActivationPolicy(.regular)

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

        if let settingsWindow {
            NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification, object: settingsWindow)
        }
        settingsWindow = window
        configureSettingsWindow(window)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(settingsWindowWillClose),
            name: NSWindow.willCloseNotification,
            object: window
        )
    }

    @objc private func settingsWindowWillClose(_ notification: Notification) {
        // willClose fires before isVisible changes. SwiftUI may reuse this window on the next open.
        DispatchQueue.main.async { [weak self] in
            self?.updateActivationPolicy()
        }
    }

    private func updateActivationPolicy() {
        let hasWindow = [mainWindow, settingsWindow].contains { window in
            window?.isVisible == true || window?.isMiniaturized == true
        }
        NSApp.setActivationPolicy(hideInDock && !hasWindow ? .accessory : .regular)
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
        NSApp.setActivationPolicy(.regular)
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}
