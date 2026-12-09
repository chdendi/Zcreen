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
        XCTAssertEqual(try run("/usr/bin/ditto", arguments: ["-c", "-k", "--keepParent", app.path, archive.path]), 0)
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
        let prepared = try installer.prepare(newApp: new, currentApp: current)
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
        XCTAssertThrowsError(try installer.prepare(newApp: new, currentApp: current))
        XCTAssertEqual(try readApp(current), "old")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted(), ["Current.app", "New.app"])
    }

    func testUnsignedOrInvalidBundlesAreRejected() throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let current = try makeApp(root, "Current.app", contents: "old")
        let new = try makeApp(root, "New.app", contents: "new")
        XCTAssertThrowsError(try UpdateInstaller().prepare(newApp: new, currentApp: current))
        XCTAssertEqual(try readApp(current), "old")
    }

    func testHelperRollsBackWhenOpeningReplacementFails() throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let current = try makeApp(root, "Current.app", contents: "old")
        let new = try makeApp(root, "New.app", contents: "new")
        let oldBackup = try makeBackup(in: root)
        let prepared = try UpdateInstaller(validate: { _, _ in }).prepare(newApp: new, currentApp: current)
        XCTAssertNotEqual(try runHelper(root: root, current: current, prepared: prepared, opener: "/usr/bin/false"), 0)
        XCTAssertEqual(try readApp(current), "old")
        XCTAssertFalse(FileManager.default.fileExists(atPath: prepared.backup.path))
        XCTAssertEqual(try readApp(oldBackup.appendingPathComponent("Previous.app")), "older")
    }

    func testHelperKeepsBackupAndTreatsSpecialPathCharactersLiterally() throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let current = try makeApp(root, "Current ' $() app.app", contents: "old")
        let new = try makeApp(root, "New.app", contents: "new")
        let prepared = try UpdateInstaller(validate: { _, _ in }).prepare(newApp: new, currentApp: current)
        XCTAssertEqual(try runHelper(root: root, current: current, prepared: prepared, opener: "/usr/bin/true"), 0)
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

        let prepared = try UpdateInstaller(validate: { _, _ in }).prepare(newApp: new, currentApp: current)
        XCTAssertEqual(try runHelper(root: root, current: current, prepared: prepared, opener: "/usr/bin/true"), 0)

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
        let plist = try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": bundleID],
                                                      format: .xml, options: 0)
        try plist.write(to: bundleContents.appendingPathComponent("Info.plist"))
        try Data(contents.utf8).write(to: url.appendingPathComponent("payload"))
        return url
    }

    private func readApp(_ url: URL) throws -> String {
        try String(contentsOf: url.appendingPathComponent("payload"), encoding: .utf8)
    }

    private func runHelper(root: URL, current: URL, prepared: UpdateInstaller.PreparedUpdate, opener: String) throws -> Int32 {
        let downloads = root.appendingPathComponent("Downloads")
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        let script = downloads.appendingPathComponent("update.sh")
        try UpdateInstaller.replacementScript.write(to: script, atomically: true, encoding: .utf8)
        // An impossible macOS PID prevents the helper from waiting on any real process.
        return try run("/bin/bash", arguments: [script.path, "2147483647", current.path, prepared.replacement.path,
                       prepared.backup.path, downloads.path, downloads.appendingPathComponent("ready").path, opener])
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
