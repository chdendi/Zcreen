import XCTest
@testable import Zcreen

final class CaffeinateManagerTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ZcreenCaffeinateTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    func testStartFailureIsVisibleAndDoesNotLeaveAnActiveTimer() {
        let manager = CaffeinateManager(caffeinateExecutableURL: tempDir.appendingPathComponent("missing"))
        manager.activate(minutes: 60)
        XCTAssertNotNil(manager.failureMessage)
        XCTAssertFalse(manager.isActive)
        XCTAssertEqual(manager.remainingMinutes, 0)
    }

    func testArgumentsIncludeOwnerPIDForTimedAndIndefiniteModes() {
        XCTAssertEqual(
            CaffeinateManager.arguments(minutes: 60, ownerPID: 4242),
            ["-d", "-i", "-t", "3600", "-w", "4242"]
        )
        XCTAssertEqual(
            CaffeinateManager.arguments(minutes: nil, ownerPID: 4242),
            ["-d", "-i", "-w", "4242"]
        )
    }

    func testIndefiniteActivationStaysActiveUntilExplicitDeactivation() throws {
        let argsFile = tempDir.appendingPathComponent("args.txt")
        let helper = try makeSleeperScript(recordingArgsTo: argsFile)
        let manager = CaffeinateManager(caffeinateExecutableURL: helper, ownerPID: 9876)

        manager.activateIndefinitely()

        XCTAssertTrue(manager.isActive)
        XCTAssertTrue(manager.isIndefinite)
        XCTAssertEqual(manager.remainingMinutes, 0)

        let recorded = waitForFileContents(at: argsFile)
        XCTAssertEqual(recorded, "-d -i -w 9876")

        manager.deactivate()

        XCTAssertFalse(manager.isActive)
        XCTAssertFalse(manager.isIndefinite)
    }

    func testUnexpectedProcessExitResetsActiveState() throws {
        let manager = CaffeinateManager(caffeinateExecutableURL: URL(fileURLWithPath: "/usr/bin/true"))

        manager.activateIndefinitely()
        XCTAssertTrue(manager.isActive)

        let deactivated = expectation(description: "manager resets after child exits")
        let cancellable = manager.$isActive
            .dropFirst()
            .filter { !$0 }
            .sink { _ in deactivated.fulfill() }
        defer { cancellable.cancel() }

        wait(for: [deactivated], timeout: 3)
        XCTAssertFalse(manager.isActive)
        XCTAssertFalse(manager.isIndefinite)
        XCTAssertEqual(manager.remainingMinutes, 0)
    }

    func testReactivationIgnoresPreviousProcessTermination() throws {
        let helper = try makeSleeperScript(recordingArgsTo: nil)
        let manager = CaffeinateManager(caffeinateExecutableURL: helper)

        manager.activate(minutes: 60)
        manager.activateIndefinitely()

        let settled = expectation(description: "wait for previous process termination callbacks")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            settled.fulfill()
        }
        wait(for: [settled], timeout: 2)

        XCTAssertTrue(manager.isActive)
        XCTAssertTrue(manager.isIndefinite)
        manager.deactivate()
    }

    func testRefreshRemainingTimeUsesEndDateAndDeactivatesAtZero() throws {
        let helper = try makeSleeperScript(recordingArgsTo: nil)
        var current = Date(timeIntervalSince1970: 1_760_000_000)
        let manager = CaffeinateManager(caffeinateExecutableURL: helper, now: { current })

        manager.activate(minutes: 60)
        XCTAssertTrue(manager.isActive)
        XCTAssertEqual(manager.remainingMinutes, 60)

        current = current.addingTimeInterval(25 * 60)
        manager.refreshRemainingTime()
        XCTAssertTrue(manager.isActive)
        XCTAssertEqual(manager.remainingMinutes, 35)

        current = current.addingTimeInterval(35 * 60)
        manager.refreshRemainingTime()
        XCTAssertFalse(manager.isActive)
        XCTAssertEqual(manager.remainingMinutes, 0)
    }

    private func makeSleeperScript(recordingArgsTo argsFile: URL?) throws -> URL {
        let scriptURL = tempDir.appendingPathComponent("fake-caffeinate-\(UUID().uuidString).sh")
        let recordLine = argsFile.map { "printf '%s' \"$*\" > \"\($0.path)\"\n" } ?? ""
        let script = """
        #!/bin/sh
        \(recordLine)trap 'exit 0' TERM INT
        sleep 30 &
        wait $!
        """
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)
        return scriptURL
    }

    private func waitForFileContents(at url: URL) -> String? {
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            if let text = try? String(contentsOf: url, encoding: .utf8), !text.isEmpty {
                return text
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return nil
    }
}
