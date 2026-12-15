import AppKit
import Combine
import Sparkle
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, ObservableObject {
    static let showsDebugMenuKey = "ShowsDebugMenu"

    let lifecycle = AppLifecycleController()
    let store = InstallStore()
    private let loginItemSettings = LoginItemSettings()
    private let panelController = FloatingInstallPanelController()
    private let termination = InstallTerminationController {
        NSApp.reply(toApplicationShouldTerminate: true)
    }
    private let updaterController = SPUStandardUpdaterController(
        startingUpdater: true,
        updaterDelegate: nil,
        userDriverDelegate: nil
    )
    private var aboutWindowController: NSWindowController?
    private var shortcutMonitor: Any?
    private var watcherRecovery: AnyCancellable?

    @Published private(set) var launchAtLogin = false
    @Published private(set) var canCheckForUpdates = false
    @Published private(set) var automaticallyChecksForUpdates = false

    override init() {
        super.init()
        let updater = updaterController.updater
        updater.publisher(for: \.canCheckForUpdates)
            .removeDuplicates()
            .assign(to: &$canCheckForUpdates)
        updater.publisher(for: \.automaticallyChecksForUpdates)
            .removeDuplicates()
            .assign(to: &$automaticallyChecksForUpdates)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSWindow.allowsAutomaticWindowTabbing = false
        lifecycle.applicationDidFinishLaunching()
        installShortcutMonitor()

        // The main window may be restored late or recreated while watching is paused.
        let defaults = UserDefaults.standard
        let loginKey = LoginItemController.launchAtLoginKey
        updateLaunchAtLogin(defaults.object(forKey: loginKey) == nil || defaults.bool(forKey: loginKey))
        panelController.bind(to: store)
        store.start(atLaunch: true)
        watcherRecovery = AppLifecycleController.observeWakeAndActivation(
            workspace: NSWorkspace.shared.notificationCenter,
            application: .default
        ) { [weak store] in
            store?.reconcileWatcherAfterWake()
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        // The user can revoke or approve launch access in System Settings.
        updateLaunchAtLogin()
    }

    func applicationWillTerminate(_ notification: Notification) {
        watcherRecovery?.cancel()
        if let shortcutMonitor {
            NSEvent.removeMonitor(shortcutMonitor)
        }
    }

    func updateLaunchAtLogin(_ requested: Bool? = nil, fromSettings: Bool = false) {
        loginItemSettings.update(requested, fromSettings: fromSettings) { [weak self] enabled, error in
            guard let self else { return }
            if fromSettings || launchAtLogin != enabled {
                launchAtLogin = enabled
            }
            if let error {
                NSLog("Failed to update launch at login: \(error.localizedDescription)")
                if fromSettings {
                    showLaunchAtLoginError(error)
                }
            }
        }
    }

    private func showLaunchAtLoginError(_ error: Error) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Could Not Update Launch at Login"
        alert.informativeText = error.localizedDescription
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        lifecycle.applicationShouldHandleReopen(hasVisibleWindows: flag)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        termination.requestTermination(of: store)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    @MainActor
    func setNotificationPosition(_ position: NotificationPosition) {
        panelController.setNotificationPosition(position)
    }

    func setAutomaticallyChecksForUpdates(_ isEnabled: Bool) {
        updaterController.updater.automaticallyChecksForUpdates = isEnabled
    }

    @MainActor
    func checkForUpdates() {
        updaterController.checkForUpdates(nil)
    }

    @MainActor
    func showAboutWindow() {
        if let window = aboutWindowController?.window {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let hostingController = NSHostingController(rootView: AboutView())
        let window = NSWindow(contentViewController: hostingController)
        window.title = "About Poppy"
        window.styleMask = [.titled, .closable]
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isReleasedWhenClosed = false
        window.center()

        lifecycle.observeSecondaryWindow(window)
        let controller = NSWindowController(window: window)
        aboutWindowController = controller
        controller.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    fileprivate func toggleWatching() {
        store.isWatching ? store.stop() : store.start()
    }

    private func installShortcutMonitor() {
        shortcutMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.modifierFlags.contains(.command) else { return event }

            // AppKit can otherwise route Command-Option-W to Close All before
            // SwiftUI's File command. Leave the panel's own shortcuts intact.
            let handled = AppShortcut.handle(
                unmodifiedKey: event.characters(byApplyingModifiers: []),
                modifiers: event.modifierFlags,
                isRepeat: event.isARepeat,
                inDialog: NSApp.modalWindow != nil || Self.isDialog(event.window) || Self.isDialog(NSApp.keyWindow)
            ) { shortcut in
                switch shortcut {
                case .toggleWatching: self.toggleWatching()
                case .toggleDebugMenu: self.toggleDebugMenu()
                }
            }
            return handled ? nil : event
        }
    }

    private static func isDialog(_ window: NSWindow?) -> Bool {
        window is NSSavePanel || window?.isSheet == true || window?.attachedSheet != nil
    }

    private func toggleDebugMenu() {
        let showsDebugMenu = UserDefaults.standard.bool(forKey: Self.showsDebugMenuKey)
        UserDefaults.standard.set(!showsDebugMenu, forKey: Self.showsDebugMenuKey)
    }
}

@main
struct PoppyApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @Environment(\.openWindow) private var openWindow
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        PoppyScenes(appDelegate: appDelegate, store: appDelegate.store)
            .onChange(of: scenePhase, initial: true) {
                appDelegate.lifecycle.setMainWindowOpener { [openWindow] in
                    openWindow(id: "main")
                }
            }
    }
}

private struct PoppyScenes: Scene {
    private static let menuItemNameLimit = 22

    @ObservedObject var appDelegate: AppDelegate
    @ObservedObject var store: InstallStore
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @AppStorage(AppLifecycleController.hideInDockKey) private var hideInDock = true
    @AppStorage(AppLifecycleController.hideInMenuBarKey) private var hideInMenuBar = false
    @AppStorage(DeleteAfterInstall.storageKey) private var deleteAfterInstall = true
    @AppStorage(AutoInstallDetectedApplications.storageKey) private var automaticallyInstallDetectedApplications = false
    @AppStorage(NotificationPosition.storageKey) private var notificationPositionValue = NotificationPosition.topRight.rawValue
    @AppStorage(NotificationDismissalDelay.storageKey) private var notificationDismissalDelayValue = NotificationDismissalDelay.after15Seconds.rawValue
    @AppStorage(HiddenItemsVisibility.storageKey) private var showsHiddenItems = false
    @AppStorage(AppDelegate.showsDebugMenuKey) private var showsDebugMenu = false

    var body: some Scene {
        WindowGroup("Poppy", id: "main") {
            MainWindowView(
                store: store,
                openSettings: {
                    appDelegate.lifecycle.showSettings {
                        openSettings()
                    }
                }
            )
                .frame(minWidth: 560, minHeight: 420)
                .navigationTitle("Poppy")
                .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
                .containerBackground(for: .window) {
                    ZStack(alignment: .top) {
                        Rectangle()
                            .fill(.regularMaterial)

                        MainWindowTopGlow()
                            .allowsHitTesting(false)
                    }
                }
                .background {
                    WindowLifecycleReporter { window in
                        appDelegate.lifecycle.observeMainWindow(window)
                    }
                    .frame(width: 0, height: 0)
                }
        }
        .defaultSize(width: 680, height: 605)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About Poppy") {
                    appDelegate.showAboutWindow()
                }

                Button("Check for Updates...") {
                    appDelegate.checkForUpdates()
                }
                .disabled(!appDelegate.canCheckForUpdates)
            }
            CommandGroup(replacing: .newItem) {
                Button(store.isWatching ? "Pause Watching" : "Start Watching") {
                    appDelegate.toggleWatching()
                }
                .keyboardShortcut("w", modifiers: [.command, .option])

                Divider()

                Button {
                    store.openWatchedFolder()
                } label: {
                    Label("Open Watching Folder in Finder", systemImage: "folder")
                }
                .keyboardShortcut("o")

                Button {
                    store.openInstallFolder()
                } label: {
                    Label("Open Install Folder in Finder", systemImage: "folder")
                }
                .keyboardShortcut("o", modifiers: [.command, .shift])

                Divider()

                Button(role: .destructive) {
                    cleanupAllInstalledItems()
                } label: {
                    Label("Cleanup All Installed", systemImage: "trash")
                }
                .disabled(store.installedItems.isEmpty)
            }
            CommandGroup(replacing: .toolbar) {}
            CommandGroup(after: .toolbar) {
                Button(showsHiddenItems ? "Hide Hidden" : "Show Hidden") {
                    showsHiddenItems.toggle()
                }
            }
            CommandGroup(replacing: .windowSize) {}
            CommandGroup(replacing: .windowArrangement) {}

            if showsDebugMenu {
                CommandMenu("Debug") {
                    Button("Open Logs") {
                        openWindow(id: "logs")
                    }
                    .keyboardShortcut("l", modifiers: [.command, .option])

                    Divider()

                    Button("Notification: Approval") {
                        store.simulateNotification(.awaitingApproval)
                    }

                    Button("Notification: Installing") {
                        store.simulateNotification(.installing("Copying ExampleApp"))
                    }

                    Button("Notification: Installed") {
                        store.simulateNotification(
                            .installed(appURL: store.installFolderURL.appendingPathComponent("ExampleApp.app", isDirectory: true))
                        )
                    }

                    Button("Notification: Failed") {
                        store.simulateNotification(
                            .failed("Check install folder permissions.")
                        )
                    }

                    Divider()

                    Button("Populate App Item Samples") {
                        store.populateDebugAppItems()
                    }

                    Button("Clear App Item Samples") {
                        store.clearDebugAppItems()
                    }

                    Divider()

                    Button("Dismiss Notification") {
                        store.dismissSimulatedNotification()
                    }
                }
            }
        }

        MenuBarExtra(
            "Poppy",
            systemImage: menuBarSystemImage,
            isInserted: Binding(
                get: { !hideInMenuBar },
                set: { setHideInMenuBar(!$0) }
            )
        ) {
            Button {
                // Let the status menu finish tracking before activating a window.
                DispatchQueue.main.async { [appDelegate, openWindow] in
                    appDelegate.lifecycle.showMainWindow {
                        openWindow(id: "main")
                    }
                }
            } label: {
                Label("Open Poppy", systemImage: "sidebar.left")
            }

            if store.isWatching || !store.readyItems.isEmpty {
                Divider()

                Text(store.isWatching ? "Active" : "Paused")
                    .foregroundStyle(.secondary)
                    .fontWeight(.semibold)

                ForEach(store.readyItems) { item in
                    Menu {
                        Button {
                            store.performReadyMenuAction(for: item, store.installNow)
                        } label: {
                            Label("Install", systemImage: "arrow.down.app")
                        }

                        Divider()

                        Button {
                            store.performReadyMenuAction(for: item, store.hide)
                        } label: {
                            Label("Hide", systemImage: "eye.slash")
                        }

                        Button {
                            store.performReadyMenuAction(for: item) {
                                NSWorkspace.shared.activateFileViewerSelecting([$0.url])
                            }
                        } label: {
                            Label("Show in Finder", systemImage: "finder")
                        }

                        Button(role: .destructive) {
                            store.performReadyMenuAction(for: item) { store.cleanup($0) }
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    } label: {
                        Label(menuItemTitle(for: item), systemImage: "app")
                    }
                }
            }

            Divider()

            Button {
                DispatchQueue.main.async { [appDelegate, openSettings] in
                    appDelegate.lifecycle.showSettings {
                        openSettings()
                    }
                }
            } label: {
                Label("Settings", systemImage: "gearshape")
            }
            .keyboardShortcut(",")

            Button {
                // Leave the menu callback before AppKit enters a modal termination
                // loop, so the main actor can still finish a cancelled install.
                RunLoop.main.perform {
                    MainActor.assumeIsolated { NSApp.terminate(nil) }
                }
            } label: {
                Label("Quit", systemImage: "xmark.rectangle")
            }
            .keyboardShortcut("q")
        }

        Settings {
            SettingsView(
                store: store,
                hideInDock: Binding(
                    get: { hideInDock },
                    set: { newValue in
                        hideInDock = newValue
                        appDelegate.lifecycle.setHideInDock(newValue)
                    }
                ),
                hideInMenuBar: Binding(
                    get: { hideInMenuBar },
                    set: { setHideInMenuBar($0) }
                ),
                launchAtLogin: Binding(
                    get: { appDelegate.launchAtLogin },
                    set: { appDelegate.updateLaunchAtLogin($0, fromSettings: true) }
                ),
                deleteAfterInstall: $deleteAfterInstall,
                automaticallyInstallDetectedApplications: $automaticallyInstallDetectedApplications,
                notificationPosition: Binding(
                    get: { notificationPosition },
                    set: { newValue in
                        notificationPositionValue = newValue.rawValue
                        appDelegate.setNotificationPosition(newValue)
                    }
                ),
                notificationDismissalDelay: Binding(
                    get: { notificationDismissalDelay },
                    set: { notificationDismissalDelayValue = $0.rawValue }
                ),
                automaticallyChecksForUpdates: Binding(
                    get: { appDelegate.automaticallyChecksForUpdates },
                    set: { appDelegate.setAutomaticallyChecksForUpdates($0) }
                )
            )
            .background {
                WindowLifecycleReporter { window in
                    appDelegate.lifecycle.observeSettingsWindow(window)
                }
                .frame(width: 0, height: 0)
            }
        }

        Window("Poppy Logs", id: "logs") {
            DiagnosticLogView(store: store)
                .background {
                    WindowLifecycleReporter { window in
                        appDelegate.lifecycle.observeSecondaryWindow(window)
                    }
                    .frame(width: 0, height: 0)
                }
        }
        .defaultSize(width: 760, height: 480)
    }

    private func menuItemTitle(for item: InstallableItem) -> String {
        item.displayName.truncated(to: Self.menuItemNameLimit)
    }

    // MenuBarExtra can report removal independently of the Settings switch.
    private func setHideInMenuBar(_ hidden: Bool) {
        hideInMenuBar = hidden
        appDelegate.lifecycle.setHideInMenuBar(hidden)
    }

    private var menuBarSystemImage: String {
        if !store.readyItems.isEmpty || store.currentJob != nil {
            return "arrow.down.circle.fill"
        }

        return "arrow.down.circle.dotted"
    }

    private var notificationPosition: NotificationPosition {
        NotificationPosition(rawValue: notificationPositionValue) ?? .topRight
    }

    private var notificationDismissalDelay: NotificationDismissalDelay {
        NotificationDismissalDelay(rawValue: notificationDismissalDelayValue) ?? .after15Seconds
    }

    private func cleanupAllInstalledItems() {
        for item in store.installedItems {
            store.cleanup(item)
        }
    }
}

private struct MainWindowTopGlow: View {
    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width

            ZStack(alignment: .top) {
                glowEllipse(width: width * 0.46, height: 170)
                    .offset(x: -width * 0.30, y: -112)

                glowEllipse(width: width * 0.54, height: 190)
                    .offset(y: -124)

                glowEllipse(width: width * 0.46, height: 170)
                    .offset(x: width * 0.30, y: -112)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .clipped()
        }
    }

    private func glowEllipse(width: CGFloat, height: CGFloat) -> some View {
        Ellipse()
            .fill(
                RadialGradient(
                    colors: [
                        Color.orange.opacity(0.22),
                        Color.orange.opacity(0.08),
                        Color.orange.opacity(0)
                    ],
                    center: .center,
                    startRadius: 0,
                    endRadius: width * 0.5
                )
            )
            .frame(width: width, height: height)
            .blur(radius: 28)
    }
}

private extension String {
    func truncated(to maxLength: Int) -> String {
        guard count > maxLength else { return self }
        guard maxLength > 3 else { return String(prefix(maxLength)) }
        return String(prefix(maxLength - 3)) + "..."
    }
}
