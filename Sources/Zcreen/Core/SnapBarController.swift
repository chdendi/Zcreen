import Cocoa
import ApplicationServices

final class SnapBarController: ObservableObject {
    struct DragTarget {
        let window: AXUIElement
        let inTitleBar: Bool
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
    private var clickedTitleBar = false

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
    }

    // MARK: - Event-driven monitoring (0 Hz idle, ~60 Hz only while dragging)

    private func startMonitoring() {
        guard eventMonitor == nil else { return }
        eventMonitor = addGlobalMonitor([.leftMouseDown, .leftMouseUp]) { [weak self] event in
            self?.handleGlobalMouseEvent(event.type)
        }
    }

    private func stopMonitoring() {
        if let monitor = eventMonitor {
            removeGlobalMonitor(monitor)
            eventMonitor = nil
        }
    }

    private func handleGlobalMouseEvent(_ type: NSEvent.EventType) {
        guard isEnabled else { return }
        switch type {
        case .leftMouseDown:
            handleMouseDown(mouseLocation())
        case .leftMouseUp:
            if dragState != .idle {
                onMouseUp(mouseLocation())
            }
        default:
            break
        }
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
        clickedTitleBar = false
        tickCount = 0
    }

    private func pollDragTick() {
        guard isEnabled, dragState != .idle else {
            stopDragPolling()
            return
        }
        let mouse = mouseLocation()
        if isLeftMouseDown() {
            onDragTick(mouse)
        } else {
            onMouseUp(mouse)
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
        guard isAccessibilityTrusted() else {
            untrustedClickCount += 1
            if untrustedClickCount == 1 || untrustedClickCount % 20 == 0 {
                Log.general.warning("Snap Bar: accessibility NOT trusted, click \(self.untrustedClickCount)")
            }
            return
        }

        // 无论是否立刻解析到目标都进入 tracking：点击背景窗口时 app 激活与 AX
        // 焦点更新是异步的，mouseDown 边沿这一瞬间经常解析失败或解析到旧窗口；
        // tracking 期间会周期性重试，直到命中标题栏或超时，超时后自动停掉定时器。
        dragState = .tracking
        tickCount = 0
        initialMousePos = mouse
        targetWindow = nil
        clickedTitleBar = false
        applyResolvedTarget(resolveTarget(at: mouse))
        if monitoringAllowed {
            startDragPolling()
        }
    }

    // MARK: - Drag tick: detect significant mouse movement from title bar

    private func onDragTick(_ mouse: NSPoint) {
        switch dragState {
        case .idle:
            stopDragPolling()
            return

        case .tracking:
            tickCount += 1

            if !clickedTitleBar {
                // 目标未命中标题栏：周期性重试解析，等待 app 激活 / AX 状态落定。
                // 一旦命中就锁定目标，不再重新解析。
                if tickCount % Constants.SnapBar.targetResolveRetryTicks == 0 {
                    applyResolvedTarget(resolveTarget(at: mouse))
                }
                if !clickedTitleBar {
                    if tickCount >= Constants.SnapBar.trackingTimeoutTicks {
                        resetDragState()
                        stopDragPolling()
                    }
                    return
                }
            }

            guard let initial = initialMousePos else { return }
            let moved = hypot(mouse.x - initial.x, mouse.y - initial.y)
            if moved > Constants.SnapBar.dragThreshold {
                guard let screen = screenProvider(mouse) else {
                    Log.general.warning("Snap Bar: no screen found at (\(mouse.x), \(mouse.y)), aborting drag")
                    resetDragState()
                    stopDragPolling()
                    return
                }
                dragState = .snapping
                showPanel(on: screen)
                updateHighlight(at: mouse)
            }

        case .snapping:
            updateHighlight(at: mouse)

            if let cur = targetScreen,
               let next = screenAt(mouse),
               next != cur {
                showPanel(on: next)
            }
        }
    }

    // MARK: - Drag target resolution

    private func resolveTarget(at mouse: NSPoint) -> DragTarget? {
        if let dragTargetResolver {
            return dragTargetResolver(mouse)
        }
        return resolveDragTarget(at: mouse)
    }

    private func applyResolvedTarget(_ target: DragTarget?) {
        guard let target else { return }
        targetWindow = target.window
        clickedTitleBar = target.inTitleBar
    }

    /// 用系统级 AX hit-test 找鼠标正下方的窗口。旧实现用 frontmostApplication +
    /// focusedWindow 推断，只在"拖当前激活 app 的聚焦窗口"时正确——点击背景窗口
    /// 标题栏直接拖动时会解析到错误窗口，导致整个拖拽期间面板不出现。
    private func resolveDragTarget(at mouse: NSPoint) -> DragTarget? {
        guard let mainScreenFrame = CoordinateConverter.mainScreenFrame(from: NSScreen.screens.map(\.frame)) else { return nil }
        let mouseAX = CoordinateConverter.nsToAccessibility(mouse, mainScreenFrame: mainScreenFrame)

        guard let win = windowAt(mouseAX) ?? frontmostFocusedWindow() else {
            Log.general.debug("Snap Bar: no window resolved at (\(mouseAX.x), \(mouseAX.y))")
            return nil
        }
        AXUIElementSetMessagingTimeout(win, Constants.SnapBar.axMessagingTimeout)
        guard isSnappable(win), let wFrame = windowFrame(win) else { return nil }

        let pad = Constants.SnapBar.titleBarPadding
        let titleBar = CGRect(x: wFrame.origin.x - pad,
                              y: wFrame.origin.y - pad,
                              width: wFrame.width + pad * 2,
                              height: Constants.SnapBar.titleBarHeight)
        return DragTarget(window: win, inTitleBar: titleBar.contains(mouseAX))
    }

    /// 系统级 hit-test：取鼠标下的 AX 元素，再取其所属窗口（kAXWindowAttribute，
    /// 个别元素不带该属性时沿 parent 链向上找 AXWindow）。
    private func windowAt(_ pointAX: CGPoint) -> AXUIElement? {
        let systemWide = AXUIElementCreateSystemWide()
        // 目标 app 无响应时 AX 调用默认可阻塞数秒，而这里跑在主线程里，
        // 必须限定超时避免拖死 UI。
        AXUIElementSetMessagingTimeout(systemWide, Constants.SnapBar.axMessagingTimeout)
        var elementRef: AXUIElement?
        guard AXUIElementCopyElementAtPosition(systemWide, Float(pointAX.x), Float(pointAX.y), &elementRef) == .success,
              let element = elementRef
        else { return nil }
        AXUIElementSetMessagingTimeout(element, Constants.SnapBar.axMessagingTimeout)

        var windowRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXWindowAttribute as CFString, &windowRef) == .success,
           let window = windowRef, CFGetTypeID(window) == AXUIElementGetTypeID() {
            return (window as! AXUIElement)
        }

        var current = element
        for _ in 0..<10 {
            if stringAttribute(current, kAXRoleAttribute as CFString) == kAXWindowRole as String {
                return current
            }
            var parentRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(current, kAXParentAttribute as CFString, &parentRef) == .success,
                  let parent = parentRef, CFGetTypeID(parent) == AXUIElementGetTypeID()
            else { return nil }
            current = (parent as! AXUIElement)
            AXUIElementSetMessagingTimeout(current, Constants.SnapBar.axMessagingTimeout)
        }
        return nil
    }

    /// hit-test 失败时的兜底：沿用旧的 frontmost + focused 推断。
    private func frontmostFocusedWindow() -> AXUIElement? {
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.bundleIdentifier != Bundle.main.bundleIdentifier,
              app.activationPolicy == .regular
        else { return nil }

        let appEl = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appEl, Constants.SnapBar.axMessagingTimeout)
        return focusedWindow(of: appEl) ?? firstWindow(of: appEl)
    }

    /// 过滤不该被 snap 的窗口：自己的面板、非常规 app（Spotlight 等）、桌面 /
    /// sheet 等非标准窗口。subrole 读不到时放行，避免误杀不规范 app 的主窗口。
    private func isSnappable(_ win: AXUIElement) -> Bool {
        var pid: pid_t = 0
        guard AXUIElementGetPid(win, &pid) == .success,
              pid != ProcessInfo.processInfo.processIdentifier
        else { return false }
        guard let app = NSRunningApplication(processIdentifier: pid),
              app.activationPolicy == .regular
        else { return false }

        if let subrole = stringAttribute(win, kAXSubroleAttribute as CFString) {
            return subrole == kAXStandardWindowSubrole as String
                || subrole == kAXDialogSubrole as String
        }
        return true
    }

    // MARK: - Mouse Up: apply preset if highlighted

    private func onMouseUp(_ mouse: NSPoint) {
        let wasSnapping = dragState == .snapping
        defer {
            resetDragState()
            stopDragPolling()
        }

        guard wasSnapping, isShowing, let panel else { return }

        // 优先用拖拽中最后一次高亮的 preset：mouseUp 可能是轮询兜底检测的，
        // 此刻读到的鼠标位置可能比真实释放时刻晚 0~16ms，
        // 用 highlightedPreset 才能保证"所见即所得"。
        // 兜底：如果上一帧还没命中过任何 zone，再用当前位置兜底命中一次。
        if let preset = panel.state.highlightedPreset ?? panel.presetAt(mouse) {
            applyPreset(preset)
        }
        hidePanel()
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
        panel?.hide()
        isShowing = false
        targetScreen = nil
    }

    private func updateHighlight(at mouse: NSPoint) {
        panel?.updateHighlight(at: mouse)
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
        windowManager.moveWindow(win, toFrame: frame, constrainedTo: accessibilityVisible)

        DispatchQueue.main.asyncAfter(deadline: .now() + Constants.SnapBar.snapSaveDelay) { [weak self] in
            self?.onSnap?()
        }
    }

    // MARK: - AX helpers

    private func focusedWindow(of app: AXUIElement) -> AXUIElement? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &ref) == .success,
              let value = ref, CFGetTypeID(value) == AXUIElementGetTypeID()
        else { return nil }
        return (value as! AXUIElement)
    }

    private func firstWindow(of app: AXUIElement) -> AXUIElement? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &ref) == .success,
              let wins = ref as? [AXUIElement], let first = wins.first
        else { return nil }
        return first
    }

    private func windowFrame(_ win: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(win, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(win, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posValue = posRef, CFGetTypeID(posValue) == AXValueGetTypeID(),
              let sizeValue = sizeRef, CFGetTypeID(sizeValue) == AXValueGetTypeID()
        else { return nil }
        var pos = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(posValue as! AXValue, .cgPoint, &pos),
              AXValueGetValue(sizeValue as! AXValue, .cgSize, &size)
        else { return nil }
        return CGRect(origin: pos, size: size)
    }

    private func stringAttribute(_ element: AXUIElement, _ attribute: CFString) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &ref) == .success else { return nil }
        return ref as? String
    }

    private func screenAt(_ point: NSPoint) -> NSScreen? {
        NSScreen.screens.first { $0.frame.contains(point) }
    }
}
