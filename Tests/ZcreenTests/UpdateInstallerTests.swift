import XCTest
import Darwin
@testable import Zcreen

final class UpdateInstallerTests: XCTestCase {
    func testExtractionPreservesSymlinksAndExtendedAttributesInReleaseZip() throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = try makeApp(root, "Zcreen.app", contents: "payload")
        let payload = app.appendingPathComponent("payload")
        let linkName = "payload-link"
        try FileManager.default.createSymbolicLink(atPath: app.appendingPathComponent(linkName).path,
                                                   withDestinationPath: payload.lastPathComponent)
        let attribute = "com.zcreen.test-metadata"
        let metadata = Array("test metadata".utf8)
        XCTAssertEqual(setxattr(payload.path, attribute, metadata, metadata.count, 0, 0), 0)

        // Use the release command and an extensionless archive like the URLSession download.
        let archive = root.appendingPathComponent("download")
        XCTAssertEqual(try run("/usr/bin/ditto", arguments: [
            "-c", "-k", "--sequesterRsrc", "--keepParent", app.path, archive.path
        ]), 0)
        // v1.2.6 extracts via unzip. Sidecar files inside Zcreen.app invalidate its signature.
        let legacy = root.appendingPathComponent("Legacy")
        XCTAssertEqual(try run("/usr/bin/unzip", arguments: ["-oq", archive.path, "-d", legacy.path]), 0)
        let legacyApp = legacy.appendingPathComponent("Zcreen.app")
        XCTAssertEqual(try readApp(legacyApp), "payload")
        let contents = try FileManager.default.subpathsOfDirectory(atPath: legacyApp.path)
        XCTAssertFalse(contents.contains { ($0 as NSString).lastPathComponent.hasPrefix("._") })

        let extracted = try UpdateInstaller.extractApp(from: archive, into: root.appendingPathComponent("Extracted"))
        XCTAssertEqual(try readApp(extracted), "payload")
        let link = extracted.appendingPathComponent(linkName)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), "payload")
        var extractedMetadata = [UInt8](repeating: 0, count: metadata.count)
        let extractedPayload = extracted.appendingPathComponent("payload")
        XCTAssertEqual(getxattr(extractedPayload.path, attribute, &extractedMetadata, metadata.count, 0, 0), metadata.count)
        XCTAssertEqual(extractedMetadata, metadata)
    }

    func testPreparationCopiesAndRevalidatesBeforeTouchingCurrentApp() throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let current = try makeApp(root, "Current.app", contents: "old")
        let new = try makeApp(root, "New.app", contents: "new")
        var validated: [URL] = []
        let installer = UpdateInstaller { candidate, original in
            XCTAssertEqual(original, current)
            validated.append(candidate)
        }
        let prepared = try installer.prepare(newApp: new, currentApp: current, expectedVersion: "1.1.0")
        XCTAssertEqual(validated, [new, prepared.replacement])
        XCTAssertEqual(try readApp(current), "old")
        XCTAssertEqual(try readApp(prepared.replacement), "new")
        XCTAssertFalse(FileManager.default.fileExists(atPath: prepared.backup.path))
    }

    func testFailedStagedValidationPreservesCurrentAppAndCleansStaging() throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let current = try makeApp(root, "Current.app", contents: "old")
        let new = try makeApp(root, "New.app", contents: "new")
        var calls = 0
        let installer = UpdateInstaller { _, _ in
            calls += 1
            if calls == 2 { throw UpdateInstaller.InstallerError.invalidSignature }
        }
        XCTAssertThrowsError(try installer.prepare(newApp: new, currentApp: current, expectedVersion: "1.1.0"))
        XCTAssertEqual(try readApp(current), "old")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted(), ["Current.app", "New.app"])
    }

    func testUnsignedOrInvalidBundlesAreRejected() throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let current = try makeApp(root, "Current.app", contents: "old")
        let new = try makeApp(root, "New.app", contents: "new")
        XCTAssertThrowsError(try UpdateInstaller().prepare(newApp: new, currentApp: current, expectedVersion: "1.1.0"))
        XCTAssertEqual(try readApp(current), "old")
    }

    func testHelperRollsBackWhenOpeningReplacementFails() throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let current = try makeApp(root, "Current.app", contents: "old")
        let new = try makeApp(root, "New.app", contents: "new")
        let oldBackup = try makeBackup(in: root)
        let prepared = try UpdateInstaller(validate: { _, _ in }).prepare(newApp: new, currentApp: current, expectedVersion: "1.1.0")
        XCTAssertEqual(install(prepared, launch: .failed), .restored)
        XCTAssertEqual(try readApp(current), "old")
        XCTAssertFalse(FileManager.default.fileExists(atPath: prepared.backup.path))
        XCTAssertEqual(try readApp(oldBackup.appendingPathComponent("Previous.app")), "older")
    }

    func testHelperKeepsBackupAndTreatsSpecialPathCharactersLiterally() throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let current = try makeApp(root, "Current ' $() app.app", contents: "old")
        let new = try makeApp(root, "New.app", contents: "new")
        let prepared = try UpdateInstaller(validate: { _, _ in }).prepare(newApp: new, currentApp: current, expectedVersion: "1.1.0")
        XCTAssertEqual(install(prepared, launch: .confirmed), .completed)
        XCTAssertEqual(try readApp(current), "new")
        XCTAssertEqual(try readApp(prepared.backup), "old")
    }

    func testHelperPrunesOnlyCompletedBackupsMatchingTheInstalledApp() throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let current = try makeApp(root, "Current.app", contents: "old")
        let new = try makeApp(root, "New.app", contents: "new")
        let older = try makeBackup(in: root)
        let oldest = try makeBackup(in: root)
        let inFlight = try makeBackup(in: root)
        try Data().write(to: inFlight.appendingPathComponent("Installing"))
        let otherApp = try makeBackup(in: root, bundleID: "com.example.other")
        let symlink = root.appendingPathComponent(".ZcreenUpdate-\(UUID().uuidString)")
        let unrelated = try makeBackup(in: root, name: ".ZcreenUpdate-not-managed")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: unrelated)

        let prepared = try UpdateInstaller(validate: { _, _ in }).prepare(newApp: new, currentApp: current, expectedVersion: "1.1.0")
        XCTAssertEqual(install(prepared, launch: .confirmed), .completed)

        XCTAssertEqual(try readApp(current), "new")
        XCTAssertEqual(try readApp(prepared.backup), "old")
        for directory in [older, oldest] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        }
        for directory in [inFlight, otherApp, symlink, unrelated] {
            XCTAssertEqual(try readApp(directory.appendingPathComponent("Previous.app")), "older")
        }
    }

    private func makeDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeBackup(in root: URL, name: String = ".ZcreenUpdate-\(UUID().uuidString)",
                            bundleID: String = "com.zcreen.app") throws -> URL {
        let directory = root.appendingPathComponent(name)
        _ = try makeApp(directory, "Previous.app", contents: "older", bundleID: bundleID)
        return directory
    }

    private func makeApp(_ root: URL, _ name: String, contents: String,
                         bundleID: String = "com.zcreen.app") throws -> URL {
        let url = root.appendingPathComponent(name)
        let bundleContents = url.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: bundleContents, withIntermediateDirectories: true)
        let plist = try PropertyListSerialization.data(fromPropertyList: [
            "CFBundleIdentifier": bundleID,
            "CFBundleShortVersionString": contents == "new" ? "1.1.0" : "1.0.0"
        ],
                                                      format: .xml, options: 0)
        try plist.write(to: bundleContents.appendingPathComponent("Info.plist"))
        try Data(contents.utf8).write(to: url.appendingPathComponent("payload"))
        return url
    }

    private func readApp(_ url: URL) throws -> String {
        try String(contentsOf: url.appendingPathComponent("payload"), encoding: .utf8)
    }

    private func install(_ update: UpdateInstaller.PreparedUpdate,
                         launch: UpdateInstaller.LaunchResult) -> UpdateInstaller.InstallResult {
        var reopened = 0
        let result = UpdateInstaller(validate: { _, _ in }).install(update, waitForExit: { true }, reopenOriginal: {
            XCTAssertEqual(try? self.readApp(update.current), "old")
            reopened += 1
        }) { staged in
            XCTAssertEqual(try? self.readApp(staged.current), "new")
            XCTAssertEqual(try? self.readApp(staged.replacement), "old")
            return launch
        }
        XCTAssertEqual(reopened, launch == .failed ? 1 : 0)
        return result
    }

    private func run(_ executable: String, arguments: [String]) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }
}

extension UpdateInstallerTests {
    func testPreparationRejectsWrongReleaseAndNonIncreasingVersions() throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let current = try makeApp(root, "Current.app", contents: "old")
        let new = try makeApp(root, "New.app", contents: "new")
        let installer = UpdateInstaller(validate: { _, _ in })
        for (original, candidate, version) in [(current, new, "1.2.0"), (current, current, "1.0.0"),
                                                (new, current, "1.0.0"), (current, new, "1.1.0-beta")] {
            XCTAssertThrowsError(try installer.prepare(newApp: candidate, currentApp: original, expectedVersion: version)) {
                XCTAssertEqual($0 as? UpdateInstaller.InstallerError, .invalidVersion)
            }
        }
        XCTAssertEqual(try readApp(current), "old")
    }

    func testExitTimeoutCleansOnlyThisTransaction() throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let current = try makeApp(root, "Current.app", contents: "old")
        let new = try makeApp(root, "New.app", contents: "new")
        let existing = try makeBackup(in: root)
        let installer = UpdateInstaller(validate: { _, _ in })
        let update = try installer.prepare(newApp: new, currentApp: current, expectedVersion: "1.1.0")
        let result = installer.install(update, waitForExit: { false }, reopenOriginal: {
            XCTFail("The old process is still running")
        }) { _ in
            XCTFail("Should not launch while the old process is running")
            return .failed
        }
        XCTAssertEqual(result, .cancelled)
        XCTAssertEqual(try readApp(current), "old")
        XCTAssertFalse(FileManager.default.fileExists(atPath: update.stagingDirectory.path))
        XCTAssertEqual(try readApp(existing.appendingPathComponent("Previous.app")), "older")
    }

    func testUnconfirmedLiveChildKeepsBothAppsAndRecoveryMarker() throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let current = try makeApp(root, "Current.app", contents: "old")
        let new = try makeApp(root, "New.app", contents: "new")
        let installer = UpdateInstaller(validate: { _, _ in })
        let update = try installer.prepare(newApp: new, currentApp: current, expectedVersion: "1.1.0")
        XCTAssertEqual(install(update, launch: .stillRunning), .needsRecovery)
        XCTAssertEqual(try readApp(current), "new")
        XCTAssertEqual(try readApp(update.replacement), "old")
        XCTAssertEqual(try String(contentsOf: update.phase, encoding: .utf8), "launching 1.1.0")
    }

    func testChangedCandidateAfterParentExitIsNeverInstalled() throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let current = try makeApp(root, "Current.app", contents: "old")
        let new = try makeApp(root, "New.app", contents: "new")
        let installer = UpdateInstaller(validate: { _, _ in })
        let update = try installer.prepare(newApp: new, currentApp: current, expectedVersion: "1.1.0")
        var reopened = 0
        let result = installer.install(update, waitForExit: {
            try? FileManager.default.removeItem(at: update.replacement)
            return true
        }, reopenOriginal: {
            reopened += 1
            XCTAssertEqual(try? self.readApp(current), "old")
        }) { _ in
            XCTFail("Should not launch a missing app")
            return .failed
        }
        XCTAssertEqual(result, .unchanged)
        XCTAssertEqual(reopened, 1)
        XCTAssertEqual(try readApp(current), "old")
    }
}

extension UpdateInstallerTests {
    func testReceiptMustMatchBothLiveChildAndVersion() throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let update = UpdateInstaller.PreparedUpdate(current: root.appendingPathComponent("Current.app"),
                                                    id: UUID(), version: "1.1.0")
        try FileManager.default.createDirectory(at: update.stagingDirectory, withIntermediateDirectories: false)
        var alive = true
        var stopped = 0
        func monitor() -> UpdateInstaller.LaunchResult {
            UpdateInstaller.monitorLaunch(update, pid: 42, running: { alive }, terminate: {
                stopped += 1
                alive = false
            }, timeout: 0, exitTimeout: 0)
        }
        XCTAssertEqual(monitor(), .failed)
        for badReceipt in ["42 1.0.0", "43 1.1.0"] {
            alive = true
            try badReceipt.write(to: update.receipt, atomically: true, encoding: .utf8)
            XCTAssertEqual(monitor(), .failed)
        }
        try "42 1.1.0".write(to: update.receipt, atomically: true, encoding: .utf8)
        XCTAssertEqual(monitor(), .failed)
        alive = true
        XCTAssertEqual(monitor(), .confirmed)
        XCTAssertEqual(stopped, 3)
    }
}

extension UpdateInstallerTests {
    func testFailureToWriteExchangeMarkerReopensVerifiedOriginal() throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let current = try makeApp(root, "Current.app", contents: "old")
        let new = try makeApp(root, "New.app", contents: "new")
        var verified = false
        let installer = UpdateInstaller(validate: { candidate, original in
            if candidate == current && original == current { verified = true }
        })
        let update = try installer.prepare(newApp: new, currentApp: current, expectedVersion: "1.1.0")
        var reopened = 0
        let result = installer.install(update, waitForExit: {
            try? FileManager.default.removeItem(at: update.phase)
            try? FileManager.default.createDirectory(at: update.phase, withIntermediateDirectories: false)
            return true
        }, reopenOriginal: {
            XCTAssertTrue(verified)
            reopened += 1
        }) { _ in
            XCTFail("Cannot swap without a valid marker")
            return .failed
        }
        XCTAssertEqual(result, .unchanged)
        XCTAssertEqual(reopened, 1)
        XCTAssertEqual(try readApp(current), "old")
    }

    func testParentExitWithChangedOriginalIdentityOrVersionPreservesBothApps() throws {
        for key in ["CFBundleIdentifier", "CFBundleShortVersionString"] {
            let root = try makeDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let current = try makeApp(root, "Current.app", contents: "old")
            let new = try makeApp(root, "New.app", contents: "new")
            let installer = UpdateInstaller(validate: { _, _ in })
            let update = try installer.prepare(newApp: new, currentApp: current, expectedVersion: "1.1.0")
            var plist = ["CFBundleIdentifier": "com.zcreen.app", "CFBundleShortVersionString": "1.0.0"]
            plist[key] = key == "CFBundleIdentifier" ? "com.example.different" : "1.0.1"
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            let result = installer.install(update, waitForExit: {
                try? data.write(to: current.appendingPathComponent("Contents/Info.plist"))
                return true
            }, reopenOriginal: {
                XCTFail("Do not launch a different app at the old path")
            }) { _ in
                XCTFail("Do not replace a changed app")
                return .failed
            }
            XCTAssertEqual(result, .needsRecovery)
            XCTAssertEqual(try readApp(current), "old")
            XCTAssertEqual(try readApp(update.replacement), "new")
        }
    }

    func testInvalidOriginalSignaturePreventsReopeningAndRetainsStaging() throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let current = try makeApp(root, "Current.app", contents: "old")
        let new = try makeApp(root, "New.app", contents: "new")
        var parentExited = false
        let installer = UpdateInstaller(validate: { _, _ in
            if parentExited { throw UpdateInstaller.InstallerError.invalidSignature }
        })
        let update = try installer.prepare(newApp: new, currentApp: current, expectedVersion: "1.1.0")
        let result = installer.install(update, waitForExit: {
            parentExited = true
            return true
        }, reopenOriginal: {
            XCTFail("Do not launch an unverified app")
        }) { _ in
            XCTFail("Do not install an unverified app")
            return .failed
        }
        XCTAssertEqual(result, .needsRecovery)
        XCTAssertEqual(try readApp(current), "old")
        XCTAssertEqual(try readApp(update.replacement), "new")
    }
}
