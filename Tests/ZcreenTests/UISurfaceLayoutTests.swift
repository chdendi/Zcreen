import AppKit
import SwiftUI
import XCTest
@testable import Zcreen

@MainActor
final class UISurfaceLayoutTests: XCTestCase {
    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
    }

    // MARK: - LayoutHistoryView popover contracts

    func testLayoutHistoryViewEmptyAndPopulatedPopoverSizing() throws {
        let fixture = try MenuBarTestFixture.make()
        defer { fixture.cleanup() }

        let emptyView = LayoutHistoryView(orchestrator: fixture.orchestrator)
        let emptySize = UIHostingProbe.sizeThatFits(emptyView, in: .zero)
        XCTAssertEqual(emptySize.width, 350, accuracy: 0.5)
        XCTAssertGreaterThanOrEqual(emptySize.height, 70, "Empty LayoutHistoryView popover must not collapse")

        // Save 3 distinct snapshots, forcing archive so 2 previous versions exist in history.
        for version in 0..<3 {
            let snapshot = makeSnapshot(
                profileKey: fixture.screenDetector.profileKey,
                title: "Window \(version)",
                x: Double(100 + version * 40),
                timestamp: Date(timeIntervalSince1970: 1_700_000_000 + Double(version) * 60)
            )
            if version > 0 {
                fixture.snapshotStore.archiveCurrentVersion(profileKey: fixture.screenDetector.profileKey, force: true)
            }
            XCTAssertTrue(fixture.snapshotStore.save(snapshot: snapshot))
        }

        let populatedView = LayoutHistoryView(orchestrator: fixture.orchestrator)
        let populatedZero = UIHostingProbe.sizeThatFits(populatedView, in: .zero)
        let populatedSmall = UIHostingProbe.sizeThatFits(populatedView, in: CGSize(width: 350, height: 10))
        XCTAssertEqual(populatedZero.width, 350, accuracy: 0.5)
        XCTAssertGreaterThan(populatedZero.height, emptySize.height + 60,
                             "Populated LayoutHistoryView must size for archived entries on first measurement")
        XCTAssertEqual(populatedSmall.height, populatedZero.height, accuracy: 1)

        // Add many versions and verify the scroll container caps total popover height.
        for version in 3..<12 {
            fixture.snapshotStore.archiveCurrentVersion(profileKey: fixture.screenDetector.profileKey, force: true)
            let snapshot = makeSnapshot(
                profileKey: fixture.screenDetector.profileKey,
                title: "Window \(version)",
                x: Double(100 + version * 25),
                timestamp: Date(timeIntervalSince1970: 1_700_000_000 + Double(version) * 60)
            )
            XCTAssertTrue(fixture.snapshotStore.save(snapshot: snapshot))
        }
        let manyView = LayoutHistoryView(orchestrator: fixture.orchestrator)
        let manySize = UIHostingProbe.sizeThatFits(manyView, in: .zero)
        XCTAssertEqual(manySize.width, 350, accuracy: 0.5)
        XCTAssertGreaterThan(manySize.height, 320)
        XCTAssertLessThan(manySize.height, 460, "History popover must stay bounded by its 320pt ScrollView cap")

        // Verify empty display list during display transition still renders safely without collapsing.
        fixture.screenDetector.setStateForTesting(screens: [], profileKey: fixture.screenDetector.profileKey, profileLabel: "")
        let headlessSize = UIHostingProbe.sizeThatFits(LayoutHistoryView(orchestrator: fixture.orchestrator), in: .zero)
        XCTAssertEqual(headlessSize.width, 350, accuracy: 0.5)
        XCTAssertGreaterThan(headlessSize.height, 320)
    }

    // MARK: - RulePreviewView popover contracts

    func testRulePreviewViewEmptySingleAndManyRulesSizing() throws {
        let fixture = try MenuBarTestFixture.make()
        defer { fixture.cleanup() }

        let emptyView = RulePreviewView(orchestrator: fixture.orchestrator, onDismiss: {})
        let emptySize = UIHostingProbe.sizeThatFits(emptyView, in: .zero)
        XCTAssertEqual(emptySize.width, 310, accuracy: 0.5)
        XCTAssertGreaterThanOrEqual(emptySize.height, 100, "Empty RulePreviewView must not collapse")

        // Configure 1 online rule + 1 offline rule.
        fixture.configManager.setStateForTesting(
            configuration: Configuration(
                version: 1,
                screens: [
                    ScreenAlias(alias: "builtin", nameContains: "Built-in"),
                    ScreenAlias(alias: "office", nameContains: "Office Monitor"),
                ],
                rules: [
                    Rule(app: AppMatcher(bundleId: "com.apple.Safari", nameContains: nil),
                         targetScreen: "builtin", profileOverrides: nil),
                    Rule(app: AppMatcher(bundleId: "com.apple.Terminal", nameContains: nil),
                         targetScreen: "office", profileOverrides: nil),
                ],
                profiles: nil,
                windowFilter: nil
            )
        )
        let twoRuleSize = UIHostingProbe.sizeThatFits(
            RulePreviewView(orchestrator: fixture.orchestrator, onDismiss: {}),
            in: .zero
        )
        XCTAssertEqual(twoRuleSize.width, 310, accuracy: 0.5)
        XCTAssertGreaterThan(twoRuleSize.height, emptySize.height + 80)

        // Configure 10 rules and verify scroll height stays bounded.
        let manyRules = (0..<10).map { index in
            Rule(app: AppMatcher(bundleId: "com.test.app\(index)", nameContains: nil),
                 targetScreen: index.isMultiple(of: 2) ? "builtin" : "office",
                 profileOverrides: nil)
        }
        fixture.configManager.setStateForTesting(
            configuration: Configuration(
                version: 1,
                screens: [ScreenAlias(alias: "builtin", nameContains: "Built-in")],
                rules: manyRules,
                profiles: nil,
                windowFilter: nil
            )
        )
        let manyRuleSize = UIHostingProbe.sizeThatFits(
            RulePreviewView(orchestrator: fixture.orchestrator, onDismiss: {}),
            in: .zero
        )
        XCTAssertEqual(manyRuleSize.width, 310, accuracy: 0.5)
        XCTAssertGreaterThan(manyRuleSize.height, 340)
        XCTAssertLessThan(manyRuleSize.height, 500, "RulePreviewView must stay bounded by its 300pt ScrollView cap")
    }

    // MARK: - FeedbackView window contracts

    func testFeedbackViewFitsDialogWindowAndDoesNotCollapseAcrossStates() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("zcreen-feedback-ui-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let archiveURL = tempDir.appendingPathComponent("report.zip")
        try Data("zip".utf8).write(to: archiveURL)

        let controller = FeedbackController(
            prepare: { _, _, completion in
                completion(.success(FeedbackReport(
                    directory: tempDir,
                    archive: archiveURL,
                    subject: "Zcreen Feedback",
                    body: "Details",
                    attachedLogCount: 0
                )))
            },
            composeEmail: { nil }
        )

        let view = FeedbackView(controller: controller)
        let idleZero = UIHostingProbe.sizeThatFits(view, in: .zero)
        let idleWindow = UIHostingProbe.sizeThatFits(view, in: CGSize(width: 480, height: 440))

        XCTAssertEqual(idleZero.width, 480, accuracy: 0.5)
        XCTAssertGreaterThanOrEqual(idleZero.height, 260, "FeedbackView must preserve TextEditor minHeight and controls")
        XCTAssertLessThanOrEqual(idleWindow.height, 440, "Idle FeedbackView should fit within its 480x440 NSWindow")

        // Trigger the fallback message + Open Package button and confirm the layout stays bounded.
        controller.descriptionText = "Menu bar collapsed on click"
        controller.createDraft()
        XCTAssertNotNil(controller.report)
        XCTAssertFalse(controller.message.isEmpty)
        let populatedSize = UIHostingProbe.sizeThatFits(FeedbackView(controller: controller), in: .zero)
        XCTAssertEqual(populatedSize.width, 480, accuracy: 0.5)
        XCTAssertGreaterThanOrEqual(populatedSize.height, idleZero.height)
    }

    // MARK: - SnapBarPanel & SnapBarContentView geometry contracts

    func testSnapBarContentViewMatchesPanelGeometryForLandscapeAndPortraitPresets() {
        let landscapeGroups: [PresetGroup] = [.full, .paddedFull, .halves, .thirds, .quarters]
        let portraitGroups: [PresetGroup] = [.full, .paddedFull, .halvesVertical, .thirdsVertical, .quarters]

        for (label, groups) in [("landscape", landscapeGroups), ("portrait", portraitGroups)] {
            let panel = SnapBarPanel(groups: groups)
            let idleSize = UIHostingProbe.sizeThatFits(
                SnapBarContentView(state: panel.state),
                in: .zero
            )
            XCTAssertEqual(
                idleSize.width,
                panel.panel.frame.width,
                accuracy: 1.5,
                "SnapBarContentView width must match \(label) NSPanel frame so hit-testing aligns"
            )
            XCTAssertEqual(
                idleSize.height,
                panel.panel.frame.height,
                accuracy: 1.5,
                "SnapBarContentView height must match \(label) NSPanel frame so hit-testing aligns"
            )

            // Highlighting a zone must not alter the SwiftUI layout footprint relative to the panel frame.
            panel.state.select(.init(group: 0, zone: 0))
            let highlightedSize = UIHostingProbe.sizeThatFits(
                SnapBarContentView(state: panel.state),
                in: .zero
            )
            XCTAssertEqual(highlightedSize.width, idleSize.width, accuracy: 0.5)
            XCTAssertEqual(highlightedSize.height, idleSize.height, accuracy: 0.5)
        }
    }

    // MARK: - MenuBarStatusIconView contracts

    func testMenuBarStatusIconViewMaintainsFixedStatusItemSizeInIdleAndActiveStates() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("zcreen-icon-ui-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let helper = tempDir.appendingPathComponent("fake-caffeinate.sh")
        try "#!/bin/sh\nsleep 30\n".write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)

        let manager = CaffeinateManager(caffeinateExecutableURL: helper)
        defer { manager.deactivate() }

        let idleSize = UIHostingProbe.sizeThatFits(MenuBarStatusIconView(caffeinateManager: manager), in: .zero)
        XCTAssertEqual(idleSize.width, 18, accuracy: 0.5)
        XCTAssertEqual(idleSize.height, 16, accuracy: 0.5)

        manager.activateIndefinitely()
        XCTAssertTrue(manager.isActive)
        let activeSize = UIHostingProbe.sizeThatFits(MenuBarStatusIconView(caffeinateManager: manager), in: .zero)
        XCTAssertEqual(activeSize.width, 18, accuracy: 0.5)
        XCTAssertEqual(activeSize.height, 16, accuracy: 0.5)
    }

    // MARK: - UI Surface Coverage Guardrail

    func testEveryTopLevelUIFileIsAccountedForInLayoutTests() throws {
        let testFile = URL(fileURLWithPath: #filePath)
        let repoRoot = testFile
            .deletingLastPathComponent() // ZcreenTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repo root
        let uiDir = repoRoot.appendingPathComponent("Sources/Zcreen/UI", isDirectory: true)
        let entries = try FileManager.default.contentsOfDirectory(
            at: uiDir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )
        let topLevelSwiftFiles = Set(entries
            .filter { $0.pathExtension == "swift" }
            .map(\.lastPathComponent))

        // Every top-level SwiftUI/AppKit UI surface must either be directly covered by
        // hosting layout tests (MenuBarViewTests / UISurfaceLayoutTests) or be a pure helper.
        let accountedFiles: Set<String> = [
            "FeedbackView.swift",
            "LayoutHistoryView.swift",
            "MenuBarHelpers.swift",
            "MenuBarStatusIcon.swift",
            "MenuBarView.swift",
            "SnapBarPanel.swift",
        ]

        let uncovered = topLevelSwiftFiles.subtracting(accountedFiles).sorted()
        XCTAssertTrue(
            uncovered.isEmpty,
            "New top-level UI file(s) \(uncovered) lack AppKit hosting layout tests. Add sizeThatFits(in: .zero) / container contract tests in MenuBarViewTests or UISurfaceLayoutTests, then register them here."
        )
    }

    // MARK: - Helpers

    private func makeSnapshot(profileKey: String, title: String, x: Double, timestamp: Date) -> LayoutSnapshot {
        LayoutSnapshot(
            profileKey: profileKey,
            profileLabel: "1 display",
            timestamp: timestamp,
            windows: [
                WindowSnapshot(
                    bundleId: "com.test.editor",
                    appName: "Editor",
                    windowTitle: title,
                    frame: WindowSnapshot.CodableRect(x: x, y: 100, width: 700, height: 500),
                    screenName: "Built-in Retina Display",
                    screenKey: "builtin-1"
                )
            ]
        )
    }
}
