import SwiftUI

struct FloatingInstallPanelView: View {
    let job: InstallJob
    let performAction: ((InstallStore) -> Void) -> Void
    @AppStorage(AutoInstallDetectedApplications.storageKey) private var automaticallyInstallDetectedApplications = false
    @AppStorage(NotificationDismissalDelay.storageKey) private var notificationDismissalDelayValue = NotificationDismissalDelay.after15Seconds.rawValue
    @Environment(\.colorScheme) private var colorScheme
    @State private var notificationCountdownStart = SuspendingClock.now

    var body: some View {
        Group {
            switch job.state {
            case .awaitingApproval:
                approvalView
            case .installing:
                installingView
            case .installed:
                installedView
            default:
                statusView
            }
        }
        .frame(height: 62)
        .task(id: countdown) { [countdown] in
            guard let countdown else { return }
            // Give the user the full countdown even if the Mac sleeps.
            notificationCountdownStart = .now
            do {
                try await Task.sleep(for: .seconds(countdown.seconds), clock: .suspending)
            } catch {
                return
            }
            // Settings can change before SwiftUI cancels an old task.
            guard !Task.isCancelled, countdown == currentCountdown(in: .standard) else { return }
            performAction { store in
                switch countdown.action {
                case .approve: store.approveCurrentInstall(automatically: true)
                case .cancel: store.cancelCurrentInstall()
                case .dismiss: store.dismissCurrentJob()
                }
            }
        }
    }

    private var approvalView: some View {
        HStack(spacing: 12) {
            Button {
                performAction { $0.cancelCurrentInstall() }
            } label: {
                approvalDismissButtonLabel
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)

            VStack(alignment: .leading, spacing: 2) {
                Text("Install Downloaded App?")
                    .font(.system(.headline, design: .rounded, weight: .semibold))
                    .lineLimit(1)

                Text(job.sourceURL.lastPathComponent)
                    .font(.system(size: 13, weight: .medium, design: .rounded))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(minWidth: 90, maxWidth: 270, alignment: .leading)
            .layoutPriority(1)

            Button {
                performAction { $0.approveCurrentInstall() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.down")
                        .font(.system(size: 17, weight: .heavy, design: .rounded))
                    Text("Install")
                        .font(.system(size: 17, weight: .semibold, design: .rounded))
                }
                .foregroundStyle(.white)
                .padding(.leading, 12)
                .padding(.trailing, 15)
                .frame(height: 40)
                .background {
                    installButtonBackground
                        .clipShape(Capsule(style: .continuous))
                }
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.defaultAction)
        }
        .padding(.vertical, 9)
        .padding(.horizontal, 11)
        .frame(minHeight: 62)
        .background(capsuleBackground)
        .fixedSize(horizontal: true, vertical: true)
    }

    private var approvalDismissButtonLabel: some View {
        ZStack {
            Circle()
                .fill(leftButtonBackground)

            if countdown?.action == .cancel {
                notificationCountdownRing
            }

            Image(systemName: "xmark")
                .font(.system(size: 15, weight: .bold, design: .rounded))
                .foregroundStyle(.secondary)
        }
        .frame(width: 40, height: 40)
    }

    private var notificationCountdownRing: some View {
        TimelineView(.animation) { _ in
            Circle()
                .trim(from: 0, to: 1 - countdownProgress)
                .stroke(
                    notificationCountdownRingColor,
                    style: StrokeStyle(lineWidth: 2.5, lineCap: .round)
                )
                .rotationEffect(.degrees(-90))
                .padding(1.25)
        }
    }

    @ViewBuilder
    private var installButtonBackground: some View {
        if countdown?.action == .approve {
            TimelineView(.animation) { _ in
                let progress = countdownProgress
                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Color.blue.opacity(0.42)

                        Color.accentColor
                            .frame(width: proxy.size.width * progress)
                    }
                }
            }
        } else {
            Color.accentColor
        }
    }

    private var statusView: some View {
        HStack(spacing: 12) {
            if isFailed {
                Button {
                    performAction { $0.dismissCurrentJob() }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 15, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                        .frame(width: 40, height: 40)
                        .background(Color.red, in: Circle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
            } else {
                Image(systemName: iconName)
                    .font(.system(size: 18, weight: iconWeight))
                    .foregroundStyle(iconColor)
                    .frame(width: 40, height: 40)
                    .background(passiveIconBackground, in: Circle())
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(.headline, design: .rounded, weight: .semibold))
                    .lineLimit(1)

                Text(message)
                    .font(.system(size: 13, weight: .medium, design: .rounded))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(minWidth: 90, maxWidth: 270, alignment: .leading)
            .layoutPriority(1)

            Spacer(minLength: 10)

            statusAction
        }
        .padding(.vertical, 9)
        .padding(.horizontal, 11)
        .frame(minHeight: 62)
        .background(capsuleBackground)
        .fixedSize(horizontal: true, vertical: true)
    }

    private var installingView: some View {
        HStack(spacing: 12) {
            Button {
                performAction { $0.cancelCurrentInstall() }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 15, weight: .bold, design: .rounded))
                    .foregroundStyle(.secondary)
                    .frame(width: 40, height: 40)
                    .background(leftButtonBackground, in: Circle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(.headline, design: .rounded, weight: .semibold))
                    .lineLimit(1)

                Text(message)
                    .font(.system(size: 13, weight: .medium, design: .rounded))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(minWidth: 90, maxWidth: 270, alignment: .leading)
            .layoutPriority(1)

            InstallingSpinner(size: 40)
        }
        .padding(.vertical, 9)
        .padding(.horizontal, 11)
        .frame(minHeight: 62)
        .background(capsuleBackground)
        .fixedSize(horizontal: true, vertical: true)
    }

    private var installedView: some View {
        HStack(spacing: 12) {
            Button {
                performAction { $0.dismissCurrentJob() }
            } label: {
                installedDismissButtonLabel
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(.headline, design: .rounded, weight: .semibold))
                    .lineLimit(1)

                Text(message)
                    .font(.system(size: 13, weight: .medium, design: .rounded))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(minWidth: 90, maxWidth: 270, alignment: .leading)
            .layoutPriority(1)

            Button {
                performAction { $0.openInstalledApp() }
            } label: {
                Text("Open")
                    .font(.system(.headline, design: .rounded, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 82, height: 40)
                    .background(Color.accentColor, in: Capsule(style: .continuous))
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.defaultAction)
        }
        .padding(.vertical, 9)
        .padding(.horizontal, 11)
        .frame(minHeight: 62)
        .background(capsuleBackground)
        .fixedSize(horizontal: true, vertical: true)
    }

    private var installedDismissButtonLabel: some View {
        ZStack {
            Circle()
                .fill(leftButtonBackground)

            if countdown?.action == .dismiss {
                notificationCountdownRing
            }

            Image(systemName: "checkmark")
                .font(.system(size: 15, weight: .bold, design: .rounded))
                .foregroundStyle(.secondary)
        }
        .frame(width: 40, height: 40)
    }


    private var capsuleBackground: some View {
        Capsule(style: .continuous)
            .fill(.regularMaterial)
            .overlay {
                Capsule(style: .continuous)
                    .stroke(capsuleStrokeColor, lineWidth: 1)
            }
    }

    private var countdown: NotificationCountdown? {
        makeCountdown(autoInstallEnabled: automaticallyInstallDetectedApplications, delay: notificationDismissalDelayValue)
    }

    private func currentCountdown(in defaults: UserDefaults) -> NotificationCountdown? {
        makeCountdown(
            autoInstallEnabled: defaults.bool(forKey: AutoInstallDetectedApplications.storageKey),
            delay: defaults.string(forKey: NotificationDismissalDelay.storageKey) ?? ""
        )
    }

    private func makeCountdown(autoInstallEnabled: Bool, delay: String) -> NotificationCountdown? {
        NotificationCountdown(
            jobID: job.id,
            state: job.state,
            approvalBehavior: job.approvalBehavior,
            autoInstallEnabled: autoInstallEnabled,
            dismissalDelay: NotificationDismissalDelay(rawValue: delay) ?? .after15Seconds
        )
    }

    private var countdownProgress: CGFloat {
        countdown?.progress(after: notificationCountdownStart.duration(to: .now)) ?? 0
    }

    @ViewBuilder
    private var statusAction: some View {
        switch job.state {
        case .awaitingApproval:
            EmptyView()
        case .installing:
            InstallingSpinner(size: 40)
        case .installed:
            Button {
                performAction { $0.openInstalledApp() }
            } label: {
                Text("Open")
                    .font(.system(.headline, design: .rounded, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 82, height: 40)
                    .background(Color.accentColor, in: Capsule(style: .continuous))
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.defaultAction)
        case .failed:
            Button {
                performAction { $0.dismissCurrentJob() }
            } label: {
                Text("Dismiss")
                    .font(.system(.headline, design: .rounded, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 94, height: 40)
                    .background(dismissButtonBackground, in: Capsule(style: .continuous))
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.defaultAction)
        }
    }

    private var title: String {
        switch job.state {
        case .awaitingApproval:
            "Install Downloaded App?"
        case .installing:
            "Installing \(job.displayName)"
        case .installed:
            "\(job.displayName) Installed"
        case .failed:
            "Install failed"
        }
    }

    private var message: String {
        switch job.state {
        case .awaitingApproval:
            job.sourceURL.lastPathComponent
        case .installing(let step):
            step
        case .installed(_, let cleanup):
            switch cleanup {
            case .trashed: "Downloads Cleaned Up"
            case .kept: "Installer Kept"
            case .failed: "Couldn’t Clean Up Download"
            }
        case .failed(let message):
            message
        }
    }

    private var iconName: String {
        switch job.state {
        case .awaitingApproval:
            "questionmark.app"
        case .installing:
            "arrow.down.circle"
        case .installed:
            "checkmark"
        case .failed:
            "exclamationmark.triangle"
        }
    }

    private var iconColor: Color {
        switch job.state {
        case .awaitingApproval:
            .accentColor
        case .installing:
            .orange
        case .installed:
            .green
        case .failed:
            .red
        }
    }

    private var iconWeight: Font.Weight {
        if case .installed = job.state {
            return .heavy
        }

        return .semibold
    }

    private var isFailed: Bool {
        if case .failed = job.state {
            return true
        }

        return false
    }

    private var passiveIconBackground: Color {
        if colorScheme == .dark {
            Color.black.opacity(0.22)
        } else {
            Color.white.opacity(0.62)
        }
    }

    private var leftButtonBackground: Color {
        if colorScheme == .dark {
            return Color.white.opacity(0.14)
        }

        return Color.white.opacity(0.72)
    }

    private var dismissButtonBackground: Color {
        if colorScheme == .dark {
            return Color.white.opacity(0.14)
        }

        return Color.white.opacity(0.72)
    }

    private var notificationCountdownRingColor: Color {
        if colorScheme == .dark {
            return Color.white.opacity(0.46)
        }

        return Color.black.opacity(0.3)
    }

    private var capsuleStrokeColor: Color {
        if colorScheme == .dark {
            return Color.white.opacity(0.16)
        }

        return Color.white.opacity(0.72)
    }
}

private struct InstallingSpinner: View {
    let size: CGFloat
    @State private var rotation = Angle.degrees(0)

    var body: some View {
        Circle()
            .trim(from: 0.08, to: 0.88)
            .stroke(
                Color.secondary,
                style: StrokeStyle(lineWidth: 2.5, lineCap: .round)
            )
            .frame(width: size * 0.6, height: size * 0.6)
            .rotationEffect(rotation)
            .frame(width: size, height: size)
            .onAppear {
                withAnimation(.linear(duration: 1.25).repeatForever(autoreverses: false)) {
                    rotation = .degrees(360)
                }
            }
    }
}
