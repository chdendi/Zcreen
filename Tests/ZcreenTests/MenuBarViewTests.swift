import AppKit
import SwiftUI
import XCTest
@testable import Zcreen

@MainActor
final class MenuBarViewTests: XCTestCase {
    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
    }

    // MARK: - ClampedVerticalLayout contracts

    func testClampedVerticalLayoutIgnoresZeroHeightProbeAndReportsIdealHeight() {
        let view = ClampedVerticalLayout(maxHeight: 800) {
            ViewThatFits(in: .vertical) {
                FixedRowsView(count: 14, rowHeight: 24).fixedSize(horizontal: false, vertical: true)
                ScrollView { FixedRowsView(count: 14, rowHeight: 24).fixedSize(horizontal: false, vertical: true) }
            }
        }
        .frame(width: MenuBarView.menuWidth)

        let zeroSize = UIHostingProbe.sizeThatFits(view, in: .zero)
        let menuBarProbeSize = UIHostingProbe.sizeThatFits(view, in: CGSize(width: 298, height: 0))
        let floorProbeSize = UIHostingProbe.sizeThatFits(view, in: CGSize(width: 300, height: 10))

        XCTAssertEqual(zeroSize.width, 300, accuracy: 0.5)
        XCTAssertEqual(zeroSize.height, 336, accuracy: 1)
        XCTAssertEqual(menuBarProbeSize.height, zeroSize.height, accuracy: 0.5)
        XCTAssertEqual(floorProbeSize.height, zeroSize.height, accuracy: 0.5)

        let laidOut = UIHostingProbe.layoutInWindow(view, size: zeroSize)
        XCTAssertTrue(UIHostingProbe.scrollViews(in: laidOut.hostingView).isEmpty,
                      "Content shorter than maxHeight should render directly without a ScrollView")
    }

    func testClampedVerticalLayoutClampsTallContentAndActivatesScrollView() {
        let maxHeight: CGFloat = 260
        let view = ClampedVerticalLayout(maxHeight: maxHeight) {
            ViewThatFits(in: .vertical) {
                FixedRowsView(count: 30, rowHeight: 24).fixedSize(horizontal: false, vertical: true)
                ScrollView { FixedRowsView(count: 30, rowHeight: 24).fixedSize(horizontal: false, vertical: true) }
            }
        }
        .frame(width: MenuBarView.menuWidth)

        let zeroSize = UIHostingProbe.sizeThatFits(view, in: .zero)
        let menuBarProbeSize = UIHostingProbe.sizeThatFits(view, in: CGSize(width: 298, height: 0))

        XCTAssertEqual(zeroSize.width, 300, accuracy: 0.5)
        XCTAssertEqual(zeroSize.height, maxHeight, accuracy: 0.5)
        XCTAssertEqual(menuBarProbeSize.height, maxHeight, accuracy: 0.5)

        let laidOut = UIHostingProbe.layoutInWindow(view, size: zeroSize)
        let scrollViews = UIHostingProbe.scrollViews(in: laidOut.hostingView)
        XCTAssertFalse(scrollViews.isEmpty, "Content taller than maxHeight must activate ScrollView")
        let documentHeight = scrollViews.first?.documentView?.frame.height ?? 0
        XCTAssertGreaterThan(documentHeight, maxHeight,
                             "ScrollView document height must exceed viewport height so content can scroll")
    }

    func testClampedVerticalLayoutRoundsUpFractionalHeightToAvoidSpuriousScrollView() {
        let view = ClampedVerticalLayout(maxHeight: 500) {
            ViewThatFits(in: .vertical) {
                Color.clear.frame(height: 200.3).fixedSize(horizontal: false, vertical: true)
                ScrollView { Color.clear.frame(height: 200.3) }
            }
        }
        .frame(width: MenuBarView.menuWidth)

        let size = UIHostingProbe.sizeThatFits(view, in: .zero)
        XCTAssertEqual(size.height, 201, accuracy: 0.01)

        // Simulate AppKit integer window sizing.
        let laidOut = UIHostingProbe.layoutInWindow(view, size: CGSize(width: 300, height: floor(size.height)))
        XCTAssertTrue(UIHostingProbe.scrollViews(in: laidOut.hostingView).isEmpty)
    }

    func testClampedVerticalLayoutExactBoundaryHeightDoesNotActivateScrollView() {
        let view = ClampedVerticalLayout(maxHeight: 300) {
            ViewThatFits(in: .vertical) {
                Color.clear.frame(height: 300).fixedSize(horizontal: false, vertical: true)
                ScrollView { Color.clear.frame(height: 300) }
            }
        }
        .frame(width: MenuBarView.menuWidth)

        let size = UIHostingProbe.sizeThatFits(view, in: .zero)
        XCTAssertEqual(size.height, 300, accuracy: 0.01)

        let laidOut = UIHostingProbe.layoutInWindow(view, size: size)
        XCTAssertTrue(UIHostingProbe.scrollViews(in: laidOut.hostingView).isEmpty)
    }

    // MARK: - Multi-screen maxMenuHeight selection

    func testMaxMenuHeightUsesScreenUnderMouseInsteadOfMainScreen() {
        let screens = [
            MenuBarView.ScreenMetrics(
                frame: CGRect(x: 0, y: 0, width: 1440, height: 2560),
                visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 2500)
            ),
            MenuBarView.ScreenMetrics(
                frame: CGRect(x: 1440, y: 0, width: 1512, height: 982),
                visibleFrame: CGRect(x: 1440, y: 0, width: 1512, height: 910)
            ),
        ]

        let height = MenuBarView.maxMenuHeight(
            mouseLocation: NSPoint(x: 2100, y: 950),
            screens: screens,
            mainVisibleHeight: 2500
        )
        XCTAssertEqual(height, 910 - MenuBarView.verticalMargin)
    }

    func testMaxMenuHeightIncludesTopMenuBarEdgeOfScreen() {
        let screens = [
            MenuBarView.ScreenMetrics(
                frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
                visibleFrame: CGRect(x: 0, y: 0, width: 1512, height: 920)
            )
        ]

        // CGRect.contains excludes maxY; clicking the top pixel of the menu bar must still match.
        let height = MenuBarView.maxMenuHeight(
            mouseLocation: NSPoint(x: 1200, y: 982),
            screens: screens,
            mainVisibleHeight: 1400
        )
        XCTAssertEqual(height, 920 - MenuBarView.verticalMargin)
    }

    func testMaxMenuHeightFallbackChainAndMinimumFloor() {
        let screen = MenuBarView.ScreenMetrics(
            frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 860)
        )

        // Mouse outside all screens falls back to mainVisibleHeight.
        XCTAssertEqual(
            MenuBarView.maxMenuHeight(mouseLocation: NSPoint(x: 5000, y: 5000), screens: [screen], mainVisibleHeight: 1000),
            1000 - MenuBarView.verticalMargin
        )
        // Missing main falls back to first screen.
        XCTAssertEqual(
            MenuBarView.maxMenuHeight(mouseLocation: NSPoint(x: 5000, y: 5000), screens: [screen], mainVisibleHeight: nil),
            860 - MenuBarView.verticalMargin
        )
        // No screens at all falls back to default constant.
        XCTAssertEqual(
            MenuBarView.maxMenuHeight(mouseLocation: .zero, screens: [], mainVisibleHeight: nil),
            MenuBarView.fallbackScreenHeight - MenuBarView.verticalMargin
        )
        // Tiny screen never collapses below minMenuHeight.
        let tiny = MenuBarView.ScreenMetrics(
            frame: CGRect(x: 0, y: 0, width: 640, height: 120),
            visibleFrame: CGRect(x: 0, y: 0, width: 640, height: 80)
        )
        XCTAssertEqual(
            MenuBarView.maxMenuHeight(mouseLocation: NSPoint(x: 100, y: 60), screens: [tiny], mainVisibleHeight: 80),
            MenuBarView.minMenuHeight
        )
    }

    // MARK: - Real MenuBarView hosting contracts

    func testMenuBarViewDefaultStateExpandsFullyUnderMenuBarExtraProbes() throws {
        let fixture = try MenuBarTestFixture.make()
        defer { fixture.cleanup() }

        let view = MenuBarView(
            orchestrator: fixture.orchestrator,
            diskSpace: fixture.diskSpace,
            maxHeightProvider: { 900 },
            isAccessibilityTrusted: { true },
            loginItemState: { (false, nil) }
        )

        let zeroSize = UIHostingProbe.sizeThatFits(view, in: .zero)
        let menuBarProbe = UIHostingProbe.sizeThatFits(view, in: CGSize(width: 298, height: 0))
        let floorProbe = UIHostingProbe.sizeThatFits(view, in: CGSize(width: 300, height: 10))
        let largeProbe = UIHostingProbe.sizeThatFits(view, in: CGSize(width: 1000, height: 1000))

        XCTAssertEqual(zeroSize.width, MenuBarView.menuWidth, accuracy: 0.5)
        XCTAssertGreaterThan(zeroSize.height, 300, "MenuBarView must expand to show all sections, never collapse to 0/10pt")
        XCTAssertLessThan(zeroSize.height, 900)
        XCTAssertEqual(menuBarProbe.width, MenuBarView.menuWidth, accuracy: 0.5)
        XCTAssertEqual(menuBarProbe.height, zeroSize.height, accuracy: 1)
        XCTAssertEqual(floorProbe.height, zeroSize.height, accuracy: 1)
        XCTAssertEqual(largeProbe.height, zeroSize.height, accuracy: 1)

        let laidOut = UIHostingProbe.layoutInWindow(view, size: zeroSize)
        XCTAssertTrue(UIHostingProbe.scrollViews(in: laidOut.hostingView).isEmpty)
    }

    func testMenuBarViewWithAllBannersExpandsWhenSpacePermitsAndScrollsWhenConstrained() async throws {
        let fixture = try await MenuBarTestFixture.makePopulatedWithAllBanners()
        defer { fixture.cleanup() }

        let baselineFixture = try MenuBarTestFixture.make()
        defer { baselineFixture.cleanup() }
        let baselineView = MenuBarView(
            orchestrator: baselineFixture.orchestrator,
            diskSpace: baselineFixture.diskSpace,
            maxHeightProvider: { 1600 },
            isAccessibilityTrusted: { true },
            loginItemState: { (false, nil) }
        )
        let baselineHeight = UIHostingProbe.sizeThatFits(baselineView, in: .zero).height

        let roomyView = MenuBarView(
            orchestrator: fixture.orchestrator,
            diskSpace: fixture.diskSpace,
            maxHeightProvider: { 1600 },
            isAccessibilityTrusted: { false },
            loginItemState: { (false, "Approve Zcreen in System Settings → General → Login Items.") }
        )
        let roomySize = UIHostingProbe.sizeThatFits(roomyView, in: .zero)
        XCTAssertEqual(roomySize.width, MenuBarView.menuWidth, accuracy: 0.5)
        XCTAssertGreaterThan(roomySize.height, baselineHeight + 180,
                             "All banners, multi-screen list, and error rows must increase expanded menu height")
        XCTAssertLessThan(roomySize.height, 1600)

        let roomyLayout = UIHostingProbe.layoutInWindow(roomyView, size: roomySize)
        XCTAssertTrue(UIHostingProbe.scrollViews(in: roomyLayout.hostingView).isEmpty)

        // Now constrain to a shorter display height and confirm it clamps and scrolls instead of collapsing.
        let shortMaxHeight: CGFloat = 420
        let constrainedView = MenuBarView(
            orchestrator: fixture.orchestrator,
            diskSpace: fixture.diskSpace,
            maxHeightProvider: { shortMaxHeight },
            isAccessibilityTrusted: { false },
            loginItemState: { (false, "Approve Zcreen in System Settings → General → Login Items.") }
        )
        let constrainedZero = UIHostingProbe.sizeThatFits(constrainedView, in: .zero)
        let constrainedProbe = UIHostingProbe.sizeThatFits(constrainedView, in: CGSize(width: 298, height: 0))

        XCTAssertEqual(constrainedZero.width, MenuBarView.menuWidth, accuracy: 0.5)
        XCTAssertEqual(constrainedZero.height, shortMaxHeight, accuracy: 0.5)
        XCTAssertEqual(constrainedProbe.height, shortMaxHeight, accuracy: 0.5)

        let constrainedLayout = UIHostingProbe.layoutInWindow(constrainedView, size: constrainedZero)
        let scrollViews = UIHostingProbe.scrollViews(in: constrainedLayout.hostingView)
        XCTAssertFalse(scrollViews.isEmpty, "Constrained tall MenuBarView must scroll")
        let documentHeight = scrollViews.first?.documentView?.frame.height ?? 0
        XCTAssertGreaterThan(documentHeight, shortMaxHeight)
    }

    func testMenuBarViewDynamicStateChangesUpdateHeightAndToggleScrolling() throws {
        let fixture = try MenuBarTestFixture.make()
        defer { fixture.cleanup() }

        let cap: CGFloat = 580
        let view = MenuBarView(
            orchestrator: fixture.orchestrator,
            diskSpace: fixture.diskSpace,
            maxHeightProvider: { cap },
            isAccessibilityTrusted: { true },
            loginItemState: { (false, nil) }
        )

        let controller = NSHostingController(rootView: view)
        _ = controller.view
        let initialSize = controller.sizeThatFits(in: .zero)
        XCTAssertGreaterThan(initialSize.height, 300)
        XCTAssertLessThan(initialSize.height, cap)

        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: initialSize),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = controller
        window.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        let mountedInitialSize = controller.sizeThatFits(in: .zero)
        XCTAssertGreaterThan(mountedInitialSize.height, 300)
        XCTAssertLessThan(mountedInitialSize.height, cap)
        XCTAssertTrue(UIHostingProbe.scrollViews(in: controller.view).isEmpty)

        // Grow the menu past the cap by connecting 6 screens and triggering a config error.
        let manyScreens: [ScreenInfo] = (0..<6).map { index -> ScreenInfo in
            let position: ScreenPosition = index == 0 ? .leftmost : .rightmost
            let id = UInt32(index + 1)
            return ScreenInfo(
                displayID: CGDirectDisplayID(100 + index),
                name: "Display \(index + 1)",
                frame: CGRect(x: CGFloat(index) * 1920, y: 0, width: 1920, height: 1080),
                isBuiltIn: index == 0,
                position: position,
                vendorID: 1,
                modelID: id,
                serialNumber: id,
                persistentID: "display-grow-\(index)"
            )
        }
        fixture.screenDetector.setStateForTesting(screens: manyScreens, profileKey: "six", profileLabel: "6 displays")
        fixture.configManager.setStateForTesting(
            configuration: .empty,
            issue: ConfigIssue(
                summary: "Invalid rule target screen alias.",
                fieldPath: "rules[0].targetScreen",
                suggestion: "Use one of the configured screen aliases in config.json."
            )
        )
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        let grownSize = controller.sizeThatFits(in: .zero)
        XCTAssertEqual(grownSize.width, MenuBarView.menuWidth, accuracy: 0.5)
        XCTAssertEqual(grownSize.height, cap, accuracy: 0.5)
        window.setContentSize(grownSize)
        window.layoutIfNeeded()
        XCTAssertFalse(UIHostingProbe.scrollViews(in: controller.view).isEmpty,
                       "MenuBarView should switch to ScrollView once dynamic content exceeds cap")

        // Shrink back to a single screen and clear the issue.
        fixture.screenDetector.setStateForTesting(screens: [manyScreens[0]], profileKey: "one", profileLabel: "1 display")
        fixture.configManager.setStateForTesting(configuration: .empty, issue: nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        let shrunkSize = controller.sizeThatFits(in: .zero)
        XCTAssertLessThan(shrunkSize.height, cap)
        XCTAssertEqual(shrunkSize.height, mountedInitialSize.height, accuracy: 2)
        window.setContentSize(shrunkSize)
        window.layoutIfNeeded()
        XCTAssertTrue(UIHostingProbe.scrollViews(in: controller.view).isEmpty,
                      "MenuBarView should drop ScrollView once content fits again")
    }
}

// MARK: - Shared UI Test Fixtures & Probes

private struct FixedRowsView: View {
    let count: Int
    let rowHeight: CGFloat

    var body: some View {
        VStack(spacing: 0) {
            ForEach(0..<count, id: \.self) { index in
                HStack {
                    Text("Row \(index)")
                    Spacer()
                }
                .frame(height: rowHeight)
            }
        }
    }
}

@MainActor
enum UIHostingProbe {
    struct HostedWindow {
        let window: NSWindow
        let hostingView: NSView
    }

    static func sizeThatFits<V: View>(_ view: V, in proposed: CGSize) -> CGSize {
        let controller = NSHostingController(rootView: view)
        _ = controller.view
        return controller.sizeThatFits(in: proposed)
    }

    static func layoutInWindow<V: View>(_ view: V, size: CGSize) -> HostedWindow {
        let hostingView = NSHostingView(rootView: view)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView = hostingView
        hostingView.frame = NSRect(origin: .zero, size: size)
        window.layoutIfNeeded()
        hostingView.layoutSubtreeIfNeeded()
        return HostedWindow(window: window, hostingView: hostingView)
    }

    static func scrollViews(in root: NSView) -> [NSScrollView] {
        var result: [NSScrollView] = []
        if let scrollView = root as? NSScrollView {
            result.append(scrollView)
        }
        for subview in root.subviews {
            result.append(contentsOf: scrollViews(in: subview))
        }
        return result
    }
}

@MainActor
struct MenuBarTestFixture {
    let tempDir: URL
    let defaultsSuite: String
    let defaults: UserDefaults
    let screenDetector: ScreenDetector
    let configManager: ConfigManager
    let snapshotStore: LayoutSnapshotStore
    let caffeinateManager: CaffeinateManager
    let autoUpdater: AutoUpdater
    let orchestrator: Orchestrator
    let diskSpace: DiskSpaceMonitor

    func cleanup() {
        defaults.removePersistentDomain(forName: defaultsSuite)
        try? FileManager.default.removeItem(at: tempDir)
    }

    static func make(
        screens: [ScreenInfo]? = nil,
        diskSnapshot: DiskSpaceSnapshot? = nil,
        cachedUpdateJSON: Data? = nil
    ) throws -> MenuBarTestFixture {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("zcreen-ui-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let suite = "Zcreen.UITests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        if let cachedUpdateJSON {
            defaults.set(cachedUpdateJSON, forKey: "pendingStableUpdate")
        }

        let defaultScreen = ScreenInfo(
            displayID: 1,
            name: "Built-in Retina Display",
            frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
            isBuiltIn: true,
            position: .single,
            vendorID: 1,
            modelID: 1,
            serialNumber: 1,
            persistentID: "builtin-1"
        )
        let resolvedScreens = screens ?? [defaultScreen]
        let screenDetector = ScreenDetector(shouldRegisterCallback: false)
        screenDetector.setStateForTesting(
            screens: resolvedScreens,
            profileKey: "ui-test-profile",
            profileLabel: "\(resolvedScreens.count) display(s)"
        )

        let configManager = ConfigManager(loadFromDisk: false, configDirectory: tempDir)
        let snapshotStore = LayoutSnapshotStore(snapshotDirectory: tempDir, loadExisting: false)
        let caffeinateManager = CaffeinateManager(
            caffeinateExecutableURL: tempDir.appendingPathComponent("missing-caffeinate")
        )
        let autoUpdater = AutoUpdater(
            autoCheckOnLaunch: false,
            defaults: defaults,
            currentVersion: "1.2.7"
        )
        let windowManager = WindowManager()
        let snapBarController = SnapBarController(
            windowManager: windowManager,
            shouldStartPolling: false,
            isAccessibilityTrusted: { true }
        )
        let orchestrator = Orchestrator(
            screenDetector: screenDetector,
            configManager: configManager,
            windowManager: windowManager,
            snapshotStore: snapshotStore,
            snapBarController: snapBarController,
            caffeinateManager: caffeinateManager,
            autoUpdater: autoUpdater,
            settingsStore: MenuSettingsStore(defaults: defaults),
            isAccessibilityTrusted: { true },
            requestAccessibilityAccess: {},
            scheduleAfter: { _, _ in },
            powerMonitor: PowerStateMonitor(observe: false),
            enableAppLaunchObserver: false,
            enableAutoSaveTimer: false
        )
        let diskSpace = DiskSpaceMonitor(startMonitoring: false, load: { diskSnapshot })

        return MenuBarTestFixture(
            tempDir: tempDir,
            defaultsSuite: suite,
            defaults: defaults,
            screenDetector: screenDetector,
            configManager: configManager,
            snapshotStore: snapshotStore,
            caffeinateManager: caffeinateManager,
            autoUpdater: autoUpdater,
            orchestrator: orchestrator,
            diskSpace: diskSpace
        )
    }

    static func makePopulatedWithAllBanners() async throws -> MenuBarTestFixture {
        let screens = [
            ScreenInfo(displayID: 1, name: "Built-in Retina Display",
                       frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
                       isBuiltIn: true, position: .leftmost, vendorID: 1, modelID: 1, serialNumber: 1,
                       persistentID: "screen-1"),
            ScreenInfo(displayID: 2, name: "Studio Display",
                       frame: CGRect(x: 1512, y: 0, width: 2560, height: 1440),
                       isBuiltIn: false, position: .center, vendorID: 2, modelID: 2, serialNumber: 2,
                       persistentID: "screen-2"),
            ScreenInfo(displayID: 3, name: "Side Vertical Monitor",
                       frame: CGRect(x: 4072, y: 0, width: 1080, height: 1920),
                       isBuiltIn: false, position: .center, vendorID: 3, modelID: 3, serialNumber: 3,
                       persistentID: "screen-3"),
            ScreenInfo(displayID: 4, name: "External Display 4",
                       frame: CGRect(x: 5152, y: 0, width: 1920, height: 1080),
                       isBuiltIn: false, position: .center, vendorID: 4, modelID: 4, serialNumber: 4,
                       persistentID: "screen-4"),
            ScreenInfo(displayID: 5, name: "External Display 5",
                       frame: CGRect(x: 7072, y: 0, width: 1920, height: 1080),
                       isBuiltIn: false, position: .rightmost, vendorID: 5, modelID: 5, serialNumber: 5,
                       persistentID: "screen-5"),
        ]
        let cachedUpdate = """
        {
          "tag_name": "v9.9.9",
          "html_url": "https://github.com/chdendi/Zcreen/releases/tag/v9.9.9",
          "assets": [
            {
              "name": "Zcreen-v9.9.9.zip",
              "browser_download_url": "https://github.com/chdendi/Zcreen/releases/download/v9.9.9/Zcreen-v9.9.9.zip"
            }
          ],
          "prerelease": false,
          "draft": false
        }
        """.data(using: .utf8)
        let lowDisk = try XCTUnwrap(DiskSpaceSnapshot(availableBytes: 5_000_000_000, totalBytes: 500_000_000_000))

        let fixture = try make(screens: screens, diskSnapshot: lowDisk, cachedUpdateJSON: cachedUpdate)
        fixture.diskSpace.refresh()
        for _ in 0..<100 where fixture.diskSpace.snapshot == nil {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(fixture.diskSpace.snapshot?.isLow == true)

        fixture.configManager.setStateForTesting(
            configuration: Configuration(
                version: 1,
                screens: [ScreenAlias(alias: "studio", nameContains: "Studio")],
                rules: [
                    Rule(
                        app: AppMatcher(bundleId: "com.apple.Safari", nameContains: nil),
                        targetScreen: "studio",
                        profileOverrides: nil
                    )
                ],
                profiles: nil,
                windowFilter: nil
            ),
            issue: ConfigIssue(
                summary: "Unknown display alias in profile override.",
                fieldPath: "rules[0].profileOverrides",
                suggestion: "Check screen aliases in config.json."
            )
        )
        // Trigger a deterministic caffeinate launch failure so the error caption renders.
        fixture.caffeinateManager.activate(minutes: 60)
        XCTAssertNotNil(fixture.caffeinateManager.failureMessage)
        XCTAssertTrue(fixture.autoUpdater.updateAvailable)

        return fixture
    }
}
