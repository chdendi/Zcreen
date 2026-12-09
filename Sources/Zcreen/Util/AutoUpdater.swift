import Cocoa

/// Checks GitHub Releases for new versions. Can download and install updates automatically.
final class AutoUpdater: ObservableObject {
    @Published private(set) var updateAvailable = false
    @Published private(set) var latestVersion = ""
    @Published private(set) var isChecking = false
    @Published private(set) var isDownloading = false
    @Published private(set) var errorMessage: String?

    private(set) var releaseURL: URL?
    private(set) var downloadURL: URL?

    private let currentVersion: String
    private let automaticChecksEnabled: Bool
    private let defaults: UserDefaults
    private let session: URLSession
    private let now: () -> Date
    private var lastAttemptAt: Date?
    private var checkTimer: Timer?
    private var wakeObserver: NSObjectProtocol?

    private static let repoAPI = URL(string: "https://api.github.com/repos/chdendi/Zcreen/releases/latest")!
    private static let lastCheckKey = "lastUpdateCheck"
    private static let checkInterval: TimeInterval = 24 * 3600
    private static let launchDelay: TimeInterval = 10

    init(autoCheckOnLaunch: Bool = true, defaults: UserDefaults = .standard,
         session: URLSession = .shared, now: @escaping () -> Date = Date.init) {
        currentVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"
        automaticChecksEnabled = autoCheckOnLaunch
        self.defaults = defaults
        self.session = session
        self.now = now
        if autoCheckOnLaunch {
            scheduleAutomaticCheck(after: Self.launchDelay)
            wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
            ) { [weak self] _ in self?.checkIfNeeded() }
        }
    }

    deinit {
        checkTimer?.invalidate()
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
    }

    // MARK: - Public

    func checkForUpdates() {
        performCheck()
    }

    func openReleasePage() {
        guard let url = releaseURL else { return }
        NSWorkspace.shared.open(url)
    }

    func downloadAndInstall() {
        // Only works when running from a .app bundle
        guard Bundle.main.bundleURL.pathExtension == "app" else {
            Log.general.warning("Auto-update: not running from .app bundle, opening release page instead")
            openReleasePage()
            return
        }
        guard let downloadURL, !isDownloading, !isChecking else { return }
        isDownloading = true
        errorMessage = nil

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ZcreenUpdate-\(UUID().uuidString)")
        do {
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        } catch {
            failUpdate(error.localizedDescription)
            return
        }

        session.downloadTask(with: downloadURL) { [weak self] fileURL, response, error in
            guard let self else { try? FileManager.default.removeItem(at: tempDir); return }
            guard let fileURL, error == nil, let response = response as? HTTPURLResponse,
                  (200..<300).contains(response.statusCode) else {
                try? FileManager.default.removeItem(at: tempDir)
                self.failUpdate(error?.localizedDescription ?? "Download request failed. Please retry.")
                return
            }
            self.installFromZip(fileURL, tempDir: tempDir)
        }.resume()
    }

    // MARK: - Private: check

    private var nextCheckDate: Date {
        let lastSuccess = Date(timeIntervalSince1970: defaults.double(forKey: Self.lastCheckKey))
        let lastCheck = max(lastSuccess, lastAttemptAt ?? .distantPast)
        let currentDate = now()
        // A clock adjustment should not postpone checks until a future saved timestamp.
        return lastCheck > currentDate ? currentDate : lastCheck.addingTimeInterval(Self.checkInterval)
    }

    private func scheduleAutomaticCheck(after minimumDelay: TimeInterval = 0) {
        guard automaticChecksEnabled else { return }
        checkTimer?.invalidate()
        let timer = Timer(fire: max(nextCheckDate, now().addingTimeInterval(minimumDelay)),
                          interval: 0, repeats: false) { [weak self] _ in
            self?.checkIfNeeded()
        }
        RunLoop.main.add(timer, forMode: .common)
        checkTimer = timer
    }

    private func checkIfNeeded() {
        // Completion of an in-flight check or failed installation schedules the next check.
        guard !isChecking, !isDownloading else { return }
        let due = nextCheckDate
        if now() >= due {
            performCheck()
        } else {
            scheduleAutomaticCheck()
        }
    }

    private func performCheck() {
        guard !isChecking, !isDownloading else { return }
        checkTimer?.invalidate()
        checkTimer = nil
        lastAttemptAt = now()
        isChecking = true
        errorMessage = nil

        var request = URLRequest(url: Self.repoAPI)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.cachePolicy = .reloadIgnoringLocalCacheData

        session.dataTask(with: request) { [weak self] data, response, error in
            DispatchQueue.main.async {
                guard let self else { return }
                defer { self.scheduleAutomaticCheck() }
                self.isChecking = false
                guard let data, error == nil, let response = response as? HTTPURLResponse,
                      response.statusCode == 200,
                      let release = try? JSONDecoder().decode(GitHubRelease.self, from: data) else {
                    self.errorMessage = "Could not check for updates. Please retry."
                    return
                }
                self.defaults.set(self.now().timeIntervalSince1970, forKey: Self.lastCheckKey)

                let remote = release.tagName.hasPrefix("v")
                    ? String(release.tagName.dropFirst())
                    : release.tagName

                if self.isNewer(remote, than: self.currentVersion) {
                    self.updateAvailable = true
                    self.latestVersion = remote
                    self.releaseURL = URL(string: release.htmlURL)
                    self.downloadURL = release.assets
                        .first { $0.name == "Zcreen-v\(remote).zip" }
                        .flatMap { URL(string: $0.browserDownloadURL) }
                    Log.general.info("Update available: \(self.currentVersion) → \(remote)")
                } else {
                    self.updateAvailable = false
                    self.latestVersion = ""
                    self.downloadURL = nil
                    self.releaseURL = nil
                    Log.general.info("Up to date: \(self.currentVersion)")
                }
            }
        }.resume()
    }

    // MARK: - Private: install

    private func installFromZip(_ zipFileURL: URL, tempDir: URL) {
        do {
            let extractionDirectory = tempDir.appendingPathComponent("Extracted", isDirectory: true)
            let newApp = try UpdateInstaller.extractApp(from: zipFileURL, into: extractionDirectory)
            let currentApp = Bundle.main.bundleURL
            let pid = ProcessInfo.processInfo.processIdentifier

            let prepared = try UpdateInstaller().prepare(newApp: newApp, currentApp: currentApp)
            let scriptURL = tempDir.appendingPathComponent("zcreen_update.sh")
            let ready = tempDir.appendingPathComponent("ready")
            let launcher = Process()
            do {
                try UpdateInstaller.replacementScript.write(to: scriptURL, atomically: true, encoding: .utf8)
                launcher.executableURL = URL(fileURLWithPath: "/bin/bash")
                launcher.arguments = [scriptURL.path, String(pid), currentApp.path,
                    prepared.replacement.path, prepared.backup.path, tempDir.path, ready.path, "/usr/bin/open"]
                launcher.standardOutput = FileHandle.nullDevice
                launcher.standardError = FileHandle.nullDevice
                try launcher.run()
                for _ in 0..<50 {
                    if FileManager.default.fileExists(atPath: ready.path) || !launcher.isRunning { break }
                    Thread.sleep(forTimeInterval: 0.02)
                }
                guard launcher.isRunning, FileManager.default.fileExists(atPath: ready.path) else {
                    throw UpdateInstaller.InstallerError.helperFailed
                }
            } catch {
                if launcher.isRunning { launcher.terminate(); launcher.waitUntilExit() }
                try? FileManager.default.removeItem(at: prepared.stagingDirectory)
                throw error
            }

            Log.general.info("Auto-update: replacement script launched, terminating app")
            DispatchQueue.main.async {
                NSApplication.shared.terminate(nil)
            }
        } catch {
            try? FileManager.default.removeItem(at: tempDir)
            failUpdate(error.localizedDescription)
        }
    }

    private func failUpdate(_ message: String) {
        Log.general.error("Auto-update failed: \(message)")
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.isDownloading = false
            self.errorMessage = message
            self.scheduleAutomaticCheck(after: Self.launchDelay)
        }
    }

    // MARK: - Helpers

    private func isNewer(_ remote: String, than local: String) -> Bool {
        let r = remote.split(separator: ".").compactMap { Int($0) }
        let l = local.split(separator: ".").compactMap { Int($0) }
        for i in 0..<max(r.count, l.count) {
            let rv = i < r.count ? r[i] : 0
            let lv = i < l.count ? l[i] : 0
            if rv > lv { return true }
            if rv < lv { return false }
        }
        return false
    }
}

// MARK: - GitHub API Model

private struct GitHubRelease: Codable {
    let tagName: String
    let htmlURL: String
    let assets: [Asset]

    struct Asset: Codable {
        let name: String
        let browserDownloadURL: String

        enum CodingKeys: String, CodingKey {
            case name
            case browserDownloadURL = "browser_download_url"
        }
    }

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case htmlURL = "html_url"
        case assets
    }
}
