import ApplicationServices
import XCTest
@testable import Zcreen

final class LayoutUndoTests: XCTestCase {
    private let original = CGRect(x: 20, y: 50, width: 500, height: 400)
    private let placed = CGRect(x: 100, y: 100, width: 740, height: 600)

    func testMultiWindowUndoSkipsMinimizedMovedAndClosedWithoutTouchingSiblings() {
        let manager = UndoWindowManager()
        let windows = (1...5).map { AXUIElementCreateApplication(pid_t(71_000 + $0)) }
        var undo = LayoutUndo(topology: "desk")
        for window in windows {
            undo.record(window, from: original, to: placed)
            manager.frames[window] = placed
        }
        manager.unavailable.insert(windows[1])
        manager.frames[windows[2]] = placed.offsetBy(dx: 3, dy: 0)
        manager.frames[windows[3]] = nil
        var confirmed: [AXUIElement] = []

        let result = undo.revert(using: manager, currentTopology: "desk") { confirmed.append($0) }

        XCTAssertEqual(result.restored, 2)
        XCTAssertEqual(result.skipped, 3)
        XCTAssertEqual(manager.writes, [windows[4], windows[0]])
        XCTAssertEqual(confirmed, manager.writes)
        XCTAssertEqual(manager.frames[windows[0]], original)
        XCTAssertEqual(manager.frames[windows[4]], original)
        XCTAssertFalse(manager.reads.contains(windows[1]))
    }

    func testRevertingSmallMoveCannotClaimSuccessOnRejectedWrite() {
        let manager = UndoWindowManager()
        let window = AXUIElementCreateApplication(71_011)
        let adjusted = original.offsetBy(dx: 6, dy: 0)
        manager.frames[window] = adjusted
        manager.rejectWrites = true
        var undo = LayoutUndo(topology: "desk")
        undo.record(window, from: original, to: adjusted)

        let result = undo.revert(using: manager, currentTopology: "desk") { _ in XCTFail() }

        XCTAssertEqual(result.restored, 0)
        XCTAssertEqual(result.skipped, 1)
        XCTAssertEqual(manager.writes, [window])
    }

    func testNetZeroChangesAreRemovedWithoutLosingOtherWindows() {
        let manager = UndoWindowManager()
        let a = AXUIElementCreateApplication(71_021)
        let b = AXUIElementCreateApplication(71_022)
        var undo = LayoutUndo(topology: "desk")
        undo.record(a, from: original, to: placed)
        undo.record(b, from: original, to: placed)
        undo.record(a, from: placed, to: original)
        manager.frames[b] = placed
        let result = undo.revert(using: manager, currentTopology: "desk") { _ in }
        XCTAssertEqual(result.restored, 1)
        XCTAssertEqual(result.skipped, 0)
        XCTAssertEqual(manager.writes, [b])
        undo.record(b, from: placed, to: original)
        XCTAssertTrue(undo.isEmpty)
    }

    func testExpiredTopologySkipsEvenTheRead() {
        let manager = UndoWindowManager()
        let window = AXUIElementCreateApplication(71_031)
        var undo = LayoutUndo(topology: "before")
        undo.record(window, from: original, to: placed)
        let result = undo.revert(using: manager, currentTopology: "after") { _ in XCTFail() }
        XCTAssertEqual(result.skipped, 1)
        XCTAssertTrue(manager.availabilityChecks.isEmpty)
        XCTAssertTrue(manager.reads.isEmpty)
        XCTAssertTrue(manager.writes.isEmpty)
    }

    func testConstrainedSnapUsesReadBackAndRestoresBeforeDrag() {
        let manager = UndoWindowManager()
        let window = AXUIElementCreateApplication(71_041)
        let controller = SnapBarController(windowManager: manager, shouldStartPolling: false)
        var undo = LayoutUndo(topology: "desk")
        controller.onUserSnap = { element, before, after in
            guard let before else { return XCTFail("Missing original frame") }
            undo.record(element, from: before, to: after)
        }
        manager.snapFrame = placed.insetBy(dx: -60, dy: 0)
        controller.commitSnap(window: window, original: original, target: placed, bounds: .infinite)
        XCTAssertEqual(manager.frames[window], manager.snapFrame)
        XCTAssertEqual(undo.revert(using: manager, currentTopology: "desk") { _ in }.restored, 1)
        XCTAssertEqual(manager.frames[window], original)
    }
}

private final class UndoWindowManager: WindowManager {
    var frames: [AXUIElement: CGRect] = [:]
    var unavailable = Set<AXUIElement>()
    var reads: [AXUIElement] = []
    var writes: [AXUIElement] = []
    var availabilityChecks: [AXUIElement] = []
    var rejectWrites = false
    var snapFrame: CGRect?

    override func isAvailableForUndo(_ window: AXUIElement) -> Bool {
        availabilityChecks.append(window)
        return !unavailable.contains(window)
    }

    override func frame(of window: AXUIElement) -> CGRect? {
        reads.append(window)
        return frames[window]
    }

    override func moveWindow(_ window: AXUIElement, toFrame frame: CGRect, constrainedTo bounds: CGRect?) {
        writes.append(window)
        if !rejectWrites { frames[window] = frame }
    }

    override func placeWindow(_ window: AXUIElement, toFrame frame: CGRect, constrainedTo bounds: CGRect?) -> Placement {
        guard let snapFrame else { return .failed }
        frames[window] = snapFrame
        return .constrained(snapFrame)
    }
}
