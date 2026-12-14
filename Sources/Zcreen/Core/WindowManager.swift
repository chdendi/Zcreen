import Cocoa
import ApplicationServices

class WindowManager {
    private let screenFramesProvider: () -> [CGRect]
    /// Apps whose AX calls recently timed out, skipped until the stored date so one hung
    /// app does not stall every enumeration on the main thread.
    private var unresponsiveUntil: [pid_t: Date] = [:]

    struct AXAccess {
        var read: (AXUIElement, CFString) -> (AXError, CFTypeRef?) = { element, key in
            var value: CFTypeRef?
            let error = AXUIElementCopyAttributeValue(element, key, &value)
            return (error, value)
        }
        var write: (AXUIElement, CFString, CFTypeRef) -> AXError = AXUIElementSetAttributeValue
    }

    private let ax: AXAccess
    /// Restrict automatic inventory only. Explicit manual Snap and Undo still address their window.
    var excludedApps: () -> [AppMatcher] = { [] }

    init(screenFramesProvider: @escaping () -> [CGRect] = { NSScreen.screens.map(\.frame) },
         ax: AXAccess = AXAccess()) {
        self.screenFramesProvider = screenFramesProvider
        self.ax = ax
    }

    struct WindowInfo {
        let pid: pid_t
        let bundleId: String?
        let appName: String
        let title: String?
        let role: String?
        let subrole: String?
        let isMinimized: Bool
        let frame: CGRect
        let axWindow: AXUIElement
    }

    struct Inventory {
        var windows: [WindowInfo]
        var incompleteBundleIds: Set<String> = []
    }

    func getWindowInventory() -> Inventory {
        guard AccessibilityHelper.isTrusted else {
            Log.window.warning("Accessibility not trusted, cannot enumerate windows")
            return Inventory(windows: [])
        }
        return enumerateWindows { _ in true }
    }

    /// Windows of the given apps only (an empty bundle ID stands for apps without one).
    /// Restore paths use this so apps absent from the snapshot are never queried.
    func getWindows(bundleIds: Set<String>) -> [WindowInfo] {
        guard !bundleIds.isEmpty, AccessibilityHelper.isTrusted else { return [] }
        return enumerateWindows { bundleIds.contains($0.bundleIdentifier ?? "") }.windows
    }

    private func enumerateWindows(including include: (NSRunningApplication) -> Bool) -> Inventory {
        var result: [WindowInfo] = []
        var incompleteBundleIds = Set<String>()
        let now = Date()
        unresponsiveUntil = unresponsiveUntil.filter { $0.value > now }

        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular && include(app) {
            let inventory = inventoryForApplication(pid: app.processIdentifier, bundleId: app.bundleIdentifier,
                                                    appName: app.localizedName ?? "Unknown")
            result += inventory.windows
            incompleteBundleIds.formUnion(inventory.incompleteBundleIds)
        }
        return Inventory(windows: result, incompleteBundleIds: incompleteBundleIds)
    }

    func inventoryForApplication(pid: pid_t, bundleId: String?, appName: String) -> Inventory {
        var result = Inventory(windows: [])
        if excludedApps().contains(where: { $0.matches(bundleId: bundleId, appName: appName) }) { return result }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, Constants.Accessibility.messagingTimeout)
        guard let windows = (try? read(app, kAXWindowsAttribute, pid: pid)) as? [AXUIElement] else {
            result.incompleteBundleIds.insert(bundleId ?? "")
            return result
        }
        for window in windows {
            AXUIElementSetMessagingTimeout(window, Constants.Accessibility.messagingTimeout)
            do {
                let frame = try readFrame(window, pid: pid)
                // Missing optional metadata is normal. Failed messaging must not turn a
                // dialog or minimized window into a valid, fully captured one.
                let title = try read(window, kAXTitleAttribute, pid: pid) as? String
                let role = try read(window, kAXRoleAttribute, pid: pid) as? String
                let subrole = try read(window, kAXSubroleAttribute, pid: pid) as? String
                let minimized = try read(window, kAXMinimizedAttribute, pid: pid) as? Bool
                result.windows.append(WindowInfo(pid: pid, bundleId: bundleId, appName: appName,
                    title: title, role: role, subrole: subrole, isMinimized: minimized ?? false,
                    frame: frame, axWindow: window))
            } catch {
                result.incompleteBundleIds.insert(bundleId ?? "")
                if isBackingOff(pid) { break }
            }
        }
        return result
    }

    func isBackingOff(_ pid: pid_t) -> Bool {
        guard let deadline = unresponsiveUntil[pid] else { return false }
        return deadline > Date()
    }

    private func noteTimeout(pid: pid_t) {
        unresponsiveUntil[pid] = Date().addingTimeInterval(Constants.Accessibility.unresponsiveBackoff)
        Log.window.warning("AX timed out for pid \(pid); skipping it for \(Int(Constants.Accessibility.unresponsiveBackoff))s")
    }

    private enum ReadError: Error { case unavailable }

    func read(_ element: AXUIElement, _ key: String, pid: pid_t) throws -> CFTypeRef? {
        guard !isBackingOff(pid) else { throw ReadError.unavailable }
        let (error, value) = ax.read(element, key as CFString)
        switch error {
        case .success: return value
        case .attributeUnsupported, .noValue, .notImplemented: return nil
        default:
            if error == .cannotComplete { noteTimeout(pid: pid) }
            throw ReadError.unavailable
        }
    }

    private func readFrame(_ window: AXUIElement, pid: pid_t) throws -> CGRect {
        var position = CGPoint.zero
        var size = CGSize.zero
        guard let point = try read(window, kAXPositionAttribute, pid: pid),
              CFGetTypeID(point) == AXValueGetTypeID(),
              AXValueGetValue(point as! AXValue, .cgPoint, &position),
              let dimensions = try read(window, kAXSizeAttribute, pid: pid),
              CFGetTypeID(dimensions) == AXValueGetTypeID(),
              AXValueGetValue(dimensions as! AXValue, .cgSize, &size)
        else { throw ReadError.unavailable }
        return CGRect(origin: position, size: size)
    }

    func frame(of window: AXUIElement) -> CGRect? {
        var pid: pid_t = 0
        guard AXUIElementGetPid(window, &pid) == .success else { return nil }
        return try? readFrame(window, pid: pid)
    }

    /// Undo addresses an existing AX element directly, so it bypasses inventory filters.
    /// If the window has closed, is minimized or cannot be queried, leave it alone.
    func isAvailableForUndo(_ window: AXUIElement) -> Bool {
        var pid: pid_t = 0
        guard AXUIElementGetPid(window, &pid) == .success, pid > 0,
              let minimized = try? read(window, kAXMinimizedAttribute, pid: pid) as? Bool else { return false }
        return !minimized
    }

    func getWindows(bundleId: String) -> [WindowInfo] {
        guard AccessibilityHelper.isTrusted else { return [] }
        return enumerateWindows { $0.bundleIdentifier == bundleId }.windows
    }

    func getAllWindows(filter: WindowFilter) -> [WindowInfo] {
        getWindowInventory().windows.filter(filter.allows(window:))
    }

    func getWindows(bundleIds: Set<String>, filter: WindowFilter) -> [WindowInfo] {
        getWindows(bundleIds: bundleIds).filter(filter.allows(window:))
    }

    func getWindows(bundleId: String, filter: WindowFilter) -> [WindowInfo] {
        getWindows(bundleId: bundleId).filter(filter.allows(window:))
    }

    enum Placement: Equatable {
        case placed(CGRect)
        case constrained(CGRect)
        case failed
        case unconfirmed
    }

    /// Record the observed result, including a constrained size, never the requested frame.
    /// A timed-out operation already placed this PID in backoff, so frame(of:) won't retry it.
    func moveAndReadBack(_ window: AXUIElement, toFrame frame: CGRect) -> CGRect? {
        moveWindow(window, toFrame: frame)
        return self.frame(of: window)
    }

    func moveWindow(_ window: AXUIElement, toFrame frame: CGRect) {
        moveWindow(window, toFrame: frame, constrainedTo: nil)
    }

    func moveWindow(_ window: AXUIElement, toFrame frame: CGRect, constrainedTo bounds: CGRect?) {
        _ = placeWindow(window, toFrame: frame, constrainedTo: bounds)
    }

    /// A successful AX write is only a request. Snap and Undo act on the read-back.
    func placeWindow(_ window: AXUIElement, toFrame frame: CGRect, constrainedTo bounds: CGRect? = nil) -> Placement {
        var pid: pid_t = 0
        guard AXUIElementGetPid(window, &pid) == .success, pid > 0, !isBackingOff(pid),
              frame.width > 0, frame.height > 0,
              [frame.minX, frame.minY, frame.width, frame.height].allSatisfy(\.isFinite)
        else { return .failed }

        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, Constants.Accessibility.messagingTimeout)
        let enhanced = "AXEnhancedUserInterface"
        var restoreEnhanced = false
        defer {
            // Even after a timeout, undo our temporary change to the app's accessibility mode.
            if restoreEnhanced {
                let error = ax.write(app, enhanced as CFString, kCFBooleanTrue)
                if error == .cannotComplete { noteTimeout(pid: pid) }
                if error != .success { Log.window.warning("Could not restore AX enhanced UI for pid \(pid)") }
            }
        }

        var wrotePosition = false
        func write(_ key: String, _ value: AXValue?) throws {
            guard let value else { throw ReadError.unavailable }
            let error = ax.write(window, key as CFString, value)
            if error == .success {
                if key == kAXPositionAttribute { wrotePosition = true }
                return
            }
            if error == .cannotComplete { noteTimeout(pid: pid) }
            // Fixed-size windows may still move. A failed position write isn't recoverable.
            if key == kAXSizeAttribute, error == .attributeUnsupported || error == .failure { return }
            throw ReadError.unavailable
        }
        func position(_ point: CGPoint) throws {
            var point = point
            try write(kAXPositionAttribute, AXValueCreate(.cgPoint, &point))
        }
        func resize() throws {
            var size = frame.size
            try write(kAXSizeAttribute, AXValueCreate(.cgSize, &size))
        }

        do {
            // Some applications reject this optional, nonstandard attribute altogether.
            let enhancedUI = try? read(app, enhanced, pid: pid)
            guard !isBackingOff(pid) else { return .failed }
            if (enhancedUI as? Bool) == true {
                let error = ax.write(app, enhanced as CFString, kCFBooleanFalse)
                if error == .cannotComplete {
                    noteTimeout(pid: pid)
                    return .failed
                }
                restoreEnhanced = error == .success
            }

            // Some apps reset position on resize. End each pass with position and only
            // repeat when the previous read-back still deviates from the target.
            try resize()
            try position(frame.origin)
            var actual = try readFrame(window, pid: pid)
            if !actual.isClose(to: frame, tolerance: 5) {
                try position(frame.origin)
                try resize()
                try position(frame.origin)
                actual = try readFrame(window, pid: pid)
            }
            if actual.isClose(to: frame, tolerance: 5) { return .placed(actual) }

            if max(abs(actual.width - frame.width), abs(actual.height - frame.height)) > 5 {
                // Terminal grids and minimum sizes can make the requested size impossible.
                let origin = Self.fallbackOrigin(actualSize: actual.size, targetFrame: frame, bounds: bounds)
                let fallback = CGRect(origin: origin, size: actual.size)
                if !actual.isClose(to: fallback, tolerance: 1) {
                    try position(origin)
                    actual = try readFrame(window, pid: pid)
                }
                if actual.isClose(to: fallback, tolerance: 5) { return .constrained(actual) }
            }
            Log.window.warning("Window placement drift for pid \(pid), target \(frame), actual \(actual)")
            return .failed
        } catch {
            Log.window.warning("Could not confirm window placement for pid \(pid)")
            return wrotePosition ? .unconfirmed : .failed
        }
    }

    static func fallbackOrigin(actualSize: CGSize, targetFrame: CGRect, bounds: CGRect?) -> CGPoint {
        let centered = CGPoint(
            x: targetFrame.midX - actualSize.width / 2,
            y: targetFrame.midY - actualSize.height / 2
        )
        guard let bounds else { return centered }
        return CGPoint(
            x: clampedOrigin(centered.x, length: actualSize.width, lowerBound: bounds.minX, upperBound: bounds.maxX),
            y: clampedOrigin(centered.y, length: actualSize.height, lowerBound: bounds.minY, upperBound: bounds.maxY)
        )
    }

    private static func clampedOrigin(
        _ origin: CGFloat,
        length: CGFloat,
        lowerBound: CGFloat,
        upperBound: CGFloat
    ) -> CGFloat {
        let maxOrigin = upperBound - length
        guard maxOrigin > lowerBound else { return lowerBound }
        return Swift.min(Swift.max(origin, lowerBound), maxOrigin)
    }

    func moveWindowToScreen(_ window: AXUIElement, currentFrame: CGRect, targetScreen: ScreenInfo) {
        let screenFrames = screenFramesProvider()
        guard let mainScreenFrame = CoordinateConverter.mainScreenFrame(from: screenFrames),
              let targetFrame = CoordinateConverter.accessibilityScreenFrame(for: targetScreen.frame, screenFrames: screenFrames)
        else { return }

        let currentCenter = CGPoint(x: currentFrame.midX, y: currentFrame.midY)
        let sourceFrame = screenFrames.map {
            CoordinateConverter.nsToAccessibility($0, mainScreenFrame: mainScreenFrame)
        }.first { $0.contains(currentCenter) } ?? CoordinateConverter.nsToAccessibility(mainScreenFrame, mainScreenFrame: mainScreenFrame)
        guard sourceFrame.width > 0, sourceFrame.height > 0 else { return }

        let live = NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == targetScreen.displayID
                && $0.frame == targetScreen.frame
        }
        let bounds = live.map {
            CoordinateConverter.nsToAccessibility($0.visibleFrame, mainScreenFrame: mainScreenFrame)
        } ?? targetFrame
        guard bounds.width > 0, bounds.height > 0 else { return }
        let target = Self.frameForTransfer(currentFrame, from: sourceFrame, to: bounds)
        moveWindow(window, toFrame: target, constrainedTo: bounds)
    }

    static func frameForTransfer(_ current: CGRect, from source: CGRect, to target: CGRect) -> CGRect {
        let width = min(current.width, target.width)
        let height = min(current.height, target.height)
        let x = target.minX + (current.minX - source.minX) / source.width * target.width
        let y = target.minY + (current.minY - source.minY) / source.height * target.height
        return CGRect(x: clampedOrigin(x, length: width, lowerBound: target.minX, upperBound: target.maxX),
                      y: clampedOrigin(y, length: height, lowerBound: target.minY, upperBound: target.maxY),
                      width: width, height: height)
    }
}
