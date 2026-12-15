import Foundation

/// The effective timer for one presentation. Changing the dismissal preference
/// should not restart the separate automatic install countdown.
struct NotificationCountdown: Equatable {
    enum Action {
        case approve
        case cancel
        case dismiss
    }

    let jobID: UUID
    let action: Action
    let seconds: Int

    init?(
        jobID: UUID,
        state: InstallJob.State,
        approvalBehavior: InstallJob.ApprovalBehavior,
        autoInstallEnabled: Bool,
        dismissalDelay: NotificationDismissalDelay
    ) {
        self.jobID = jobID
        switch state {
        case .awaitingApproval:
            if autoInstallEnabled, case .autoInstall(let delay) = approvalBehavior {
                action = .approve
                seconds = delay
                return
            }
            action = .cancel
        case .installed:
            action = .dismiss
        case .installing, .failed:
            return nil
        }
        guard let delay = dismissalDelay.seconds else { return nil }
        seconds = delay
    }

    func progress(after elapsed: Duration) -> Double {
        min(1, max(0, elapsed / .seconds(seconds)))
    }
}
