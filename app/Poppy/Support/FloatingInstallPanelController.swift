import AppKit
import Combine
import SwiftUI

@MainActor
final class FloatingInstallPanelController {
    private static let minimumPanelSize = NSSize(width: 300, height: 62)
    private static let maximumPanelSize = NSSize(width: 500, height: 62)
    private var panel: NSPanel?
    private var presentationID: UUID?
    private var cancellable: AnyCancellable?
    private var displayChanges: AnyCancellable?
    private var preferredPanelSize: NSSize = .zero
    private var needsPlacement = false
    private var notificationPosition: NotificationPosition

    init(
        notificationPosition: NotificationPosition = NotificationPosition(
            rawValue: UserDefaults.standard.string(forKey: NotificationPosition.storageKey) ?? ""
        ) ?? .topRight
    ) {
        self.notificationPosition = notificationPosition
    }

    func bind(to store: InstallStore) {
        cancellable = store.$currentJob.combineLatest(store.$simulatedJob)
            .map { $0 ?? $1 }
            .removeDuplicates()
            .sink { [weak self, weak store] job in
                guard let self, let store else { return }
                if let job {
                    self.show(job: job, store: store)
                } else {
                    self.close()
                }
            }
    }

    func setNotificationPosition(_ position: NotificationPosition) {
        notificationPosition = position
        needsPlacement = true
        positionPanel()
    }

    private func show(job: InstallJob, store: InstallStore) {
        if panel == nil {
            panel = makePanel()
        }

        let hostingController = NSHostingController(rootView: makeContent(for: job, store: store))
        panel?.contentViewController = hostingController
        hostingController.view.layoutSubtreeIfNeeded()
        let fittingSize = hostingController.view.fittingSize
        let width = min(Self.maximumPanelSize.width, max(Self.minimumPanelSize.width, fittingSize.width))
        preferredPanelSize = NSSize(width: width, height: Self.maximumPanelSize.height)
        // AppKit must allow a frame smaller than the SwiftUI view's intrinsic size.
        hostingController.sizingOptions = []
        needsPlacement = true
        if positionPanel() { panel?.orderFrontRegardless() }
    }

    private func makeContent(for job: InstallJob, store: InstallStore) -> FloatingInstallPanelView {
        // A preempted prompt can return with the same job ID. Its old timers must stay invalid.
        let id = UUID()
        presentationID = id
        return FloatingInstallPanelView(job: job) { [weak self, weak store] action in
            guard self?.presentationID == id else { return }
            store?.performNotificationAction(for: job, action)
        }
    }

    private func close() {
        presentationID = nil
        panel?.orderOut(nil)
        panel?.contentViewController = nil
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: Self.maximumPanelSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isMovableByWindowBackground = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        // Timed prompts still need a working Cancel button while Poppy is
        // hidden or a folder picker or Settings alert is running modally.
        panel.canHide = false
        panel.worksWhenModal = true

        // Borderless panels have no title bar for AppKit to keep on screen.
        // Reposition the existing presentation without restarting its timer.
        let workspace = NSWorkspace.shared.notificationCenter
        displayChanges = NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .merge(
                with: workspace.publisher(for: NSWorkspace.didWakeNotification),
                workspace.publisher(for: NSWorkspace.screensDidWakeNotification),
                workspace.publisher(for: NSWorkspace.sessionDidBecomeActiveNotification)
            )
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.restorePanel() }
        return panel
    }

    private func restorePanel() {
        guard positionPanel(), let panel, !panel.isVisible else { return }
        panel.orderFrontRegardless()
    }

    @discardableResult
    private func positionPanel() -> Bool {
        guard presentationID != nil, let panel,
              let frame = notificationPosition.panelFrame(
                  for: panel.frame,
                  preferredSize: preferredPanelSize,
                  visibleFrames: NSScreen.screens.map(\.visibleFrame),
                  mainFrame: NSScreen.main?.visibleFrame,
                  preservingPosition: !needsPlacement
              ) else { return false }
        needsPlacement = false
        if frame != panel.frame { panel.setFrame(frame, display: true) }
        // The SwiftUI content has a fixed size. Scale its drawing and hit testing
        // together without replacing the hosting controller or restarting its timer.
        if let content = panel.contentView, content.bounds.size != preferredPanelSize {
            content.setBoundsSize(preferredPanelSize)
        }
        return true
    }
}
