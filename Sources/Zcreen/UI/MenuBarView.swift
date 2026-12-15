import AppKit
import SwiftUI

/// Measures its child at unconstrained vertical height so containers like
/// `MenuBarExtra(.window)` — which probe with `height = 0` — receive the real
/// content height clamped to `maxHeight` instead of collapsing a `ScrollView`
/// fallback to zero.
struct ClampedVerticalLayout: Layout {
    let maxHeight: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let subview = subviews.first else { return .zero }
        let ideal = subview.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        let ceiling = max(0, floor(maxHeight))
        // Round up fractional heights so AppKit frame rounding does not fall slightly
        // below the content's ideal height and push ViewThatFits into ScrollView.
        let height = min(ceil(ideal.height), ceiling)
        return CGSize(width: ideal.width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let subview = subviews.first else { return }
        subview.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

struct MenuBarView: View {
    static let menuWidth: CGFloat = 300
    static let verticalMargin: CGFloat = 48
    static let minMenuHeight: CGFloat = 240
    static let fallbackScreenHeight: CGFloat = 800

    struct ScreenMetrics: Equatable {
        let frame: CGRect
        let visibleFrame: CGRect
    }

    @ObservedObject var orchestrator: Orchestrator
    @ObservedObject var diskSpace: DiskSpaceMonitor
    private let maxHeightProvider: () -> CGFloat
    private let isAccessibilityTrusted: () -> Bool
    private let loginItemState: () -> (enabled: Bool, approvalMessage: String?)
    @State private var maxHeight: CGFloat
    @State private var launchAtLogin: Bool
    @State private var hoveredButton: String?
    @State private var loginError: String?
    @State private var accessibilityOK: Bool

    init(
        orchestrator: Orchestrator,
        diskSpace: DiskSpaceMonitor,
        maxHeightProvider: @escaping () -> CGFloat = MenuBarView.defaultMaxHeight,
        isAccessibilityTrusted: @escaping () -> Bool = { AccessibilityHelper.isTrusted },
        loginItemState: @escaping () -> (enabled: Bool, approvalMessage: String?) = {
            (LoginItemManager.isEnabled, LoginItemManager.approvalMessage)
        }
    ) {
        self.orchestrator = orchestrator
        self.diskSpace = diskSpace
        self.maxHeightProvider = maxHeightProvider
        self.isAccessibilityTrusted = isAccessibilityTrusted
        self.loginItemState = loginItemState
        let login = loginItemState()
        self._maxHeight = State(initialValue: maxHeightProvider())
        self._launchAtLogin = State(initialValue: login.enabled)
        self._loginError = State(initialValue: login.approvalMessage)
        self._accessibilityOK = State(initialValue: isAccessibilityTrusted())
    }

    static func maxMenuHeight(
        mouseLocation: NSPoint,
        screens: [ScreenMetrics],
        mainVisibleHeight: CGFloat?
    ) -> CGFloat {
        let matchedScreen = screens.first { screen in
            let frame = screen.frame
            return mouseLocation.x >= frame.minX && mouseLocation.x <= frame.maxX
                && mouseLocation.y >= frame.minY && mouseLocation.y <= frame.maxY
        }
        let visibleHeight = matchedScreen?.visibleFrame.height
            ?? mainVisibleHeight
            ?? screens.first?.visibleFrame.height
            ?? fallbackScreenHeight
        return max(minMenuHeight, floor(visibleHeight - verticalMargin))
    }

    static func defaultMaxHeight() -> CGFloat {
        let metrics = NSScreen.screens.map {
            ScreenMetrics(frame: $0.frame, visibleFrame: $0.visibleFrame)
        }
        return maxMenuHeight(
            mouseLocation: NSEvent.mouseLocation,
            screens: metrics,
            mainVisibleHeight: NSScreen.main?.visibleFrame.height
        )
    }

    var body: some View {
        ClampedVerticalLayout(maxHeight: maxHeight) {
            ViewThatFits(in: .vertical) {
                content.fixedSize(horizontal: false, vertical: true)
                ScrollView { content.fixedSize(horizontal: false, vertical: true) }
            }
        }
        .frame(width: Self.menuWidth)
        .onAppear {
            maxHeight = maxHeightProvider()
            accessibilityOK = isAccessibilityTrusted()
            let login = loginItemState()
            launchAtLogin = login.enabled
            loginError = login.approvalMessage
            orchestrator.caffeinateManager.refreshRemainingTime()
            diskSpace.refresh()
        }
    }

    private var content: some View {
        VStack(spacing: 0) {
            HeaderSection(orchestrator: orchestrator)

            if let space = diskSpace.snapshot, space.isLow {
                LowDiskSpaceWarning(availableBytes: space.availableBytes)
            }

            if !accessibilityOK {
                PermissionBanner()
                    .onReceive(Timer.publish(every: 2, on: .main, in: .common).autoconnect()) { _ in
                        accessibilityOK = isAccessibilityTrusted()
                    }
            }

            if orchestrator.autoUpdater.updateAvailable {
                UpdateBanner(updater: orchestrator.autoUpdater)
            }

            if let issue = orchestrator.configManager.configIssue {
                ConfigErrorBanner(issue: issue) {
                    orchestrator.configManager.openConfigInEditor()
                }
            }

            ScreenListSection(screens: orchestrator.screenDetector.screens, hoveredButton: $hoveredButton)
            QuickActionsSection(orchestrator: orchestrator)

            if !orchestrator.lastAction.isEmpty {
                statusSection
            }

            SettingsSection(menuState: orchestrator.menuState, launchAtLogin: loginItemBinding)
            if let loginError {
                Text(loginError).font(.caption).foregroundStyle(.orange).padding(.horizontal, 12)
            }
            CaffeinateSection(manager: orchestrator.caffeinateManager, hoveredButton: $hoveredButton)
            FooterSection(updater: orchestrator.autoUpdater, hoveredButton: $hoveredButton)
        }
    }

    private var loginItemBinding: Binding<Bool> {
        Binding(get: { launchAtLogin }, set: { enabled in
            launchAtLogin = enabled
            loginError = nil
            if LoginItemManager.setEnabled(enabled) != enabled {
                loginError = LoginItemManager.approvalMessage ?? "Could not change Launch at Login. Check System Settings."
                // Let the switch finish handling the click before restoring the system value.
                DispatchQueue.main.async { launchAtLogin = LoginItemManager.isEnabled }
            }
        })
    }

    // MARK: - Status

    private var statusSection: some View {
        HStack(spacing: 6) {
            Image(systemName: "info.circle")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
            Text(orchestrator.lastAction)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
    }
}
