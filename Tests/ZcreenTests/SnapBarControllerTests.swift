import XCTest
import Cocoa
import ApplicationServices
@testable import Zcreen

final class SnapBarControllerTests: XCTestCase {

    func testIdleDoesNotStartPollingTimerAndRegistersGlobalMonitor() {
        var registerCount = 0
        var removeCount = 0
        let token = NSObject()

        var controller: SnapBarController? = SnapBarController(
            windowManager: WindowManager(),
            shouldStartPolling: true,
            isAccessibilityTrusted: { true },
            addGlobalMonitor: { mask, _ in
                registerCount += 1
                XCTAssertTrue(mask.contains(.leftMouseDown))
                XCTAssertTrue(mask.contains(.leftMouseUp))
                return token
            },
            removeGlobalMonitor: { removed in
                XCTAssertTrue((removed as AnyObject) === token)
                removeCount += 1
            }
        )

        XCTAssertEqual(registerCount, 1)
        XCTAssertTrue(controller?.hasGlobalMonitorForTesting == true)
        XCTAssertFalse(controller?.isPollingActiveForTesting == true)

        controller = nil
        XCTAssertEqual(removeCount, 1)
    }

    func testMouseDownStartsDragPollingAndMouseUpStopsIt() {
        var mouseIsDown = true
        let controller = SnapBarController(
            windowManager: WindowManager(),
            shouldStartPolling: true,
            isAccessibilityTrusted: { true },
            isLeftMouseDown: { mouseIsDown },
            mouseLocation: { NSPoint(x: 100, y: 100) },
            dragTargetResolver: { _ in nil },
            addGlobalMonitor: { _, _ in NSObject() },
            removeGlobalMonitor: { _ in }
        )

        XCTAssertFalse(controller.isPollingActiveForTesting)

        controller.handleMouseDownForTesting(NSPoint(x: 100, y: 100))
        XCTAssertTrue(controller.isPollingActiveForTesting)

        mouseIsDown = false
        controller.handleMouseUpForTesting(NSPoint(x: 100, y: 100))
        XCTAssertFalse(controller.isPollingActiveForTesting)
    }

    func testTrackingTimeoutStopsDragPolling() {
        let controller = SnapBarController(
            windowManager: WindowManager(),
            shouldStartPolling: true,
            isAccessibilityTrusted: { true },
            isLeftMouseDown: { true },
            mouseLocation: { NSPoint(x: 100, y: 100) },
            dragTargetResolver: { _ in nil },
            addGlobalMonitor: { _, _ in NSObject() },
            removeGlobalMonitor: { _ in }
        )

        controller.handleMouseDownForTesting(NSPoint(x: 100, y: 100))
        XCTAssertTrue(controller.isPollingActiveForTesting)

        for _ in 0..<Constants.SnapBar.trackingTimeoutTicks {
            controller.pollDragTickForTesting()
        }

        XCTAssertFalse(controller.isPollingActiveForTesting)
    }

    func testDisablingRemovesGlobalMonitorAndStopsActivePolling() {
        var registerCount = 0
        var removeCount = 0

        let controller = SnapBarController(
            windowManager: WindowManager(),
            shouldStartPolling: true,
            isAccessibilityTrusted: { true },
            isLeftMouseDown: { true },
            mouseLocation: { NSPoint(x: 100, y: 100) },
            dragTargetResolver: { _ in nil },
            addGlobalMonitor: { _, _ in
                registerCount += 1
                return NSObject()
            },
            removeGlobalMonitor: { _ in
                removeCount += 1
            }
        )

        controller.handleMouseDownForTesting(NSPoint(x: 100, y: 100))
        XCTAssertTrue(controller.isPollingActiveForTesting)

        controller.isEnabled = false
        XCTAssertFalse(controller.hasGlobalMonitorForTesting)
        XCTAssertFalse(controller.isPollingActiveForTesting)
        XCTAssertEqual(removeCount, 1)

        controller.isEnabled = true
        XCTAssertTrue(controller.hasGlobalMonitorForTesting)
        XCTAssertFalse(controller.isPollingActiveForTesting)
        XCTAssertEqual(registerCount, 2)
    }

    func testUntrustedAccessibilityDoesNotStartPollingOnMouseDown() {
        let controller = SnapBarController(
            windowManager: WindowManager(),
            shouldStartPolling: true,
            isAccessibilityTrusted: { false },
            addGlobalMonitor: { _, _ in NSObject() },
            removeGlobalMonitor: { _ in }
        )

        controller.handleMouseDownForTesting(NSPoint(x: 100, y: 100))
        XCTAssertFalse(controller.isPollingActiveForTesting)
    }

    func testMissingScreenDuringDragAbortsCleanlyWithoutCrashing() {
        var currentMouse = NSPoint(x: 100, y: 100)
        let dummyWindow = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)

        let controller = SnapBarController(
            windowManager: WindowManager(),
            shouldStartPolling: true,
            isAccessibilityTrusted: { true },
            isLeftMouseDown: { true },
            mouseLocation: { currentMouse },
            screenProvider: { _ in nil },
            dragTargetResolver: { _ in
                SnapBarController.DragTarget(window: dummyWindow, inTitleBar: true)
            },
            addGlobalMonitor: { _, _ in NSObject() },
            removeGlobalMonitor: { _ in }
        )

        controller.handleMouseDownForTesting(currentMouse)
        XCTAssertTrue(controller.isPollingActiveForTesting)

        currentMouse = NSPoint(x: 100 + Constants.SnapBar.dragThreshold + 20, y: 100)
        controller.pollDragTickForTesting()

        XCTAssertFalse(controller.isSnappingForTesting)
        XCTAssertFalse(controller.isPollingActiveForTesting)
    }
}

extension SnapBarControllerTests {
    func testContentDragCannotAcquireAnotherWindow() {
        let a = AXUIElementCreateApplication(901)
        let b = AXUIElementCreateApplication(902)
        var points = [NSPoint]()
        let controller = SnapBarController(
            windowManager: WindowManager(), shouldStartPolling: false, isAccessibilityTrusted: { true },
            isLeftMouseDown: { true }, mouseLocation: { NSPoint(x: 300, y: 400) },
            screenProvider: { _ in XCTFail("Content drag started snapping"); return nil },
            dragTargetResolver: { point in
                points.append(point)
                return point.x < 200 ? .init(window: a, inTitleBar: false) : .init(window: b, inTitleBar: true)
            })
        controller.handleMouseDownForTesting(.zero)
        for _ in 0..<Constants.SnapBar.trackingTimeoutTicks { controller.pollDragTickForTesting() }
        XCTAssertEqual(points, [.zero])
    }

    func testUnresolvedMouseDownRetriesOnlyAtOriginalLocationAndCancels() {
        var points = [NSPoint]()
        let controller = SnapBarController(
            windowManager: WindowManager(), shouldStartPolling: true, isAccessibilityTrusted: { true },
            isLeftMouseDown: { true }, mouseLocation: { NSPoint(x: 300, y: 400) },
            dragTargetResolver: { point in points.append(point); return nil },
            addGlobalMonitor: { _, _ in NSObject() }, removeGlobalMonitor: { _ in })
        controller.handleMouseDownForTesting(.zero)
        for _ in 0..<Constants.SnapBar.targetResolveRetryTicks { controller.pollDragTickForTesting() }
        XCTAssertEqual(points, [.zero, .zero])
        controller.cancelDrag()
        XCTAssertFalse(controller.isPollingActiveForTesting)
        XCTAssertFalse(controller.isSnappingForTesting)
    }

    func testToolbarClickRequiresWindowMotionInDragDirection() {
        let frame = CGRect(x: 10, y: 30, width: 400, height: 300)
        let mouse = NSPoint(x: 0, y: 80)
        for (dy, expected) in [(0.0, false), (20.0, false), (-20.0, true)] {
            XCTAssertEqual(SnapBarController.windowFollowedPointer(
                from: frame, to: frame.offsetBy(dx: 0, dy: dy), down: .zero, at: mouse), expected)
        }
    }

    func testReleaseUsesFreshZoneAndDoesNotPublishRedundantHighlight() {
        let state = SnapBarState(groups: [.full, .paddedFull])
        let frame = CGRect(x: 0, y: 0, width: 202, height: 108)
        var changes = 0
        let token = state.objectWillChange.sink { changes += 1 }
        defer { token.cancel() }
        for _ in 0..<60 { state.select(state.hitTest(NSPoint(x: 56, y: 66), in: frame)) }
        XCTAssertEqual(changes, 1)
        XCTAssertEqual(state.highlightedPreset?.id, "full")
        XCTAssertNil(state.preset(at: state.hitTest(NSPoint(x: 56, y: -2), in: frame)))
        XCTAssertEqual(state.preset(at: state.hitTest(NSPoint(x: 146, y: 66), in: frame))?.id, "padded-full")
        XCTAssertEqual(state.preset(at: state.hitTest(NSPoint(x: 56, y: 27), in: frame))?.id, "full")
        XCTAssertEqual(state.preset(at: state.hitTest(NSPoint(x: 92, y: 66), in: frame))?.id, "full")
        XCTAssertEqual(state.preset(at: state.hitTest(NSPoint(x: 20, y: 66), in: frame))?.id, "full")
    }

    func testZoneCentersAndTileEdges() {
        for group in [PresetGroup.halves, .halvesVertical, .thirds, .thirdsVertical, .quarters] {
            let state = SnapBarState(groups: [group])
            let frame = CGRect(x: -500, y: 100, width: group.iconWidth + 44, height: group.iconHeight + 60)
            for zone in group.zones {
                let pt = NSPoint(x: frame.minX + 22 + group.iconWidth * zone.hitRect.midX,
                                 y: frame.maxY - 18 - group.iconHeight * zone.hitRect.midY)
                XCTAssertEqual(state.preset(at: state.hitTest(pt, in: frame)), zone.preset)
            }
        }
        let visible = CGRect(x: 0, y: 30, width: 1440, height: 900)
        XCTAssertEqual(PresetGroup.paddedFull.zones[0].preset.frame(for: visible),
                       CGRect(x: 144, y: 120, width: 1152, height: 720))
        let tiles = PresetGroup.halves.zones.map { $0.preset.frame(for: visible) }
        XCTAssertEqual(tiles[1].minX - tiles[0].maxX, 6)
    }

    func testOnlyConfirmedSnapPublishesUndoAndSchedulesSave() {
        let manager = SnapPlacementManager()
        let controller = SnapBarController(windowManager: manager, shouldStartPolling: false)
        let window = AXUIElementCreateApplication(901)
        let before = CGRect(x: 75, y: 50, width: 640, height: 480)
        let target = CGRect(x: 10, y: 30, width: 500, height: 400)
        let adjusted = CGRect(x: 0, y: 30, width: 520, height: 400)
        var received = [CGRect]()
        let saved = expectation(description: "Only a confirmed move schedules a save")
        saved.assertForOverFulfill = true
        controller.onSnap = { saved.fulfill() }
        controller.onUserSnap = { element, original, actual in
            XCTAssertTrue(CFEqual(element, window))
            XCTAssertEqual(original, before)
            received.append(actual)
        }
        for result in [WindowManager.Placement.failed, .unconfirmed, .constrained(adjusted)] {
            manager.result = result
            controller.commitSnap(window: window, original: before, target: target, bounds: target)
        }
        XCTAssertEqual(received, [adjusted])
        withExtendedLifetime(controller) { wait(for: [saved], timeout: 2) }
    }
}

private final class SnapPlacementManager: WindowManager {
    var result: Placement = .failed
    override func placeWindow(_ window: AXUIElement, toFrame frame: CGRect, constrainedTo bounds: CGRect?) -> Placement {
        result
    }
}
