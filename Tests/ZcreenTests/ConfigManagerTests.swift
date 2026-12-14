import XCTest
import Combine
@testable import Zcreen

final class ConfigManagerTests: XCTestCase {

    func testInvalidReloadKeepsLastValidConfiguration() throws {
        let directory = tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try writeConfig("""
        {"version":1,"screens":[{"alias":"main","nameContains":"Display"}],
         "rules":[{"app":{"bundleId":"com.test.app"},"targetScreen":"main"}]}
        """, to: directory)
        let manager = ConfigManager(configDirectory: directory)
        try writeConfig("{ invalid json }", to: directory)
        manager.reload()
        XCTAssertNotNil(manager.configIssue)
        XCTAssertEqual(manager.configuration.effectiveRules.first?.app.bundleId, "com.test.app")
        try writeConfig("""
        {"version":2,"rules":[{"app":{"bundleId":"com.other.app"},"targetScreen":"missing"}]}
        """, to: directory)
        manager.reload()
        XCTAssertEqual(manager.configuration.version, 1)
        XCTAssertEqual(manager.configuration.effectiveRules.first?.app.bundleId, "com.test.app")
    }

    func testBlankNameMatcherIsRejected() throws {
        let directory = tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try writeConfig("""
        {"version":1,"screens":[{"alias":"main","nameContains":"Display"}],
         "rules":[{"app":{"nameContains":"   "},"targetScreen":"main"}]}
        """, to: directory)
        let manager = ConfigManager(configDirectory: directory)
        XCTAssertNotNil(manager.configIssue)
        XCTAssertTrue(manager.configuration.effectiveRules.isEmpty)
    }

    func testConfigIssueIncludesFieldPathForMissingVersion() throws {
        let configDirectory = tempDirectory()
        try writeConfig(
            """
            {
                "screens": [{"alias": "main", "nameContains": "Built-in"}]
            }
            """,
            to: configDirectory
        )

        let manager = ConfigManager(loadFromDisk: true, configDirectory: configDirectory)

        XCTAssertEqual(manager.configIssue?.summary, "Missing required field")
        XCTAssertEqual(manager.configIssue?.fieldPath, "version")
        XCTAssertEqual(manager.configIssue?.suggestion, "Add the missing field to config.json.")
    }

    func testConfigIssueIncludesSuggestionForUnknownTargetScreen() throws {
        let configDirectory = tempDirectory()
        try writeConfig(
            """
            {
                "version": 1,
                "screens": [{"alias": "main", "nameContains": "Built-in"}],
                "rules": [{
                    "app": {"bundleId": "com.apple.Safari"},
                    "targetScreen": "external"
                }]
            }
            """,
            to: configDirectory
        )

        let manager = ConfigManager(loadFromDisk: true, configDirectory: configDirectory)

        XCTAssertEqual(manager.configIssue?.summary, "Unknown target screen alias 'external'")
        XCTAssertEqual(manager.configIssue?.fieldPath, "rules[0].targetScreen")
        XCTAssertEqual(manager.configIssue?.suggestion, "Add the alias to screens or change targetScreen to an existing alias.")
    }

    func testWatcherCoalescesWritesAndStillWatchesAfterAtomicSave() throws {
        let directory = tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try writeConfig(configJSON(alias: "initial"), to: directory)
        let manager = ConfigManager(configDirectory: directory)
        let reloaded = expectation(description: "Reload the final config")
        let duplicate = expectation(description: "Skip redundant reloads")
        duplicate.isInverted = true

        var aliases: [String?] = []
        let initialSave = manager.$configuration.dropFirst().sink { configuration in
            aliases.append(configuration.screens?.first?.alias)
            if aliases.count == 1 {
                reloaded.fulfill()
            } else {
                duplicate.fulfill()
            }
        }
        scheduleFileChange(after: 0.05) {
            try self.writeConfig(self.configJSON(alias: "intermediate"), to: directory)
        }
        scheduleFileChange(after: 0.1) {
            try self.writeConfig(self.configJSON(alias: "final"), to: directory, options: .atomic)
        }
        wait(for: [reloaded, duplicate], timeout: 0.8)
        XCTAssertEqual(aliases, ["final"])
        initialSave.cancel()

        let laterWrite = expectation(description: "Reload a write to the replacement file")
        let subscription = manager.$configuration.dropFirst().sink { configuration in
            XCTAssertEqual(configuration.screens?.first?.alias, "later")
            laterWrite.fulfill()
        }
        try writeConfig(configJSON(alias: "later"), to: directory)
        wait(for: [laterWrite], timeout: 2)
        withExtendedLifetime(subscription) {}
    }

    func testWatcherPicksUpConfigRecreatedAfterDeletion() throws {
        let directory = tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try writeConfig(configJSON(alias: "initial"), to: directory)
        let manager = ConfigManager(configDirectory: directory)
        let reloaded = expectation(description: "Reload a config recreated after the debounce interval")
        let subscription = manager.$configuration.dropFirst().sink { configuration in
            XCTAssertEqual(configuration.screens?.first?.alias, "recreated")
            reloaded.fulfill()
        }
        scheduleFileChange(after: 0.05) {
            try FileManager.default.removeItem(at: directory.appendingPathComponent("config.json"))
        }
        scheduleFileChange(after: Constants.Timing.configReloadDelay + 0.15) {
            XCTAssertEqual(manager.configuration.screens?.first?.alias, "initial")
            try self.writeConfig(self.configJSON(alias: "recreated"), to: directory)
        }
        wait(for: [reloaded], timeout: 2)
        withExtendedLifetime(subscription) {}
    }

    private func configJSON(alias: String) -> String {
        """
        {"version":1,"screens":[{"alias":"\(alias)","nameContains":"Display"}]}
        """
    }

    private func scheduleFileChange(after delay: TimeInterval, _ change: @escaping () throws -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            do {
                try change()
            } catch {
                XCTFail("Could not change config fixture: \(error)")
            }
        }
    }

    private func writeConfig(_ json: String, to directory: URL, options: Data.WritingOptions = []) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try XCTUnwrap(json.data(using: .utf8))
        try data.write(to: directory.appendingPathComponent("config.json"), options: options)
    }

    private func tempDirectory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }
}

extension ConfigManagerTests {
    func testReloadReportsMissingConfig() throws {
        let dir = tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try writeConfig(configJSON(alias: "initial"), to: dir)
        let c = ConfigManager(configDirectory: dir)
        try FileManager.default.removeItem(at: dir.appendingPathComponent("config.json"))
        c.reload()
        XCTAssertEqual(c.configuration.screens?.first?.alias, "initial")
        XCTAssertNotNil(c.configIssue)
    }

    func testEmptyTemplateCannotReplaceAnExistingUserFile() throws {
        let dir = tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let manager = ConfigManager(configDirectory: dir)
        let json = configJSON(alias: "user")
        try writeConfig(json, to: dir)
        manager.createExampleConfig()
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("config.json"), encoding: .utf8), json)
        XCTAssertEqual(manager.configuration.screens?.first?.alias, "user")
    }

    func testProfileOverrideRequiresAnExistingProfile() throws {
        let dir = tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try writeConfig("""
        {"version":1,"screens":[{"alias":"main","nameContains":"Built-in"}],
        "rules":[{"app":{"bundleId":"com.test"},"targetScreen":"main","profileOverrides":{"none":"main"}}]}
        """, to: dir)
        let manager = ConfigManager(configDirectory: dir)
        XCTAssertEqual(manager.configIssue?.fieldPath, "rules[0].profileOverrides.none")
    }

    func testConflictingProfiles() throws {
        let dir = tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try writeConfig(
            #"{"version":1,"profiles":{"home":{"screenCount":2},"desk":{"screenCount":2}}}"#, to: dir)
        let c = ConfigManager(configDirectory: dir)
        XCTAssertNotNil(c.configIssue, "Duplicate counts cannot identify two different profiles")
    }
}
