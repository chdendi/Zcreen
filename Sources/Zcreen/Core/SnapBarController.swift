import Cocoa
import ApplicationServices

final class SnapBarController: ObservableObject {
    struct DragTarget {
        let window: AXUIElement
        let inTitleBar: Bool
        var frame: CGRect? = nil
    }

    @Published var isEnabled = true {
        didSet {
            guard oldValue != isEnabled else { return }
            if isEnabled {
                if monitoringAllowed { startMonitoring() }
            } else {
                stopMonitoring()
                stopDragPolling()
                hidePanel()
                resetDragState()
            }
        }
    }

    /// Called after a preset is applied, so the layout can be saved
    var onSnap: (() -> Void)?
    /// Synchronous: older restore work must relinquish this window before the delayed save.
    var onUserDrag: ((AXUIElement) -> Void)?
    var onUserSnap: ((AXUIElement, CGRect?, CGRect) -> Void)?

    private let windowManager: WindowManager
    private let monitoringAllowed: Bool
    private let isAccessibilityTrusted: () -> Bool
    private let isLeftMouseDown: () -> Bool
    private let mouseLocation: () -> NSPoint
    private let screenProvider: (NSPoint) -> NSScreen?
    private let dragTargetResolver: ((NSPoint) -> DragTarget?)?
    private let addGlobalMonitor: (NSEvent.EventTypeMask, @escaping (NSEvent) -> Void) -> Any?
    private let removeGlobalMonitor: (Any) -> Void

    private var eventMonitor: Any?
    private var escapeMonitor: Any?
    private var panel: SnapBarPanel?
    private var isShowing = false
    private var targetWindow: AXUIElement?
    private var targetScreen: NSScreen?

    private var pollTimer: Timer?

    private enum DragState { case idle, tracking, snapping }
    private var dragState: DragState = .idle
    private var tickCount = 0
    private var untrustedClickCount = 0
    private var initialMousePos: NSPoint?
    private var initialWindowFrame: CGRect?
    private var pendingRelease: NSPoint?
    private var motionSamples = 0

    var isPollingActiveForTesting: Bool { pollTimer != nil }
    var hasGlobalMonitorForTesting: Bool { eventMonitor != nil }
    var isSnappingForTesting: Bool { dragState == .snapping }

    init(
        windowManager: WindowManager,
        shouldStartPolling: Bool = true,
        isAccessibilityTrusted: @escaping () -> Bool = { AccessibilityHelper.isTrusted },
        isLeftMouseDown: @escaping () -> Bool = { (NSEvent.pressedMouseButtons & 1) != 0 },
        mouseLocation: @escaping () -> NSPoint = { NSEvent.mouseLocation },
        screenProvider: @escaping (NSPoint) -> NSScreen? = { point in
            NSScreen.screens.first { $0.frame.contains(point) } ?? NSScreen.main
        },
        dragTargetResolver: ((NSPoint) -> DragTarget?)? = nil,
        addGlobalMonitor: @escaping (NSEvent.EventTypeMask, @escaping (NSEvent) -> Void) -> Any? = {
            NSEvent.addGlobalMonitorForEvents(matching: $0, handler: $1)
        },
        removeGlobalMonitor: @escaping (Any) -> Void = { NSEvent.removeMonitor($0) }
    ) {
        self.windowManager = windowManager
        self.monitoringAllowed = shouldStartPolling
        self.isAccessibilityTrusted = isAccessibilityTrusted
        self.isLeftMouseDown = isLeftMouseDown
        self.mouseLocation = mouseLocation
        self.screenProvider = screenProvider
        self.dragTargetResolver = dragTargetResolver
        self.addGlobalMonitor = addGlobalMonitor
        self.removeGlobalMonitor = removeGlobalMonitor
        if shouldStartPolling {
            startMonitoring()
        }
    }

    deinit {
        stopMonitoring()
        stopDragPolling()
        hidePanel()
    }

    // MARK: - Event-driven monitoring (0 Hz idle, ~60 Hz only while dragging)

    private func startMonitoring() {
        guard eventMonitor == nil else { return }
        eventMonitor = addGlobalMonitor([.leftMouseDown, .leftMouseUp]) { [weak self] event in
            self?.handleGlobalMouseEvent(event)
        }
    }

    private func stopMonitoring() {
        if let monitor = eventMonitor {
            removeGlobalMonitor(monitor)
            eventMonitor = nil
        }
    }

    private func handleGlobalMouseEvent(_ event: NSEvent) {
        guard isEnabled else { return }
        // CGEvent carries the position at dispatch time. NSEvent.mouseLocation may already
        // be in a different zone by the time the event reaches the main thread.
        let point: NSPoint
        if let location = event.cgEvent?.location,
           let main = CoordinateConverter.mainScreenFrame(from: NSScreen.screens.map(\.frame)) {
            point = CoordinateConverter.accessibilityToNS(location, mainScreenFrame: main)
        } else {
            point = event.window?.convertPoint(toScreen: event.locationInWindow) ?? event.locationInWindow
        }
        switch event.type {
        case .leftMouseDown: handleMouseDown(point)
        case .leftMouseUp where dragState != .idle: onMouseUp(point)
        default: break
        }
    }

    func cancelDrag() {
        hidePanel()
        resetDragState()
        stopDragPolling()
    }

    private func startDragPolling() {
        guard pollTimer == nil else { return }
        let timer = Timer(timeInterval: Constants.SnapBar.highFrequencyInterval, repeats: true) { [weak self] _ in
            self?.pollDragTick()
        }
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    private func stopDragPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    private func resetDragState() {
        dragState = .idle
        targetWindow = nil
        initialMousePos = nil
        initialWindowFrame = nil
        motionSamples = 0
        pendingRelease = nil
        tickCount = 0
    }

    private func pollDragTick() {
        guard isEnabled, dragState != .idle else {
            stopDragPolling()
            return
        }
        let mouse = mouseLocation()
        if isLeftMouseDown() {
            pendingRelease = nil
            onDragTick(mouse)
        } else if let pendingRelease {
            onMouseUp(pendingRelease)
        } else {
            // Give the real mouseUp event one run-loop interval to arrive first.
            pendingRelease = mouse
        }
    }

    // MARK: - Testing hooks

    func handleMouseDownForTesting(_ mouse: NSPoint) {
        handleMouseDown(mouse)
    }

    func handleMouseUpForTesting(_ mouse: NSPoint) {
        if dragState != .idle {
            onMouseUp(mouse)
        }
    }

    func pollDragTickForTesting() {
        pollDragTick()
    }

    // MARK: - Mouse Down: resolve the window under the mouse

    private func handleMouseDown(_ mouse: NSPoint) {
        guard isEnabled else { return }
        if dragState != .idle { cancelDrag() }
        guard isAccessibilityTrusted() else {
            untrustedClickCount += 1
            if untrustedClickCount == 1 || untrustedClickCount % 20 == 0 {
                Log.general.warning("Snap Bar: accessibility NOT trusted, click \(self.untrustedClickCount)")
            }
            return
        }

        dragState = .tracking
        initialMousePos = mouse
        resolveInitialTarget(at: mouse)
        if dragState == .tracking, monitoringAllowed { startDragPolling() }
    }

    private func resolveInitialTarget(at point: NSPoint) {
        // A definite content click ends the gesture. Only unresolved clicks may retry,
        // always at the mouse-down point, never at a window crossed during the drag.
        guard let target = resolveTarget(at: point) else { return }
        guard target.inTitleBar else { cancelDrag(); return }
        targetWindow = target.window
        initialWindowFrame = target.frame
    }

    private func onDragTick(_ mouse: NSPoint) {
        switch dragState {
        case .idle:
            stopDragPolling()
        case .tracking:
            guard let initial = initialMousePos else { cancelDrag(); return }
            tickCount += 1
            if targetWindow == nil, tickCount % Constants.SnapBar.targetResolveRetryTicks == 0 {
                resolveInitialTarget(at: initial)
            }
            guard let window = targetWindow else {
                if tickCount >= Constants.SnapBar.trackingTimeoutTicks { cancelDrag() }
                return
            }
            guard hypot(mouse.x - initial.x, mouse.y - initial.y) > Constants.SnapBar.dragThreshold else { return }
            guard let screen = screenProvider(mouse) else { cancelDrag(); return }
            if let original = initialWindowFrame {
                // A browser tab or toolbar may be in the title strip without moving the window.
                // Bound the number of AX samples when a drag isn't actually moving the window.
                motionSamples += 1
                guard motionSamples == 1 || motionSamples % 3 == 0 else { return }
                guard let current = windowManager.frame(of: window),
                      Self.windowFollowedPointer(from: original, to: current, down: initial, at: mouse) else {
                    if motionSamples >= Constants.SnapBar.trackingTimeoutTicks { cancelDrag() }
                    return
                }
                // A confirmed manual drag supersedes delayed corrections even
                // when the user releases outside the bar or presses Escape.
                onUserDrag?(window)
            }
            dragState = .snapping
            if monitoringAllowed {
                escapeMonitor = addGlobalMonitor(.keyDown) { [weak self] event in
                    if event.keyCode == 53 { self?.cancelDrag() }
                }
            }
            showPanel(on: screen)
            updateHighlight(at: mouse)

        case .snapping:
            if let next = screenProvider(mouse), next != targetScreen {
                showPanel(on: next)
            }
            updateHighlight(at: mouse)
        }
    }

    static func windowFollowedPointer(from original: CGRect, to current: CGRect,
                                      down: NSPoint, at point: NSPoint) -> Bool {
        let dx = current.minX - original.minX
        let dy = original.minY - current.minY // AX and AppKit use opposite Y axes.
        guard hypot(dx, dy) > 2 else { return false }
        return dx * (point.x - down.x) + dy * (point.y - down.y) > 0
    }

    // MARK: - Drag target resolution

    private func resolveTarget(at mouse: NSPoint) -> DragTarget? {
        if let dragTargetResolver {
            return dragTargetResolver(mouse)
        }
        return resolveDragTarget(at: mouse)
    }

    /// 用系统级 AX hit-test 找鼠标正下方的窗口。旧实现用 frontmostApplication +
    /// focusedWindow 推断，只在"拖当前激活 app 的聚焦窗口"时正确——点击背景窗口
    /// 标题栏直接拖动时会解析到错误窗口，导致整个拖拽期间面板不出现。
    private func resolveDragTarget(at mouse: NSPoint) -> DragTarget? {
        guard let mainScreenFrame = CoordinateConverter.mainScreenFrame(from: NSScreen.screens.map(\.frame)) else { return nil }
        let mouseAX = CoordinateConverter.nsToAccessibility(mouse, mainScreenFrame: mainScreenFrame)

        guard let win = windowAt(mouseAX) else { return nil }
        AXUIElementSetMessagingTimeout(win, Constants.SnapBar.axMessagingTimeout)
        guard isSnappable(win), let wFrame = windowManager.frame(of: win) else { return nil }

        let pad = Constants.SnapBar.titleBarPadding
        let titleBar = CGRect(x: wFrame.origin.x - pad,
                              y: wFrame.origin.y - pad,
                              width: wFrame.width + pad * 2,
                              height: Constants.SnapBar.titleBarHeight)
        return DragTarget(window: win, inTitleBar: titleBar.contains(mouseAX), frame: wFrame)
    }

    /// 系统级 hit-test：取鼠标下的 AX 元素，再取其所属窗口（kAXWindowAttribute，
    /// 个别元素不带该属性时沿 parent 链向上找 AXWindow）。
    private func windowAt(_ pointAX: CGPoint) -> AXUIElement? {
        let systemWide = AXUIElementCreateSystemWide()
        // 目标 app 无响应时 AX 调用默认可阻塞数秒，而这里跑在主线程里，
        // 必须限定超时避免拖死 UI。
        AXUIElementSetMessagingTimeout(systemWide, Constants.SnapBar.axMessagingTimeout)
        var elementRef: AXUIElement?
        let result = AXUIElementCopyElementAtPosition(systemWide, Float(pointAX.x), Float(pointAX.y), &elementRef)
        // A system-wide element changes the process default, unlike a per-window timeout.
        AXUIElementSetMessagingTimeout(systemWide, 0)
        guard result == .success, let element = elementRef else { return nil }
        AXUIElementSetMessagingTimeout(element, Constants.SnapBar.axMessagingTimeout)

        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success else { return nil }
        do {
            if let window = try windowManager.read(element, kAXWindowAttribute, pid: pid),
               CFGetTypeID(window) == AXUIElementGetTypeID() {
                return (window as! AXUIElement)
            }
            var current = element
            for _ in 0..<10 {
                if (try windowManager.read(current, kAXRoleAttribute, pid: pid) as? String) == kAXWindowRole {
                    return current
                }
                guard let parent = try windowManager.read(current, kAXParentAttribute, pid: pid),
                      CFGetTypeID(parent) == AXUIElementGetTypeID() else { break }
                current = (parent as! AXUIElement)
                AXUIElementSetMessagingTimeout(current, Constants.SnapBar.axMessagingTimeout)
            }
        } catch { return nil }
        return nil
    }

    /// 过滤不该被 snap 的窗口：自己的面板、非常规 app（Spotlight 等）、桌面 /
    /// sheet 等非标准窗口。subrole 读不到时放行，避免误杀不规范 app 的主窗口。
    private func isSnappable(_ win: AXUIElement) -> Bool {
        var pid: pid_t = 0
        guard AXUIElementGetPid(win, &pid) == .success,
              pid != ProcessInfo.processInfo.processIdentifier, !windowManager.isBackingOff(pid)
        else { return false }
        guard let app = NSRunningApplication(processIdentifier: pid),
              app.activationPolicy == .regular
        else { return false }

        do {
            let subrole = try windowManager.read(win, kAXSubroleAttribute, pid: pid) as? String
            return subrole == nil || subrole == kAXStandardWindowSubrole
        } catch { return false }
    }

    // MARK: - Mouse Up: apply preset if highlighted

    private func onMouseUp(_ mouse: NSPoint) {
        defer { cancelDrag() }
        guard dragState == .snapping, isShowing, let panel,
              let screen = targetScreen, screenProvider(mouse) == screen,
              let preset = panel.presetAt(mouse) else { return }
        applyPreset(preset)
    }

    // MARK: - Panel management

    private func showPanel(on screen: NSScreen) {
        panel?.hide()
        let groups = PresetGroup.groups(for: screen)
        panel = SnapBarPanel(groups: groups)
        panel?.show(on: screen)
        targetScreen = screen
        isShowing = true
    }

    private func hidePanel() {
        if let monitor = escapeMonitor {
            removeGlobalMonitor(monitor)
            escapeMonitor = nil
        }
        panel?.hide()
        panel = nil
        isShowing = false
        targetScreen = nil
    }

    private func updateHighlight(at mouse: NSPoint) {
        if let screen = targetScreen { panel?.updateHighlight(at: mouse, on: screen) }
    }

    // MARK: - Apply preset

    private func applyPreset(_ preset: LayoutPreset) {
        guard let win = targetWindow, let screen = targetScreen else { return }
        guard let mainScreenFrame = CoordinateConverter.mainScreenFrame(from: NSScreen.screens.map(\.frame)) else { return }

        let accessibilityVisible = CoordinateConverter.nsToAccessibility(screen.visibleFrame, mainScreenFrame: mainScreenFrame)
        let frame = preset.frame(for: accessibilityVisible)
        Log.general.info(
            "Snap '\(preset.id)' on \(screen.localizedName) "
            + "target=(\(frame.origin.x), \(frame.origin.y), \(frame.width), \(frame.height))"
        )
        commitSnap(window: win, original: initialWindowFrame, target: frame, bounds: accessibilityVisible)
    }

    func commitSnap(window: AXUIElement, original: CGRect?, target: CGRect, bounds: CGRect) {
        switch windowManager.placeWindow(window, toFrame: target, constrainedTo: bounds) {
        case .placed(let actual), .constrained(let actual):
            onUserSnap?(window, original, actual)
        case .failed, .unconfirmed:
            return
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + Constants.SnapBar.snapSaveDelay) { [weak self] in
            self?.onSnap?()
        }
    }
}
