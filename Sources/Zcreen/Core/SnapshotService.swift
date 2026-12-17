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
    /// Only the immediately preceding capture can confirm a newly seen AX identity.
    private var pendingAdmissions: [String: [AXUIElement]] = [:]
    var needsConfirmationCapture: Bool {
        pendingAdmissions[screenSession.currentProfileKey] != nil
    }
    private static let maxPendingPerProfile = 128
    private static let maxMissingPerApp = 32
    /// A snap may happen while a newly visible window is still missing from the
    /// restore inventory. Keep that choice until a capture can associate it.
    private var snappedDuringRestore: [String: [AXUIElement]] = [:]
    var onRestoreFinished: ((RestoreOutcome) -> Void)?

    func userDidSnap(_ window: AXUIElement) {
        let key = screenSession.currentProfileKey
        if snapshotStore.isRestoreInFlight || restoreGuards[key] != nil {
            var recent = snappedDuringRestore[key] ?? []
            recent.removeAll { CFEqual($0, window) }
            recent.append(window)
            snappedDuringRestore[key] = Array(recent.suffix(Self.maxPendingPerProfile))
        }
        snapshotStore.userDidSnap(window)
        guard var state = restoreGuards[key] else { return }
        for entry in state.protected where CFEqual(entry.window, window) {
            if let saved = entry.saved, let index = state.carried.firstIndex(of: saved) {
                state.carried.remove(at: index)
            }
        }
        state.protected.removeAll { CFEqual($0.window, window) }
        restoreGuards[key] = state.carried.isEmpty ? nil : state
    }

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
        var candidates: [AXUIElement] = []
        let pairs = merging(captured: capturedWindows, into: previous, layout: captured,
                            force: force, candidates: &candidates)
            .sorted { LayoutSnapshotStore.compareWindowSnapshots($0.window, $1.window) }
        let snapshot = LayoutSnapshot(
            profileKey: captured.snapshot.profileKey,
            profileLabel: captured.snapshot.profileLabel,
            timestamp: captured.snapshot.timestamp,
            windows: pairs.map(\.window)
        )

        pendingAdmissions[profileKey] = candidates.isEmpty ? nil : candidates

        // Empty AX captures cannot erase saved positions. Explicit exclusions may
        // still remove old entries, even when every current app is excluded.
        if captured.snapshot.windows.isEmpty, existing == nil || existing?.windows == snapshot.windows {
            Log.snapshot.info("Skipped snapshot save [\(trigger.logLabel)] because no windows were captured")
            return .noWindows
        }

        let rememberIdentities = { [snapshotStore] in
            // A capture of another app cannot confirm a snap whose window AX omitted.
            if restoreGuard == nil {
                self.snappedDuringRestore[profileKey] = nil
            } else {
                self.snappedDuringRestore[profileKey]?.removeAll { snapped in
                    pairs.contains { $0.element.map { CFEqual(snapped, $0) } == true }
                }
            }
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
        // A failed checkpoint must leave retries and their guards intact. After a
        // successful one, cancel before clearing any guards installed by cancellation.
        if trigger == .manual { snapshotStore.cancelRestore() }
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
        if now() < guardState.expiresAt {
            // A missing window may reappear after the last retry. Bind it to its saved
            // slot before carrying that slot forward, or we would persist two copies.
            let profile = captured.snapshot.profileKey
            let identities = snapshotStore.identityElements(for: previous, profileKey: profile)
            let snapped = snappedDuringRestore[profile] ?? []
            for pair in pairs {
                guard let element = pair.element, !remaining.contains(where: { CFEqual($0.window, element) }) else { continue }
                let saved: WindowSnapshot
                if let index = identities.firstIndex(where: { $0.map { CFEqual($0, element) } == true }) {
                    saved = previous[index]
                } else {
                    guard !captured.incompleteBundleIds.contains(pair.window.bundleId),
                          let title = pair.window.windowTitle, !title.isEmpty,
                          let app = previousByApp[pair.window.bundleId],
                          app.filter({ $0.windowTitle == title }).count == 1,
                          capturedByApp[pair.window.bundleId]?.filter({ $0.windowTitle == title }).count == 1,
                          let entry = app.first(where: { $0.windowTitle == title && $0.appName == pair.window.appName })
                    else { continue }
                    // Reserve identity matches first, even if another window with the
                    // old title appeared earlier in the current enumeration.
                    if let index = previous.firstIndex(of: entry), let known = identities[index] {
                        let minimized = captured.minimizedElements[entry.bundleId] ?? []
                        if minimized.contains(where: { CFEqual($0, known) }) ||
                            captured.elements.contains(where: { $0.map { CFEqual($0, known) } == true }) { continue }
                    }
                    saved = entry
                }
                guard let carriedIndex = guardState.carried.firstIndex(of: saved),
                      !remaining.contains(where: { $0.saved == saved }) else { continue }
                if snapped.contains(where: { CFEqual($0, element) }) {
                    guardState.carried.remove(at: carriedIndex)
                    continue
                }
                remaining.append(.init(window: element, bundleId: saved.bundleId, baseline: pair.window.frame.cgRect,
                                       target: saved.resolvedFrame(using: screenSession.currentScreens), saved: saved))
            }
        }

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

    /// A user-requested retry must never substitute a lookalike for an original AX
    /// window. Recheck both visibility and the last verified position before moving.
    func retryDrifted(_ outcome: RestoreOutcome) -> RestoreOutcome {
        guard !outcome.canceled, outcome.profileKey == screenSession.currentProfileKey,
              !snapshotStore.isRestoreInFlight, !outcome.drifted.isEmpty else { return outcome }
        let windows = windowManager.getWindows(bundleIds: Set(outcome.drifted.map { $0.saved.bundleId }),
                                                filter: WindowFilter(configuration: configManager.configuration))
        var verified = outcome.verified
        var unresolved = outcome.unresolved
        var drifted: [RestoreOutcome.Drifted] = []
        for item in outcome.drifted {
            guard let current = windows.first(where: { CFEqual($0.axWindow, item.window) }) else {
                unresolved.append(item.saved)
                continue
            }
            guard let target = item.target else {
                drifted.append(item)
                continue
            }
            if !current.frame.isClose(to: target, tolerance: Constants.Restore.driftTolerance) {
                guard let baseline = item.frame else {
                    drifted.append(.init(window: item.window, saved: item.saved, frame: current.frame, target: target))
                    continue
                }
                guard current.frame.isClose(to: baseline, tolerance: Constants.Restore.inPlaceTolerance) else {
                    unresolved.append(item.saved)
                    continue
                }
                let frame = windowManager.moveAndReadBack(item.window, toFrame: target)
                if let frame, !frame.isClose(to: current.frame, tolerance: Constants.Restore.inPlaceTolerance) {
                    snapshotStore.onRestoreMove?(item.window, current.frame, frame)
                }
                guard frame?.isClose(to: target, tolerance: Constants.Restore.driftTolerance) == true else {
                    drifted.append(.init(window: item.window, saved: item.saved, frame: frame, target: target))
                    continue
                }
            }
            verified.append(.init(window: item.window, saved: item.saved))
        }
        let result = RestoreOutcome(profileKey: outcome.profileKey,
            placedCount: outcome.placedCount + verified.count - outcome.verified.count,
            drifted: drifted, orphans: outcome.orphans, unresolved: unresolved, verified: verified,
            inactiveWindowCount: outcome.inactiveWindowCount)
        recordRestoreOutcome(result)
        return result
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
    private func merging(captured: [CapturedWindow], into previous: [WindowSnapshot], layout: CapturedLayout,
                         force: Bool, candidates: inout [AXUIElement]) -> [CapturedWindow] {
        guard !previous.isEmpty else { return captured }
        let profileKey = layout.snapshot.profileKey
        let identities = snapshotStore.identityElements(for: previous, profileKey: profileKey)
        let oldByApp = Dictionary(grouping: zip(previous, identities).map { (window: $0.0, element: $0.1) }) {
            $0.window.bundleId
        }
        let capturedByApp = Dictionary(grouping: captured) { $0.window.bundleId }
        // Protected historical slots in 'captured' are not observations. Adding them
        // must not make a smaller AX inventory look complete and erase a sibling.
        let observedCounts = layout.snapshot.windows.reduce(into: [String: Int]()) { counts, window in
            counts[window.bundleId, default: 0] += 1
        }
        return Set(oldByApp.keys).union(capturedByApp.keys).flatMap { bundleId -> [CapturedWindow] in
            let old = oldByApp[bundleId] ?? []
            guard let current = capturedByApp[bundleId] else { return old }
            let incomplete = layout.incompleteBundleIds.contains(bundleId)
            let minimized = layout.minimizedElements[bundleId] ?? []
            // A manual checkpoint confirms a smaller visible set only if AX successfully read it.
            let smaller = current.count < old.count || observedCounts[bundleId, default: 0] < old.count
            guard !old.isEmpty, incomplete || (!force && (smaller || !minimized.isEmpty)) else { return current }
            return mergingPartialCapture(current, into: old, incomplete: incomplete, minimized: minimized,
                                         previousCandidates: pendingAdmissions[profileKey] ?? [], candidates: &candidates)
        }
    }

    private func mergingPartialCapture(_ current: [CapturedWindow], into old: [CapturedWindow],
                                       incomplete: Bool, minimized: [AXUIElement], previousCandidates: [AXUIElement],
                                       candidates: inout [AXUIElement]) -> [CapturedWindow] {
        var remaining = current
        var merged = old
        var matched = Set<Int>()
        for index in old.indices {
            guard let element = old[index].element,
                  let byIdentity = remaining.firstIndex(where: { $0.element.map { CFEqual(element, $0) } == true })
            else { continue }
            merged[index] = remaining.remove(at: byIdentity)
            matched.insert(index)
        }
        // Match identity across the whole app before considering titles at all.
        for index in old.indices where !matched.contains(index) {
            if let known = old[index].element,
               incomplete || minimized.contains(where: { CFEqual($0, known) }) { continue }
            guard let title = old[index].window.windowTitle, !title.isEmpty,
                  current.filter({ $0.window.windowTitle == title }).count == 1,
                  old.filter({ $0.window.windowTitle == title }).count == 1 else { continue }
            let sameTitle = remaining.indices.filter {
                remaining[$0].window.windowTitle == title && remaining[$0].window.appName == old[index].window.appName
            }
            if let match = sameTitle.first, sameTitle.count == 1 {
                merged[index] = remaining.remove(at: match)
                matched.insert(index)
            }
        }
        guard !incomplete else { return merged }
        // A clean but smaller inventory can include genuinely new windows. Require
        // the same AX identity twice. Missing windows may live on another Space,
        // so never replace the whole inventory merely because counts stabilized.
        var additions: [CapturedWindow] = []
        for pair in remaining {
            guard let element = pair.element else { continue }
            if previousCandidates.contains(where: { CFEqual($0, element) }) {
                additions.append(pair)
            } else if candidates.count < Self.maxPendingPerProfile {
                candidates.append(element)
            }
        }
        guard !additions.isEmpty else { return merged }
        // Only admitting a new identity can grow this list. Bound unconfirmed
        // absences per app without evicting known minimized or visible windows.
        var missing = 0
        let retained = merged.enumerated().compactMap { index, pair -> CapturedWindow? in
            if matched.contains(index) { return pair }
            if let element = pair.element, minimized.contains(where: { CFEqual($0, element) }) { return pair }
            missing += 1
            return missing <= Self.maxMissingPerApp ? pair : nil
        }
        return retained + additions
    }

    func restoreCurrentLayout(resetProtection: Bool = false) -> RestoreResult {
        if resetProtection {
            pendingAdmissions.removeValue(forKey: screenSession.currentProfileKey)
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
            useOtherProfiles: true,
            successLogMessage: { snapshot in
                "Requested layout restore for '\(snapshot.profileLabel)' (\(snapshot.windows.count) saved windows)"
            }
        )
    }

    private func restoreLayout(profileKey: String,
                               profileLabel: String,
                               useOtherProfiles: Bool = false,
                               successLogMessage: (LayoutSnapshot) -> String) -> RestoreResult {
        let stored = snapshotStore.load(profileKey: profileKey)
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
        let filter = WindowFilter(configuration: configuration)
        let fallbacks = useOtherProfiles ? snapshotStore.fallbackProfiles(
            excluding: profileKey, screens: screenSession.currentScreens,
            excludeAppMatchers: ruleApps, windowFilter: filter
        ) : []
        guard stored != nil || !fallbacks.isEmpty else {
            snapshotStore.cancelRestore()
            return .missing(profileLabel: profileLabel)
        }
        // A first visit can restore individual windows without creating a saved layout.
        let snapshot = stored ?? LayoutSnapshot(profileKey: profileKey, profileLabel: profileLabel,
                                                timestamp: now(), windows: [])
        snappedDuringRestore[profileKey] = nil
        snapshotStore.restoreSnapshot(
            snapshot,
            windowManager: windowManager,
            excludeAppMatchers: ruleApps,
            windowFilter: filter, fallbackProfiles: fallbacks,
            completion: { [weak self] outcome in
                self?.recordRestoreOutcome(outcome)
                if !outcome.canceled { self?.onRestoreFinished?(outcome) }
            }
        )
        let message = successLogMessage(snapshot)
        Log.snapshot.info(message)
        return .restored(profileLabel: snapshot.profileLabel)
    }

}
