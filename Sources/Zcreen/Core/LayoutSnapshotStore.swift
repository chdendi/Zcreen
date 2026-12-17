import Foundation
import Cocoa
import CryptoKit

/// One capture of the current layout plus the AX element each window came from.
struct CapturedLayout {
    let snapshot: LayoutSnapshot
    /// Aligned by index with `snapshot.windows`; nil when the source element is unknown.
    let elements: [AXUIElement?]
    var incompleteBundleIds: Set<String> = []
    /// Minimized windows are intentionally invisible to a capture, not evidence of closure.
    var minimizedElements: [String: [AXUIElement]] = [:]
}

/// What a finished restore actually achieved. Saves use it to keep windows that were not
/// put back from being written into the snapshot at the position macOS left them in.
struct RestoreOutcome {
    struct Placement {
        let window: AXUIElement
        let saved: WindowSnapshot
    }

    struct Drifted {
        let window: AXUIElement
        let saved: WindowSnapshot
        /// Nil when the restored position could not be read back.
        let frame: CGRect?
        var target: CGRect? = nil
    }

    struct Orphan {
        let window: AXUIElement
        let bundleId: String
        let frame: CGRect?
    }

    let profileKey: String
    let placedCount: Int
    /// The requested position was missed or could not be confirmed.
    let drifted: [Drifted]
    /// Unmatched running windows of apps that still have unresolved saved entries.
    let orphans: [Orphan]
    /// Saved windows of running apps that were never placed.
    let unresolved: [WindowSnapshot]
    var verified: [Placement] = []
    var canceled = false
    var inactiveWindowCount = 0

    var isComplete: Bool { drifted.isEmpty && unresolved.isEmpty }
}

class LayoutSnapshotStore: ObservableObject {
    @Published private(set) var savedProfileCount: Int = 0

    private let snapshotDir: URL
    private var cache: [String: LayoutSnapshot] = [:]
    /// Never lose the last pre-launch layout to a cold capture during archive throttling.
    private var needsLaunchArchive = Set<String>()
    private weak var screenDetector: ScreenDetector?
    /// The in-flight restore, if any. Retry and verification closures only act while their
    /// run is still the active one, so a newer restore or a cancel silently ends older chains.
    private var activeRestore: RestoreRun?
    var onRestoreMove: ((AXUIElement, CGRect, CGRect) -> Void)?
    var onStaleDisplays: (() -> Void)?
    /// Per profile: the AX element each saved entry was captured from in this session.
    private var windowIdentities: [String: [(snapshot: WindowSnapshot, element: AXUIElement)]] = [:]
    private let scheduleAfter: (TimeInterval, @escaping () -> Void) -> Void
    private let runningBundleIds: () -> Set<String>

    init(snapshotDirectory: URL? = nil, loadExisting: Bool = true, screenDetector: ScreenDetector? = nil,
         scheduleAfter: @escaping (TimeInterval, @escaping () -> Void) -> Void = { delay, action in
             DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: action)
         },
         runningBundleIds: @escaping () -> Set<String> = {
             Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
         }) {
        self.scheduleAfter = scheduleAfter
        self.runningBundleIds = runningBundleIds
        let configDir = snapshotDirectory ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/zcreen/snapshots")
        self.snapshotDir = configDir
        self.screenDetector = screenDetector
        try? FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
        if loadExisting {
            loadAll()
        }
    }

    /// Allow the store to be constructed before the orchestrator wires up the detector.
    func setScreenDetector(_ detector: ScreenDetector) {
        self.screenDetector = detector
    }

    @discardableResult
    func save(snapshot: LayoutSnapshot) -> Bool {
        do {
            let data = try encode(snapshot)
            let key = snapshot.profileKey
            let preserveStartup = needsLaunchArchive.contains(key)
            let stale = try archiveSnapshot(profileKey: key, force: preserveStartup,
                                            fallback: preserveStartup ? cache[key] : nil)
            try write(snapshot, data: data)
            pruneHistory(stale)
            Log.snapshot.info("Saved snapshot for '\(snapshot.profileLabel)' (\(snapshot.windows.count) windows)")
            return true
        } catch {
            Log.snapshot.error("Failed to save snapshot: \(error.localizedDescription)")
            return false
        }
    }

    private func write(_ snapshot: LayoutSnapshot, data: Data) throws {
        let fileURL = snapshotFileLocation(for: snapshot.profileKey)
        try data.write(to: fileURL, options: .atomic)
        cache[snapshot.profileKey] = snapshot
        needsLaunchArchive.remove(snapshot.profileKey)
        savedProfileCount = cache.count
    }

    private func encode(_ snapshot: LayoutSnapshot) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(snapshot)
    }

    func load(profileKey: String) -> LayoutSnapshot? {
        cache[profileKey] ?? migrateLegacySnapshot(profileKey: profileKey)
    }

    private func migrateLegacySnapshot(profileKey: String) -> LayoutSnapshot? {
        guard let screens = screenDetector?.screens, !screens.isEmpty,
              screens.map(\.uniqueKey).sorted().joined(separator: "+") == profileKey else { return nil }
        let legacyKeys = screens.map { "\($0.vendorID)-\($0.modelID)-\($0.serialNumber)" }
        // A zero serial number may have collapsed two identical displays in the old
        // format. Preserve that file rather than guessing which monitor it meant.
        guard Set(legacyKeys).count == screens.count,
              let old = cache[legacyKeys.sorted().joined(separator: "+")] else { return nil }
        let mapping = Dictionary(uniqueKeysWithValues: zip(legacyKeys, screens.map(\.uniqueKey)))
        let migrated = LayoutSnapshot(profileKey: profileKey, profileLabel: old.profileLabel,
            timestamp: old.timestamp, windows: old.windows.map { window in
                WindowSnapshot(bundleId: window.bundleId, appName: window.appName, windowTitle: window.windowTitle,
                    frame: window.frame, screenName: window.screenName,
                    screenKey: window.screenKey.flatMap { mapping[$0] ?? $0 }, relativeFrame: window.relativeFrame,
                    windowRole: window.windowRole, windowSubrole: window.windowSubrole)
            })
        guard save(snapshot: migrated) else { return nil }
        Log.snapshot.info("Migrated legacy snapshot to UUID profile; original file preserved")
        return migrated
    }

    func savedProfiles() -> [(key: String, label: String, windowCount: Int, date: Date)] {
        cache.values
            .sorted { $0.timestamp > $1.timestamp }
            .map { (key: $0.profileKey, label: $0.profileLabel, windowCount: $0.windows.count, date: $0.timestamp) }
    }

    func savedTimestamp(for key: String) -> Date? { cache[key]?.timestamp }

    func savedAppNames(for profileKey: String) -> [String] {
        guard let snapshot = cache[profileKey] else { return [] }
        var seen = Set<String>()
        return snapshot.windows.compactMap { w in
            guard !w.appName.isEmpty, seen.insert(w.appName).inserted else { return nil }
            return w.appName
        }
    }

    func snapshotFileURL(for profileKey: String) -> URL? {
        guard cache[profileKey] != nil else { return nil }
        let fileURL = snapshotFileLocation(for: profileKey)
        return FileManager.default.fileExists(atPath: fileURL.path) ? fileURL : nil
    }

    // MARK: - Capture

    func captureLayout(profileKey: String, profileLabel: String, windowManager: WindowManager,
                       screens: [ScreenInfo], excludeAppMatchers: [AppMatcher] = [],
                       windowFilter: WindowFilter) -> CapturedLayout {
        let inventory = windowManager.getWindowInventory()
        var minimized: [String: [AXUIElement]] = [:]
        if windowFilter.excludeMinimized {
            for window in inventory.windows where window.isMinimized {
                minimized[window.bundleId ?? "", default: []].append(window.axWindow)
            }
        }
        let allWindows = inventory.windows.filter {
            windowFilter.allows(window: $0) &&
                !isExcluded(bundleId: $0.bundleId, appName: $0.appName, excludeAppMatchers: excludeAppMatchers)
        }
        let pairs = allWindows.map { win -> (snapshot: WindowSnapshot, element: AXUIElement) in
            let screen = findScreen(for: win.frame, in: screens)
            let snapshot = WindowSnapshot(
                bundleId: win.bundleId ?? "",
                appName: win.appName,
                windowTitle: win.title,
                frame: WindowSnapshot.CodableRect(win.frame),
                screenName: screen?.name ?? "Unknown",
                screenKey: screen?.uniqueKey,
                relativeFrame: screen.flatMap { screen in
                    guard let screenFrame = CoordinateConverter.accessibilityScreenFrame(for: screen, screens: screens) else {
                        return nil
                    }
                    return WindowSnapshot.CodableRect.relative(from: win.frame, in: screenFrame)
                },
                windowRole: win.role,
                windowSubrole: win.subrole
            )
            return (snapshot, win.axWindow)
        }
        .sorted { Self.compareWindowSnapshots($0.snapshot, $1.snapshot) }

        return CapturedLayout(
            snapshot: LayoutSnapshot(profileKey: profileKey, profileLabel: profileLabel,
                                     timestamp: Date(), windows: pairs.map(\.snapshot)),
            elements: pairs.map { Optional($0.element) },
            incompleteBundleIds: inventory.incompleteBundleIds, minimizedElements: minimized
        )
    }

    func captureSnapshot(profileKey: String, profileLabel: String, windowManager: WindowManager,
                         screens: [ScreenInfo], excludeAppMatchers: [AppMatcher] = [],
                         windowFilter: WindowFilter) -> LayoutSnapshot {
        captureLayout(profileKey: profileKey, profileLabel: profileLabel, windowManager: windowManager,
                      screens: screens, excludeAppMatchers: excludeAppMatchers, windowFilter: windowFilter).snapshot
    }

    // MARK: - Window identity

    /// Remember which AX element each entry of `profileKey`'s snapshot came from, so a later
    /// restore in this session can pair them exactly instead of guessing by title and size.
    func rememberIdentities(profileKey: String, windows: [WindowSnapshot], elements: [AXUIElement?]) {
        windowIdentities[profileKey] = zip(windows, elements).compactMap { window, element in
            element.map { (snapshot: window, element: $0) }
        }
    }

    /// Known AX elements for `saved`, aligned by index; nil where none is known.
    func identityElements(for saved: [WindowSnapshot], profileKey: String) -> [AXUIElement?] {
        var available = windowIdentities[profileKey] ?? []
        return saved.map { window in
            guard let index = available.firstIndex(where: { $0.snapshot == window }) else { return nil }
            return available.remove(at: index).element
        }
    }

    // MARK: - Restore

    var isRestoreInFlight: Bool { activeRestore != nil }

    /// A snap supersedes retries and delayed frame verification for just this window.
    func userDidSnap(_ window: AXUIElement) {
        guard let run = activeRestore else { return }
        let identities = identityElements(for: run.pending, profileKey: run.profileKey)
        run.pending = zip(run.pending, identities).compactMap { saved, identity in
            if let identity, CFEqual(window, identity) { return nil }
            return saved
        }
        run.dropWindow(window)
        if run.moved.isEmpty, run.pending.isEmpty, run.fallbacks.isEmpty {
            completeRestore(run, drifted: [], canceled: run.placed.isEmpty)
        }
    }

    /// Stops the in-flight restore. Returns whether one was still placing or verifying windows.
    @discardableResult
    func cancelRestore() -> Bool {
        guard let run = activeRestore else { return false }
        // A canceled restore still owns the positions it may have changed.
        let unverified = run.moved.map {
            RestoreOutcome.Drifted(window: $0.window, saved: $0.saved, frame: nil, target: $0.target)
        }
        completeRestore(run, drifted: unverified, canceled: true)
        return true
    }

    /// Only current versions from other display sets are candidates. Never use
    /// absolute desktop coordinates from another arrangement.
    func fallbackProfiles(excluding key: String, screens: [ScreenInfo],
                          excludeAppMatchers: [AppMatcher], windowFilter: WindowFilter) -> [LayoutSnapshot] {
        let connected = Set(screens.map(\.uniqueKey))
        let active = runningBundleIds()
        return cache.values.compactMap { profile -> LayoutSnapshot? in
            guard profile.profileKey != key else { return nil }
            let windows = profile.windows.filter { saved in
                guard active.contains(saved.bundleId), let screen = saved.screenKey, connected.contains(screen),
                      let rect = saved.relativeFrame, rect.width > 0, rect.height > 0 else { return false }
                return windowFilter.allows(snapshot: saved) &&
                    !isExcluded(bundleId: saved.bundleId, appName: saved.appName, excludeAppMatchers: excludeAppMatchers)
            }
            guard !windows.isEmpty else { return nil }
            return LayoutSnapshot(profileKey: profile.profileKey, profileLabel: profile.profileLabel,
                                  timestamp: profile.timestamp, windows: windows)
        }.sorted { $0.timestamp == $1.timestamp ? $0.profileKey < $1.profileKey : $0.timestamp > $1.timestamp }
    }

    typealias FallbackSource = (key: String, windows: [WindowSnapshot])

    /// Match against the full app group so a sibling cannot inherit a slot
    /// already taken by a primary match. Only unclaimed live windows are moved.
    func fallbackMatches(from sources: [FallbackSource], candidates: [WindowMatchCandidate],
                         elements: [AXUIElement], claimed: Set<Int>,
                         hasPrimary: Bool) -> [(WindowSnapshot, WindowMatchAssignment)] {
        var used = claimed
        var result: [(WindowSnapshot, WindowMatchAssignment)] = []
        for source in sources {
            if used.count == candidates.count { break }
            let matches = WindowMatcher.match(
                saved: source.windows, running: candidates,
                savedElements: identityElements(for: source.windows, profileKey: source.key),
                runningElements: elements
            )
            for match in matches where !used.contains(match.runningIndex) {
                let other = source.windows[match.savedIndex]
                let title = other.windowTitle
                let uniqueTitle = title?.isEmpty == false && title == candidates[match.runningIndex].title
                    && candidates.filter { $0.title == title }.count == 1
                    && source.windows.filter { $0.windowTitle == title }.count == 1
                guard match.isIdentity || uniqueTitle ||
                    (!hasPrimary && candidates.count == 1 && source.windows.count == 1) else { continue }
                used.insert(match.runningIndex)
                result.append((other, match))
            }
        }
        return result
    }

    func restoreSnapshot(_ snapshot: LayoutSnapshot, windowManager: WindowManager,
                         excludeAppMatchers: [AppMatcher] = [], windowFilter: WindowFilter,
                         fallbackProfiles: [LayoutSnapshot] = [],
                         completion: ((RestoreOutcome) -> Void)? = nil) {
        cancelRestore()
        let savedWindows = snapshot.windows.filter {
            !isExcluded(bundleId: $0.bundleId, appName: $0.appName, excludeAppMatchers: excludeAppMatchers) &&
                windowFilter.allows(snapshot: $0)
        }
        let run = RestoreRun(profileKey: snapshot.profileKey, profileLabel: snapshot.profileLabel,
                             windowManager: windowManager, excludeAppMatchers: excludeAppMatchers,
                             windowFilter: windowFilter, pending: savedWindows, completion: completion)
        for profile in fallbackProfiles {
            for (id, windows) in Dictionary(grouping: profile.windows, by: \.bundleId) {
                run.fallbacks[id, default: []].append((profile.profileKey, windows))
            }
        }
        run.topology = screenDetector?.topologyFingerprint
        activeRestore = run
        restoreAttempt(run, attempt: 0)
    }

    /// A display notification may still be waiting on the main queue when an
    /// earlier retry or final verification is due. Never replay stale coordinates.
    private func canContinue(_ run: RestoreRun) -> Bool {
        guard run === activeRestore else { return false }
        guard let detector = screenDetector else { return true }
        guard detector.topologyFingerprint == run.topology, detector.liveGeometryMatchesScreens() else {
            cancelRestore()
            onStaleDisplays?()
            return false
        }
        return true
    }

    private func restoreAttempt(_ run: RestoreRun, attempt: Int) {
        guard canContinue(run) else { return }
        let bundles = Set(run.pending.map(\.bundleId)).union(run.fallbacks.keys)
        let available = run.windowManager.getWindows(bundleIds: bundles).filter { window in
            run.windowFilter.allows(window: window) && !run.isCompleted(window.axWindow) &&
                !isExcluded(bundleId: window.bundleId, appName: window.appName,
                            excludeAppMatchers: run.excludeAppMatchers)
        }
        guard canContinue(run) else { return }
        let currentScreens = currentScreensSnapshot()
        let activeApps = runningBundleIds()
        let savedByBundle = Dictionary(grouping: run.pending, by: \.bundleId)
        let runningByBundle = Dictionary(grouping: available, by: { $0.bundleId ?? "" })
        var stillPending: [WindowSnapshot] = []
        var requested = 0
        Log.snapshot.info("RESTORE: profile '\(run.profileLabel)', attempt \(attempt), \(run.pending.count) pending saved windows, \(available.count) available")

        for bundleId in bundles.sorted() {
            let saved = savedByBundle[bundleId] ?? []
            let running = runningByBundle[bundleId] ?? []
            if saved.count > 1 || running.count > 1 { run.ambiguousBundles.insert(bundleId) }
            guard !running.isEmpty else {
                if activeApps.contains(bundleId) {
                    stillPending.append(contentsOf: saved)
                } else {
                    run.fallbacks[bundleId] = nil
                    run.inactiveWindowCount += saved.count
                }
                continue
            }
            let candidates = running.map { window -> WindowMatchCandidate in
                let screen = currentScreenContext(for: window.frame, in: currentScreens)
                return WindowMatchCandidate(title: window.title, frame: window.frame, screenName: screen.name,
                    screenKey: screen.key, role: window.role, subrole: window.subrole)
            }
            let assignments = WindowMatcher.match(
                saved: saved, running: candidates,
                savedElements: identityElements(for: saved, profileKey: run.profileKey),
                runningElements: running.map(\.axWindow),
                previouslyAmbiguous: run.ambiguousBundles.contains(bundleId)
            )
            let matchedSaved = Set(assignments.map(\.savedIndex))
            var matchedRunning = Set(assignments.map(\.runningIndex))
            var placements = assignments.sorted { $0.savedIndex < $1.savedIndex }.map {
                (saved[$0.savedIndex], $0, false)
            }
            let sources = run.fallbacks.removeValue(forKey: bundleId) ?? []
            let additional = fallbackMatches(from: sources, candidates: candidates,
                elements: running.map(\.axWindow), claimed: matchedRunning, hasPrimary: !saved.isEmpty)
            for (other, match) in additional {
                matchedRunning.insert(match.runningIndex)
                placements.append((other, match, true))
            }
            for (savedWindow, assignment, fallback) in placements {
                let window = running[assignment.runningIndex]
                let target = savedWindow.resolvedFrame(using: currentScreens)
                let confidence = assignment.isLowConfidence ? "low-confidence" : "matched"
                let label = fallback ? "other profile" : (assignment.isIdentity ? "identity" : confidence)
                let name = savedWindow.appName
                run.markPlaced(window.axWindow, saved: savedWindow)
                // Re-setting a frame the window already has still makes apps re-layout and flicker.
                if window.frame.isClose(to: target, tolerance: Constants.Restore.inPlaceTolerance) {
                    Log.snapshot.info("RESTORE: \(label) '\(name)' already in place")
                    continue
                }
                Log.snapshot.info("RESTORE: \(label) '\(name)' [score=\(assignment.score)] → \(target)")
                let actual = run.windowManager.moveAndReadBack(window.axWindow, toFrame: target)
                if let actual, !actual.isClose(to: window.frame, tolerance: Constants.Restore.inPlaceTolerance) {
                    onRestoreMove?(window.axWindow, window.frame, actual)
                }
                run.moved.append((window: window.axWindow, saved: savedWindow, target: target))
                requested += 1
            }
            for (index, window) in running.enumerated() where !matchedRunning.contains(index) {
                run.noteOrphan(window)
            }
            if activeApps.contains(bundleId) {
                stillPending.append(contentsOf: saved.enumerated().filter { !matchedSaved.contains($0.offset) }.map(\.element))
            }
        }
        run.pending = stillPending
        Log.snapshot.info("RESTORE: requested \(requested) window moves; \(stillPending.count) windows pending")

        guard !stillPending.isEmpty || !run.fallbacks.isEmpty, attempt < Constants.Timing.snapshotMaxRetries else {
            if !stillPending.isEmpty {
                Log.snapshot.warning("RESTORE: retry limit reached; \(stillPending.count) saved windows remain unmatched")
            }
            finishRestore(run)
            return
        }
        let delay = Constants.Timing.snapshotRetryBaseDelay * pow(2, Double(attempt))
        scheduleAfter(delay) { [weak self] in
            self?.restoreAttempt(run, attempt: attempt + 1)
        }
    }

    /// Re-reads moved windows once they had time to settle. Apps (and macOS itself, while a
    /// display finishes negotiating) sometimes move a window again right after we set it.
    private func finishRestore(_ run: RestoreRun) {
        guard run === activeRestore else { return }
        guard !run.moved.isEmpty else {
            completeRestore(run, drifted: [])
            return
        }
        scheduleAfter(Constants.Timing.restoreVerifyDelay) { [weak self] in
            guard let self, self.canContinue(run) else { return }
            var drifted: [RestoreOutcome.Drifted] = []
            for move in run.moved {
                var actual = run.windowManager.frame(of: move.window)
                if let frame = actual, !frame.isClose(to: move.target, tolerance: Constants.Restore.driftTolerance) {
                    let name = move.saved.appName
                    Log.snapshot.info("RESTORE: '\(name)' drifted to \(frame); re-applying \(move.target)")
                    actual = run.windowManager.moveAndReadBack(move.window, toFrame: move.target)
                    if let actual, !actual.isClose(to: frame, tolerance: Constants.Restore.inPlaceTolerance) {
                        self.onRestoreMove?(move.window, frame, actual)
                    }
                }
                if actual?.isClose(to: move.target, tolerance: Constants.Restore.driftTolerance) != true {
                    drifted.append(.init(window: move.window, saved: move.saved, frame: actual, target: move.target))
                }
            }
            self.completeRestore(run, drifted: drifted)
        }
    }

    private func completeRestore(_ run: RestoreRun, drifted: [RestoreOutcome.Drifted], canceled: Bool = false) {
        activeRestore = nil
        let unresolvedBundles = Set(run.pending.map(\.bundleId))
        let orphans = run.orphans
            .filter { unresolvedBundles.contains($0.bundleId) }
            .map { orphan in
                let frame = canceled ? nil : run.windowManager.frame(of: orphan.window) ?? orphan.frame
                return RestoreOutcome.Orphan(window: orphan.window, bundleId: orphan.bundleId, frame: frame)
            }
        let verified = run.placed.filter { placement in !drifted.contains { CFEqual($0.window, placement.window) } }
        let outcome = RestoreOutcome(profileKey: run.profileKey, placedCount: verified.count,
                                     drifted: drifted, orphans: orphans, unresolved: run.pending, verified: verified,
                                     canceled: canceled, inactiveWindowCount: run.inactiveWindowCount)
        if canceled {
            Log.snapshot.info("RESTORE: canceled for '\(run.profileLabel)'")
        } else if outcome.isComplete {
            Log.snapshot.info("RESTORE: finished for '\(run.profileLabel)' (\(outcome.placedCount) windows placed)")
        } else {
            Log.snapshot.warning(
                "RESTORE: finished for '\(run.profileLabel)' with \(drifted.count) drifted and "
                + "\(run.pending.count) unresolved windows; their saved positions stay protected until moved by the user"
            )
        }
        run.completion?(outcome)
    }

    private func isExcluded(bundleId: String?, appName: String?, excludeAppMatchers: [AppMatcher]) -> Bool {
        excludeAppMatchers.contains { $0.matches(bundleId: bundleId, appName: appName) }
    }

    // MARK: - History

    /// Read only when History opens. Activation reads the file again because
    /// automatic saves may have rotated it out while the user was choosing.
    func versions(for key: String) -> [LayoutSnapshot] {
        let current = load(profileKey: key)
        var versions: [LayoutSnapshot] = []
        for url in historyVersions(in: historyDirectory(for: key)).reversed() {
            guard let (snapshot, _) = archivedVersion(at: url, key: key, current: current),
                  !versions.contains(where: { $0.windows == snapshot.windows }) else { continue }
            versions.append(snapshot)
        }
        return versions
    }

    private func archivedVersion(at url: URL, key: String, current: LayoutSnapshot?) -> (LayoutSnapshot, Data)? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: url),
              let snapshot = try? decoder.decode(LayoutSnapshot.self, from: data),
              snapshot.profileKey == key, !snapshot.windows.isEmpty, snapshot.windows != current?.windows
        else { return nil }
        return (snapshot, data)
    }

    /// Promote the newest valid layout that differs from the active snapshot.
    /// A manual save can have already archived a copy of the active layout.
    func activatePreviousVersion(profileKey: String) throws -> Bool {
        try activateVersion(profileKey: profileKey, selected: nil)
    }

    /// Always read from the archive again: it may have rotated since the menu opened.
    func activateVersion(profileKey: String, selected: LayoutSnapshot?) throws -> Bool {
        if let selected, selected.profileKey != profileKey { return false }
        let current = cache[profileKey]
        for version in historyVersions(in: historyDirectory(for: profileKey)).reversed() {
            guard let (snapshot, data) = archivedVersion(at: version, key: profileKey, current: current) else { continue }
            if let selected, snapshot.timestamp != selected.timestamp || snapshot.windows != selected.windows { continue }

            let stale = try archiveSnapshot(profileKey: profileKey, force: true, fallback: current)
            try write(snapshot, data: data)
            windowIdentities.removeValue(forKey: profileKey)
            pruneHistory(stale)
            Log.snapshot.info("Activated historical layout for '\(snapshot.profileLabel)'")
            return true
        }
        return false
    }

    /// Copies the current file for `profileKey` into `history/<hash>/` before it is replaced,
    /// so a bad save can be rolled back. Automatic overwrites are archived at most
    /// once per `minArchiveInterval`; `force` archives regardless (manual saves).
    func archiveCurrentVersion(profileKey: String, force: Bool) {
        do {
            pruneHistory(try archiveSnapshot(profileKey: profileKey, force: force, fallback: cache[profileKey]))
            if force { needsLaunchArchive.remove(profileKey) }
        } catch {
            Log.snapshot.warning("Could not archive previous snapshot: \(error.localizedDescription)")
        }
    }

    /// Returns versions that can be pruned once the caller has committed the new snapshot.
    private func archiveSnapshot(profileKey: String, force: Bool, fallback: LayoutSnapshot? = nil) throws -> ArraySlice<URL> {
        let source = snapshotFileLocation(for: profileKey)
        let files = FileManager.default
        let hasSource = files.fileExists(atPath: source.path)
        guard hasSource || fallback != nil else { return [] }
        let directory = historyDirectory(for: profileKey)
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        let versions = historyVersions(in: directory)
        let now = Date()
        let timestamp = Self.historyFormatter.string(from: now)
        // copyItem preserves the modification date of the old layout. The archive
        // filename, before any optional sequence suffix, records the actual copy time.
        if !force, let newest = versions.last,
           let date = Self.historyFormatter.date(from: String(newest.lastPathComponent.prefix(timestamp.count))),
           (0..<Constants.SnapshotHistory.minArchiveInterval).contains(now.timeIntervalSince(date)) {
            return []
        }
        var destination = directory.appendingPathComponent("\(timestamp).json")
        var sequence = 0
        while files.fileExists(atPath: destination.path) {
            sequence += 1
            let suffix = String(format: "%04d", sequence)
            destination = directory.appendingPathComponent("\(timestamp)-\(suffix).json")
        }
        if hasSource {
            try files.copyItem(at: source, to: destination)
        } else if let fallback {
            try encode(fallback).write(to: destination, options: .atomic)
        }
        return versions.dropLast(Constants.SnapshotHistory.maxVersions - 1)
    }

    private func pruneHistory(_ stale: ArraySlice<URL>) {
        for version in stale {
            try? FileManager.default.removeItem(at: version)
        }
    }

    func historyDirectory(for profileKey: String) -> URL {
        snapshotDir.appendingPathComponent("history", isDirectory: true)
            .appendingPathComponent(fileNameHash(profileKey), isDirectory: true)
    }

    func historyVersions(in directory: URL) -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil
        )) ?? []
        // Timestamped names sort chronologically.
        return files.filter { $0.pathExtension == "json" }.sorted {
            $0.deletingPathExtension().lastPathComponent < $1.deletingPathExtension().lastPathComponent
        }
    }

    private static let historyFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
        return formatter
    }()

    // MARK: - Private

    private func loadAll() {
        guard let files = try? FileManager.default.contentsOfDirectory(at: snapshotDir, includingPropertiesForKeys: nil)
        else { return }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        for file in files where file.pathExtension == "json" {
            if let data = try? Data(contentsOf: file),
               let snapshot = try? decoder.decode(LayoutSnapshot.self, from: data) {
                cache[snapshot.profileKey] = snapshot
            }
        }
        needsLaunchArchive = Set(cache.keys)
        savedProfileCount = cache.count
        Log.snapshot.info("Loaded \(self.cache.count) cached snapshots")
    }

    private func snapshotFileLocation(for profileKey: String) -> URL {
        snapshotDir.appendingPathComponent("\(fileNameHash(profileKey)).json")
    }

    /// SHA256 hash of profile key → short hex string for filename
    private func fileNameHash(_ key: String) -> String {
        let digest = SHA256.hash(data: Data(key.utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    private func findScreen(for windowFrame: CGRect, in screens: [ScreenInfo]) -> ScreenInfo? {
        let center = CGPoint(x: windowFrame.midX, y: windowFrame.midY)
        return CoordinateConverter.screenContainingAccessibilityPoint(center, in: screens)
    }

    /// Resolve the current screen for a window frame, returning both display name and persistent key.
    private func currentScreenContext(for frame: CGRect, in screens: [ScreenInfo]) -> (name: String, key: String?) {
        let center = CGPoint(x: frame.midX, y: frame.midY)
        if let screen = CoordinateConverter.screenContainingAccessibilityPoint(center, in: screens) {
            return (screen.name, screen.uniqueKey)
        }
        return ("Unknown", nil)
    }

    /// Prefer the injected `ScreenDetector` (single source of truth) and fall back to a
    /// directly-built list from `NSScreen.screens` for tests / standalone usage.
    private func currentScreensSnapshot() -> [ScreenInfo] {
        if let detectorScreens = screenDetector?.screens, !detectorScreens.isEmpty {
            return detectorScreens
        }
        return ScreenDetector.currentSystemScreens()
    }

    /// Canonical ordering for snapshot windows, shared with merge logic so the
    /// "unchanged" comparison stays stable regardless of how a window list was built.
    static func sortedForSnapshot(_ windows: [WindowSnapshot]) -> [WindowSnapshot] {
        windows.sorted(by: compareWindowSnapshots)
    }

    static func compareWindowSnapshots(_ lhs: WindowSnapshot, _ rhs: WindowSnapshot) -> Bool {
        // Lexicographic order over a stable key tuple. Split into two tuples because Swift only
        // synthesizes Comparable for tuples up to 6 elements.
        let lKey1 = (lhs.bundleId, lhs.appName, lhs.windowTitle ?? "", lhs.windowRole ?? "", lhs.windowSubrole ?? "", lhs.screenName)
        let rKey1 = (rhs.bundleId, rhs.appName, rhs.windowTitle ?? "", rhs.windowRole ?? "", rhs.windowSubrole ?? "", rhs.screenName)
        if lKey1 != rKey1 { return lKey1 < rKey1 }
        return (lhs.frame.x, lhs.frame.y, lhs.frame.width, lhs.frame.height) <
               (rhs.frame.x, rhs.frame.y, rhs.frame.width, rhs.frame.height)
    }
}

/// Mutable state of one restore chain (initial attempt, retries and verification).
private final class RestoreRun {
    let profileKey: String
    let profileLabel: String
    let windowManager: WindowManager
    let excludeAppMatchers: [AppMatcher]
    let windowFilter: WindowFilter
    let completion: ((RestoreOutcome) -> Void)?
    var pending: [WindowSnapshot]
    var fallbacks: [String: [LayoutSnapshotStore.FallbackSource]] = [:]
    var topology: String?
    var ambiguousBundles = Set<String>()
    var inactiveWindowCount = 0
    private var snapped: [AXUIElement] = []
    var moved: [(window: AXUIElement, saved: WindowSnapshot, target: CGRect)] = []
    private(set) var orphans: [RestoreOutcome.Orphan] = []
    private(set) var placed: [RestoreOutcome.Placement] = []

    init(profileKey: String, profileLabel: String, windowManager: WindowManager,
         excludeAppMatchers: [AppMatcher], windowFilter: WindowFilter,
         pending: [WindowSnapshot], completion: ((RestoreOutcome) -> Void)?) {
        self.profileKey = profileKey
        self.profileLabel = profileLabel
        self.windowManager = windowManager
        self.excludeAppMatchers = excludeAppMatchers
        self.windowFilter = windowFilter
        self.pending = pending
        self.completion = completion
    }

    func isCompleted(_ window: AXUIElement) -> Bool {
        placed.contains { CFEqual($0.window, window) } || snapped.contains { CFEqual($0, window) }
    }

    func dropWindow(_ window: AXUIElement) {
        snapped.append(window)
        moved.removeAll { CFEqual($0.window, window) }
        placed.removeAll { CFEqual($0.window, window) }
        orphans.removeAll { CFEqual($0.window, window) }
    }

    func markPlaced(_ window: AXUIElement, saved: WindowSnapshot) {
        placed.append(.init(window: window, saved: saved))
        orphans.removeAll { CFEqual($0.window, window) }
    }

    func noteOrphan(_ window: WindowManager.WindowInfo) {
        orphans.removeAll { CFEqual($0.window, window.axWindow) }
        orphans.append(.init(window: window.axWindow, bundleId: window.bundleId ?? "", frame: window.frame))
    }
}
