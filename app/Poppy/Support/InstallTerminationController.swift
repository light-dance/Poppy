import AppKit

@MainActor
final class InstallTerminationController: NSObject {
    private let reply: () -> Void
    private var terminationDeadline: Timer?

    init(reply: @escaping () -> Void) {
        self.reply = reply
    }

    func requestTermination(of store: InstallStore) -> NSApplication.TerminateReply {
        guard terminationDeadline == nil else { return .terminateLater }
        guard let install = store.cancelForTermination() else { return .terminateNow }

        // AppKit waits in modal-panel mode. Give staging and disk-image cleanup
        // time to finish, but don't let a stuck system utility block Quit forever.
        let deadline = Timer(
            timeInterval: 30, target: self, selector: #selector(terminationTimedOut),
            userInfo: nil, repeats: false
        )
        terminationDeadline = deadline
        RunLoop.main.add(deadline, forMode: .modalPanel)
        Task { [weak self] in
            await install.value
            self?.finishTermination()
        }
        return .terminateLater
    }

    @objc private func terminationTimedOut(_ timer: Timer) {
        guard timer === terminationDeadline else { return }
        NSLog("Timed out waiting for installer cleanup during shutdown")
        finishTermination()
    }

    private func finishTermination() {
        guard let deadline = terminationDeadline else { return }
        terminationDeadline = nil
        deadline.invalidate()
        reply()
    }
}
