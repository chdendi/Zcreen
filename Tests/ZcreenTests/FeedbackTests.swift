import XCTest
@testable import Zcreen

final class FeedbackTests: XCTestCase {
    func testFiveTapsOpenFeedbackOnceAndPauseResetsCount() {
        var gesture = FeedbackGesture()
        let start = Date(timeIntervalSince1970: 100)
        for index in 0..<4 { XCTAssertFalse(gesture.tap(at: start.addingTimeInterval(Double(index) * 0.2))) }
        XCTAssertTrue(gesture.tap(at: start.addingTimeInterval(0.8)))
        XCTAssertFalse(gesture.tap(at: start.addingTimeInterval(1)))
        XCTAssertFalse(gesture.tap(at: start.addingTimeInterval(5)))
        for index in 1..<4 { XCTAssertFalse(gesture.tap(at: start.addingTimeInterval(5 + Double(index) * 0.2))) }
        XCTAssertTrue(gesture.tap(at: start.addingTimeInterval(5.8)))
    }

    func testReportContainsDescriptionAndOnlyRecentBoundedLogs() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let logs = root.appendingPathComponent("logs")
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        let recent = logs.appendingPathComponent("zcreen-20261011.log")
        try Data("abcdefghij".utf8).write(to: recent)
        let old = logs.appendingPathComponent("zcreen-20261001.log")
        try Data("old".utf8).write(to: old)
        let now = Date()
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-3 * 86_400)], ofItemAtPath: old.path)
        try Data("secret".utf8).write(to: logs.appendingPathComponent("other.txt"))
        try FileManager.default.createSymbolicLink(at: logs.appendingPathComponent("zcreen-20261010.log"), withDestinationURL: recent)
        let builder = FeedbackReportBuilder(logsDirectory: logs, outputDirectory: root.appendingPathComponent("output"),
            version: "1.2.4", systemVersion: "macOS test", maximumLogBytes: 5)
        let report = try builder.build(description: "  Windows moved unexpectedly  ", includeLogs: true, now: now)
        XCTAssertEqual(report.attachedLogCount, 1)
        let content = report.directory.appendingPathComponent("Feedback")
        XCTAssertEqual(try Data(contentsOf: content.appendingPathComponent(recent.lastPathComponent)), Data("fghij".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: content.appendingPathComponent(old.lastPathComponent).path))
        XCTAssertTrue(report.body.contains("Windows moved unexpectedly"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: report.archive.path))
    }

    func testOptingOutOfLogsCreatesDescriptionOnlyPackage() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let builder = FeedbackReportBuilder(logsDirectory: root.appendingPathComponent("missing"), outputDirectory: root,
                                           version: "test", systemVersion: "test")
        let report = try builder.build(description: "A problem", includeLogs: false)
        XCTAssertEqual(report.attachedLogCount, 0)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: report.directory.appendingPathComponent("Feedback").path), ["feedback.txt"])
    }

    func testEmptyDescriptionDoesNotCreatePackage() {
        let builder = FeedbackReportBuilder(logsDirectory: URL(fileURLWithPath: "/unused"),
            outputDirectory: URL(fileURLWithPath: "/unused"), version: "test", systemVersion: "test")
        XCTAssertThrowsError(try builder.build(description: "  \n", includeLogs: true))
    }

    func testNewReportPrunesOnlyExpiredPackageDirectories() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let output = root.appendingPathComponent("output")
        let builder = FeedbackReportBuilder(logsDirectory: root.appendingPathComponent("logs"),
                                           outputDirectory: output, version: "test", systemVersion: "test")
        let now = Date()
        let old = try builder.build(description: "Old", includeLogs: false, now: now)
        let recent = try builder.build(description: "Recent", includeLogs: false, now: now)
        let oldDate = now.addingTimeInterval(-8 * 86_400)
        try files.setAttributes([.modificationDate: oldDate], ofItemAtPath: old.directory.path)
        let unrelated = output.appendingPathComponent("Zcreen-feedback-not-a-package")
        try files.createDirectory(at: unrelated, withIntermediateDirectories: true)
        try files.setAttributes([.modificationDate: oldDate], ofItemAtPath: unrelated.path)
        let link = output.appendingPathComponent("Zcreen-feedback-\(UUID().uuidString)")
        try files.createSymbolicLink(at: link, withDestinationURL: unrelated)

        let current = try builder.build(description: "Current", includeLogs: false, now: now)

        XCTAssertFalse(files.fileExists(atPath: old.directory.path))
        XCTAssertTrue(files.fileExists(atPath: recent.archive.path))
        XCTAssertTrue(files.fileExists(atPath: current.archive.path))
        XCTAssertTrue(files.fileExists(atPath: unrelated.path))
        XCTAssertTrue(files.fileExists(atPath: link.path))
    }
}

extension FeedbackTests {
    func testUTF8FeedbackCutoff() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let filename = "zcreen-20261214.log"
        try Data("标题\nnext\n".utf8).write(to: dir.appendingPathComponent(filename))
        let b = FeedbackReportBuilder(
            logsDirectory: dir, outputDirectory: dir, version: "test", systemVersion: "test",
            maximumLogBytes: 7)
        let report = try b.build(description: "test", includeLogs: true)
        let content = try Data(
            contentsOf: report.directory.appendingPathComponent("Feedback/" + filename))
        XCTAssertNotNil(String(data: content, encoding: .utf8))
    }
}

extension FeedbackTests {
    func testCancelOrCloseDiscardsLateReportWithoutOpeningMail() throws {
        var deliver: ((Result<FeedbackReport, Error>) -> Void)?
        let controller = FeedbackController(prepare: { _, logs, completion in
            XCTAssertFalse(logs)
            deliver = completion
        }, composeEmail: { XCTFail("A cancelled report must never open Mail"); return nil })
        controller.descriptionText = "Test"
        for cancel in [true, false] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            controller.createDraft()
            XCTAssertTrue(controller.isPreparing)
            if cancel { controller.dismiss() }
            else { controller.windowWillClose(Notification(name: .init("Closed"))) }
            let report = FeedbackReport(directory: root, archive: root.appendingPathComponent("report.zip"),
                                        subject: "Test", body: "Test", attachedLogCount: 0)
            try XCTUnwrap(deliver)(.success(report))
            XCTAssertFalse(controller.isPreparing)
            XCTAssertNil(controller.report)
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        }
    }

    func testChangingInputsInvalidatesTheOldAttachment() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let controller = FeedbackController(prepare: { text, _, completion in
            completion(.success(FeedbackReport(directory: root, archive: root.appendingPathComponent("report.zip"),
                                               subject: "Test", body: text, attachedLogCount: 0)))
        }, composeEmail: { nil })
        controller.descriptionText = "A"
        controller.includeLogs = true
        controller.createDraft()
        XCTAssertNotNil(controller.report)
        controller.includeLogs = false
        XCTAssertNil(controller.report)
        controller.createDraft()
        XCTAssertNotNil(controller.report)
        controller.descriptionText = "B"
        XCTAssertNil(controller.report)
    }
}
