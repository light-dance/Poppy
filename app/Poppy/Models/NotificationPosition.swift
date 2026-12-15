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
        for current: CGRect, preferredSize: CGSize, visibleFrames: [CGRect], mainFrame: CGRect?,
        preservingPosition: Bool
    ) -> CGRect? {
        guard preferredSize.width > 0, preferredSize.height > 0 else { return nil }
        let screens = visibleFrames.filter { !$0.isEmpty }
        func scale(on screen: CGRect) -> CGFloat {
            min(1, screen.width / preferredSize.width, screen.height / preferredSize.height)
        }

        // Prefer full-size controls. If every display is constrained, use the
        // largest scale that keeps the entire prompt on a single display.
        guard let bestScale = screens.map(scale).max() else { return nil }
        let candidates = screens.filter { scale(on: $0) == bestScale }
        guard let screen = candidates.first(where: { $0 == mainFrame }) ?? candidates.first else { return nil }
        let size = CGSize(
            width: min(screen.width, max(1, preferredSize.width * bestScale)),
            height: min(screen.height, max(1, preferredSize.height * bestScale))
        )
        if preservingPosition, current.size == size, candidates.contains(where: { $0.contains(current) }) {
            return current
        }

        let padding: CGFloat = 24
        let inset = min(padding, (screen.width - size.width) / 2)
        let x = switch self {
        case .topLeft: screen.minX + inset
        case .topCenter: screen.midX - size.width / 2
        case .topRight: screen.maxX - size.width - inset
        }
        let y = max(screen.minY, screen.maxY - size.height - padding)
        return CGRect(origin: CGPoint(x: x, y: y), size: size)
    }
}
