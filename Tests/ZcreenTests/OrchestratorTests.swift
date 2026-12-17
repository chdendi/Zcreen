import XCTest
import ApplicationServices
@testable import Zcreen

final class OrchestratorTests: XCTestCase {
    func testFirstVisitBorrowsNewestConnectedDisplayGeometry() {
        checkOtherProfile(primary: [], expected: [borrowedFrame])
    }

    func testCurrentProfileWinsAndOnlyMissingSiblingBorrowsGeometry() {
        checkOtherProfile(primary: ["One"], titles: ["One", "Two"],
                          expected: [primaryFrame, borrowedFrame])
    }

    func testCurrentProfileWinsEvenWithNewerOtherProfile() {
        checkOtherProfile(primary: ["Two"], expected: [primaryFrame])
    }

    func testManualRestoreDoesNotBorrowOtherProfiles() {
        checkOtherProfile(primary: ["One"], titles: ["One", "Two"], manual: true, expected: [primaryFrame])
    }

    func testRuleBorrowsGeometryOnlyFromItsOwnDestination() {
        checkOtherProfile(primary: [], rule: "Portrait", expected: [borrowedFrame])
        checkOtherProfile(primary: [], rule: "Built-in", expected: [])
    }

    func testAmbiguousSameTitleWindowsDoNotBorrowOneSlot() {
        checkOtherProfile(primary: [], titles: ["Two", "Two"], expected: [])
    }

    func testUnrelatedWindowDoesNotInheritSiblingGeometry() {
        checkOtherProfile(primary: ["One"], titles: ["One", "Other"], expected: [primaryFrame])
    }

    private var borrowedFrame: CGRect { CGRect(x: 1612, y: 200, width: 500, height: 1000) }
    private var primaryFrame: CGRect { CGRect(x: 20, y: 30, width: 600, height: 400) }

    private func checkOtherProfile(primary: [String], titles: [String] = ["Two"], rule: String? = nil,
                                   manual: Bool = false, expected: [CGRect],
                                   file: StaticString = #filePath, line: UInt = #line) {
        let detector = ScreenDetector(shouldRegisterCallback: false)
        let portrait = makeScreen(displayID: 2, name: "Portrait",
                                  frame: CGRect(x: 1512, y: -1018, width: 1000, height: 2000))
        detector.setStateForTesting(screens: [makeScreen(), portrait], profileKey: "two")
        let id = "com.test.app"
        let config = ConfigManager(loadFromDisk: false, configDirectory: tempDirectory())
        if let rule {
            config.setStateForTesting(configuration: Configuration(version: 1,
                screens: [ScreenAlias(alias: "target", nameContains: rule)],
                rules: [Rule(app: AppMatcher(bundleId: id, nameContains: nil),
                             targetScreen: "target", profileOverrides: nil)], profiles: nil, windowFilter: nil))
        }
        let directory = tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = LayoutSnapshotStore(snapshotDirectory: directory, scheduleAfter: { _, _ in },
                                        runningBundleIds: { [id] })
        let manager = TestWindowManager()
        manager.windowsByBundle[id] = titles.enumerated().map { index, title in
            WindowManager.WindowInfo(pid: 1, bundleId: id, appName: "Test App", title: title,
                role: "AXWindow", subrole: "AXStandardWindow", isMinimized: false,
                frame: CGRect(x: 100, y: 100, width: 400, height: 300),
                axWindow: AXUIElementCreateApplication(pid_t(500 + index)))
        }
        let orchestrator = makeOrchestrator(screenDetector: detector, configManager: config,
                                            windowManager: manager, snapshotStore: store)
        for (index, key) in [portrait.uniqueKey, portrait.uniqueKey, "removed"].enumerated() {
            let window = WindowSnapshot(bundleId: id, appName: "Test App", windowTitle: "Two",
                frame: .init(CGRect(x: 4100, y: 200, width: 500, height: 1000)),
                screenName: "Portrait", screenKey: key,
                relativeFrame: .init(x: index == 1 ? 0.1 : 0.3, y: 0.1, width: 0.5, height: 0.5))
            XCTAssertTrue(store.save(snapshot: LayoutSnapshot(profileKey: "other-\(index)", profileLabel: "Other",
                timestamp: Date(timeIntervalSince1970: Double(index + 100)), windows: [window])))
        }
        if !primary.isEmpty {
            let current = makeLayoutSnapshot(profileKey: "two", profileLabel: "Two", titles: primary)
            XCTAssertTrue(store.save(snapshot: LayoutSnapshot(profileKey: "two", profileLabel: "Two",
                timestamp: Date(timeIntervalSince1970: 1), windows: current.windows)))
        }
        if manual { orchestrator.restoreCurrentLayout() }
        else { orchestrator.handleScreenChange(newProfileKey: "two") }
        XCTAssertEqual(manager.movedFrames, expected, file: file, line: line)
        XCTAssertEqual(store.load(profileKey: "two")?.windows.count ?? 0, primary.count, file: file, line: line)
    }

    func testWakeWithoutAutomaticRestoreReopensSaveGateAfterSettling() {
        let detector = makeScreenDetector(screen: makeScreen(), profileKey: "main", profileLabel: "Main")
        let store = TestSnapshotStore()
        let scheduler = TestScheduler()
        let power = PowerStateMonitor(observe: false)
        let orchestrator = makeOrchestrator(screenDetector: detector,
            configManager: ConfigManager(loadFromDisk: false, configDirectory: tempDirectory()),
            snapshotStore: store, scheduler: scheduler, powerMonitor: power)
        orchestrator.autoApplyOnScreenChange = false
        power.simulateScreenLocked(true)
        store.nextCapturedSnapshot = makeLayoutSnapshot(profileKey: "main", profileLabel: "Main", titles: ["Current"])
        power.simulateScreenLocked(false)
        orchestrator.performPeriodicAutoSaveForTesting()
        XCTAssertEqual(store.saveCallCount, 0)
        scheduler.runAll()
        XCTAssertEqual(store.saveCallCount, 1)
        XCTAssertEqual(store.restoreCallCount, 0)
    }

    func testWakeCooldownBeginDoesNotLeavePeriodicSavePermanentlyBlocked() {
        let detector = makeScreenDetector(screen: makeScreen(), profileKey: "main", profileLabel: "Main")
        let store = TestSnapshotStore()
        let scheduler = TestScheduler()
        let orchestrator = makeOrchestrator(screenDetector: detector,
            configManager: ConfigManager(loadFromDisk: false, configDirectory: tempDirectory()),
            snapshotStore: store, scheduler: scheduler)
        store.storedSnapshots["main"] = makeLayoutSnapshot(profileKey: "main", profileLabel: "Main", titles: ["Saved"])
        orchestrator.enterWakeSettleWindow()
        orchestrator.routeScreenChange(newProfileKey: "main")
        orchestrator.handleScreenWillChange()
        orchestrator.routeScreenChange(newProfileKey: "main")
        scheduler.runAll()
        store.nextCapturedSnapshot = makeLayoutSnapshot(profileKey: "main", profileLabel: "Main", titles: ["Current"])
        orchestrator.performPeriodicAutoSaveForTesting()
        XCTAssertEqual(store.saveCallCount, 1)
    }

    func testDisplayBeginCancelsAppLaunchPollingAndMovement() {
        let detector = makeScreenDetector(screen: makeScreen(), profileKey: "main", profileLabel: "Main")
        let config = ConfigManager(loadFromDisk: false, configDirectory: tempDirectory())
        config.setStateForTesting(configuration: Configuration(version: 1,
            screens: [ScreenAlias(alias: "main", nameContains: "Built-in")],
            rules: [Rule(app: AppMatcher(bundleId: "com.test.app", nameContains: nil),
                         targetScreen: "main", profileOverrides: nil)], profiles: nil, windowFilter: nil))
        let store = TestSnapshotStore()
        let scheduler = TestScheduler()
        let manager = TestWindowManager()
        let orchestrator = makeOrchestrator(screenDetector: detector, configManager: config,
            windowManager: manager, snapshotStore: store, scheduler: scheduler)
        orchestrator.handleAppLaunch(bundleId: "com.test.app", appName: "Test")
        orchestrator.handleScreenWillChange()
        manager.windowsByBundle["com.test.app"] = [makeWindowInfo(bundleId: "com.test.app", title: "New",
            frame: CGRect(x: 9000, y: 50, width: 600, height: 400))]
        scheduler.runAll()
        XCTAssertEqual(manager.moveToScreenCallCount, 0)
        XCTAssertEqual(scheduler.delays.count, 1, "Cancellation must also stop further polling")
    }

    // MARK: - Wake / suspend

    func testSuspendSavesTheLayoutBeforeSavesAreGated() {
        let detector = makeScreenDetector(screen: makeScreen(), profileKey: "main", profileLabel: "Main")
        let store = TestSnapshotStore()
        let power = PowerStateMonitor(observe: false)
        let orchestrator = makeOrchestrator(screenDetector: detector,
            configManager: ConfigManager(loadFromDisk: false, configDirectory: tempDirectory()),
            snapshotStore: store, powerMonitor: power)
        store.nextCapturedSnapshot = makeLayoutSnapshot(profileKey: "main", profileLabel: "Main", titles: ["Before lock"])

        power.simulateScreenLocked(true)

        XCTAssertEqual(store.saveCallCount, 1)
        XCTAssertEqual(store.storedSnapshots["main"]?.windows.first?.windowTitle, "Before lock")
        orchestrator.performPeriodicAutoSaveForTesting()
        XCTAssertEqual(store.saveCallCount, 1)
    }

    func testUnlockWithoutDisplayEventsSkipsRestore() {
        let detector = makeScreenDetector(screen: makeScreen(), profileKey: "stable", profileLabel: "Stable")
        let store = TestSnapshotStore()
        let scheduler = TestScheduler()
        let power = PowerStateMonitor(observe: false)
        store.storedSnapshots["stable"] = makeLayoutSnapshot(profileKey: "stable", profileLabel: "Stable", titles: ["W"])
        let orchestrator = makeOrchestrator(screenDetector: detector,
            configManager: ConfigManager(loadFromDisk: false, configDirectory: tempDirectory()),
            snapshotStore: store, scheduler: scheduler, powerMonitor: power)

        power.simulateScreenLocked(true)
        power.simulateScreenLocked(false)
        scheduler.runAll()

        XCTAssertEqual(store.restoreCallCount, 0, "Nothing moved the windows, so nothing should be restored")
        store.nextCapturedSnapshot = makeLayoutSnapshot(profileKey: "stable", profileLabel: "Stable", titles: ["After"])
        orchestrator.performPeriodicAutoSaveForTesting()
        XCTAssertEqual(store.saveCallCount, 1, "Leaving the wake window must reopen saves")
    }

    func testDisplayEventDuringSuspendStillRestoresAfterWake() {
        let detector = makeScreenDetector(screen: makeScreen(), profileKey: "stable", profileLabel: "Stable")
        let store = TestSnapshotStore()
        let scheduler = TestScheduler()
        let power = PowerStateMonitor(observe: false)
        store.storedSnapshots["stable"] = makeLayoutSnapshot(profileKey: "stable", profileLabel: "Stable", titles: ["W"])
        let orchestrator = makeOrchestrator(screenDetector: detector,
            configManager: ConfigManager(loadFromDisk: false, configDirectory: tempDirectory()),
            snapshotStore: store, scheduler: scheduler, powerMonitor: power)

        power.simulateScreenLocked(true)
        // A display dropped out and came back while asleep: macOS may have moved windows.
        orchestrator.handleScreenWillChange()
        orchestrator.routeScreenChange(newProfileKey: "stable")
        power.simulateScreenLocked(false)
        scheduler.runAll()

        XCTAssertEqual(store.restoreCallCount, 1)
    }

    func testWakeCooldownRetriesARestoreInterruptedByABeginPulse() {
        let detector = makeScreenDetector(screen: makeScreen(), profileKey: "stable", profileLabel: "Stable")
        let store = TestSnapshotStore()
        store.simulateInFlightRestore = true
        let scheduler = TestScheduler()
        let power = PowerStateMonitor(observe: false)
        store.storedSnapshots["stable"] = makeLayoutSnapshot(profileKey: "stable", profileLabel: "Stable", titles: ["W"])
        let orchestrator = makeOrchestrator(screenDetector: detector,
            configManager: ConfigManager(loadFromDisk: false, configDirectory: tempDirectory()),
            snapshotStore: store, scheduler: scheduler, powerMonitor: power)

        power.simulateScreenLocked(true)
        power.simulateScreenLocked(false)
        orchestrator.routeScreenChange(newProfileKey: "stable")
        XCTAssertEqual(store.restoreCallCount, 1)

        // An echo of the same profile cancels the restore while it is still retrying.
        orchestrator.handleScreenWillChange()
        orchestrator.routeScreenChange(newProfileKey: "stable")
        XCTAssertEqual(store.restoreCallCount, 1, "The echo itself is absorbed")

        scheduler.runAll()
        XCTAssertEqual(store.restoreCallCount, 2, "The interrupted restore must run again before the window closes")

        store.simulateInFlightRestore = false
        store.finishInFlightRestore()
        scheduler.runAll()
        XCTAssertEqual(store.restoreCallCount, 2)
    }

    func testWakeCooldownRestoresAgainWhenSameDisplaysChangeGeometry() {
        let screen = makeScreen(frame: CGRect(x: 0, y: 0, width: 1512, height: 982))
        let detector = makeScreenDetector(screen: screen, profileKey: "stable", profileLabel: "Stable")
        let store = TestSnapshotStore()
        let scheduler = TestScheduler()
        let power = PowerStateMonitor(observe: false)
        store.storedSnapshots["stable"] = makeLayoutSnapshot(profileKey: "stable", profileLabel: "Stable", titles: ["W"])
        let orchestrator = makeOrchestrator(screenDetector: detector,
            configManager: ConfigManager(loadFromDisk: false, configDirectory: tempDirectory()),
            snapshotStore: store, scheduler: scheduler, powerMonitor: power)

        power.simulateScreenLocked(true)
        power.simulateScreenLocked(false)
        orchestrator.routeScreenChange(newProfileKey: "stable")
        XCTAssertEqual(store.restoreCallCount, 1)

        // Same display (same profile key) settles on a different resolution mid-cooldown.
        detector.setStateForTesting(screens: [makeScreen(frame: CGRect(x: 0, y: 0, width: 1800, height: 1169))],
                                    profileKey: "stable", profileLabel: "Stable")
        orchestrator.routeScreenChange(newProfileKey: "stable")
        XCTAssertEqual(store.restoreCallCount, 1)

        scheduler.runAll()
        XCTAssertEqual(store.restoreCallCount, 2, "Restoring against the old geometry must be redone")
    }

    func testWakeWithAnUnfamiliarDisplayUsesTheShortTimeout() {
        let detector = makeScreenDetector(screen: makeScreen(), profileKey: "builtin+office", profileLabel: "Office")
        let scheduler = TestScheduler()
        let power = PowerStateMonitor(observe: false)
        let orchestrator = makeOrchestrator(screenDetector: detector,
            configManager: ConfigManager(loadFromDisk: false, configDirectory: tempDirectory()),
            snapshotStore: TestSnapshotStore(), scheduler: scheduler, powerMonitor: power)

        orchestrator.enterWakeSettleWindow()
        orchestrator.routeScreenChange(newProfileKey: "builtin")
        XCTAssertEqual(scheduler.delays.last, Constants.Timing.wakeSettleDelay, "A missing display may still come back")
        orchestrator.routeScreenChange(newProfileKey: "builtin+home")
        XCTAssertEqual(scheduler.delays.last, Constants.Timing.wakeSettleForeignDisplayDelay)
    }

    // MARK: - Saves

    func testScreenWillChangeDiscardsCaptureWhenDisplaysAlreadyChanged() {
        let screen = makeScreen()
        let detector = ScreenDetector(shouldRegisterCallback: false)
        detector.setStateForTesting(screens: [screen], profileKey: "main", profileLabel: "Main",
                                    liveGeometry: [.init(displayID: 99, frame: CGRect(x: 0, y: 0, width: 800, height: 600))])
        let store = TestSnapshotStore()
        store.nextCapturedSnapshot = makeLayoutSnapshot(profileKey: "main", profileLabel: "Main", titles: ["Half moved"])
        let orchestrator = makeOrchestrator(screenDetector: detector,
            configManager: ConfigManager(loadFromDisk: false, configDirectory: tempDirectory()), snapshotStore: store)

        orchestrator.handleScreenWillChange()

        XCTAssertEqual(store.saveCallCount, 0)
    }

    func testPeriodicTickSkipsTheSweepWithoutUserInput() {
        let detector = makeScreenDetector(screen: makeScreen(), profileKey: "main", profileLabel: "Main")
        let store = TestSnapshotStore()
        let clock = TestClock()
        var idleSeconds: TimeInterval = 0
        let orchestrator = makeOrchestrator(screenDetector: detector,
            configManager: ConfigManager(loadFromDisk: false, configDirectory: tempDirectory()),
            snapshotStore: store, now: { clock.now }, secondsSinceLastUserInput: { idleSeconds })
        store.nextCapturedSnapshot = makeLayoutSnapshot(profileKey: "main", profileLabel: "Main", titles: ["First"])
        orchestrator.performPeriodicTickForTesting()
        XCTAssertEqual(store.saveCallCount, 1)

        clock.advance(by: 15)
        idleSeconds = 20
        store.nextCapturedSnapshot = makeLayoutSnapshot(profileKey: "main", profileLabel: "Main", titles: ["Second"])
        orchestrator.performPeriodicTickForTesting()
        XCTAssertEqual(store.saveCallCount, 1, "No input since the last capture: skip the AX sweep")

        clock.advance(by: 15)
        idleSeconds = 3
        orchestrator.performPeriodicTickForTesting()
        XCTAssertEqual(store.saveCallCount, 2)
    }

    func testStuckReconfigurationFlagIsClearedAndDeferredLaunchReplayed() {
        let detector = makeScreenDetector(screen: makeScreen(), profileKey: "main", profileLabel: "Main")
        let config = ConfigManager(loadFromDisk: false, configDirectory: tempDirectory())
        config.setStateForTesting(configuration: Configuration(version: 1,
            screens: [ScreenAlias(alias: "main", nameContains: "Built-in")],
            rules: [Rule(app: AppMatcher(bundleId: "com.test.app", nameContains: nil),
                         targetScreen: "main", profileOverrides: nil)], profiles: nil, windowFilter: nil))
        let manager = TestWindowManager()
        manager.windowsByBundle["com.test.app"] = [makeWindowInfo(bundleId: "com.test.app", title: "New",
            frame: CGRect(x: 9000, y: 50, width: 600, height: 400))]
        let store = TestSnapshotStore()
        let clock = TestClock()
        let orchestrator = makeOrchestrator(screenDetector: detector, configManager: config,
            windowManager: manager, snapshotStore: store, now: { clock.now })

        orchestrator.handleScreenWillChange()
        orchestrator.handleAppLaunch(bundleId: "com.test.app", appName: "Test")
        XCTAssertEqual(manager.moveToScreenCallCount, 0, "Launch rules wait while displays change")

        clock.advance(by: Constants.Timing.reconfigWatchdogDelay - 1)
        orchestrator.performPeriodicAutoSaveForTesting()
        XCTAssertEqual(manager.moveToScreenCallCount, 0)

        clock.advance(by: 2)
        store.nextCapturedSnapshot = makeLayoutSnapshot(profileKey: "main", profileLabel: "Main", titles: ["Now"])
        orchestrator.performPeriodicAutoSaveForTesting()
        XCTAssertEqual(manager.moveToScreenCallCount, 1, "The deferred launch rule runs once the flag clears")
        XCTAssertEqual(store.saveCallCount, 1)
    }

    func testDeferredLaunchKeepsUserPlacedWindowButStillMovesSibling() {
        let detector = makeScreenDetector(screen: makeScreen(), profileKey: "main", profileLabel: "Main")
        let config = ConfigManager(loadFromDisk: false, configDirectory: tempDirectory())
        config.setStateForTesting(configuration: Configuration(version: 1,
            screens: [ScreenAlias(alias: "main", nameContains: "Built-in")],
            rules: [Rule(app: AppMatcher(bundleId: "com.test.app", nameContains: nil),
                         targetScreen: "main", profileOverrides: nil)], profiles: nil, windowFilter: nil))
        let manager = TestWindowManager()
        let clock = TestClock()
        let orchestrator = makeOrchestrator(screenDetector: detector, configManager: config,
            windowManager: manager, snapshotStore: TestSnapshotStore(), now: { clock.now })
        let frame = CGRect(x: 9000, y: 50, width: 600, height: 400)
        let snapped = makeWindowInfo(bundleId: "com.test.app", title: "Placed", frame: frame)
        let sibling = WindowManager.WindowInfo(pid: 1, bundleId: "com.test.app", appName: "Test App",
            title: "Sibling", role: "AXWindow", subrole: "AXStandardWindow", isMinimized: false,
            frame: frame, axWindow: AXUIElementCreateApplication(71_006))
        manager.windowsByBundle["com.test.app"] = [snapped, sibling]
        orchestrator.handleScreenWillChange()
        orchestrator.handleAppLaunch(bundleId: "com.test.app", appName: "Test App")
        orchestrator.snapBarController.onUserSnap?(snapped.axWindow, frame.offsetBy(dx: 50, dy: 0), frame)
        clock.advance(by: Constants.Timing.reconfigWatchdogDelay + 1)
        orchestrator.performPeriodicAutoSaveForTesting()
        XCTAssertEqual(manager.screenMoves, [sibling.axWindow])

        // The exemption expires with this queue, not with the lifetime of the window.
        orchestrator.handleAppLaunch(bundleId: "com.test.app", appName: "Test App")
        XCTAssertEqual(manager.screenMoves, [sibling.axWindow, snapped.axWindow, sibling.axWindow])
    }

    func testDeferredLaunchStillRespectsDragWhenWindowArrivesOnLaterPoll() {
        let detector = makeScreenDetector(screen: makeScreen(), profileKey: "main", profileLabel: "Main")
        let config = ConfigManager(loadFromDisk: false, configDirectory: tempDirectory())
        config.setStateForTesting(configuration: Configuration(version: 1,
            screens: [ScreenAlias(alias: "main", nameContains: "Built-in")],
            rules: [Rule(app: AppMatcher(bundleId: "com.test.app", nameContains: nil),
                         targetScreen: "main", profileOverrides: nil)], profiles: nil, windowFilter: nil))
        let manager = TestWindowManager()
        let clock = TestClock()
        let scheduler = TestScheduler()
        let orchestrator = makeOrchestrator(screenDetector: detector, configManager: config,
            windowManager: manager, snapshotStore: TestSnapshotStore(), scheduler: scheduler, now: { clock.now })
        let window = makeWindowInfo(bundleId: "com.test.app", title: "Dragged",
            frame: CGRect(x: 9000, y: 50, width: 600, height: 400))
        orchestrator.handleScreenWillChange()
        orchestrator.handleAppLaunch(bundleId: "com.test.app", appName: "Test App")
        orchestrator.snapBarController.onUserDrag?(window.axWindow)
        clock.advance(by: Constants.Timing.reconfigWatchdogDelay + 1)
        orchestrator.performPeriodicAutoSaveForTesting()
        XCTAssertTrue(scheduler.delays.contains(Constants.Timing.appLaunchPollInterval))
        manager.windowsByBundle["com.test.app"] = [window]
        scheduler.runAll()
        XCTAssertTrue(manager.screenMoves.isEmpty)
    }

    func testMissingProfileSwitchAndLockCancelPendingRestore() {
        let detector = makeScreenDetector(screen: makeScreen(), profileKey: "main", profileLabel: "Main")
        let store = TestSnapshotStore()
        let power = PowerStateMonitor(observe: false)
        let orchestrator = makeOrchestrator(screenDetector: detector,
            configManager: ConfigManager(loadFromDisk: false, configDirectory: tempDirectory()),
            snapshotStore: store, powerMonitor: power)
        orchestrator.handleScreenChange(newProfileKey: "missing")
        XCTAssertEqual(store.cancelRestoreCallCount, 2)
        XCTAssertEqual(store.restoreCallCount, 0)
        power.simulateScreenLocked(true)
        XCTAssertEqual(store.cancelRestoreCallCount, 3)
    }

    func testNewBeginInvalidatesPreviouslyScheduledScreenSave() {
        let detector = makeScreenDetector(screen: makeScreen(), profileKey: "main", profileLabel: "Main")
        let store = TestSnapshotStore()
        let scheduler = TestScheduler()
        let orchestrator = makeOrchestrator(screenDetector: detector,
            configManager: ConfigManager(loadFromDisk: false, configDirectory: tempDirectory()),
            snapshotStore: store, scheduler: scheduler)
        orchestrator.handleScreenChange(newProfileKey: "main")
        // Another reconfiguration starts before the first completion's five-second save.
        orchestrator.handleScreenWillChange()
        store.nextCapturedSnapshot = makeLayoutSnapshot(profileKey: "main", profileLabel: "Main", titles: ["Transient"])
        scheduler.runAll()
        orchestrator.performPeriodicAutoSaveForTesting()
        XCTAssertEqual(store.saveCallCount, 0)
        orchestrator.handleScreenChange(newProfileKey: "main")
        scheduler.runAll()
        XCTAssertEqual(store.saveCallCount, 1)
    }

    func testPeriodicSaveCannotOverwritePreChangeSnapshot() {
        let detector = makeScreenDetector(screen: makeScreen(), profileKey: "main", profileLabel: "Main")
        let store = TestSnapshotStore()
        store.nextCapturedSnapshot = makeLayoutSnapshot(profileKey: "main", profileLabel: "Main", titles: ["Before"])
        let orchestrator = makeOrchestrator(screenDetector: detector,
            configManager: ConfigManager(loadFromDisk: false, configDirectory: tempDirectory()), snapshotStore: store)
        orchestrator.handleScreenWillChange()
        store.nextCapturedSnapshot = makeLayoutSnapshot(profileKey: "main", profileLabel: "Main", titles: ["Transient"])
        orchestrator.handleScreenWillChange()
        orchestrator.performPeriodicAutoSaveForTesting()
        XCTAssertEqual(store.saveCallCount, 1)
        XCTAssertEqual(store.storedSnapshots["main"]?.windows.first?.windowTitle, "Before")
    }

    func testMenuStatePersistsSettingChanges() {
        let defaults = temporaryUserDefaults()
        let menuState = MenuState(settingsStore: MenuSettingsStore(defaults: defaults))
        menuState.autoApplyOnScreenChange = false
        menuState.autoApplyOnAppLaunch = false
        menuState.snapBarEnabled = false

        XCTAssertFalse(menuState.autoApplyOnScreenChange)
        XCTAssertFalse(menuState.autoApplyOnAppLaunch)
        XCTAssertFalse(menuState.snapBarEnabled)
        XCTAssertEqual(defaults.object(forKey: MenuSettingsStore.Key.autoApplyOnScreenChange.rawValue) as? Bool, false)
        XCTAssertEqual(defaults.object(forKey: MenuSettingsStore.Key.autoApplyOnAppLaunch.rawValue) as? Bool, false)
        XCTAssertEqual(defaults.object(forKey: MenuSettingsStore.Key.snapBarEnabled.rawValue) as? Bool, false)
    }

    func testScreenSessionTracksPreviousProfileAcrossChanges() {
        let oldScreen = makeScreen(displayID: 1, name: "Built-in Retina Display")
        let newScreen = makeScreen(displayID: 2, name: "Dell U2723QE")
        let detector = makeScreenDetector(screen: oldScreen, profileKey: "old-profile", profileLabel: "Old")
        let session = ScreenSessionService(screenDetector: detector)

        detector.setStateForTesting(screens: [newScreen], profileKey: "new-profile", profileLabel: "New")
        let context = session.recordScreenChange(to: "new-profile")

        XCTAssertEqual(context.oldProfileKey, "old-profile")
        XCTAssertEqual(context.newProfileKey, "new-profile")
        XCTAssertEqual(context.newProfileLabel, "New")
        XCTAssertEqual(session.previousProfileKey, "new-profile")
    }

    func testOrchestratorLoadsPersistedMenuSettings() {
        let defaults = temporaryUserDefaults()
        defaults.set(false, forKey: MenuSettingsStore.Key.autoApplyOnScreenChange.rawValue)
        defaults.set(false, forKey: MenuSettingsStore.Key.autoApplyOnAppLaunch.rawValue)
        defaults.set(false, forKey: MenuSettingsStore.Key.snapBarEnabled.rawValue)

        let orchestrator = makeOrchestrator(
            screenDetector: makeScreenDetector(screen: makeScreen(), profileKey: "main-profile", profileLabel: "Main"),
            configManager: ConfigManager(loadFromDisk: false, configDirectory: tempDirectory()),
            snapshotStore: TestSnapshotStore(),
            settingsStore: MenuSettingsStore(defaults: defaults)
        )

        XCTAssertFalse(orchestrator.autoApplyOnScreenChange)
        XCTAssertFalse(orchestrator.autoApplyOnAppLaunch)
        XCTAssertFalse(orchestrator.snapBarController.isEnabled)
    }

    func testOrchestratorPersistsMenuSettingChanges() {
        let defaults = temporaryUserDefaults()
        let orchestrator = makeOrchestrator(
            screenDetector: makeScreenDetector(screen: makeScreen(), profileKey: "main-profile", profileLabel: "Main"),
            configManager: ConfigManager(loadFromDisk: false, configDirectory: tempDirectory()),
            snapshotStore: TestSnapshotStore(),
            settingsStore: MenuSettingsStore(defaults: defaults)
        )

        orchestrator.autoApplyOnScreenChange = false
        orchestrator.autoApplyOnAppLaunch = false
        orchestrator.snapBarController.isEnabled = false

        XCTAssertEqual(defaults.object(forKey: MenuSettingsStore.Key.autoApplyOnScreenChange.rawValue) as? Bool, false)
        XCTAssertEqual(defaults.object(forKey: MenuSettingsStore.Key.autoApplyOnAppLaunch.rawValue) as? Bool, false)
        XCTAssertEqual(defaults.object(forKey: MenuSettingsStore.Key.snapBarEnabled.rawValue) as? Bool, false)
    }

    func testManualSaveDoesNotOverwriteExistingSnapshotWithEmptyCapture() {
        let screen = makeScreen()
        let detector = makeScreenDetector(screen: screen, profileKey: "main-profile", profileLabel: "Main")
        let configManager = ConfigManager(loadFromDisk: false, configDirectory: tempDirectory())
        let snapshotStore = TestSnapshotStore()
        let existingSnapshot = makeLayoutSnapshot(profileKey: "main-profile", profileLabel: "Main", titles: ["Existing"])
        snapshotStore.storedSnapshots["main-profile"] = existingSnapshot
        snapshotStore.nextCapturedSnapshot = makeLayoutSnapshot(profileKey: "main-profile", profileLabel: "Main", titles: [])

        let orchestrator = makeOrchestrator(
            screenDetector: detector,
            configManager: configManager,
            snapshotStore: snapshotStore
        )

        orchestrator.saveCurrentLayout()

        XCTAssertEqual(snapshotStore.saveCallCount, 0)
        XCTAssertEqual(orchestrator.lastAction, "No windows available to save")
        XCTAssertEqual(snapshotStore.load(profileKey: "main-profile")?.windows.count, 1)
    }

    func testPeriodicAutoSaveSkipsUnchangedLayout() {
        let screen = makeScreen()
        let detector = makeScreenDetector(screen: screen, profileKey: "main-profile", profileLabel: "Main")
        let configManager = ConfigManager(loadFromDisk: false, configDirectory: tempDirectory())
        let snapshotStore = TestSnapshotStore()
        let unchanged = makeLayoutSnapshot(profileKey: "main-profile", profileLabel: "Main", titles: ["Editor"])
        snapshotStore.storedSnapshots["main-profile"] = unchanged
        snapshotStore.nextCapturedSnapshot = unchanged

        let orchestrator = makeOrchestrator(
            screenDetector: detector,
            configManager: configManager,
            snapshotStore: snapshotStore
        )

        orchestrator.performPeriodicAutoSaveForTesting()

        XCTAssertEqual(snapshotStore.saveCallCount, 0)
    }

    func testScreenChangeSchedulesDelayedAutoSave() {
        let oldScreen = makeScreen(displayID: 1, name: "Built-in Retina Display", frame: CGRect(x: 0, y: 0, width: 1512, height: 982))
        let newScreen = makeScreen(displayID: 2, name: "Dell U2723QE", frame: CGRect(x: 1512, y: 0, width: 2560, height: 1440))
        let detector = makeScreenDetector(screen: oldScreen, profileKey: "old-profile", profileLabel: "Old")
        let configManager = ConfigManager(loadFromDisk: false, configDirectory: tempDirectory())
        let snapshotStore = TestSnapshotStore()
        let scheduler = TestScheduler()

        snapshotStore.storedSnapshots["new-profile"] = makeLayoutSnapshot(
            profileKey: "new-profile",
            profileLabel: "New",
            titles: ["Restored"]
        )
        snapshotStore.nextCapturedSnapshot = makeLayoutSnapshot(
            profileKey: "new-profile",
            profileLabel: "New",
            titles: ["Saved Again"]
        )

        let orchestrator = makeOrchestrator(
            screenDetector: detector,
            configManager: configManager,
            snapshotStore: snapshotStore,
            scheduler: scheduler
        )

        detector.setStateForTesting(screens: [newScreen], profileKey: "new-profile", profileLabel: "New")
        orchestrator.handleScreenChange(newProfileKey: "new-profile")

        XCTAssertEqual(snapshotStore.restoreCallCount, 1)
        XCTAssertEqual(scheduler.delays, [Constants.Timing.screenChangeAutoSaveDelay])

        scheduler.runAll()

        XCTAssertEqual(snapshotStore.saveCallCount, 1)
    }

    func testScreenChangeAppliesRulesAfterSnapshotRestore() {
        let builtIn = makeScreen(
            displayID: 1,
            name: "Built-in Retina Display",
            frame: CGRect(x: 0, y: 0, width: 1512, height: 982)
        )
        let portrait = makeScreen(
            displayID: 2,
            name: "Dell U2723QE",
            frame: CGRect(x: -1080, y: 142, width: 1080, height: 1920)
        )
        let detector = ScreenDetector(shouldRegisterCallback: false)
        detector.setStateForTesting(screens: [builtIn, portrait], profileKey: "dual", profileLabel: "Dual")

        let configManager = ConfigManager(loadFromDisk: false, configDirectory: tempDirectory())
        let config = Configuration(
            version: 1,
            screens: [ScreenAlias(alias: "portrait", nameContains: "U2723QE")],
            rules: [Rule(app: AppMatcher(bundleId: "com.mitchellh.ghostty", nameContains: nil), targetScreen: "portrait", profileOverrides: nil)],
            profiles: nil,
            windowFilter: nil
        )
        configManager.setStateForTesting(configuration: config)

        let snapshotStore = TestSnapshotStore()
        snapshotStore.storedSnapshots["dual"] = LayoutSnapshot(
            profileKey: "dual",
            profileLabel: "Dual",
            timestamp: Date(),
            windows: [
                WindowSnapshot(
                    bundleId: "com.mitchellh.ghostty",
                    appName: "Ghostty",
                    windowTitle: "Claude",
                    frame: .init(CGRect(x: 216, y: 33, width: 1080, height: 898)),
                    screenName: "Built-in Retina Display",
                    screenKey: builtIn.uniqueKey,
                    relativeFrame: .relative(
                        from: CGRect(x: 216, y: 33, width: 1080, height: 898), in: builtIn.frame
                    ),
                    windowRole: "AXWindow",
                    windowSubrole: "AXStandardWindow"
                )
            ]
        )

        let windowManager = TestWindowManager()
        windowManager.windowsByBundle["com.mitchellh.ghostty"] = [
            makeWindowInfo(
                bundleId: "com.mitchellh.ghostty",
                title: "Claude",
                frame: CGRect(x: 216, y: 33, width: 1080, height: 898),
                appName: "Ghostty"
            )
        ]

        let orchestrator = makeOrchestrator(
            screenDetector: detector,
            configManager: configManager,
            windowManager: windowManager,
            snapshotStore: snapshotStore
        )

        orchestrator.handleScreenChange(newProfileKey: "dual")

        XCTAssertEqual(snapshotStore.restoreCallCount, 1)
        XCTAssertEqual(snapshotStore.lastExcludeAppMatchers.first?.bundleId, "com.mitchellh.ghostty")
        XCTAssertEqual(windowManager.moveToScreenCallCount, 0)
        XCTAssertEqual(windowManager.movedFrames.count, 1)
        XCTAssertEqual(windowManager.movedFrames.first?.width ?? 0, 1080, accuracy: 0.001)
        XCTAssertEqual(windowManager.movedFrames.first?.height ?? 0, 898, accuracy: 0.001)
        XCTAssertEqual(orchestrator.lastAction, "Restoring layout for Dual")
    }

    func testAppLaunchSchedulesDelayedAutoSaveAfterRuleMatch() {
        let screen = makeScreen(name: "Built-in Retina Display", frame: CGRect(x: 0, y: 0, width: 1512, height: 982))
        let detector = makeScreenDetector(screen: screen, profileKey: "main-profile", profileLabel: "Main")
        let configManager = ConfigManager(loadFromDisk: false, configDirectory: tempDirectory())
        let scheduler = TestScheduler()
        let snapshotStore = TestSnapshotStore()
        let windowManager = TestWindowManager()
        let config = Configuration(
            version: 1,
            screens: [ScreenAlias(alias: "main", nameContains: "Built-in")],
            rules: [Rule(app: AppMatcher(bundleId: "com.test.app", nameContains: nil), targetScreen: "main", profileOverrides: nil)],
            profiles: nil,
            windowFilter: nil
        )
        configManager.setStateForTesting(configuration: config)
        windowManager.windowsByBundle["com.test.app"] = [
            makeWindowInfo(bundleId: "com.test.app", title: "Editor", frame: CGRect(x: 40, y: 40, width: 600, height: 400))
        ]
        snapshotStore.nextCapturedSnapshot = makeLayoutSnapshot(
            profileKey: "main-profile",
            profileLabel: "Main",
            titles: ["Editor"]
        )

        let orchestrator = makeOrchestrator(
            screenDetector: detector,
            configManager: configManager,
            windowManager: windowManager,
            snapshotStore: snapshotStore,
            scheduler: scheduler
        )

        orchestrator.handleAppLaunch(bundleId: "com.test.app", appName: "Test App")

        XCTAssertEqual(scheduler.delays, [Constants.Timing.appLaunchAutoSaveDelay])
        XCTAssertEqual(orchestrator.lastAction, "Test App already on main")

        scheduler.runAll()

        XCTAssertEqual(snapshotStore.saveCallCount, 1)
    }

    func testRouteScreenChangeIsSuppressedWhileSuspended() {
        let oldScreen = makeScreen(displayID: 1, name: "Built-in Retina Display", frame: CGRect(x: 0, y: 0, width: 1512, height: 982))
        let detector = makeScreenDetector(screen: oldScreen, profileKey: "old-profile", profileLabel: "Old")
        let configManager = ConfigManager(loadFromDisk: false, configDirectory: tempDirectory())
        let snapshotStore = TestSnapshotStore()
        let scheduler = TestScheduler()
        let powerMonitor = PowerStateMonitor(observe: false)
        snapshotStore.storedSnapshots["transient"] = makeLayoutSnapshot(profileKey: "transient", profileLabel: "Transient", titles: ["Restored"])

        let orchestrator = makeOrchestrator(
            screenDetector: detector,
            configManager: configManager,
            snapshotStore: snapshotStore,
            scheduler: scheduler,
            powerMonitor: powerMonitor
        )

        powerMonitor.simulateScreenLocked(true)
        orchestrator.routeScreenChange(newProfileKey: "transient")

        XCTAssertEqual(snapshotStore.restoreCallCount, 0, "Suspended state must not trigger restores")
        XCTAssertEqual(scheduler.delays, [], "No autosave should be scheduled either")
    }

    func testWakeSettleRestoresEarlyWhenProfileMatchesPreSuspendKey() {
        // Pre-suspend profile is "stable" (3-screen). After resume we see two
        // transient profiles before macOS finishes bringing back all displays;
        // when the detector finally exposes the "stable" key the heuristic
        // should fire restore immediately rather than waiting for the timeout.
        let initialScreen = makeScreen(displayID: 1, name: "Built-in", frame: CGRect(x: 0, y: 0, width: 1512, height: 982))
        let detector = makeScreenDetector(screen: initialScreen, profileKey: "stable", profileLabel: "Stable")
        let snapshotStore = TestSnapshotStore()
        let scheduler = TestScheduler()
        let powerMonitor = PowerStateMonitor(observe: false)
        snapshotStore.storedSnapshots["stable"] = makeLayoutSnapshot(profileKey: "stable", profileLabel: "Stable", titles: ["W"])

        let orchestrator = makeOrchestrator(
            screenDetector: detector,
            configManager: ConfigManager(loadFromDisk: false, configDirectory: tempDirectory()),
            snapshotStore: snapshotStore,
            scheduler: scheduler,
            powerMonitor: powerMonitor
        )

        powerMonitor.simulateScreenLocked(true)
        powerMonitor.simulateScreenLocked(false)

        // Initial debounce timer scheduled.
        XCTAssertEqual(scheduler.delays, [Constants.Timing.wakeSettleDelay])
        XCTAssertEqual(snapshotStore.restoreCallCount, 0)

        // Two transient events that don't match expected — re-arm only.
        orchestrator.routeScreenChange(newProfileKey: "transient-1")
        orchestrator.routeScreenChange(newProfileKey: "transient-2")
        XCTAssertEqual(snapshotStore.restoreCallCount, 0)
        XCTAssertEqual(scheduler.delays.count, 3, "Each non-match re-arms initial debounce")

        // Profile drifts back to expected — should restore immediately, no wait.
        orchestrator.routeScreenChange(newProfileKey: "stable")
        XCTAssertEqual(snapshotStore.restoreCallCount, 1, "Heuristic match must restore immediately")
        XCTAssertEqual(orchestrator.lastAction, "Restoring layout for Stable")

        // Restore transitions to cooldown — last delay queued is the cooldown timer.
        XCTAssertEqual(scheduler.delays.last, Constants.Timing.wakeSettleCooldownDelay)
    }

    func testWakeSettleCooldownAbsorbsTransientsButReRestoresOnDriftBack() {
        let initialScreen = makeScreen(displayID: 1, name: "Built-in", frame: CGRect(x: 0, y: 0, width: 1512, height: 982))
        let detector = makeScreenDetector(screen: initialScreen, profileKey: "stable", profileLabel: "Stable")
        let snapshotStore = TestSnapshotStore()
        let scheduler = TestScheduler()
        let powerMonitor = PowerStateMonitor(observe: false)
        snapshotStore.storedSnapshots["stable"] = makeLayoutSnapshot(profileKey: "stable", profileLabel: "Stable", titles: ["W"])
        snapshotStore.storedSnapshots["partial"] = makeLayoutSnapshot(profileKey: "partial", profileLabel: "Partial", titles: ["P"])

        let orchestrator = makeOrchestrator(
            screenDetector: detector,
            configManager: ConfigManager(loadFromDisk: false, configDirectory: tempDirectory()),
            snapshotStore: snapshotStore,
            scheduler: scheduler,
            powerMonitor: powerMonitor
        )

        powerMonitor.simulateScreenLocked(true)
        powerMonitor.simulateScreenLocked(false)

        // Drive into cooldown via heuristic match.
        orchestrator.routeScreenChange(newProfileKey: "stable")
        XCTAssertEqual(snapshotStore.restoreCallCount, 1)

        // Transient flicker in cooldown — must be absorbed (no restore).
        orchestrator.routeScreenChange(newProfileKey: "partial")
        XCTAssertEqual(snapshotStore.restoreCallCount, 1, "Cooldown must absorb non-expected transients")

        // Echo of the last restored profile — also absorbed (no duplicate restore).
        orchestrator.routeScreenChange(newProfileKey: "stable")
        XCTAssertEqual(snapshotStore.restoreCallCount, 1, "Cooldown echo must not duplicate the restore")
    }

    func testWakeSettleTimeoutRestoresAgainstWhateverDetectorReports() {
        // Pre-suspend was "stable" but after resume the matching profile never
        // returns within the timeout — we should still restore once against the
        // current profile so windows aren't left in their transient layout.
        let initialScreen = makeScreen(displayID: 1, name: "Built-in", frame: CGRect(x: 0, y: 0, width: 1512, height: 982))
        let detector = makeScreenDetector(screen: initialScreen, profileKey: "stable", profileLabel: "Stable")
        let snapshotStore = TestSnapshotStore()
        let scheduler = TestScheduler()
        let powerMonitor = PowerStateMonitor(observe: false)
        snapshotStore.storedSnapshots["fallback"] = makeLayoutSnapshot(profileKey: "fallback", profileLabel: "Fallback", titles: ["F"])

        let orchestrator = makeOrchestrator(
            screenDetector: detector,
            configManager: ConfigManager(loadFromDisk: false, configDirectory: tempDirectory()),
            snapshotStore: snapshotStore,
            scheduler: scheduler,
            powerMonitor: powerMonitor
        )

        powerMonitor.simulateScreenLocked(true)
        powerMonitor.simulateScreenLocked(false)

        // Detector now reports the fallback profile — but no event matches
        // the pre-suspend "stable" key. The timeout closure should fire and
        // restore against this current profile.
        detector.setStateForTesting(screens: [initialScreen], profileKey: "fallback", profileLabel: "Fallback")
        scheduler.runAll()

        XCTAssertEqual(snapshotStore.restoreCallCount, 1, "Timeout must do best-effort restore")
        XCTAssertEqual(orchestrator.lastAction, "Restoring layout for Fallback")
    }

    func testAutoSaveSuppressedWhileSuspended() {
        let detector = makeScreenDetector(screen: makeScreen(), profileKey: "main-profile", profileLabel: "Main")
        let snapshotStore = TestSnapshotStore()
        let powerMonitor = PowerStateMonitor(observe: false)

        let orchestrator = makeOrchestrator(
            screenDetector: detector,
            configManager: ConfigManager(loadFromDisk: false, configDirectory: tempDirectory()),
            snapshotStore: snapshotStore,
            powerMonitor: powerMonitor
        )

        powerMonitor.simulateScreenLocked(true)
        snapshotStore.nextCapturedSnapshot = makeLayoutSnapshot(profileKey: "main-profile", profileLabel: "Main", titles: ["Mangled"])
        orchestrator.performPeriodicAutoSaveForTesting()

        XCTAssertEqual(snapshotStore.saveCallCount, 0, "Locked/suspended state must not persist snapshots")
    }

    func testAutoSaveSuppressedDuringWakeSettleWindowAndResumesAfterExit() {
        let detector = makeScreenDetector(screen: makeScreen(), profileKey: "stable", profileLabel: "Stable")
        let snapshotStore = TestSnapshotStore()
        let scheduler = TestScheduler()
        let powerMonitor = PowerStateMonitor(observe: false)
        snapshotStore.storedSnapshots["stable"] = makeLayoutSnapshot(profileKey: "stable", profileLabel: "Stable", titles: ["W"])
        snapshotStore.nextCapturedSnapshot = makeLayoutSnapshot(profileKey: "stable", profileLabel: "Stable", titles: ["W"])

        let orchestrator = makeOrchestrator(
            screenDetector: detector,
            configManager: ConfigManager(loadFromDisk: false, configDirectory: tempDirectory()),
            snapshotStore: snapshotStore,
            scheduler: scheduler,
            powerMonitor: powerMonitor
        )

        powerMonitor.simulateScreenLocked(true)
        snapshotStore.nextCapturedSnapshot = makeLayoutSnapshot(profileKey: "stable", profileLabel: "Stable", titles: ["Changed"])
        powerMonitor.simulateScreenLocked(false)

        // Inside the wake-settle window: all auto-save triggers are absorbed.
        orchestrator.performPeriodicAutoSaveForTesting()
        XCTAssertEqual(snapshotStore.saveCallCount, 0, "Wake-settle window must not persist snapshots")

        // Restore + cooldown elapse exits the window (profile matches last restored).
        orchestrator.routeScreenChange(newProfileKey: "stable")
        scheduler.runAll()

        orchestrator.performPeriodicAutoSaveForTesting()
        XCTAssertEqual(snapshotStore.saveCallCount, 1, "Auto-save must resume once the wake-settle window exits")
    }

    func testWakeSettleExitRestoresWhenProfileDriftedDuringCooldown() {
        let detector = makeScreenDetector(screen: makeScreen(), profileKey: "stable", profileLabel: "Stable")
        let snapshotStore = TestSnapshotStore()
        let scheduler = TestScheduler()
        let powerMonitor = PowerStateMonitor(observe: false)
        snapshotStore.storedSnapshots["stable"] = makeLayoutSnapshot(profileKey: "stable", profileLabel: "Stable", titles: ["W"])
        snapshotStore.storedSnapshots["docked"] = makeLayoutSnapshot(profileKey: "docked", profileLabel: "Docked", titles: ["D"])

        let orchestrator = makeOrchestrator(
            screenDetector: detector,
            configManager: ConfigManager(loadFromDisk: false, configDirectory: tempDirectory()),
            snapshotStore: snapshotStore,
            scheduler: scheduler,
            powerMonitor: powerMonitor
        )

        powerMonitor.simulateScreenLocked(true)
        powerMonitor.simulateScreenLocked(false)

        // First restore via heuristic match, entering cooldown.
        orchestrator.routeScreenChange(newProfileKey: "stable")
        XCTAssertEqual(snapshotStore.restoreCallCount, 1)

        // A genuine change arrives mid-cooldown and is absorbed; the detector
        // meanwhile reports the new profile.
        orchestrator.routeScreenChange(newProfileKey: "docked")
        XCTAssertEqual(snapshotStore.restoreCallCount, 1, "Cooldown absorbs the event itself")
        detector.setStateForTesting(screens: [makeScreen()], profileKey: "docked", profileLabel: "Docked")

        // Cooldown elapses: the drift must be detected and restored instead of
        // exiting the window with a stale layout.
        scheduler.runAll()
        XCTAssertEqual(snapshotStore.restoreCallCount, 2, "Exit check must restore the drifted profile")
        XCTAssertEqual(orchestrator.lastAction, "Restoring layout for Docked")
    }

    func testScreenWillChangeSavesCurrentProfileUnlessSuspended() {
        let detector = makeScreenDetector(screen: makeScreen(), profileKey: "main-profile", profileLabel: "Main")
        let snapshotStore = TestSnapshotStore()
        let powerMonitor = PowerStateMonitor(observe: false)
        snapshotStore.nextCapturedSnapshot = makeLayoutSnapshot(profileKey: "main-profile", profileLabel: "Main", titles: ["Fresh"])

        let orchestrator = makeOrchestrator(
            screenDetector: detector,
            configManager: ConfigManager(loadFromDisk: false, configDirectory: tempDirectory()),
            snapshotStore: snapshotStore,
            powerMonitor: powerMonitor
        )

        orchestrator.handleScreenWillChange()
        XCTAssertEqual(snapshotStore.saveCallCount, 1, "Begin-configuration must save the pre-change layout")

        powerMonitor.simulateScreenLocked(true)
        orchestrator.handleScreenWillChange()
        XCTAssertEqual(snapshotStore.saveCallCount, 1, "Begin pulses while suspended must not save")
    }

    func testManualRestoreReportsMissingSnapshot() {
        let screen = makeScreen()
        let detector = makeScreenDetector(screen: screen, profileKey: "main-profile", profileLabel: "Main")
        let configManager = ConfigManager(loadFromDisk: false, configDirectory: tempDirectory())
        let snapshotStore = TestSnapshotStore()

        let orchestrator = makeOrchestrator(
            screenDetector: detector,
            configManager: configManager,
            snapshotStore: snapshotStore
        )

        orchestrator.restoreCurrentLayout()

        XCTAssertEqual(orchestrator.lastAction, "No saved layout for Main")
        XCTAssertEqual(snapshotStore.restoreCallCount, 0)
    }

    func testRestorePreviousLayoutUsesPromotedSnapshotAndWaitsForStableDisplays() {
        let root = tempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let screen = makeScreen()
        let detector = makeScreenDetector(screen: screen, profileKey: "desk", profileLabel: "Desk")
        let manager = TestWindowManager()
        manager.windowsByBundle["com.test.app"] = [makeWindowInfo(
            bundleId: "com.test.app", title: "Editor", frame: CGRect(x: 300, y: 200, width: 600, height: 400),
            appName: "Test App"
        )]
        let store = LayoutSnapshotStore(snapshotDirectory: root.appendingPathComponent("snapshots"), loadExisting: false,
                                       scheduleAfter: { _, _ in }, runningBundleIds: { ["com.test.app"] })
        let previous = makeLayoutSnapshot(profileKey: "desk", profileLabel: "Desk", titles: ["Editor"])
        let current = makeLayoutSnapshot(profileKey: "desk", profileLabel: "Desk", titles: ["Other"])
        XCTAssertTrue(store.save(snapshot: previous))
        XCTAssertTrue(store.save(snapshot: current))
        let orchestrator = makeOrchestrator(screenDetector: detector,
            configManager: ConfigManager(loadFromDisk: false, configDirectory: root.appendingPathComponent("config")),
            windowManager: manager, snapshotStore: store)

        detector.setStateForTesting(screens: [screen], profileKey: "desk", profileLabel: "Desk",
            liveGeometry: [.init(displayID: screen.displayID, frame: CGRect(x: 0, y: 0, width: 400, height: 300))])
        orchestrator.restorePreviousLayout()
        XCTAssertTrue(manager.movedFrames.isEmpty)
        XCTAssertEqual(store.load(profileKey: "desk")?.windows, current.windows)

        detector.setStateForTesting(screens: [screen], profileKey: "desk", profileLabel: "Desk")
        orchestrator.restorePreviousLayout()
        XCTAssertEqual(orchestrator.lastAction, "Restoring layout for Desk")
        XCTAssertEqual(store.load(profileKey: "desk")?.windows, previous.windows)
        XCTAssertEqual(manager.movedFrames.count, 1)
    }

    func testApplyAllRulesSupportsNameContainsMatcher() {
        let screen = makeScreen()
        let detector = makeScreenDetector(screen: screen, profileKey: "main-profile", profileLabel: "Main")
        let configManager = ConfigManager(loadFromDisk: false, configDirectory: tempDirectory())
        let snapshotStore = TestSnapshotStore()
        let windowManager = TestWindowManager()
        let config = Configuration(
            version: 1,
            screens: [ScreenAlias(alias: "main", nameContains: "Built-in")],
            rules: [Rule(app: AppMatcher(bundleId: nil, nameContains: "Slack"), targetScreen: "main", profileOverrides: nil)],
            profiles: nil,
            windowFilter: nil
        )
        configManager.setStateForTesting(configuration: config)
        windowManager.windowsByBundle["com.tinyspeck.slackmacgap"] = [
            makeWindowInfo(
                bundleId: "com.tinyspeck.slackmacgap",
                title: "Workspace",
                frame: CGRect(x: 2200, y: 100, width: 900, height: 700),
                appName: "Slack"
            )
        ]

        let orchestrator = makeOrchestrator(
            screenDetector: detector,
            configManager: configManager,
            windowManager: windowManager,
            snapshotStore: snapshotStore
        )

        orchestrator.applyAllRules()

        XCTAssertEqual(windowManager.moveToScreenCallCount, 1)
        XCTAssertEqual(orchestrator.lastAction, "Rule moves requested: 1")
    }

    func testApplyAllRulesSkipsWindowAlreadyOnTargetExternalDisplay() {
        let mainScreen = makeScreen(
            displayID: 1,
            name: "Built-in Retina Display",
            frame: CGRect(x: 0, y: 0, width: 1512, height: 982)
        )
        let externalScreen = makeScreen(
            displayID: 2,
            name: "Dell U2723QE",
            frame: CGRect(x: 1512, y: 0, width: 2560, height: 1440)
        )
        let detector = ScreenDetector(shouldRegisterCallback: false)
        detector.setStateForTesting(screens: [mainScreen, externalScreen], profileKey: "dual", profileLabel: "Dual")

        let configManager = ConfigManager(loadFromDisk: false, configDirectory: tempDirectory())
        let snapshotStore = TestSnapshotStore()
        let windowManager = TestWindowManager()
        let config = Configuration(
            version: 1,
            screens: [ScreenAlias(alias: "external", nameContains: "Dell")],
            rules: [Rule(app: AppMatcher(bundleId: nil, nameContains: "Slack"), targetScreen: "external", profileOverrides: nil)],
            profiles: nil,
            windowFilter: nil
        )
        configManager.setStateForTesting(configuration: config)
        windowManager.windowsByBundle["com.tinyspeck.slackmacgap"] = [
            makeWindowInfo(
                bundleId: "com.tinyspeck.slackmacgap",
                title: "Workspace",
                frame: CGRect(x: 1800, y: -120, width: 900, height: 700),
                appName: "Slack"
            )
        ]

        let orchestrator = makeOrchestrator(
            screenDetector: detector,
            configManager: configManager,
            windowManager: windowManager,
            snapshotStore: snapshotStore
        )

        orchestrator.applyAllRules()

        XCTAssertEqual(windowManager.moveToScreenCallCount, 0)
        XCTAssertEqual(orchestrator.lastAction, "Rule moves requested: 0")
    }

    private func makeOrchestrator(
        screenDetector: ScreenDetector,
        configManager: ConfigManager,
        windowManager: WindowManager = TestWindowManager(),
        snapshotStore: LayoutSnapshotStore,
        scheduler: TestScheduler? = nil,
        settingsStore: MenuSettingsStore? = nil,
        powerMonitor: PowerStateMonitor = PowerStateMonitor(observe: false),
        now: @escaping () -> Date = Date.init,
        secondsSinceLastUserInput: @escaping () -> TimeInterval = { 0 }
    ) -> Orchestrator {
        let runLoopScheduler = scheduler ?? TestScheduler()
        let resolvedSettingsStore = settingsStore ?? MenuSettingsStore(defaults: temporaryUserDefaults())
        return Orchestrator(
            screenDetector: screenDetector,
            configManager: configManager,
            windowManager: windowManager,
            snapshotStore: snapshotStore,
            snapBarController: SnapBarController(windowManager: windowManager, shouldStartPolling: false),
            autoUpdater: AutoUpdater(autoCheckOnLaunch: false),
            settingsStore: resolvedSettingsStore,
            isAccessibilityTrusted: { true },
            requestAccessibilityAccess: {},
            scheduleAfter: { delay, action in
                runLoopScheduler.schedule(after: delay, action)
            },
            powerMonitor: powerMonitor,
            enableAppLaunchObserver: false,
            enableAutoSaveTimer: false,
            now: now,
            secondsSinceLastUserInput: secondsSinceLastUserInput
        )
    }

    private func makeScreenDetector(screen: ScreenInfo, profileKey: String, profileLabel: String) -> ScreenDetector {
        let detector = ScreenDetector(shouldRegisterCallback: false)
        detector.setStateForTesting(screens: [screen], profileKey: profileKey, profileLabel: profileLabel)
        return detector
    }

    private func makeLayoutSnapshot(profileKey: String, profileLabel: String, titles: [String]) -> LayoutSnapshot {
        LayoutSnapshot(
            profileKey: profileKey,
            profileLabel: profileLabel,
            timestamp: Date(),
            windows: titles.map {
                WindowSnapshot(
                    bundleId: "com.test.app",
                    appName: "Test App",
                    windowTitle: $0,
                    frame: .init(CGRect(x: 20, y: 30, width: 600, height: 400)),
                    screenName: profileLabel,
                    screenKey: "screen-key-\(profileLabel)",
                    relativeFrame: .init(x: 0.1, y: 0.1, width: 0.5, height: 0.5),
                    windowRole: "AXWindow",
                    windowSubrole: "AXStandardWindow"
                )
            }
        )
    }

    private func makeScreen(displayID: CGDirectDisplayID = 1, name: String = "Built-in Retina Display",
                            frame: CGRect = CGRect(x: 0, y: 0, width: 1512, height: 982)) -> ScreenInfo {
        ScreenInfo(
            displayID: displayID,
            name: name,
            frame: frame,
            isBuiltIn: true,
            position: .single,
            vendorID: UInt32(displayID),
            modelID: 100 + UInt32(displayID),
            serialNumber: 1000 + UInt32(displayID)
        )
    }

    private func makeWindowInfo(bundleId: String, title: String?, frame: CGRect, appName: String = "Test App") -> WindowManager.WindowInfo {
        WindowManager.WindowInfo(
            pid: 1,
            bundleId: bundleId,
            appName: appName,
            title: title,
            role: "AXWindow",
            subrole: "AXStandardWindow",
            isMinimized: false,
            frame: frame,
            axWindow: AXUIElementCreateSystemWide()
        )
    }

    private func tempDirectory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }

    private func temporaryUserDefaults() -> UserDefaults {
        let suiteName = "zcreen.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }
}

private final class TestScheduler {
    private(set) var delays: [TimeInterval] = []
    private var actions: [() -> Void] = []

    func schedule(after delay: TimeInterval, _ action: @escaping () -> Void) {
        delays.append(delay)
        actions.append(action)
    }

    func runAll() {
        let pending = actions
        actions.removeAll()
        pending.forEach { $0() }
    }
}

private final class TestClock {
    private(set) var now = Date(timeIntervalSince1970: 2_000_000)
    func advance(by interval: TimeInterval) { now = now.addingTimeInterval(interval) }
}

private final class TestSnapshotStore: LayoutSnapshotStore {
    var nextCapturedSnapshot = LayoutSnapshot(profileKey: "", profileLabel: "", timestamp: Date(), windows: [])
    /// When set, each restore stays "in flight" (retrying) until cancelled or finished.
    var simulateInFlightRestore = false
    private var restoreInFlight = false
    var storedSnapshots: [String: LayoutSnapshot] = [:]
    private(set) var lastExcludeAppMatchers: [AppMatcher] = []
    private(set) var saveCallCount = 0
    private(set) var restoreCallCount = 0
    private(set) var cancelRestoreCallCount = 0

    init() {
        super.init(snapshotDirectory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), loadExisting: false)
    }

    override func save(snapshot: LayoutSnapshot) -> Bool {
        saveCallCount += 1
        storedSnapshots[snapshot.profileKey] = snapshot
        return true
    }

    override func load(profileKey: String) -> LayoutSnapshot? {
        storedSnapshots[profileKey]
    }

    override var isRestoreInFlight: Bool { restoreInFlight }

    func finishInFlightRestore() { restoreInFlight = false }

    override func cancelRestore() -> Bool {
        cancelRestoreCallCount += 1
        let wasInFlight = restoreInFlight
        restoreInFlight = false
        return super.cancelRestore() || wasInFlight
    }

    override func captureLayout(profileKey: String, profileLabel: String, windowManager: WindowManager,
                                screens: [ScreenInfo], excludeAppMatchers: [AppMatcher],
                                windowFilter: WindowFilter) -> CapturedLayout {
        CapturedLayout(snapshot: nextCapturedSnapshot, elements: [])
    }

    override func restoreSnapshot(_ snapshot: LayoutSnapshot, windowManager: WindowManager,
                                  excludeAppMatchers: [AppMatcher], windowFilter: WindowFilter,
                                  fallbackProfiles: [LayoutSnapshot],
                                  completion: ((RestoreOutcome) -> Void)?) {
        lastExcludeAppMatchers = excludeAppMatchers
        restoreCallCount += 1
        restoreInFlight = simulateInFlightRestore
    }
}

private final class TestWindowManager: WindowManager {
    var windowsByBundle: [String: [WindowInfo]] = [:]
    var liveFrame: CGRect?
    override func frame(of window: AXUIElement) -> CGRect? { liveFrame }
    override func isAvailableForUndo(_ window: AXUIElement) -> Bool { true }
    private(set) var screenMoves: [AXUIElement] = []
    var moveToScreenCallCount: Int { screenMoves.count }
    private(set) var movedFrames: [CGRect] = []

    override func getWindowInventory() -> Inventory {
        Inventory(windows: windowsByBundle.values.flatMap { $0 })
    }

    override func getWindows(bundleId: String) -> [WindowInfo] {
        windowsByBundle[bundleId] ?? []
    }

    override func getWindows(bundleIds: Set<String>) -> [WindowInfo] {
        bundleIds.flatMap { windowsByBundle[$0] ?? [] }
    }

    override func moveWindowToScreen(_ window: AXUIElement, currentFrame: CGRect, targetScreen: ScreenInfo) {
        screenMoves.append(window)
    }

    override func moveWindow(_ window: AXUIElement, toFrame frame: CGRect, constrainedTo bounds: CGRect? = nil) {
        movedFrames.append(frame)
        liveFrame = frame
    }
}

extension OrchestratorTests {
    func testStaleProfileAfterWatchdog() {
        let detector = ScreenDetector(shouldRegisterCallback: false)
        detector.setStateForTesting(
            screens: [makeScreen()], profileKey: "main", profileLabel: "Main",
            liveGeometry: [.init(displayID: 99, frame: CGRect(x: 0, y: 0, width: 800, height: 600))])
        let store = TestSnapshotStore()
        let clock = TestClock()
        let orchestrator = makeOrchestrator(
            screenDetector: detector,
            configManager: ConfigManager(loadFromDisk: false, configDirectory: tempDirectory()),
            snapshotStore: store, now: { clock.now })
        store.storedSnapshots["main"] = makeLayoutSnapshot(
            profileKey: "main", profileLabel: "Main", titles: ["Saved"])
        store.nextCapturedSnapshot = makeLayoutSnapshot(
            profileKey: "main", profileLabel: "Main", titles: ["Evicted"])
        orchestrator.handleScreenWillChange()
        XCTAssertEqual(store.saveCallCount, 0)
        clock.advance(by: Constants.Timing.reconfigWatchdogDelay + 1)
        orchestrator.performPeriodicTickForTesting()
        XCTAssertEqual(store.saveCallCount, 0, "Detector geometry still stale after watchdog timeout")
    }

    func testVerticalChangeUsesWindowServerCoordinates() {
        let detector = ScreenDetector(shouldRegisterCallback: false)
        let a = makeScreen()
        let b = makeScreen(displayID: 11, frame: CGRect(x: 0, y: 982, width: 1200, height: 700))
        detector.setStateForTesting(
            screens: [a, b],
            liveGeometry: [
                .init(displayID: 1, frame: a.frame),
                .init(displayID: 11, frame: CGRect(x: 0, y: 982, width: 1200, height: 700)),
            ])
        XCTAssertFalse(
            detector.liveGeometryMatchesScreens(), "Upper screen in AppKit is now below in CoreGraphics")
    }

    func testWakeInterrupted() {
        let detector = makeScreenDetector(
            screen: makeScreen(), profileKey: "main", profileLabel: "Main")
        let store = TestSnapshotStore()
        let scheduler = TestScheduler()
        let power = PowerStateMonitor(observe: false)
        let orchestrator = makeOrchestrator(
            screenDetector: detector,
            configManager: ConfigManager(loadFromDisk: false, configDirectory: tempDirectory()),
            snapshotStore: store, scheduler: scheduler, powerMonitor: power)
        store.storedSnapshots["main"] = makeLayoutSnapshot(
            profileKey: "main", profileLabel: "Main", titles: ["Saved"])
        store.simulateInFlightRestore = true
        orchestrator.routeScreenChange(newProfileKey: "main")
        XCTAssertTrue(store.isRestoreInFlight)
        power.simulateScreenLocked(true)
        XCTAssertFalse(store.isRestoreInFlight)
        power.simulateScreenLocked(false)
        scheduler.runAll()
        XCTAssertEqual(
            store.restoreCallCount, 2, "Restore in progress before lock should resume after unlock")
    }

    func testDisabledLaunchWhileQueued() {
        let detector = makeScreenDetector(
            screen: makeScreen(), profileKey: "main", profileLabel: "Main")
        let config = ConfigManager(loadFromDisk: false, configDirectory: tempDirectory())
        config.setStateForTesting(
            configuration: Configuration(
                version: 1, screens: [.init(alias: "main", nameContains: "Built-in")],
                rules: [
                    .init(
                        app: .init(bundleId: "com.test.app", nameContains: nil), targetScreen: "main",
                        profileOverrides: nil)
                ], profiles: nil, windowFilter: nil))
        let wm = TestWindowManager()
        let scheduler = TestScheduler()
        let o = makeOrchestrator(
            screenDetector: detector, configManager: config, windowManager: wm,
            snapshotStore: TestSnapshotStore(), scheduler: scheduler)
        o.handleAppLaunch(bundleId: "com.test.app", appName: "Test")
        o.autoApplyOnAppLaunch = false
        wm.windowsByBundle["com.test.app"] = [
            makeWindowInfo(
                bundleId: "com.test.app", title: "New",
                frame: .init(x: 9000, y: 50, width: 600, height: 400))
        ]
        scheduler.runAll()
        XCTAssertEqual(wm.moveToScreenCallCount, 0)
    }
}

extension OrchestratorTests {
    func testManualRestoreDuringReconfiguration() {
        let detector = makeScreenDetector(
            screen: makeScreen(), profileKey: "main", profileLabel: "Main")
        let store = TestSnapshotStore()
        let orchestrator = makeOrchestrator(
            screenDetector: detector,
            configManager: ConfigManager(loadFromDisk: false, configDirectory: tempDirectory()),
            snapshotStore: store)
        store.storedSnapshots["main"] = makeLayoutSnapshot(
            profileKey: "main", profileLabel: "Main", titles: ["Saved"])
        orchestrator.handleScreenWillChange()
        orchestrator.restoreCurrentLayout()
        XCTAssertEqual(
            store.restoreCallCount, 0,
            "Manual restore should wait just like manual save and previous layout restore")
    }

    func testDisabledAutomaticRestore() {
        let detector = makeScreenDetector(
            screen: makeScreen(), profileKey: "main", profileLabel: "Main")
        let store = TestSnapshotStore()
        let scheduler = TestScheduler()
        let power = PowerStateMonitor(observe: false)
        let orchestrator = makeOrchestrator(
            screenDetector: detector,
            configManager: ConfigManager(loadFromDisk: false, configDirectory: tempDirectory()),
            snapshotStore: store, scheduler: scheduler, powerMonitor: power)
        store.storedSnapshots["main"] = makeLayoutSnapshot(
            profileKey: "main", profileLabel: "Main", titles: ["Saved"])
        power.simulateScreenLocked(true)
        orchestrator.routeScreenChange(newProfileKey: "main")
        power.simulateScreenLocked(false)
        orchestrator.autoApplyOnScreenChange = false
        scheduler.runAll()
        XCTAssertEqual(
            store.restoreCallCount, 0, "Turning auto-restore off during the wait should cancel it")
    }
}

extension OrchestratorTests {
    func testUndoOfSnapRestoresOriginalOnceAndRespectsUserMoves() {
        let detector = makeScreenDetector(screen: makeScreen(), profileKey: "desk", profileLabel: "Desk")
        let wm = TestWindowManager()
        let o = makeOrchestrator(screenDetector: detector,
            configManager: ConfigManager(loadFromDisk: false, configDirectory: tempDirectory()),
            windowManager: wm, snapshotStore: TestSnapshotStore())
        let before = CGRect(x: 150, y: 200, width: 700, height: 480)
        let after = CGRect(x: 0, y: 25, width: 800, height: 800)
        let window = AXUIElementCreateSystemWide()

        wm.liveFrame = after
        o.snapBarController.onUserSnap?(window, before, after)
        XCTAssertTrue(o.canUndo)
        o.undoLastAction()
        o.undoLastAction()
        XCTAssertFalse(o.canUndo)
        XCTAssertEqual(wm.movedFrames, [before])
        XCTAssertEqual(o.lastAction, "Undo: 1 restored · 0 skipped")

        o.snapBarController.onUserSnap?(window, before, after)
        wm.liveFrame = after.offsetBy(dx: 75, dy: 0)
        o.undoLastAction()
        XCTAssertEqual(wm.movedFrames, [before])
        XCTAssertEqual(o.lastAction, "Undo: 0 restored · 1 skipped")

        o.snapBarController.onUserSnap?(window, before, after)
        wm.liveFrame = after
        detector.setStateForTesting(screens: [makeScreen(frame: CGRect(x: 0, y: 0, width: 800, height: 600))])
        XCTAssertFalse(o.canUndo)
        o.undoLastAction()
        XCTAssertEqual(wm.movedFrames, [before])
    }

    func testUndoUsesFirstFrameAndRequiresSuccessfulReadback() {
        let wm = TestWindowManager()
        let window = AXUIElementCreateSystemWide()
        let first = CGRect(x: 200, y: 300, width: 700, height: 600)
        let last = first.offsetBy(dx: 150, dy: 25)
        var change = LayoutUndo(topology: "one")
        change.record(window, from: first, to: .zero)
        change.record(window, from: .zero, to: last)
        XCTAssertEqual(change.revert(using: wm, currentTopology: "one") { _ in XCTFail() }.skipped, 1)
        wm.liveFrame = last
        XCTAssertEqual(change.revert(using: wm, currentTopology: "two") { _ in XCTFail() }.skipped, 1)
        XCTAssertEqual(change.revert(using: wm, currentTopology: "one") { _ in }.restored, 1)
        XCTAssertEqual(wm.movedFrames, [first])
    }

    func testHistoryCanSelectAnOlderLayoutAndRejectsStaleChoices() throws {
        let root = tempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LayoutSnapshotStore(snapshotDirectory: root, loadExisting: false)
        for title in ["First", "Second", "Current"] {
            let snapshot = makeLayoutSnapshot(profileKey: "desk", profileLabel: "Desk", titles: [title])
            XCTAssertTrue(store.save(snapshot: snapshot))
            store.archiveCurrentVersion(profileKey: "desk", force: true)
        }
        let history = store.versions(for: "desk")
        XCTAssertEqual(history.compactMap { $0.windows.first?.windowTitle }, ["Second", "First"])
        let first = try XCTUnwrap(history.last)
        XCTAssertFalse(try store.activateVersion(profileKey: "other", selected: first))
        XCTAssertTrue(try store.activateVersion(profileKey: "desk", selected: first))
        XCTAssertEqual(store.load(profileKey: "desk")?.windows, first.windows)
        XCTAssertFalse(try store.activateVersion(profileKey: "desk", selected: first))
        try FileManager.default.removeItem(at: store.historyDirectory(for: "desk"))
        XCTAssertFalse(try store.activateVersion(profileKey: "desk", selected: history.first))
        XCTAssertEqual(store.load(profileKey: "desk")?.windows, first.windows)
    }

    func testRecoveryStatusAndUndoAfterRealRestoreCompletion() throws {
        let root = tempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let detector = makeScreenDetector(screen: makeScreen(), profileKey: "desk", profileLabel: "Desk")
        let wm = TestWindowManager()
        let initial = CGRect(x: 150, y: 200, width: 700, height: 480)
        wm.windowsByBundle["com.test.app"] = [makeWindowInfo(bundleId: "com.test.app", title: "Editor", frame: initial)]
        let scheduler = TestScheduler()
        let store = LayoutSnapshotStore(snapshotDirectory: root, loadExisting: false,
            scheduleAfter: { scheduler.schedule(after: $0, $1) }, runningBundleIds: { ["com.test.app"] })
        let saved = makeLayoutSnapshot(profileKey: "desk", profileLabel: "Desk", titles: ["Editor"])
        XCTAssertTrue(store.save(snapshot: saved))
        let o = makeOrchestrator(screenDetector: detector,
            configManager: ConfigManager(loadFromDisk: false, configDirectory: root),
            windowManager: wm, snapshotStore: store, scheduler: scheduler)
        o.restoreCurrentLayout()
        scheduler.runAll()
        XCTAssertEqual(o.lastAction, "Layout: 1 confirmed · 0 unconfirmed · 0 unmatched")
        XCTAssertTrue(o.canUndo)
        XCTAssertFalse(o.canRetry)
        o.undoLastAction()
        XCTAssertEqual(wm.movedFrames, [saved.windows[0].frame.cgRect, initial])
    }
}

extension OrchestratorTests {
    func testAutomaticRestoreWaitsForMatchingLiveGeometryBeforeMovingOrSaving() {
        let detector = makeScreenDetector(screen: makeScreen(), profileKey: "main", profileLabel: "Main")
        let store = TestSnapshotStore()
        let scheduler = TestScheduler()
        let orchestrator = makeOrchestrator(screenDetector: detector,
            configManager: ConfigManager(loadFromDisk: false, configDirectory: tempDirectory()),
            snapshotStore: store, scheduler: scheduler)
        store.storedSnapshots["main"] = makeLayoutSnapshot(profileKey: "main", profileLabel: "Main", titles: ["One"])
        detector.setStateForTesting(screens: [makeScreen()], profileKey: "main", profileLabel: "Main",
            liveGeometry: [.init(displayID: 5, frame: CGRect(x: 0, y: 0, width: 1600, height: 900))])
        orchestrator.handleScreenChange(newProfileKey: "main")
        XCTAssertEqual(store.restoreCallCount, 0)
        XCTAssertEqual(store.saveCallCount, 0)
        detector.setStateForTesting(screens: [makeScreen()], profileKey: "main", profileLabel: "Main")
        scheduler.runAll()
        XCTAssertEqual(store.restoreCallCount, 1)
        XCTAssertEqual(store.saveCallCount, 0)
    }

    func testLaunchPollingAloneDoesNotCauseAFullRestoreAfterUnlock() {
        let detector = makeScreenDetector(screen: makeScreen(), profileKey: "main", profileLabel: "Main")
        let config = ConfigManager(loadFromDisk: false, configDirectory: tempDirectory())
        config.setStateForTesting(configuration: Configuration(version: 1,
            screens: [.init(alias: "main", nameContains: "Built-in")],
            rules: [.init(app: .init(bundleId: "com.test.app", nameContains: nil),
                          targetScreen: "main", profileOverrides: nil)], profiles: nil, windowFilter: nil))
        let store = TestSnapshotStore()
        let scheduler = TestScheduler()
        let power = PowerStateMonitor(observe: false)
        let orchestrator = makeOrchestrator(screenDetector: detector, configManager: config,
            snapshotStore: store, scheduler: scheduler, powerMonitor: power)
        store.storedSnapshots["main"] = makeLayoutSnapshot(profileKey: "main", profileLabel: "Main", titles: ["One"])
        orchestrator.handleAppLaunch(bundleId: "com.test.app", appName: "Test")
        XCTAssertEqual(scheduler.delays.count, 1)
        power.simulateScreenLocked(true)
        power.simulateScreenLocked(false)
        scheduler.runAll()
        XCTAssertEqual(store.restoreCallCount, 0)
    }
}

extension OrchestratorTests {
    func testManualDragBeforeVerificationIsNotReversedWhenReleasedOutsideSnapBar() {
        let root = tempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let detector = makeScreenDetector(screen: makeScreen(), profileKey: "desk", profileLabel: "Desk")
        let manager = TestWindowManager()
        let window = makeWindowInfo(bundleId: "com.test.app", title: "Editor",
                                    frame: CGRect(x: 200, y: 200, width: 700, height: 600))
        manager.windowsByBundle["com.test.app"] = [window]
        let scheduler = TestScheduler()
        let store = LayoutSnapshotStore(snapshotDirectory: root, loadExisting: false,
            scheduleAfter: { scheduler.schedule(after: $0, $1) }, runningBundleIds: { ["com.test.app"] })
        XCTAssertTrue(store.save(snapshot: makeLayoutSnapshot(profileKey: "desk", profileLabel: "Desk", titles: ["Editor"])))
        let orchestrator = makeOrchestrator(screenDetector: detector,
            configManager: ConfigManager(loadFromDisk: false, configDirectory: root),
            windowManager: manager, snapshotStore: store, scheduler: scheduler)
        orchestrator.restoreCurrentLayout()
        XCTAssertTrue(store.isRestoreInFlight)
        manager.liveFrame = window.frame.offsetBy(dx: 60, dy: 80)
        orchestrator.snapBarController.onUserDrag?(window.axWindow)
        scheduler.runAll()
        XCTAssertEqual(manager.movedFrames.count, 1)
        XCTAssertFalse(store.isRestoreInFlight)
        XCTAssertEqual(orchestrator.lastAction, "Kept your window position")
    }
}
