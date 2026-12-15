import CoreGraphics
import Foundation

enum NotificationPosition: String, CaseIterable, Identifiable {
    static let storageKey = "notificationPosition"

    case topLeft
    case topCenter
    case topRight

    var id: String { rawValue }

    var title: String {
        switch self {
        case .topLeft:
            return "Top Left"
        case .topCenter:
            return "Top Center"
        case .topRight:
            return "Top Right"
        }
    }

    // A display can disappear while an approval is waiting. Keep a panel the
    // user moved if both action buttons still fit on a connected screen.
    func panelFrame(
        for current: CGRect, visibleFrames: [CGRect], mainFrame: CGRect?, preservingPosition: Bool
    ) -> CGRect? {
        let screens = visibleFrames.filter { !$0.isEmpty }
        if preservingPosition, screens.contains(where: { $0.contains(current) }) { return current }
        let fitting = screens.filter { $0.width >= current.width && $0.height >= current.height }
        let candidates = fitting.isEmpty ? screens : fitting
        guard let screen = candidates.first(where: { $0 == mainFrame }) ?? candidates.first else { return nil }

        let padding: CGFloat = 24
        let inset = min(padding, max(0, (screen.width - current.width) / 2))
        let x = switch self {
        case .topLeft: screen.minX + inset
        case .topCenter: screen.midX - current.width / 2
        case .topRight: screen.maxX - current.width - inset
        }
        let y = max(screen.minY, screen.maxY - current.height - padding)
        return CGRect(origin: CGPoint(x: x, y: y), size: current.size)
    }
}
