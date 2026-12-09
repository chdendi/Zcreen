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
