import ServiceManagement

enum LoginItemManager {
    static var approvalMessage: String? {
        SMAppService.mainApp.status == .requiresApproval
            ? "Approve Zcreen in System Settings → General → Login Items." : nil
    }

    static var isEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    static func setEnabled(_ enabled: Bool) -> Bool {
        do {
            if enabled {
                try SMAppService.mainApp.register()
                Log.general.info("Login item registered")
            } else {
                try SMAppService.mainApp.unregister()
                Log.general.info("Login item unregistered")
            }
        } catch {
            Log.general.error("Failed to update login item: \(error.localizedDescription)")
        }
        return isEnabled
    }
}
