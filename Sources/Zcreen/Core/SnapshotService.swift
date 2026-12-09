import ApplicationServices
import Foundation

final class SnapshotService {
    private typealias CapturedWindow = (window: WindowSnapshot, element: AXUIElement?)

    enum Trigger: String {
        case manual
        case periodic
        case snapBar = "snap_bar"
        case screenChange = "screen_change"
        case screenWillChange = "screen_will_change"
        case appLaunch = "app_launch"
        case suspend

        var logLabel: String { rawValue }
    }

    enum SaveResult {
        case saved(windowCount: Int)
        case noWindows
        case unchanged
        /// The capture was thrown away because displays changed while it ran.
        case discarded
        /// Skipped because a restore is still placing windows.
        case deferred
        case failed

        var statusMessage: String? {
            switch self {
            case let .saved(windowCount):
                return "Saved layout (\(windowCount) windows)"
            case .noWindows:
                return "No windows available to save"
            case .unchanged, .discarded, .deferred:
                return nil
            case .failed:
                return "Could not save layout. Check the logs and retry."
            }
        }
    }

    enum RestoreResult {
        case restored(profileLabel: String)
        case missing(profileLabel: String)

        var statusMessage: String {
            switch self {
            case let .restored(profileLabel):
                return "Restoring layout for \(profileLabel)"
            case let .missing(profileLabel):
                return "No saved layout for \(profileLabel)"
            }
        }
    }

    /// Windows an automatic restore could not put back. Until the user moves them, saves keep
    /// their saved slots instead of recording where macOS happened to leave them.
    private struct RestoreGuard {
        struct Protected {
            let window: AXUIElement
            let bundleId: String
            var baseline: CGRect?
            let target: CGRect?
            /// The saved entry a drifted window belongs to; nil for unmatched windows.
            let saved: WindowSnapshot?
        }

        var protected: [Protected]
        var carried: [WindowSnapshot]
        /// Carried entries without protected windows (an app that has not reopened a window
        /// yet) are kept only until this date.
        var expiresAt: Date
    }

    private let screenSession: ScreenSessionService
    private let configManager: ConfigManager
    private let windowManager: WindowManager
    private let snapshotStore: LayoutSnapshotStore
    private let now: () -> Date
    private var restoreGuards: [String: RestoreGuard] = [:]

    init(screenSession: ScreenSessionService,
         configManager: ConfigManager,
         windowManager: WindowManager,
         snapshotStore: LayoutSnapshotStore,
         now: @escaping () -> Date = Date.init) {
        self.screenSession = screenSession
        self.configManager = configManager
        self.windowManager = windowManager
        self.snapshotStore = snapshotStore
        self.now = now
    }

    /// - Parameter validate: Checked after capturing; returning false discards the capture.
    func saveCurrentLayout(trigger: Trigger, force: Bool, validate: (() -> Bool)? = nil) -> SaveResult {
        if !force, snapshotStore.isRestoreInFlight {
            Log.snapshot.info("Skipped snapshot save [\(trigger.logLabel)] while a restore is still placing windows")
            return .deferred
        }

        let filter = WindowFilter(configuration: configManager.configuration)
        let captured = snapshotStore.captureLayout(
            profileKey: screenSession.currentProfileKey,
            profileLabel: screenSession.currentProfileLabel,
            windowManager: windowManager,
            screens: screenSession.currentScreens,
            windowFilter: filter
        )

        if let validate, !validate() {
            Log.snapshot.warning("Discarded snapshot capture [\(trigger.logLabel)]: displays changed while capturing")
            return .discarded
        }

        let profileKey = captured.snapshot.profileKey
        let existing = snapshotStore.load(profileKey: profileKey)
        let previous = existing?.windows.filter(filter.allows(snapshot:)) ?? []
        var restoreGuard = force ? nil : restoreGuards[profileKey]
        let capturedWindows = guardedWindows(in: captured, previous: previous, restoreGuard: &restoreGuard)
        let pairs = merging(captured: capturedWindows, into: previous,
                            profileKey: profileKey, force: force, incompleteBundleIds: captured.incompleteBundleIds)
            .sorted { LayoutSnapshotStore.compareWindowSnapshots($0.window, $1.window) }
        let snapshot = LayoutSnapshot(
            profileKey: captured.snapshot.profileKey,
            profileLabel: captured.snapshot.profileLabel,
            timestamp: captured.snapshot.timestamp,
            windows: pairs.map(\.window)
        )

        // Empty AX captures cannot erase saved positions. Explicit exclusions may
        // still remove old entries, even when every current app is excluded.
        if captured.snapshot.windows.isEmpty, existing == nil || existing?.windows == snapshot.windows {
            Log.snapshot.info("Skipped snapshot save [\(trigger.logLabel)] because no windows were captured")
            return .noWindows
        }

        let rememberIdentities = { [snapshotStore] in
            snapshotStore.rememberIdentities(profileKey: profileKey,
                                             windows: pairs.map(\.window), elements: pairs.map(\.element))
        }

        if !force,
           let existing,
           existing.windows == snapshot.windows {
            restoreGuards[profileKey] = restoreGuard
            rememberIdentities()
            Log.snapshot.info("Skipped snapshot save [\(trigger.logLabel)] because layout is unchanged")
            return .unchanged
        }

        // A manual save is the user's checkpoint: keep both the layout it replaces and the
        // new one in history, regardless of how recently automatic saves were archived.
        if trigger == .manual {
            snapshotStore.archiveCurrentVersion(profileKey: snapshot.profileKey, force: true)
        }
        guard snapshotStore.save(snapshot: snapshot) else { return .failed }
        restoreGuards[profileKey] = restoreGuard
        if trigger == .manual {
            snapshotStore.archiveCurrentVersion(profileKey: snapshot.profileKey, force: true)
        }
        rememberIdentities()
        Log.snapshot.info("Saved snapshot [\(trigger.logLabel)] for '\(snapshot.profileLabel)'")
        return .saved(windowCount: snapshot.windows.count)
    }

    /// Applies the restore guard to a capture: protected windows the user has not touched are
    /// left out and their saved slots carried over instead.
    private func guardedWindows(in captured: CapturedLayout, previous: [WindowSnapshot],
                                restoreGuard: inout RestoreGuard?) -> [CapturedWindow] {
        let pairs = captured.snapshot.windows.enumerated().map { index, window in
            (window: window, element: index < captured.elements.count ? captured.elements[index] : nil)
        }
        guard var guardState = restoreGuard else { return pairs }
        // A manual checkpoint written while older work was in flight takes precedence
        // over entries reported by that restore when it eventually finishes.
        guardState.carried.removeAll { !previous.contains($0) }

        let capturedByApp = Dictionary(grouping: captured.snapshot.windows, by: \.bundleId)
        let previousByApp = Dictionary(grouping: previous, by: \.bundleId)
        var kept: [CapturedWindow] = []
        var remaining = guardState.protected.filter { entry in
            if let saved = entry.saved { return guardState.carried.contains(saved) }
            return guardState.carried.contains { $0.bundleId == entry.bundleId }
        }
        var stillProtected: [RestoreGuard.Protected] = []

        for pair in pairs {
            guard let element = pair.element,
                  let index = remaining.firstIndex(where: { CFEqual($0.window, element) }) else {
                kept.append(pair)
                continue
            }
            var protected = remaining.remove(at: index)
            let current = pair.window.frame.cgRect
            let reachedTarget = protected.target?.isClose(to: current, tolerance: Constants.Restore.driftTolerance) == true
            if !reachedTarget, current.isClose(to: protected.baseline ?? current, tolerance: Constants.Restore.inPlaceTolerance) {
                if protected.baseline == nil { protected.baseline = current }
                stillProtected.append(protected)
                continue
            }
            kept.append(pair)
            if let saved = protected.saved, let carriedIndex = guardState.carried.firstIndex(of: saved) {
                guardState.carried.remove(at: carriedIndex)
            }
        }
        // A missing window may be closed or temporarily unavailable. Keep the guard
        // when AX reported a failure or the capture itself looks incomplete.
        stillProtected += remaining.filter {
            guard let current = capturedByApp[$0.bundleId] else { return true }
            return captured.incompleteBundleIds.contains($0.bundleId) ||
                current.count < (previousByApp[$0.bundleId]?.count ?? 0)
        }
        guardState.protected = stillProtected

        if stillProtected.isEmpty, guardState.carried.isEmpty || now() >= guardState.expiresAt {
            Log.snapshot.info("Restore guard released for '\(captured.snapshot.profileLabel)'")
            restoreGuard = nil
            return kept
        }
        restoreGuard = guardState

        // Only stand in for apps present in this capture; for absent apps the regular merge
        // already keeps every saved entry.
        let carried = guardState.carried.filter { capturedByApp[$0.bundleId] != nil }
        return kept + carried.map { entry in
            (window: entry, element: stillProtected.first { $0.saved == entry }?.window)
        }
    }

    func recordRestoreOutcome(_ outcome: RestoreOutcome) {
        let protected = outcome.orphans.map {
            RestoreGuard.Protected(window: $0.window, bundleId: $0.bundleId, baseline: $0.frame, target: nil, saved: nil)
        } + outcome.drifted.map {
            RestoreGuard.Protected(window: $0.window, bundleId: $0.saved.bundleId, baseline: $0.frame,
                                   target: $0.target, saved: $0.saved)
        }
        let carried = outcome.unresolved + outcome.drifted.map(\.saved)
        let verified = outcome.verified.map(\.saved)
        var state = restoreGuards[outcome.profileKey] ?? RestoreGuard(protected: [], carried: [], expiresAt: now())
        state.carried.removeAll { verified.contains($0) || carried.contains($0) }
        state.carried += carried
        state.protected.removeAll { entry in
            outcome.verified.contains { CFEqual($0.window, entry.window) || $0.saved == entry.saved }
                || protected.contains { CFEqual($0.window, entry.window) || (entry.saved != nil && $0.saved == entry.saved) }
                || (entry.saved == nil && !state.carried.contains { $0.bundleId == entry.bundleId })
        }
        state.protected += protected
        if !carried.isEmpty {
            state.expiresAt = now().addingTimeInterval(Constants.Timing.restoreGuardLifetime)
        }
        restoreGuards[outcome.profileKey] = state.carried.isEmpty && state.protected.isEmpty ? nil : state
    }

    /// An automatic capture with fewer windows may be an incomplete AX response.
    /// Replace only entries that can be identified confidently in such a capture.
    private func merging(captured: [CapturedWindow], into previous: [WindowSnapshot], profileKey: String,
                         force: Bool, incompleteBundleIds: Set<String>) -> [CapturedWindow] {
        guard !previous.isEmpty else { return captured }
        let identities = snapshotStore.identityElements(for: previous, profileKey: profileKey)
        let oldByApp = Dictionary(grouping: zip(previous, identities).map { (window: $0.0, element: $0.1) }) {
            $0.window.bundleId
        }
        let capturedByApp = Dictionary(grouping: captured) { $0.window.bundleId }
        return Set(oldByApp.keys).union(capturedByApp.keys).flatMap { bundleId -> [CapturedWindow] in
            let old = oldByApp[bundleId] ?? []
            guard let current = capturedByApp[bundleId] else { return old }
            guard !force, !old.isEmpty,
                  current.count < old.count || incompleteBundleIds.contains(bundleId) else { return current }
            return mergingPartialCapture(current, into: old)
        }
    }

    private func mergingPartialCapture(_ current: [CapturedWindow], into old: [CapturedWindow]) -> [CapturedWindow] {
        var remaining = current
        var merged = old
        for index in old.indices {
            guard let element = old[index].element,
                  let byIdentity = remaining.firstIndex(where: { $0.element.map { CFEqual(element, $0) } == true })
            else { continue }
            merged[index] = remaining.remove(at: byIdentity)
        }
        // Match identity across the whole app before considering titles at all.
        for index in old.indices where old[index].element == nil {
            guard let title = old[index].window.windowTitle, !title.isEmpty,
                  old.filter({ $0.window.windowTitle == title }).count == 1 else { continue }
            let sameTitle = remaining.indices.filter {
                remaining[$0].window.windowTitle == title && remaining[$0].window.appName == old[index].window.appName
            }
            if let match = sameTitle.first, sameTitle.count == 1 { merged[index] = remaining.remove(at: match) }
        }
        return merged
    }

    func restoreCurrentLayout(resetProtection: Bool = false) -> RestoreResult {
        if resetProtection {
            restoreGuards.removeValue(forKey: screenSession.currentProfileKey)
        }
        return restoreLayout(
            profileKey: screenSession.currentProfileKey,
            profileLabel: screenSession.currentProfileLabel,
            successLogMessage: { snapshot in
                "Manual restore for '\(snapshot.profileLabel)'"
            }
        )
    }

    func restoreLayout(profileKey: String, profileLabel: String) -> RestoreResult {
        restoreLayout(
            profileKey: profileKey,
            profileLabel: profileLabel,
            successLogMessage: { snapshot in
                "Requested layout restore for '\(snapshot.profileLabel)' (\(snapshot.windows.count) saved windows)"
            }
        )
    }

    private func restoreLayout(profileKey: String,
                               profileLabel: String,
                               successLogMessage: (LayoutSnapshot) -> String) -> RestoreResult {
        guard let snapshot = snapshotStore.load(profileKey: profileKey) else {
            snapshotStore.cancelRestore()
            return .missing(profileLabel: profileLabel)
        }

        let configuration = configManager.configuration
        let profileName = configuration.profileName(for: screenSession.screenCount)
        // Rules with a connected target restore their saved geometry through
        // RuleApplyService. Other apps use the ordinary snapshot restore path.
        let ruleApps = configuration.effectiveRules.filter { rule in
            screenSession.screenDetector.screenInfo(
                forAlias: rule.resolvedTargetScreen(for: profileName),
                configuration: configuration
            ) != nil
        }.map(\.app)
        snapshotStore.restoreSnapshot(
            snapshot,
            windowManager: windowManager,
            excludeAppMatchers: ruleApps,
            windowFilter: WindowFilter(configuration: configuration),
            completion: { [weak self] outcome in
                self?.recordRestoreOutcome(outcome)
            }
        )
        let message = successLogMessage(snapshot)
        Log.snapshot.info(message)
        return .restored(profileLabel: snapshot.profileLabel)
    }

}
