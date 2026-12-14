import ApplicationServices
import Foundation

/// One in-memory action, keyed by live AX identities. Never rediscover windows by title.
struct LayoutUndo {
    private struct Move {
        let window: AXUIElement
        let before: CGRect
        var after: CGRect
    }

    let topology: String
    private var moves: [Move] = []
    var isEmpty: Bool { moves.isEmpty }

    init(topology: String) {
        self.topology = topology
    }

    mutating func record(_ window: AXUIElement, from before: CGRect, to after: CGRect) {
        if let index = moves.firstIndex(where: { CFEqual($0.window, window) }) {
            moves[index].after = after
        } else if !before.isClose(to: after, tolerance: Constants.Restore.inPlaceTolerance) {
            moves.append(Move(window: window, before: before, after: after))
        }
    }

    func revert(using manager: WindowManager, currentTopology: String,
                onReverted: (AXUIElement) -> Void) -> (restored: Int, skipped: Int) {
        guard currentTopology == topology else { return (0, moves.count) }
        var restored = 0
        for move in moves.reversed() {
            // Ignore closed windows and any placement the user has changed since.
            guard let current = manager.frame(of: move.window),
                  current.isClose(to: move.after, tolerance: Constants.Restore.driftTolerance) else { continue }
            manager.moveWindow(move.window, toFrame: move.before)
            guard let actual = manager.frame(of: move.window),
                  actual.isClose(to: move.before, tolerance: Constants.Restore.driftTolerance) else { continue }
            onReverted(move.window)
            restored += 1
        }
        return (restored, moves.count - restored)
    }
}
