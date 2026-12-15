import CoreGraphics
import Foundation

@main
struct NotificationPositionTests {
    static func main() {
        let primary = CGRect(x: 0, y: 48, width: 1440, height: 824)
        let secondary = CGRect(x: -1920, y: -240, width: 1920, height: 1050)
        let moved = CGRect(x: -760, y: 130, width: 400, height: 62)
        let screens = [primary, secondary]

        for position in NotificationPosition.allCases {
            let unchanged = position.panelFrame(
                for: moved, visibleFrames: screens, mainFrame: primary, preservingPosition: true
            )
            precondition(unchanged == moved, "A wake must not move a visible panel")

            let recovered = position.panelFrame(
                for: moved, visibleFrames: [primary], mainFrame: secondary, preservingPosition: true
            )
            let expectedX: CGFloat = switch position {
            case .topLeft: 24
            case .topCenter: 520
            case .topRight: 1016
            }
            precondition(recovered == CGRect(x: expectedX, y: 786, width: 400, height: 62))

            let hidden = position.panelFrame(
                for: moved, visibleFrames: [], mainFrame: nil, preservingPosition: true
            )
            precondition(hidden == nil, "Wait for a real display during wake")
        }

        let position = NotificationPosition.topRight
        let initial = position.panelFrame(
            for: moved, visibleFrames: screens, mainFrame: secondary, preservingPosition: false
        )
        precondition(initial == CGRect(x: -424, y: 724, width: 400, height: 62))

        let clipped = CGRect(x: 1200, y: 410, width: 400, height: 62)
        let narrow = CGRect(x: 100, y: 0, width: 410, height: 400)
        let restored = position.panelFrame(
            for: clipped, visibleFrames: [.zero, narrow], mainFrame: nil, preservingPosition: true
        )
        precondition(restored.map(narrow.contains) == true, "Keep the dismiss and install controls accessible")
        let tiny = CGRect(x: 0, y: 0, width: 320, height: 200)
        let fallback = position.panelFrame(
            for: clipped, visibleFrames: [tiny, secondary], mainFrame: tiny, preservingPosition: true
        )
        precondition(fallback == initial, "Prefer a screen that fits both actions")
        print("Notification position tests passed")
    }
}
