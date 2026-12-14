import Foundation

/// 本地滚动日志：写入 `~/Library/Logs/Zcreen/zcreen-YYYYMMDD.log`。
/// 启动时清理超过 retentionDays 的旧文件。线程安全（单 serial queue 串行追加）。
final class FileLogSink {
    static let shared = FileLogSink()

    /// 保留几天的日志（含今天）。1d 活跃 = 今天 + 昨天，便于跨日复盘。
    private let retentionDays: Int
    /// 单文件最大字节数，避免长时间运行单天日志撑爆。超过后追加内容轮转到 `.1` 后缀。
    private let maxFileBytes: Int

    private let queue = DispatchQueue(label: "com.zcreen.filelogsink", qos: .utility)
    private let dateFormatter: DateFormatter
    private let dayFormatter: DateFormatter
    private let logsDirectory: URL
    private let now: () -> Date

    private var currentDayKey: String = ""
    private var currentFileURL: URL?
    private var currentHandle: FileHandle?
    private var currentFileBytes: Int = 0

    init(
        logsDirectory: URL? = nil,
        retentionDays: Int = 2,
        maxFileBytes: Int = 10 * 1024 * 1024,
        now: @escaping () -> Date = Date.init
    ) {
        let fm = FileManager.default
        if let logsDirectory {
            self.logsDirectory = logsDirectory
        } else {
            self.logsDirectory = fm.urls(for: .libraryDirectory, in: .userDomainMask).first?
                .appendingPathComponent("Logs", isDirectory: true)
                .appendingPathComponent("Zcreen", isDirectory: true)
                ?? URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("Zcreen-Logs")
        }
        self.retentionDays = retentionDays
        self.maxFileBytes = maxFileBytes
        self.now = now
        try? fm.createDirectory(at: self.logsDirectory, withIntermediateDirectories: true)

        dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        dateFormatter.locale = Locale(identifier: "en_US_POSIX")
        dayFormatter = DateFormatter()
        dayFormatter.dateFormat = "yyyyMMdd"
        dayFormatter.locale = Locale(identifier: "en_US_POSIX")
    }

    deinit {
        currentHandle?.closeFile()
    }

    /// 必须在 app 启动尽早调用一次，做清理 + 写入启动分隔符。
    func bootstrap() {
        let launchedAt = now()
        queue.async { [weak self] in
            guard let self else { return }
            self.cleanupOldFiles(referenceDate: launchedAt)
            self.writeLine("---- Zcreen launched at \(launchedAt) ----", at: launchedAt)
        }
    }

    var directoryURL: URL { logsDirectory }

    /// Run an export after all previously queued log writes have completed.
    func flush(_ action: @escaping () -> Void) {
        queue.async { [weak self] in
            try? self?.currentHandle?.synchronize()
            action()
        }
    }

    func append(level: String, category: String, message: String) {
        let timestamp = now()
        queue.async { [weak self] in
            guard let self else { return }
            let formatted = self.dateFormatter.string(from: timestamp)
            let line = "\(formatted) [\(level)] [\(category)] \(message)\n"
            self.writeRaw(line, at: timestamp)
        }
    }

    private func writeLine(_ message: String, at date: Date) {
        let line = "\(dateFormatter.string(from: date)) \(message)\n"
        writeRaw(line, at: date)
    }

    private func writeRaw(_ line: String, at date: Date) {
        let dayKey = dayFormatter.string(from: date)
        if dayKey != currentDayKey || currentHandle == nil {
            rotateTo(dayKey: dayKey)
            cleanupOldFiles(referenceDate: date)
        }
        guard let handle = currentHandle, let data = line.data(using: .utf8) else { return }
        do {
            try handle.write(contentsOf: data)
            currentFileBytes += data.count
        } catch {
            // 写失败时一次性重开 handle 兜底
            currentHandle = nil
            currentFileBytes = 0
            return
        }
        if currentFileBytes > maxFileBytes {
            rolloverOversizedFile()
        }
    }

    private func rotateTo(dayKey: String) {
        currentHandle?.closeFile()
        currentHandle = nil
        currentFileBytes = 0
        let url = logsDirectory.appendingPathComponent("zcreen-\(dayKey).log")
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        if let handle = try? FileHandle(forWritingTo: url) {
            let endOffset = (try? handle.seekToEnd()) ?? 0
            currentHandle = handle
            currentFileURL = url
            currentDayKey = dayKey
            currentFileBytes = Int(endOffset)
        }
    }

    private func rolloverOversizedFile() {
        guard let url = currentFileURL else { return }
        currentHandle?.closeFile()
        currentHandle = nil
        currentFileBytes = 0
        let archived = url.deletingPathExtension().appendingPathExtension("1.log")
        try? FileManager.default.removeItem(at: archived)
        try? FileManager.default.moveItem(at: url, to: archived)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        if let handle = try? FileHandle(forWritingTo: url) {
            currentHandle = handle
        }
    }

    static func isManagedLog(_ file: URL) -> Bool {
        guard file.lastPathComponent.range(of: #"^zcreen-[0-9]{8}(\.1)?\.log\z"#, options: .regularExpression) != nil,
              let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        else { return false }
        return values.isRegularFile == true && values.isSymbolicLink == false
    }

    private func cleanupOldFiles(referenceDate: Date) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: logsDirectory,
                                                       includingPropertiesForKeys: [.contentModificationDateKey],
                                                       options: [.skipsHiddenFiles])
        else { return }
        let cutoff = referenceDate.addingTimeInterval(-Double(retentionDays) * 86_400)
        for url in entries where Self.isManagedLog(url) {
            guard let mod = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                  mod < cutoff
            else { continue }
            try? fm.removeItem(at: url)
        }
    }
}
