import SwiftUI

struct MenuBarView: View {
    @ObservedObject var orchestrator: Orchestrator
    @ObservedObject var diskSpace: DiskSpaceMonitor
    @State private var launchAtLogin = LoginItemManager.isEnabled
    @State private var hoveredButton: String?
    @State private var loginError: String?
    @State private var accessibilityOK = AccessibilityHelper.isTrusted

    var body: some View {
        let height = (NSScreen.main?.visibleFrame.height ?? 800) - 48
        ViewThatFits(in: .vertical) {
            content.fixedSize(horizontal: false, vertical: true)
            ScrollView { content }
        }
        .frame(width: 300)
        .frame(maxHeight: height)
        .onAppear {
            accessibilityOK = AccessibilityHelper.isTrusted
            launchAtLogin = LoginItemManager.isEnabled
            loginError = LoginItemManager.approvalMessage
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
                        accessibilityOK = AccessibilityHelper.isTrusted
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
