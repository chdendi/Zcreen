import AppKit
import CoreGraphics
import Foundation

final class RuleApplyService {
    struct RunningApp {
        let bundleId: String?
        let name: String?

        static func current() -> [RunningApp] {
            NSWorkspace.shared.runningApplications
                .filter { $0.activationPolicy == .regular }
                .map { RunningApp(bundleId: $0.bundleIdentifier, name: $0.localizedName) }
        }
    }

    enum ApplyResult {
        case noRulesConfigured
        case applied(moveCount: Int)

        var statusMessage: String {
            switch self {
            case .noRulesConfigured:
                return "No rules configured"
            case let .applied(moveCount):
                return "Rule moves requested: \(moveCount)"
            }
        }
    }

    struct Move {
        let window: AXUIElement
        let before: CGRect
        let after: CGRect
    }

    struct AppLaunchResult {
        let appName: String
        let targetScreenAlias: String
        let moveCount: Int
        let placements: [Move]

        var statusMessage: String {
            moveCount == 0 ? "\(appName) already on \(targetScreenAlias)" : "Requested \(appName) → \(targetScreenAlias)"
        }
    }

    private let screenSession: ScreenSessionService
    private let configManager: ConfigManager
    private let windowManager: WindowManager
    private let ruleEngine: RuleEngine
    private let snapshotStore: LayoutSnapshotStore
    private let scheduleAfter: (TimeInterval, @escaping () -> Void) -> Void
    private let runningApps: () -> [RunningApp]
    private let onRestoreOutcome: ((RestoreOutcome) -> Void)?
    var onRuleBatch: ((Int) -> Void)?
    var onMove: ((Move) -> Void)?
    private var retryGeneration: UInt64 = 0
    private var launchGeneration: UInt64 = 0
    private var pendingLaunches = 0
    private var pendingRetries = 0
    var hasPendingRetries: Bool { pendingRetries > 0 }
    var hasPendingWork: Bool { pendingLaunches > 0 || hasPendingRetries }

    func cancelLaunches() {
        launchGeneration &+= 1
        pendingLaunches = 0
    }

    func cancelRetries() {
        retryGeneration &+= 1
        pendingRetries = 0
    }

    /// Stops launch polling and rule retries. Returns whether any were still scheduled.
    @discardableResult
    func cancelPendingWork() -> Bool {
        let hadPendingWork = hasPendingWork
        cancelLaunches()
        cancelRetries()
        return hadPendingWork
    }

    init(screenSession: ScreenSessionService,
         configManager: ConfigManager,
         windowManager: WindowManager,
         ruleEngine: RuleEngine,
         snapshotStore: LayoutSnapshotStore,
         scheduleAfter: @escaping (TimeInterval, @escaping () -> Void) -> Void,
         runningApps: @escaping () -> [RunningApp] = RunningApp.current,
         onRestoreOutcome: ((RestoreOutcome) -> Void)? = nil) {
        self.screenSession = screenSession
        self.configManager = configManager
        self.windowManager = windowManager
        self.ruleEngine = ruleEngine
        self.snapshotStore = snapshotStore
        self.scheduleAfter = scheduleAfter
        self.runningApps = runningApps
        self.onRestoreOutcome = onRestoreOutcome
    }

    struct RulePreview {
        let matcher: String
        let target: String
        let screenName: String?
        let apps: [String]
    }

    /// Resolve once per batch, in config order. A disconnected destination does
    /// not claim the app. Explicit exclusions never enter the retry queue.
    private struct Destinations {
        let rules: [(match: RuleEngine.RuleMatch, screen: ScreenInfo?)]
        let exclusions: [AppMatcher]

        func index(bundleId: String?, name: String?) -> Int? {
            guard !exclusions.contains(where: { $0.matches(bundleId: bundleId, appName: name) }) else { return nil }
            return rules.firstIndex {
                $0.screen != nil && $0.match.rule.app.matches(bundleId: bundleId, appName: name)
            }
        }
    }

    private func destinations(_ configuration: Configuration) -> Destinations {
        let matches = ruleEngine.matchRules(configuration: configuration, screenCount: screenSession.screenCount)
        return Destinations(rules: matches.map { match in
            (match, screenSession.screenDetector.screenInfo(forAlias: match.targetScreenAlias, configuration: configuration))
        }, exclusions: configuration.windowFilter?.excludedApps ?? [])
    }

    /// A preview only consults the application list. Reading window titles and
    /// asking for Accessibility access can wait for a deliberate Apply.
    func preview() -> [RulePreview] {
        let targets = destinations(configManager.configuration)
        var names = [Int: [String]]()
        for app in runningApps() {
            guard let index = targets.index(bundleId: app.bundleId, name: app.name) else { continue }
            names[index, default: []].append(app.name ?? app.bundleId ?? "Unknown app")
        }
        return targets.rules.enumerated().map { index, entry in
            let matcher = entry.match.rule.app
            let label = [matcher.bundleId, matcher.nameContains.map { "name contains \($0)" }]
                .compactMap { $0 }.joined(separator: " or ")
            return RulePreview(matcher: label, target: entry.match.targetScreenAlias,
                               screenName: entry.screen?.name, apps: names[index, default: []].sorted())
        }
    }

    func applyAllRules() -> ApplyResult {
        let config = configManager.configuration
        guard !config.effectiveRules.isEmpty else {
            return .noRulesConfigured
        }

        return .applied(moveCount: applyResolvedRules(configuration: config))
    }

    /// Applies rules after a restore. Rule apps are left out of the snapshot restore, so they
    /// get the same retry treatment: a running app whose windows AX cannot see yet (common
    /// right after a display change or wake) is retried with backoff.
    @discardableResult
    func applyRulesIfAvailable(useOtherProfiles: Bool = false) -> Int? {
        let config = configManager.configuration
        guard !config.effectiveRules.isEmpty else {
            return nil
        }

        return applyResolvedRules(configuration: config, retryAttempt: 0, useOtherProfiles: useOtherProfiles)
    }

    @discardableResult
    func applyFallbackRulesIfAvailable() -> Int? {
        applyRulesIfAvailable(useOtherProfiles: true)
    }

    func handleAppLaunch(bundleId: String?, appName: String?, keeping positioned: Set<AXUIElement> = [],
                         completion: @escaping (AppLaunchResult?) -> Void) {
        let config = configManager.configuration
        guard !config.effectiveRules.isEmpty else {
            completion(nil)
            return
        }

        guard let matchedBundleId = bundleId,
              destinations(config).index(bundleId: matchedBundleId, name: appName) != nil else {
            completion(nil)
            return
        }

        let generation = launchGeneration
        let topology = screenSession.screenDetector.topologyFingerprint
        waitForWindows(
            bundleId: matchedBundleId,
            generation: generation,
            action: { [weak self] windows in
                guard let self else { return }
                let currentConfig = self.configManager.configuration
                let targets = self.destinations(currentConfig)
                guard generation == self.launchGeneration,
                      windows.contains(where: { !positioned.contains($0.axWindow) }),
                      topology == self.screenSession.screenDetector.topologyFingerprint,
                      let index = targets.index(bundleId: matchedBundleId, name: appName),
                      let screen = targets.rules[index].screen else {
                    completion(nil)
                    return
                }
                var placements: [Move] = []
                let moves = self.applyWindows(windows, to: screen, configuration: currentConfig,
                                              keeping: positioned) {
                    placements.append($0)
                }
                completion(AppLaunchResult(appName: appName ?? "app",
                                           targetScreenAlias: targets.rules[index].match.targetScreenAlias,
                                           moveCount: moves, placements: placements))
            },
            onTimeout: {
                completion(nil)
            }
        )
    }

    private func waitForWindows(bundleId: String,
                                generation: UInt64,
                                attempt: Int = 1,
                                action: @escaping ([WindowManager.WindowInfo]) -> Void,
                                onTimeout: (() -> Void)? = nil) {
        guard generation == launchGeneration, screenSession.screenDetector.liveGeometryMatchesScreens()
        else { onTimeout?(); return }
        let windows = windowManager.getWindows(bundleId: bundleId,
            filter: WindowFilter(configuration: configManager.configuration))
        if !windows.isEmpty {
            action(windows)
        } else if attempt < Constants.Timing.appLaunchPollMaxAttempts {
            pendingLaunches += 1
            scheduleAfter(Constants.Timing.appLaunchPollInterval) { [weak self] in
                guard let self, self.launchGeneration == generation else { onTimeout?(); return }
                self.pendingLaunches -= 1
                self.waitForWindows(
                    bundleId: bundleId,
                    generation: generation,
                    attempt: attempt + 1,
                    action: action,
                    onTimeout: onTimeout
                )
            }
        } else {
            Log.rule.info(
                "Launch rule: gave up waiting for windows of \(bundleId) after \(Constants.Timing.appLaunchPollMaxAttempts) attempts"
            )
            onTimeout?()
        }
    }

    /// - Parameter retryAttempt: nil disables retries (manual "apply rules").
    private func applyResolvedRules(configuration: Configuration, retryAttempt: Int? = nil,
                                    pending: Set<String>? = nil, useOtherProfiles: Bool = false) -> Int {
        guard screenSession.screenDetector.liveGeometryMatchesScreens() else { return 0 }
        let targets = destinations(configuration)
        let filter = WindowFilter(configuration: configuration)
        let windows = pending.map { windowManager.getWindows(bundleIds: $0, filter: filter) }
            ?? windowManager.getAllWindows(filter: filter)
        let groups = Dictionary(grouping: windows, by: { $0.bundleId ?? "pid:\($0.pid)" })
        let profiles = useOtherProfiles ? snapshotStore.fallbackProfiles(
            excluding: screenSession.currentProfileKey, screens: screenSession.currentScreens,
            excludeAppMatchers: [], windowFilter: filter
        ) : []
        var applied = 0
        for appWindows in groups.values {
            guard let win = appWindows.first,
                  let index = targets.index(bundleId: win.bundleId, name: win.appName),
                  let screen = targets.rules[index].screen else { continue }
            applied += applyWindows(appWindows, to: screen, configuration: configuration,
                                    fallbackProfiles: profiles, recordMove: onMove)
        }

        onRuleBatch?(applied)

        // One matcher can serve many apps, and one app can match several rules.
        // Only retry invisible apps. Re-resolve their destinations against live settings.
        guard let attempt = retryAttempt, attempt < Constants.Timing.snapshotMaxRetries else { return applied }
        let waiting = Set(runningApps().compactMap { app -> String? in
            guard let id = app.bundleId, pending?.contains(id) ?? true, groups[id] == nil,
                  targets.index(bundleId: id, name: app.name) != nil else { return nil }
            return id
        })
        guard !waiting.isEmpty else { return applied }

        let generation = retryGeneration
        let topology = screenSession.screenDetector.topologyFingerprint
        pendingRetries += 1
        let delay = Constants.Timing.snapshotRetryBaseDelay * pow(2, Double(attempt))
        scheduleAfter(delay) { [weak self] in
            guard let self, generation == self.retryGeneration else { return }
            self.pendingRetries -= 1
            guard topology == self.screenSession.screenDetector.topologyFingerprint else { return }
            let current = self.configManager.configuration
            guard !current.effectiveRules.isEmpty else { return }
            _ = self.applyResolvedRules(configuration: current, retryAttempt: attempt + 1, pending: waiting,
                                        useOtherProfiles: useOtherProfiles)
        }
        return applied
    }

    private func applyWindows(_ windows: [WindowManager.WindowInfo], to targetScreen: ScreenInfo,
                              configuration: Configuration, keeping positioned: Set<AXUIElement> = [],
                              fallbackProfiles: [LayoutSnapshot] = [],
                              recordMove: ((Move) -> Void)?) -> Int {
        guard screenSession.screenDetector.liveGeometryMatchesScreens() else { return 0 }
        func record(_ win: WindowManager.WindowInfo, _ frame: CGRect?) {
            guard let frame, !win.frame.isClose(to: frame, tolerance: Constants.Restore.inPlaceTolerance) else { return }
            recordMove?(Move(window: win.axWindow, before: win.frame, after: frame))
        }
        let screens = screenSession.currentScreens
        let windowFilter = WindowFilter(configuration: configuration)
        let profileKey = screenSession.currentProfileKey
        let savedWindows = snapshotStore.load(profileKey: profileKey)?.windows.filter {
            $0.bundleId == windows.first?.bundleId && windowFilter.allows(snapshot: $0)
                && $0.resolvedFrame(on: targetScreen, using: screens) != nil
        } ?? []
        let candidates = windows.map { win -> WindowMatchCandidate in
            let screen = CoordinateConverter.screenContainingAccessibilityPoint(
                CGPoint(x: win.frame.midX, y: win.frame.midY), in: screens
            )
            return WindowMatchCandidate(title: win.title, frame: win.frame,
                                        screenName: screen?.name ?? "Unknown", screenKey: screen?.uniqueKey,
                                        role: win.role, subrole: win.subrole)
        }
        let assignments = WindowMatcher.match(
            saved: savedWindows, running: candidates,
            savedElements: snapshotStore.identityElements(for: savedWindows, profileKey: profileKey),
            runningElements: windows.map(\.axWindow)
        )
        var savedByRunningIndex = Dictionary(uniqueKeysWithValues: assignments.map {
            ($0.runningIndex, savedWindows[$0.savedIndex])
        })

        if savedByRunningIndex.count < windows.count, !fallbackProfiles.isEmpty {
            // A rule owns the destination. Only borrow geometry recorded on that display.
            let sources = fallbackProfiles.map { profile in
                (profile.profileKey, profile.windows.filter {
                    $0.bundleId == windows.first?.bundleId && $0.screenKey == targetScreen.uniqueKey
                })
            }
            let extra = snapshotStore.fallbackMatches(from: sources, candidates: candidates,
                elements: windows.map(\.axWindow), claimed: Set(savedByRunningIndex.keys),
                hasPrimary: !savedWindows.isEmpty)
            for (saved, match) in extra { savedByRunningIndex[match.runningIndex] = saved }
        }

        var applied = 0
        var verified: [RestoreOutcome.Placement] = []
        var unverified: [RestoreOutcome.Drifted] = []
        var orphans: [RestoreOutcome.Orphan] = []
        let assignedSlots = Set(assignments.map(\.savedIndex))
        let unresolved = savedWindows.enumerated().filter { !assignedSlots.contains($0.offset) }.map(\.element)
        for (index, win) in windows.enumerated() {
            // Match first so a manually placed window's saved slot cannot go to a sibling.
            guard !positioned.contains(win.axWindow) else { continue }
            if let saved = savedByRunningIndex[index],
               let target = saved.resolvedFrame(on: targetScreen, using: screens) {
                if win.frame.isClose(to: target, tolerance: Constants.Restore.inPlaceTolerance) {
                    verified.append(.init(window: win.axWindow, saved: saved))
                    continue
                }
                // An application may impose a minimum size or refuse the request.
                // Undo must compare with the observed frame, never the requested one.
                record(win, windowManager.moveAndReadBack(win.axWindow, toFrame: target))
                // A request is not proof that AX honored the move. The next capture
                // confirms the target or records where the window actually settled.
                unverified.append(.init(window: win.axWindow, saved: saved, frame: nil, target: target))
                Log.rule.info("Restored saved geometry for \(win.appName) on \(targetScreen.name) at \(target.debugDescription)")
                applied += 1
                continue
            }

            let center = CGPoint(x: win.frame.midX, y: win.frame.midY)
            let isOnTarget = CoordinateConverter.containsAccessibilityPoint(
                center,
                in: targetScreen,
                screens: screens
            )
            if !unresolved.isEmpty {
                orphans.append(.init(window: win.axWindow, bundleId: win.bundleId ?? "",
                                     frame: isOnTarget ? win.frame : nil))
            }
            if isOnTarget { continue }

            windowManager.moveWindowToScreen(win.axWindow, currentFrame: win.frame, targetScreen: targetScreen)
            if recordMove != nil { record(win, windowManager.frame(of: win.axWindow)) }
            applied += 1
        }

        onRestoreOutcome?(.init(profileKey: profileKey, placedCount: verified.count,
                                drifted: unverified, orphans: orphans, unresolved: unresolved, verified: verified))
        return applied
    }
}
