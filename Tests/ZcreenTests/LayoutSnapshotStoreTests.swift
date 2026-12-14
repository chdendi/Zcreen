import XCTest
import ApplicationServices
@testable import Zcreen

final class LayoutSnapshotStoreTests: XCTestCase {

    func testRestoreAlsoChecksCurrentAppNameAgainstExclusions() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let current = makeWindowInfo(bundleId: "com.test.app", appName: "Excluded Edition",
                                     title: "Editor", frame: CGRect(x: 100, y: 100, width: 600, height: 400))
        let manager = RestoreCountingWindowManager(windows: [current])
        let store = LayoutSnapshotStore(snapshotDirectory: directory, loadExisting: false, runningBundleIds: { [] })
        let snapshot = LayoutSnapshot(profileKey: "main", profileLabel: "Main", timestamp: Date(),
            windows: [makeWindowSnapshot(bundleId: "com.test.app", appName: "Previous Name", title: "Editor")])
        store.restoreSnapshot(snapshot, windowManager: manager, excludeAppMatchers: [AppMatcher(bundleId: nil, nameContains: "Excluded")],
            windowFilter: WindowFilter(configuration: .empty))
        XCTAssertEqual(manager.moveWindowCallCount, 0)
    }

    func testLegacySnapshotMigratesToCurrentDisplayUUIDAndSurvivesReload() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let detector = ScreenDetector(shouldRegisterCallback: false)
        detector.setStateForTesting(screens: [legacyScreen(id: 1, uuid: "uuid-main", serial: 1001)])
        let oldKey = "1-101-1001"
        let oldWindow = WindowSnapshot(bundleId: "com.test.app", appName: "Test", windowTitle: "Editor",
            frame: .init(CGRect(x: 100, y: 50, width: 600, height: 400)), screenName: "Main",
            screenKey: oldKey, relativeFrame: .init(x: 0.1, y: 0.1, width: 0.5, height: 0.5),
            windowRole: "AXWindow", windowSubrole: "AXStandardWindow")
        let legacy = LayoutSnapshot(profileKey: oldKey, profileLabel: "Desk",
                                    timestamp: Date(timeIntervalSince1970: 1_000_000), windows: [oldWindow])
        let store = LayoutSnapshotStore(snapshotDirectory: directory, loadExisting: false, screenDetector: detector)
        XCTAssertTrue(store.save(snapshot: legacy))
        let originalFile = try XCTUnwrap(store.snapshotFileURL(for: oldKey))
        let migrated = try XCTUnwrap(store.load(profileKey: "uuid-main"))
        XCTAssertEqual(migrated.windows.first?.screenKey, "uuid-main")
        XCTAssertEqual(migrated.windows.first?.relativeFrame, oldWindow.relativeFrame)
        XCTAssertEqual(migrated.timestamp, legacy.timestamp)
        XCTAssertTrue(FileManager.default.fileExists(atPath: originalFile.path))
        let reloaded = LayoutSnapshotStore(snapshotDirectory: directory, screenDetector: detector)
        XCTAssertEqual(reloaded.load(profileKey: "uuid-main")?.windows, migrated.windows)
    }

    func testAmbiguousLegacyDisplaysAreNotMigratedByGuessing() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let detector = ScreenDetector(shouldRegisterCallback: false)
        detector.setStateForTesting(screens: [legacyScreen(id: 1, uuid: "uuid-a", serial: 0),
                                             legacyScreen(id: 2, uuid: "uuid-b", serial: 0)])
        let store = LayoutSnapshotStore(snapshotDirectory: directory, loadExisting: false, screenDetector: detector)
        let legacy = LayoutSnapshot(profileKey: "1-101-0+1-101-0", profileLabel: "Desk", timestamp: Date(), windows: [])
        XCTAssertTrue(store.save(snapshot: legacy))
        XCTAssertNil(store.load(profileKey: "uuid-a+uuid-b"))
        XCTAssertNotNil(store.load(profileKey: legacy.profileKey))
        XCTAssertEqual(store.savedProfileCount, 1)
    }

    private func legacyScreen(id: UInt32, uuid: String, serial: UInt32) -> ScreenInfo {
        ScreenInfo(displayID: id, name: "Main", frame: CGRect(x: 0, y: 0, width: 1200, height: 800),
                   isBuiltIn: false, position: .single, vendorID: 1, modelID: 101,
                   serialNumber: serial, persistentID: uuid)
    }

    func testFailedWriteDoesNotPublishOrCacheSnapshot() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("not a directory".utf8).write(to: directory)
        let store = LayoutSnapshotStore(snapshotDirectory: directory, loadExisting: false)
        store.save(snapshot: LayoutSnapshot(profileKey: "desk", profileLabel: "Desk", timestamp: Date(), windows: []))
        XCTAssertNil(store.load(profileKey: "desk"))
        XCTAssertEqual(store.savedProfileCount, 0)
    }

    func testSnapshotFileURLReturnsSavedJSONForProfile() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = LayoutSnapshotStore(snapshotDirectory: directory, loadExisting: false)
        let snapshot = LayoutSnapshot(
            profileKey: "desk-profile",
            profileLabel: "Desk",
            timestamp: Date(),
            windows: []
        )

        store.save(snapshot: snapshot)

        let fileURL = try XCTUnwrap(store.snapshotFileURL(for: "desk-profile"))
        XCTAssertEqual(fileURL.pathExtension, "json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
    }

    func testCaptureSnapshotUsesAccessibilityScreenFrameForTallerExternalDisplay() throws {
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
        let windowFrame = CGRect(x: 1768, y: -170, width: 1280, height: 360)
        let windowManager = SnapshotTestWindowManager(window: makeWindowInfo(frame: windowFrame))
        let store = LayoutSnapshotStore(
            snapshotDirectory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
            loadExisting: false
        )

        let snapshot = store.captureSnapshot(
            profileKey: "dual",
            profileLabel: "Dual",
            windowManager: windowManager,
            screens: [mainScreen, externalScreen],
            windowFilter: WindowFilter(configuration: .empty)
        )
        let savedWindow = try XCTUnwrap(snapshot.windows.first)
        let relativeFrame = try XCTUnwrap(savedWindow.relativeFrame)

        XCTAssertEqual(savedWindow.screenKey, externalScreen.uniqueKey)
        XCTAssertEqual(savedWindow.screenName, externalScreen.name)
        XCTAssertEqual(relativeFrame.x, 0.1, accuracy: 0.001)
        XCTAssertEqual(relativeFrame.y, 0.2, accuracy: 0.001)
        XCTAssertEqual(relativeFrame.width, 0.5, accuracy: 0.001)
        XCTAssertEqual(relativeFrame.height, 0.25, accuracy: 0.001)
    }

    func testCaptureSnapshotSkipsFloatingAndExcludedWindows() {
        let mainScreen = makeScreen(
            displayID: 1,
            name: "Built-in Retina Display",
            frame: CGRect(x: 0, y: 0, width: 1512, height: 982)
        )
        let windows = [
            makeWindowInfo(
                bundleId: "com.google.Chrome",
                appName: "Google Chrome",
                title: "Main",
                role: "AXWindow",
                subrole: "AXStandardWindow",
                frame: CGRect(x: 100, y: 100, width: 1200, height: 800)
            ),
            makeWindowInfo(
                bundleId: "com.google.Chrome",
                appName: "Google Chrome",
                title: "Palette",
                role: "AXWindow",
                subrole: "AXFloatingWindow",
                frame: CGRect(x: 20, y: 20, width: 300, height: 200)
            ),
            makeWindowInfo(
                bundleId: "com.apple.finder",
                appName: "Finder",
                title: "Downloads",
                role: "AXWindow",
                subrole: "AXStandardWindow",
                frame: CGRect(x: 200, y: 150, width: 900, height: 700)
            ),
        ]
        let windowManager = SnapshotTestWindowManager(windows: windows)
        let store = LayoutSnapshotStore(
            snapshotDirectory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
            loadExisting: false
        )
        let config = Configuration(
            version: 1,
            screens: nil,
            rules: nil,
            profiles: nil,
            windowFilter: WindowFilterConfig(
                excludedApps: [AppMatcher(bundleId: "com.apple.finder", nameContains: nil)],
                excludedRoles: nil,
                excludedSubroles: nil,
                minWidth: nil,
                minHeight: nil,
                excludeMinimized: true
            )
        )

        let snapshot = store.captureSnapshot(
            profileKey: "single",
            profileLabel: "Single",
            windowManager: windowManager,
            screens: [mainScreen],
            windowFilter: WindowFilter(configuration: config)
        )

        XCTAssertEqual(snapshot.windows.count, 1)
        XCTAssertEqual(snapshot.windows.first?.bundleId, "com.google.Chrome")
        XCTAssertEqual(snapshot.windows.first?.windowTitle, "Main")
    }

    func testCaptureSnapshotSkipsExplicitlyExcludedApps() {
        let mainScreen = makeScreen(
            displayID: 1,
            name: "Built-in Retina Display",
            frame: CGRect(x: 0, y: 0, width: 1512, height: 982)
        )
        let windows = [
            makeWindowInfo(
                bundleId: "com.mitchellh.ghostty",
                appName: "Ghostty",
                title: "Claude",
                frame: CGRect(x: 216, y: 33, width: 1080, height: 898)
            ),
            makeWindowInfo(
                bundleId: "com.google.Chrome",
                appName: "Google Chrome",
                title: "Browser",
                frame: CGRect(x: 0, y: 33, width: 1512, height: 898)
            ),
        ]
        let windowManager = SnapshotTestWindowManager(windows: windows)
        let store = LayoutSnapshotStore(
            snapshotDirectory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
            loadExisting: false
        )

        let snapshot = store.captureSnapshot(
            profileKey: "single",
            profileLabel: "Single",
            windowManager: windowManager,
            screens: [mainScreen],
            excludeAppMatchers: [AppMatcher(bundleId: "com.mitchellh.ghostty", nameContains: nil)],
            windowFilter: WindowFilter(configuration: .empty)
        )

        XCTAssertEqual(snapshot.windows.count, 1)
        XCTAssertEqual(snapshot.windows.first?.bundleId, "com.google.Chrome")
    }

    func testRestoreSkipsSnapshotWindowsMatchingExcludedAppMatchers() {
        let ghostty = makeWindowInfo(
            bundleId: "com.mitchellh.ghostty",
            appName: "Ghostty",
            title: "Claude",
            frame: CGRect(x: 216, y: 33, width: 1080, height: 898)
        )
        let chrome = makeWindowInfo(
            bundleId: "com.google.Chrome",
            appName: "Google Chrome",
            title: "Browser",
            frame: CGRect(x: 0, y: 33, width: 1512, height: 898)
        )
        let windowManager = RestoreCountingWindowManager(windows: [ghostty, chrome])
        let store = LayoutSnapshotStore(
            snapshotDirectory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
            loadExisting: false
        )
        let snapshot = LayoutSnapshot(
            profileKey: "dual",
            profileLabel: "Dual",
            timestamp: Date(),
            windows: [
                makeWindowSnapshot(bundleId: "com.mitchellh.ghostty", appName: "Ghostty", title: "Claude"),
                makeWindowSnapshot(bundleId: "com.google.Chrome", appName: "Google Chrome", title: "Browser"),
            ]
        )

        store.restoreSnapshot(
            snapshot,
            windowManager: windowManager,
            excludeAppMatchers: [AppMatcher(bundleId: "com.mitchellh.ghostty", nameContains: nil)],
            windowFilter: WindowFilter(configuration: .empty)
        )

        XCTAssertEqual(windowManager.moveWindowCallCount, 1)
    }

    func testOverwritesAreArchivedAtMostOncePerIntervalUnlessForced() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = LayoutSnapshotStore(snapshotDirectory: directory, loadExisting: false)
        let history = store.historyDirectory(for: "desk")
        func versions() -> Int {
            ((try? FileManager.default.contentsOfDirectory(atPath: history.path)) ?? []).filter { $0.hasSuffix(".json") }.count
        }
        func layout(_ title: String) -> LayoutSnapshot {
            LayoutSnapshot(profileKey: "desk", profileLabel: "Desk", timestamp: Date(),
                           windows: [makeWindowSnapshot(bundleId: "com.test.app", appName: "Test", title: title)])
        }

        XCTAssertTrue(store.save(snapshot: layout("First")))
        XCTAssertEqual(versions(), 0, "Nothing to archive before the first overwrite")
        XCTAssertTrue(store.save(snapshot: layout("Second")))
        XCTAssertEqual(versions(), 1)
        XCTAssertTrue(store.save(snapshot: layout("Third")))
        XCTAssertEqual(versions(), 1, "Automatic overwrites within the interval are not archived again")

        Thread.sleep(forTimeInterval: 0.002)
        store.archiveCurrentVersion(profileKey: "desk", force: true)
        XCTAssertEqual(versions(), 2)

        let archived = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: history, includingPropertiesForKeys: nil)
            .sorted { $0.lastPathComponent < $1.lastPathComponent }.first)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let restored = try decoder.decode(LayoutSnapshot.self, from: Data(contentsOf: archived))
        XCTAssertEqual(restored.windows.first?.windowTitle, "First")
    }

    func testArchiveThrottleUsesTimeOfCopyRatherThanSourceModificationDate() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = LayoutSnapshotStore(snapshotDirectory: directory, loadExisting: false)
        let layout = LayoutSnapshot(profileKey: "desk", profileLabel: "Desk", timestamp: Date(), windows: [])
        XCTAssertTrue(store.save(snapshot: layout))
        let file = try XCTUnwrap(store.snapshotFileURL(for: "desk"))
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-1200)],
                                              ofItemAtPath: file.path)
        XCTAssertTrue(store.save(snapshot: layout))
        XCTAssertTrue(store.save(snapshot: layout))
        XCTAssertEqual(store.historyVersions(in: store.historyDirectory(for: "desk")).count, 1)
    }

    func testFirstOverwriteAfterLaunchPreservesTheStartupLayoutEvenDuringThrottle() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let initial = LayoutSnapshotStore(snapshotDirectory: directory, loadExisting: false)
        func layout(_ title: String) -> LayoutSnapshot {
            LayoutSnapshot(profileKey: "desk", profileLabel: "Desk", timestamp: Date(),
                windows: [makeWindowSnapshot(bundleId: "app", appName: "App", title: title)])
        }
        XCTAssertTrue(initial.save(snapshot: layout("Old")))
        XCTAssertTrue(initial.save(snapshot: layout("Before restart")))
        let reloaded = LayoutSnapshotStore(snapshotDirectory: directory)
        XCTAssertTrue(reloaded.save(snapshot: layout("First capture")))
        XCTAssertTrue(reloaded.save(snapshot: layout("Second capture")))
        XCTAssertEqual(reloaded.historyVersions(in: reloaded.historyDirectory(for: "desk")).count, 2)
        XCTAssertTrue(try reloaded.activatePreviousVersion(profileKey: "desk"))
        XCTAssertEqual(reloaded.load(profileKey: "desk")?.windows, layout("Before restart").windows)
    }

    func testStartupBackupFailurePreservesOriginalFileAndCanRetry() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = LayoutSnapshot(profileKey: "desk", profileLabel: "Desk", timestamp: Date(),
            windows: [makeWindowSnapshot(bundleId: "app", appName: "App", title: "Saved")])
        let store = LayoutSnapshotStore(snapshotDirectory: directory)
        XCTAssertTrue(store.save(snapshot: original))
        let reloaded = LayoutSnapshotStore(snapshotDirectory: directory)
        let file = try XCTUnwrap(reloaded.snapshotFileURL(for: "desk"))
        let bytes = try Data(contentsOf: file)
        let blocked = directory.appendingPathComponent("history")
        try Data().write(to: blocked)
        let replacement = LayoutSnapshot(profileKey: "desk", profileLabel: "Desk", timestamp: Date(), windows: [])
        XCTAssertFalse(reloaded.save(snapshot: replacement))
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        XCTAssertEqual(reloaded.load(profileKey: "desk")?.windows, original.windows)
        try FileManager.default.removeItem(at: blocked)
        XCTAssertTrue(reloaded.save(snapshot: replacement))
        XCTAssertTrue(try reloaded.activatePreviousVersion(profileKey: "desk"))
        XCTAssertEqual(reloaded.load(profileKey: "desk")?.windows, original.windows)
    }

    func testSelectedHistoryVersionMustStillExist() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = LayoutSnapshotStore(snapshotDirectory: directory, loadExisting: false)
        func layout(_ title: String) -> LayoutSnapshot {
            LayoutSnapshot(profileKey: "desk", profileLabel: "Desk", timestamp: Date(timeIntervalSince1970: 500),
                windows: [makeWindowSnapshot(bundleId: "app", appName: "App", title: title)])
        }
        XCTAssertTrue(store.save(snapshot: layout("First")))
        XCTAssertTrue(store.save(snapshot: layout("Second")))
        store.archiveCurrentVersion(profileKey: "desk", force: true)
        XCTAssertTrue(store.save(snapshot: layout("Last")))
        XCTAssertFalse(try store.activateVersion(profileKey: "desk", selected: layout("Missing")))
        XCTAssertEqual(store.load(profileKey: "desk")?.windows, layout("Last").windows)
        XCTAssertTrue(try store.activateVersion(profileKey: "desk", selected: layout("First")))
        XCTAssertEqual(store.load(profileKey: "desk")?.windows, layout("First").windows)
    }

    func testHistoryKeepsOnlyTheNewestVersions() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = LayoutSnapshotStore(snapshotDirectory: directory, loadExisting: false)
        store.save(snapshot: LayoutSnapshot(profileKey: "desk", profileLabel: "Desk", timestamp: Date(), windows: []))
        for _ in 0...Constants.SnapshotHistory.maxVersions {
            Thread.sleep(forTimeInterval: 0.002)
            store.archiveCurrentVersion(profileKey: "desk", force: true)
        }
        let count = ((try? FileManager.default.contentsOfDirectory(atPath: store.historyDirectory(for: "desk").path)) ?? []).count
        XCTAssertEqual(count, Constants.SnapshotHistory.maxVersions)
    }

    func testRestoringPreviousVersionSkipsInvalidAndDuplicateArchivesAndKeepsCurrentLayout() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = LayoutSnapshotStore(snapshotDirectory: directory, loadExisting: false)
        func layout(_ title: String, profile: String = "desk") -> LayoutSnapshot {
            LayoutSnapshot(profileKey: profile, profileLabel: "Desk", timestamp: Date(),
                windows: [makeWindowSnapshot(bundleId: "com.test.app", appName: "Test", title: title)])
        }

        let earlier = layout("Earlier")
        let current = layout("Current")
        XCTAssertTrue(store.save(snapshot: earlier))
        XCTAssertTrue(store.save(snapshot: current))
        store.archiveCurrentVersion(profileKey: "desk", force: true)
        let history = store.historyDirectory(for: "desk")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(layout("Other", profile: "other")).write(to: history.appendingPathComponent("9998.json"))
        try Data("not a snapshot".utf8).write(to: history.appendingPathComponent("9999.json"))

        XCTAssertTrue(try store.activatePreviousVersion(profileKey: "desk"))
        XCTAssertEqual(store.load(profileKey: "desk")?.windows, earlier.windows)
        let reloaded = LayoutSnapshotStore(snapshotDirectory: directory)
        XCTAssertEqual(reloaded.load(profileKey: "desk")?.windows, earlier.windows)
        XCTAssertTrue(try reloaded.activatePreviousVersion(profileKey: "desk"))
        XCTAssertEqual(reloaded.load(profileKey: "desk")?.windows, current.windows)
        XCTAssertFalse(try reloaded.activatePreviousVersion(profileKey: "other"))
    }

    func testCaptureLayoutKeepsElementsAlignedWithSortedWindows() {
        let zed = makeWindowInfo(bundleId: "com.z.app", appName: "Z", title: "Z", frame: CGRect(x: 0, y: 40, width: 600, height: 400))
        let alpha = makeWindowInfo(bundleId: "com.a.app", appName: "A", title: "A", frame: CGRect(x: 0, y: 40, width: 600, height: 400))
        let zedElement = AXUIElementCreateApplication(701)
        let alphaElement = AXUIElementCreateApplication(702)
        let manager = SnapshotTestWindowManager(windows: [
            withElement(zed, zedElement), withElement(alpha, alphaElement),
        ])
        let store = LayoutSnapshotStore(
            snapshotDirectory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
            loadExisting: false
        )

        let captured = store.captureLayout(profileKey: "p", profileLabel: "P", windowManager: manager,
                                           screens: [], windowFilter: WindowFilter(configuration: .empty))

        XCTAssertEqual(captured.snapshot.windows.map(\.bundleId), ["com.a.app", "com.z.app"])
        XCTAssertTrue(captured.elements[0].map { CFEqual($0, alphaElement) } == true)
        XCTAssertTrue(captured.elements[1].map { CFEqual($0, zedElement) } == true)
    }

    private func withElement(_ window: WindowManager.WindowInfo, _ element: AXUIElement) -> WindowManager.WindowInfo {
        WindowManager.WindowInfo(pid: window.pid, bundleId: window.bundleId, appName: window.appName, title: window.title,
                                 role: window.role, subrole: window.subrole, isMinimized: window.isMinimized,
                                 frame: window.frame, axWindow: element)
    }

    private func makeScreen(displayID: CGDirectDisplayID, name: String, frame: CGRect) -> ScreenInfo {
        ScreenInfo(
            displayID: displayID,
            name: name,
            frame: frame,
            isBuiltIn: displayID == 1,
            position: .single,
            vendorID: displayID,
            modelID: 100 + displayID,
            serialNumber: 1000 + displayID
        )
    }

    private func makeWindowInfo(bundleId: String = "com.test.app", appName: String = "Test App",
                                title: String? = "Editor", role: String? = "AXWindow",
                                subrole: String? = "AXStandardWindow", frame: CGRect,
                                isMinimized: Bool = false) -> WindowManager.WindowInfo {
        WindowManager.WindowInfo(
            pid: 1,
            bundleId: bundleId,
            appName: appName,
            title: title,
            role: role,
            subrole: subrole,
            isMinimized: isMinimized,
            frame: frame,
            axWindow: AXUIElementCreateSystemWide()
        )
    }

    private func makeWindowSnapshot(bundleId: String, appName: String, title: String) -> WindowSnapshot {
        WindowSnapshot(
            bundleId: bundleId,
            appName: appName,
            windowTitle: title,
            frame: .init(CGRect(x: 10, y: 20, width: 600, height: 400)),
            screenName: "Built-in Retina Display",
            screenKey: nil,
            relativeFrame: nil,
            windowRole: "AXWindow",
            windowSubrole: "AXStandardWindow"
        )
    }
}

private final class SnapshotTestWindowManager: WindowManager {
    private let windows: [WindowInfo]

    init(window: WindowInfo) {
        self.windows = [window]
        super.init()
    }

    init(windows: [WindowInfo]) {
        self.windows = windows
        super.init()
    }

    override func getWindowInventory() -> Inventory {
        Inventory(windows: windows)
    }
}

private final class RestoreCountingWindowManager: WindowManager {
    private let windows: [WindowInfo]
    private(set) var moveWindowCallCount = 0

    init(windows: [WindowInfo]) {
        self.windows = windows
        super.init()
    }

    override func getWindowInventory() -> Inventory {
        Inventory(windows: windows)
    }

    override func getWindows(bundleIds: Set<String>) -> [WindowInfo] {
        windows.filter { bundleIds.contains($0.bundleId ?? "") }
    }

    override func moveWindow(_ window: AXUIElement, toFrame frame: CGRect, constrainedTo bounds: CGRect? = nil) {
        moveWindowCallCount += 1
    }

    override func frame(of window: AXUIElement) -> CGRect? {
        windows.first { CFEqual($0.axWindow, window) }?.frame
    }
}
