import SwiftUI

@main
struct ZcreenApp: App {
    @StateObject private var orchestrator = Orchestrator()
    @StateObject private var diskSpace = DiskSpaceMonitor()

    var body: some Scene {
        MenuBarExtra {
            MenuBarView(orchestrator: orchestrator, diskSpace: diskSpace)
        } label: {
            MenuBarStatusIconView(caffeinateManager: orchestrator.caffeinateManager)
        }
        .menuBarExtraStyle(.window)
    }

    init() {
        UpdateInstaller.runHelperIfRequested()
        // 启动本地日志（清理 >2 天的旧文件 + 写启动分隔符），早于其它日志调用
        FileLogSink.shared.bootstrap()

        // Prompt for accessibility permission on first launch
        if !AccessibilityHelper.isTrusted {
            AccessibilityHelper.requestAccess()
        }
    }
}
