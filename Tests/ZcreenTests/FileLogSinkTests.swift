import XCTest
@testable import Zcreen

final class FileLogSinkTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ZcreenFileLogSinkTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    func testConcurrentAppendIsThreadSafeAndWritesEveryLine() throws {
        let fixedDate = Date(timeIntervalSince1970: 1_760_000_000) // deterministic day
        let sink = FileLogSink(logsDirectory: tempDir, now: { fixedDate })
        sink.bootstrap()

        let totalWrites = 120
        DispatchQueue.concurrentPerform(iterations: totalWrites) { index in
            sink.append(level: "INFO", category: "test", message: "entry-\(index)")
        }

        let flushed = expectation(description: "flushed")
        sink.flush { flushed.fulfill() }
        wait(for: [flushed], timeout: 5)

        let logFiles = try FileManager.default.contentsOfDirectory(at: tempDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "log" }
        XCTAssertEqual(logFiles.count, 1)

        let contents = try String(contentsOf: logFiles[0], encoding: .utf8)
        let lines = contents.split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.count, totalWrites + 1) // 1 bootstrap line + 120 entries
        for index in 0..<totalWrites {
            XCTAssertTrue(lines.contains { $0.hasSuffix("[INFO] [test] entry-\(index)") })
        }
    }

    func testRolloverMovesOversizedFileToDotOneLog() throws {
        let fixedDate = Date(timeIntervalSince1970: 1_760_000_000)
        let sink = FileLogSink(logsDirectory: tempDir, maxFileBytes: 120, now: { fixedDate })

        for i in 0..<6 {
            sink.append(level: "INFO", category: "roll", message: "payload-\(i)-\(String(repeating: "x", count: 30))")
        }

        let flushed = expectation(description: "flushed")
        sink.flush { flushed.fulfill() }
        wait(for: [flushed], timeout: 5)

        let names = try FileManager.default.contentsOfDirectory(at: tempDir, includingPropertiesForKeys: nil)
            .map(\.lastPathComponent)
        XCTAssertTrue(names.contains { $0.hasSuffix(".1.log") }, "Expected rolled-over .1.log file, got: \(names)")
        XCTAssertTrue(names.contains { $0.hasSuffix(".log") && !$0.hasSuffix(".1.log") })
    }

    func testCleanupRemovesExpiredLogsAndKeepsRecentLogs() throws {
        let referenceDate = Date(timeIntervalSince1970: 1_760_000_000)
        let oldLog = tempDir.appendingPathComponent("zcreen-20200101.log")
        let recentLog = tempDir.appendingPathComponent("zcreen-recent.log")
        try Data("old".utf8).write(to: oldLog)
        try Data("recent".utf8).write(to: recentLog)

        try FileManager.default.setAttributes(
            [.modificationDate: referenceDate.addingTimeInterval(-3 * 86_400)],
            ofItemAtPath: oldLog.path
        )
        try FileManager.default.setAttributes(
            [.modificationDate: referenceDate.addingTimeInterval(-12 * 3600)],
            ofItemAtPath: recentLog.path
        )

        let sink = FileLogSink(logsDirectory: tempDir, retentionDays: 2, now: { referenceDate })
        sink.bootstrap()

        let flushed = expectation(description: "flushed")
        sink.flush { flushed.fulfill() }
        wait(for: [flushed], timeout: 5)

        XCTAssertFalse(FileManager.default.fileExists(atPath: oldLog.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: recentLog.path))
    }
}
