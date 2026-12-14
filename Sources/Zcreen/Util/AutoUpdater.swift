import Cocoa

/// Checks the stable release channel. Cached metadata is for display only.
final class AutoUpdater: ObservableObject {
    @Published private(set) var updateAvailable = false
    @Published private(set) var latestVersion = ""
    @Published private(set) var isChecking = false
    @Published private(set) var installStatus: String?
    @Published private(set) var errorMessage: String?
    @Published private(set) var upToDate = false

    var isDownloading: Bool { installStatus != nil }
    private(set) var releaseURL: URL?
    private(set) var downloadURL: URL?
    private(set) lazy var supportsInstallation = UpdateInstaller.hasSigningTeam(Bundle.main.bundleURL)

    private let currentVersion: String
    private let automaticChecksEnabled: Bool
    private let defaults: UserDefaults
    private let session: URLSession
    private let now: () -> Date
    private let elapsed: () -> TimeInterval
    private var retryAt: TimeInterval?
    private var retryDelay: TimeInterval = 60
    private var checkTimer: Timer?
    private var wakeObserver: NSObjectProtocol?

    private static let repoAPI = URL(string: "https://api.github.com/repos/chdendi/Zcreen/releases/latest")!
    private static let lastCheckKey = "lastUpdateCheck"
    private static let cachedReleaseKey = "pendingStableUpdate"
    private static let checkInterval: TimeInterval = 24 * 3600
    private static let launchDelay: TimeInterval = 10

    init(autoCheckOnLaunch: Bool = true, defaults: UserDefaults = .standard,
         session: URLSession = .shared, now: (() -> Date)? = nil,
         elapsed: (() -> TimeInterval)? = nil,
         currentVersion: String = Bundle.main.bundleURL.pathExtension == "app"
            ? (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "") : "0.0.0") {
        self.currentVersion = currentVersion
        automaticChecksEnabled = autoCheckOnLaunch
        self.defaults = defaults
        self.session = session
        self.now = now ?? Date.init
        // ContinuousClock includes sleep and is independent of wall-clock adjustments.
        // Tests may drive both clocks with one injected date or advance them separately.
        let origin = ContinuousClock.now
        self.elapsed = elapsed ?? {
            if let now { return now().timeIntervalSince1970 }
            let duration = origin.duration(to: .now).components
            return Double(duration.seconds) + Double(duration.attoseconds) / 1e18
        }

        if let data = defaults.data(forKey: Self.cachedReleaseKey),
           let cached = try? JSONDecoder().decode(GitHubRelease.self, from: data) {
            showRelease(cached)
        }

        if autoCheckOnLaunch {
            if CommandLine.arguments.contains("--zcreen-update-failed") {
                errorMessage = "Update failed. The previous version was restored."
            }
            UpdateInstaller.confirmLaunchIfRequested(version: currentVersion)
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

    func checkForUpdates() {
        performCheck(manual: true)
    }

    func openReleasePage() {
        guard let url = releaseURL else { return }
        NSWorkspace.shared.open(url)
    }

    func downloadAndInstall() {
        guard supportsInstallation else { openReleasePage(); return }
        guard updateAvailable, downloadURL != nil else { return }
        // Never use persisted download URLs. Reconfirm availability and the user's chosen version.
        performCheck(manual: true, installing: latestVersion)
    }

    private var secondsUntilCheck: TimeInterval {
        let saved = defaults.double(forKey: Self.lastCheckKey)
        let age = now().timeIntervalSince1970 - saved
        if age < 0 { defaults.removeObject(forKey: Self.lastCheckKey) }
        if let retryAt { return max(0, retryAt - elapsed()) }
        guard saved > 0, age >= 0 else { return 0 }
        return max(0, Self.checkInterval - age)
    }

    private func scheduleAutomaticCheck(after minimumDelay: TimeInterval = 0) {
        guard automaticChecksEnabled, !isDownloading else { return }
        checkTimer?.invalidate()
        let timer = Timer(timeInterval: max(secondsUntilCheck, minimumDelay), repeats: false) { [weak self] _ in
            self?.checkIfNeeded()
        }
        RunLoop.main.add(timer, forMode: .common)
        checkTimer = timer
    }

    private func checkIfNeeded() {
        guard !isChecking, !isDownloading else { return }
        if secondsUntilCheck == 0 { performCheck() } else { scheduleAutomaticCheck() }
    }

    private func performCheck(manual: Bool = false, installing version: String? = nil) {
        guard !isChecking, !isDownloading else { return }
        checkTimer?.invalidate()
        checkTimer = nil
        isChecking = true
        upToDate = false
        errorMessage = nil

        var request = URLRequest(url: Self.repoAPI)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.cachePolicy = .reloadIgnoringLocalCacheData

        session.dataTask(with: request) { [weak self] data, response, error in
            DispatchQueue.main.async {
                guard let self else { return }
                defer {
                    self.isChecking = false
                    self.scheduleAutomaticCheck()
                }
                guard let data, error == nil, let response = response as? HTTPURLResponse,
                      response.statusCode == 200,
                      let release = try? JSONDecoder().decode(GitHubRelease.self, from: data),
                      release.stableVersion != nil, ReleaseVersion(self.currentVersion) != nil else {
                    self.retryAt = self.elapsed() + self.retryDelay
                    self.retryDelay = min(3600, self.retryDelay * 2)
                    self.errorMessage = "Could not check for updates. Please retry."
                    return
                }
                self.retryAt = nil
                self.retryDelay = 60
                self.defaults.set(self.now().timeIntervalSince1970, forKey: Self.lastCheckKey)
                self.showRelease(release)
                if !self.updateAvailable {
                    self.upToDate = manual
                } else if let version {
                    guard version == self.latestVersion, let url = self.downloadURL else {
                        self.errorMessage = "The release changed. Review the latest version before updating."
                        return
                    }
                    self.download(url, version: version)
                }
            }
        }.resume()
    }

    private func showRelease(_ release: GitHubRelease) {
        guard let remote = release.stableVersion, let current = ReleaseVersion(currentVersion),
              remote > current else {
            updateAvailable = false
            latestVersion = ""
            downloadURL = nil
            releaseURL = nil
            defaults.removeObject(forKey: Self.cachedReleaseKey)
            return
        }
        latestVersion = remote.string
        releaseURL = release.page
        downloadURL = release.assets.first { $0.name == "Zcreen-v\(remote.string).zip" }
            .flatMap { URL(string: $0.browserDownloadURL) }
            .flatMap { $0.scheme == "https" ? $0 : nil }
        updateAvailable = true
        defaults.set(try? JSONEncoder().encode(release), forKey: Self.cachedReleaseKey)
    }

    private func download(_ url: URL, version: String) {
        installStatus = "Downloading update…"
        session.downloadTask(with: url) { [weak self] fileURL, response, error in
            guard let self else { return }
            guard let fileURL, error == nil, let response = response as? HTTPURLResponse,
                  (200..<300).contains(response.statusCode) else {
                self.failUpdate(error?.localizedDescription ?? "Download request failed. Please retry.")
                return
            }
            DispatchQueue.main.async { self.installStatus = "Verifying update…" }
            do {
                let temp = FileManager.default.temporaryDirectory.appendingPathComponent("ZcreenUpdate-\(UUID())")
                try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: false)
                defer { try? FileManager.default.removeItem(at: temp) }
                let app = try UpdateInstaller.extractApp(from: fileURL, into: temp)
                let prepared = try UpdateInstaller().prepare(newApp: app, currentApp: Bundle.main.bundleURL,
                                                             expectedVersion: version)
                try UpdateInstaller.launchHelper(prepared)
                DispatchQueue.main.async {
                    self.installStatus = "Restarting Zcreen…"
                    NSApplication.shared.terminate(nil)
                }
            } catch {
                self.failUpdate(error.localizedDescription)
            }
        }.resume()
    }

    private func failUpdate(_ message: String) {
        Log.general.error("Auto-update failed: \(message)")
        DispatchQueue.main.async { [weak self] in
            self?.installStatus = nil
            self?.errorMessage = message
            self?.scheduleAutomaticCheck(after: Self.launchDelay)
        }
    }
}

private struct GitHubRelease: Codable {
    let tagName: String
    let htmlURL: String
    let assets: [Asset]
    let prerelease: Bool?
    let draft: Bool?

    var page: URL? {
        guard let url = URL(string: htmlURL), url.scheme == "https" else { return nil }
        return url
    }

    var stableVersion: ReleaseVersion? {
        guard prerelease != true, draft != true, page != nil else { return nil }
        return ReleaseVersion(tagName.hasPrefix("v") ? String(tagName.dropFirst()) : tagName)
    }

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
        case assets, prerelease, draft
    }
}
