import XCTest
import CoreGraphics
import ApplicationServices
@testable import Zcreen

final class WindowManagerTests: XCTestCase {

    func testFallbackOriginClampsOversizedLeftHalfWithinBounds() {
        let targetFrame = CGRect(x: 0, y: 33, width: 753, height: 898)
        let bounds = CGRect(x: 0, y: 33, width: 1512, height: 898)

        let origin = WindowManager.fallbackOrigin(
            actualSize: CGSize(width: 940, height: 897),
            targetFrame: targetFrame,
            bounds: bounds
        )

        XCTAssertEqual(origin.x, 0, accuracy: 0.001)
        XCTAssertEqual(origin.y, 33.5, accuracy: 0.001)
    }

    func testFallbackOriginClampsOversizedRightHalfWithinBounds() {
        let targetFrame = CGRect(x: 759, y: 33, width: 753, height: 898)
        let bounds = CGRect(x: 0, y: 33, width: 1512, height: 898)

        let origin = WindowManager.fallbackOrigin(
            actualSize: CGSize(width: 940, height: 897),
            targetFrame: targetFrame,
            bounds: bounds
        )

        XCTAssertEqual(origin.x, 572, accuracy: 0.001)
        XCTAssertEqual(origin.y, 33.5, accuracy: 0.001)
    }

    func testFallbackOriginKeepsCenteredOriginWhenWindowFitsBounds() {
        let targetFrame = CGRect(x: 100, y: 100, width: 500, height: 400)
        let bounds = CGRect(x: 0, y: 0, width: 800, height: 600)

        let origin = WindowManager.fallbackOrigin(
            actualSize: CGSize(width: 300, height: 200),
            targetFrame: targetFrame,
            bounds: bounds
        )

        XCTAssertEqual(origin.x, 200, accuracy: 0.001)
        XCTAssertEqual(origin.y, 200, accuracy: 0.001)
    }

    func testFallbackOriginPreservesPreviousCenteringWhenBoundsAreUnknown() {
        let targetFrame = CGRect(x: 0, y: 33, width: 753, height: 898)

        let origin = WindowManager.fallbackOrigin(
            actualSize: CGSize(width: 940, height: 897),
            targetFrame: targetFrame,
            bounds: nil
        )

        XCTAssertEqual(origin.x, -93.5, accuracy: 0.001)
        XCTAssertEqual(origin.y, 33.5, accuracy: 0.001)
    }
}

extension WindowManagerTests {
    func testTransferPreservesSizeAndMovesSpanningWindowInsideVisibleFrame() {
        let source = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let target = CGRect(x: 1440, y: 30, width: 1440, height: 820)
        let current = CGRect(x: 1160, y: 50, width: 500, height: 600)
        let frame = WindowManager.frameForTransfer(current, from: source, to: target)
        XCTAssertEqual(frame.size, current.size)
        XCTAssertEqual(frame.maxX, target.maxX)
        XCTAssertTrue(target.contains(frame))
        XCTAssertEqual(WindowManager.frameForTransfer(source, from: source, to: target), target)
    }

    func testExcludedApplicationsSkipInventoryButExplicitPlacementRemainsAvailable() {
        let io = StubAX()
        let manager = WindowManager(ax: io.access)
        manager.excludedApps = { [AppMatcher(bundleId: "a", nameContains: nil)] }
        let inventory = manager.inventoryForApplication(pid: io.pid, bundleId: "a", appName: "A")
        XCTAssertTrue(inventory.windows.isEmpty)
        XCTAssertTrue(inventory.incompleteBundleIds.isEmpty)
        XCTAssertTrue(io.reads.isEmpty)
        XCTAssertEqual(manager.placeWindow(io.window, toFrame: io.frame), .placed(io.frame))
    }

    func testMetadataTimeoutAbortsAppAndBacksOffButUnsupportedSubroleIsOptional() {
        for key in [kAXTitleAttribute, kAXRoleAttribute, kAXSubroleAttribute, kAXMinimizedAttribute] {
            let io = StubAX()
            io.readTimeout = key
            let manager = WindowManager(ax: io.access)
            let inventory = manager.inventoryForApplication(pid: io.pid, bundleId: "a", appName: "A")
            XCTAssertTrue(inventory.windows.isEmpty)
            XCTAssertEqual(inventory.incompleteBundleIds, ["a"])
            XCTAssertEqual(io.reads.last, key)
            let calls = io.reads
            _ = manager.inventoryForApplication(pid: io.pid, bundleId: "a", appName: "A")
            XCTAssertEqual(io.reads, calls)
        }
        let io = StubAX()
        let manager = WindowManager(ax: io.access)
        let inventory = manager.inventoryForApplication(pid: io.pid, bundleId: "a", appName: "A")
        XCTAssertTrue(inventory.incompleteBundleIds.isEmpty)
        XCTAssertEqual(inventory.windows.count, 1)
        XCTAssertNil(inventory.windows.first?.subrole)
    }

    func testWriteTimeoutStopsFurtherRequestsExceptForEnhancedUIRestoration() {
        let io = StubAX()
        io.enhanced = true
        io.writeTimeout = kAXPositionAttribute
        let manager = WindowManager(ax: io.access)
        let result = manager.placeWindow(io.window, toFrame: io.frame)
        XCTAssertEqual(result, .failed)
        XCTAssertEqual(io.writes, ["AXEnhancedUserInterface", kAXSizeAttribute, kAXPositionAttribute, "AXEnhancedUserInterface"])
        XCTAssertEqual(io.reads, ["AXEnhancedUserInterface"])
        XCTAssertTrue(manager.isBackingOff(io.pid))
        XCTAssertNil(manager.frame(of: io.window))
        XCTAssertEqual(io.reads.count, 1)
    }

    func testUndoRequiresReadableNonMinimizedStateAndRespectsBackoff() {
        let io = StubAX()
        let manager = WindowManager(ax: io.access)
        XCTAssertFalse(manager.isAvailableForUndo(io.window), "Unknown minimization state")
        io.minimized = true
        XCTAssertFalse(manager.isAvailableForUndo(io.window))
        io.minimized = false
        XCTAssertTrue(manager.isAvailableForUndo(io.window))
        io.readTimeout = kAXMinimizedAttribute
        XCTAssertFalse(manager.isAvailableForUndo(io.window))
        let reads = io.reads
        XCTAssertFalse(manager.isAvailableForUndo(io.window))
        XCTAssertEqual(io.reads, reads)
        XCTAssertTrue(io.writes.isEmpty)
    }

    func testUndoReadbackUsesConstrainedFrameAndStopsOnTimeout() {
        let io = StubAX()
        let manager = WindowManager(ax: io.access)
        let requested = io.frame.insetBy(dx: 50, dy: 50)
        XCTAssertEqual(manager.moveAndReadBack(io.window, toFrame: requested), io.frame)
        io.writeTimeout = kAXPositionAttribute
        io.reads = []
        XCTAssertNil(manager.moveAndReadBack(io.window, toFrame: requested))
        XCTAssertEqual(io.reads, ["AXEnhancedUserInterface"])
    }

    func testPlacementDistinguishesReadbackFromRequest() {
        let io = StubAX()
        let manager = WindowManager(ax: io.access)
        XCTAssertEqual(manager.placeWindow(io.window, toFrame: io.frame), .placed(io.frame))
        XCTAssertEqual(manager.placeWindow(io.window, toFrame: io.frame.insetBy(dx: 50, dy: 50)), .constrained(io.frame))
        XCTAssertEqual(manager.placeWindow(io.window, toFrame: io.frame.offsetBy(dx: 150, dy: 0)), .failed)
        io.readTimeout = kAXPositionAttribute
        XCTAssertEqual(manager.placeWindow(io.window, toFrame: io.frame), .unconfirmed)
        XCTAssertTrue(manager.isBackingOff(io.pid))
    }
}

private final class StubAX {
    let pid: pid_t = 98765
    lazy var window = AXUIElementCreateApplication(pid)
    let frame = CGRect(x: 0, y: 30, width: 800, height: 600)
    var reads = [String]()
    var writes = [String]()
    var readTimeout: String?
    var writeTimeout: String?
    var enhanced = false
    var minimized: Bool?

    var access: WindowManager.AXAccess {
        WindowManager.AXAccess(read: { [self] _, attribute in
            let key = attribute as String
            reads.append(key)
            if key == readTimeout { return (.cannotComplete, nil) }
            var origin = frame.origin
            var size = frame.size
            switch key {
            case "AXEnhancedUserInterface": return (.success, enhanced as NSNumber)
            case kAXMinimizedAttribute:
                guard let minimized else { return (.attributeUnsupported, nil) }
                return (.success, minimized as NSNumber)
            case kAXWindowsAttribute: return (.success, [window] as NSArray)
            case kAXPositionAttribute: return (.success, AXValueCreate(.cgPoint, &origin))
            case kAXSizeAttribute: return (.success, AXValueCreate(.cgSize, &size))
            default: return (.attributeUnsupported, nil)
            }
        }, write: { [self] _, attribute, _ in
            let key = attribute as String
            writes.append(key)
            return key == writeTimeout ? .cannotComplete : .success
        })
    }
}
