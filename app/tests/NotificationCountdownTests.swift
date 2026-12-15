import Foundation

@main
struct NotificationCountdownTests {
    static func main() {
        let firstID = UUID()
        func countdown(
            _ delay: NotificationDismissalDelay,
            enabled: Bool = true,
            state: InstallJob.State = .awaitingApproval,
            behavior: InstallJob.ApprovalBehavior = .autoInstall(afterSeconds: 7),
            id: UUID? = nil
        ) -> NotificationCountdown? {
            NotificationCountdown(
                jobID: id ?? firstID,
                state: state,
                approvalBehavior: behavior,
                autoInstallEnabled: enabled,
                dismissalDelay: delay
            )
        }

        let approve = countdown(.after7Seconds)!
        precondition(approve.action == .approve && approve.seconds == 7)
        precondition(approve == countdown(.never), "Dismissal settings must not restart auto-install")
        precondition(approve != countdown(.after7Seconds, id: UUID()))
        precondition(approve.progress(after: .seconds(-1)) == 0)
        precondition(approve.progress(after: .milliseconds(3500)) == 0.5)
        precondition(approve.progress(after: .seconds(8)) == 1)

        let cancel = countdown(.after7Seconds, enabled: false)!
        precondition(cancel.action == .cancel && cancel != approve)
        precondition(cancel == countdown(.after7Seconds, behavior: .manual))
        precondition(cancel != countdown(.after30Seconds, enabled: false))
        precondition(countdown(.never, enabled: false) == nil)
        precondition(countdown(.never, behavior: .manual) == nil)

        let installed = InstallJob.State.installed(appURL: URL(fileURLWithPath: "/Example.app"))
        let dismiss = countdown(.after7Seconds, state: installed)!
        precondition(dismiss.action == .dismiss && dismiss != cancel && dismiss != approve)
        precondition(countdown(.never, state: installed) == nil)
        precondition(countdown(.after7Seconds, state: .installing("Copying")) == nil)
        precondition(countdown(.after7Seconds, state: .failed("Error")) == nil)
        print("Notification countdown tests passed")
    }
}
