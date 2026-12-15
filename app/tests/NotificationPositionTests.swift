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
                for: moved, preferredSize: moved.size, visibleFrames: screens,
                mainFrame: primary, preservingPosition: true
            )
            precondition(unchanged == moved, "A wake must not move a visible panel")

            let recovered = position.panelFrame(
                for: moved, preferredSize: moved.size, visibleFrames: [primary],
                mainFrame: secondary, preservingPosition: true
            )
            let expectedX: CGFloat = switch position {
            case .topLeft: 24
            case .topCenter: 520
            case .topRight: 1016
            }
            precondition(recovered == CGRect(x: expectedX, y: 786, width: 400, height: 62))

            let hidden = position.panelFrame(
                for: moved, preferredSize: moved.size, visibleFrames: [],
                mainFrame: nil, preservingPosition: true
            )
            precondition(hidden == nil, "Wait for a real display during wake")

            let narrow = CGRect(x: -320, y: 64, width: 320, height: 200)
            let tiny = CGRect(x: 0, y: 0, width: 100, height: 120)
            guard let reduced = position.panelFrame(
                for: moved, preferredSize: moved.size, visibleFrames: [tiny, narrow],
                mainFrame: tiny, preservingPosition: true
            ) else { preconditionFailure("A small screen must not hide a prompt") }
            precondition(narrow.contains(reduced) && reduced.width == narrow.width)
            precondition(reduced.height == moved.height * (reduced.width / moved.width))

            let shifted = reduced.offsetBy(dx: 0, dy: -40)
            let unchangedSmall = position.panelFrame(
                for: shifted, preferredSize: moved.size, visibleFrames: [narrow],
                mainFrame: narrow, preservingPosition: true
            )
            precondition(unchangedSmall == shifted, "Keep user positioning on a constrained display")

            let enlarged = position.panelFrame(
                for: reduced, preferredSize: moved.size, visibleFrames: [narrow, primary],
                mainFrame: narrow, preservingPosition: true
            )
            precondition(enlarged == recovered, "A reconnected display should restore the preferred size")

            let smallest = CGRect(x: 0, y: 0, width: 1, height: 1)
            let minimum = position.panelFrame(
                for: moved, preferredSize: moved.size, visibleFrames: [smallest],
                mainFrame: nil, preservingPosition: true
            )
            precondition(minimum == smallest, "Avoid rounding a transitional frame down to zero")

            let short = CGRect(x: 0, y: -40, width: 500, height: 31)
            let compressed = position.panelFrame(
                for: moved, preferredSize: moved.size, visibleFrames: [short],
                mainFrame: short, preservingPosition: false
            )
            precondition(compressed.map(short.contains) == true && compressed?.width == 200)
        }

        let position = NotificationPosition.topRight
        let initial = position.panelFrame(
            for: moved, preferredSize: moved.size, visibleFrames: screens,
            mainFrame: secondary, preservingPosition: false
        )
        precondition(initial == CGRect(x: -424, y: 724, width: 400, height: 62))

        let clipped = CGRect(x: 1200, y: 410, width: 400, height: 62)
        let narrow = CGRect(x: 100, y: 0, width: 410, height: 400)
        let restored = position.panelFrame(
            for: clipped, preferredSize: clipped.size, visibleFrames: [.zero, narrow],
            mainFrame: nil, preservingPosition: true
        )
        precondition(restored.map(narrow.contains) == true, "Keep the dismiss and install controls accessible")
        let tiny = CGRect(x: 0, y: 0, width: 320, height: 200)
        let fallback = position.panelFrame(
            for: clipped, preferredSize: clipped.size, visibleFrames: [tiny, secondary],
            mainFrame: tiny, preservingPosition: true
        )
        precondition(fallback == initial, "Prefer a screen that fits both actions")
        print("Notification position tests passed")
    }
}
