import AppKit
import Security

struct ReleaseVersion: Comparable {
    let string: String
    private let components: [Int]

    init?(_ string: String) {
        let fields = string.split(separator: ".", omittingEmptySubsequences: false)
        guard fields.count == 3, fields.allSatisfy({ part in
            (part == "0" || part.first != "0") && part.utf8.allSatisfy { (48...57).contains($0) }
        }) else { return nil }
        let values = fields.compactMap { Int($0) }
        guard values.count == 3 else { return nil }
        self.string = string
        self.components = values
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.components.lexicographicallyPrecedes(rhs.components)
    }
}

struct UpdateInstaller {
    struct PreparedUpdate {
        let current: URL
        let id: UUID
        let version: String

        var stagingDirectory: URL {
            current.deletingLastPathComponent().appendingPathComponent(".ZcreenUpdate-\(id.uuidString)")
        }
        var replacement: URL { stagingDirectory.appendingPathComponent("Replacement.app") }
        var backup: URL { stagingDirectory.appendingPathComponent("Previous.app") }
        var phase: URL { stagingDirectory.appendingPathComponent("Installing") }
        var receipt: URL { stagingDirectory.appendingPathComponent("Launched") }
    }

    private let validate: (URL, URL) throws -> Void

    init(validate: @escaping (URL, URL) throws -> Void = UpdateInstaller.validateSignature) {
        self.validate = validate
    }

    static func extractApp(from archive: URL, into directory: URL) throws -> URL {
        let ditto = Process()
        ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        ditto.arguments = ["-x", "-k", archive.path, directory.path]
        ditto.standardInput = FileHandle.nullDevice
        ditto.standardOutput = FileHandle.nullDevice
        ditto.standardError = FileHandle.nullDevice
        try ditto.run()
        ditto.waitUntilExit()
        guard ditto.terminationStatus == 0 else { throw InstallerError.extractionFailed }

        let app = directory.appendingPathComponent("Zcreen.app", isDirectory: true)
        guard Self.directory(app) else { throw InstallerError.noAppFound }
        return app
    }

    // Read from disk directly. Bundle caches metadata by URL across an atomic exchange.
    private static func info(_ app: URL, key: String) -> String? {
        guard let data = try? Data(contentsOf: app.appendingPathComponent("Contents/Info.plist")),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return nil }
        return plist[key] as? String
    }

    private static func directory(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return false }
        return values.isDirectory == true && values.isSymbolicLink == false
    }

    private func verify(_ candidate: URL, current: URL, target: String) throws {
        guard Self.directory(candidate), Self.directory(current),
              let version = ReleaseVersion(target),
              let installed = Self.info(current, key: "CFBundleShortVersionString").flatMap(ReleaseVersion.init),
              version > installed, Self.info(candidate, key: "CFBundleShortVersionString") == target else {
            throw InstallerError.invalidVersion
        }
        try validate(candidate, current)
    }

    func prepare(newApp: URL, currentApp: URL, expectedVersion: String) throws -> PreparedUpdate {
        try verify(newApp, current: currentApp, target: expectedVersion)
        let update = PreparedUpdate(current: currentApp, id: UUID(), version: expectedVersion)
        try FileManager.default.createDirectory(at: update.stagingDirectory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        do {
            try FileManager.default.copyItem(at: newApp, to: update.replacement)
            try verify(update.replacement, current: currentApp, target: expectedVersion)
            return update
        } catch {
            try? FileManager.default.removeItem(at: update.stagingDirectory)
            throw error
        }
    }

    static func hasSigningTeam(_ app: URL) -> Bool {
        app.pathExtension == "app" && signingTeam(app) != nil
    }

    private static func signingTeam(_ app: URL) -> String? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code else { return nil }
        return signingTeam(code)
    }

    private static func signingTeam(_ code: SecStaticCode) -> String? {
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
              let info = information as? [String: Any],
              let team = info[kSecCodeInfoTeamIdentifier as String] as? String,
              team.range(of: "^[A-Z0-9]+$", options: .regularExpression) != nil else { return nil }
        return team
    }

    static func validateSignature(_ newApp: URL, _ currentApp: URL) throws {
        guard let expectedID = info(currentApp, key: "CFBundleIdentifier"),
              info(newApp, key: "CFBundleIdentifier") == expectedID,
              expectedID.range(of: "^[A-Za-z0-9.-]+$", options: .regularExpression) != nil else {
            throw InstallerError.invalidIdentity
        }
        var currentCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(currentApp as CFURL, [], &currentCode) == errSecSuccess,
              let currentCode else { throw InstallerError.invalidSignature }
        guard let team = signingTeam(currentCode) else { throw InstallerError.unsignedCurrentApp }
        let rule = "anchor apple generic and identifier \"\(expectedID)\" and certificate leaf[subject.OU] = \"\(team)\""
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess,
              let requirement else { throw InstallerError.invalidSignature }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate)
        guard SecStaticCodeCheckValidity(currentCode, flags, requirement) == errSecSuccess else {
            throw InstallerError.invalidSignature
        }
        var newCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(newApp as CFURL, [], &newCode) == errSecSuccess,
              let newCode, SecStaticCodeCheckValidity(newCode, flags, requirement) == errSecSuccess else {
            throw InstallerError.invalidSignature
        }
    }

    enum InstallerError: LocalizedError {
        case invalidVersion, extractionFailed, noAppFound, invalidIdentity, invalidSignature, unsignedCurrentApp, helperFailed
        var errorDescription: String? {
            switch self {
            case .invalidVersion: return "The downloaded app does not match the selected newer version."
            case .extractionFailed: return "Failed to extract update archive."
            case .noAppFound: return "No Zcreen.app found in downloaded archive."
            case .invalidIdentity: return "The update does not match this application."
            case .invalidSignature: return "The update signature could not be verified. Download a signed release instead."
            case .unsignedCurrentApp: return "Automatic updates require a Developer ID signed app. Download the release manually."
            case .helperFailed: return "The update helper could not start. The existing app has been preserved; please retry."
            }
        }
    }
}

// The helper is another instance of our signed executable, started directly by the running app.
// It accepts only a UUID and a version. Every path is derived from its own bundle.
extension UpdateInstaller {
    private static let helperFlag = "--zcreen-update-helper"
    private static let confirmFlag = "--zcreen-update-confirm"

    private static func wait(seconds: Double, until completed: () -> Bool) -> Bool {
        let deadline = SuspendingClock.now + .seconds(seconds)
        while !completed() {
            if SuspendingClock.now >= deadline { return false }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return true
    }

    static func launchHelper(_ update: PreparedUpdate) throws {
        let helper = Process()
        helper.executableURL = Bundle.main.executableURL
        helper.arguments = [helperFlag, update.id.uuidString, update.version]
        helper.standardInput = FileHandle.nullDevice
        helper.standardOutput = FileHandle.nullDevice
        helper.standardError = FileHandle.nullDevice
        do {
            try helper.run()
            guard wait(seconds: 10, until: {
                !helper.isRunning || FileManager.default.fileExists(atPath: update.phase.path)
            }), helper.isRunning else { throw InstallerError.helperFailed }
        } catch {
            if helper.isRunning { helper.terminate() }
            try? FileManager.default.removeItem(at: update.stagingDirectory)
            throw error
        }
    }

    static func runHelperIfRequested() {
        let args = CommandLine.arguments
        guard args.count >= 2, args[1] == helperFlag else { return }
        let parent = getppid()
        guard parent > 1, args.count == 4, let id = UUID(uuidString: args[2]),
              Bundle.main.bundleURL.pathExtension == "app",
              let executable = Bundle.main.executableURL,
              NSRunningApplication(processIdentifier: parent)?.executableURL?.resolvingSymlinksInPath().path
                == executable.resolvingSymlinksInPath().path else { exit(1) }
        let update = PreparedUpdate(current: Bundle.main.bundleURL, id: id, version: args[3])
        let result = UpdateInstaller().install(update, waitForExit: {
            wait(seconds: 30) { getppid() != parent }
        }, reopenOriginal: {
            let old = Process()
            old.executableURL = executable
            old.arguments = ["--zcreen-update-failed"]
            try old.run()
        }, launch: launchAndConfirm)
        if result != .completed {
            Log.general.error("Auto-update helper: \(result), transaction \(update.id.uuidString)")
            let flushed = DispatchSemaphore(value: 0)
            FileLogSink.shared.flush { flushed.signal() }
            _ = flushed.wait(timeout: .now() + 1)
        }
        exit(result == .completed ? 0 : 1)
    }

    // Called by AutoUpdater. A prior release launching this version normally needs no handshake.
    static func confirmLaunchIfRequested(version: String) {
        let args = CommandLine.arguments
        guard args.count == 3, args[1] == confirmFlag, let id = UUID(uuidString: args[2]) else { return }
        let update = PreparedUpdate(current: Bundle.main.bundleURL, id: id, version: version)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            guard NSApp.isRunning, directory(update.stagingDirectory),
                  (try? String(contentsOf: update.phase, encoding: .utf8)) == "launching \(version)" else { return }
            try? "\(getpid()) \(version)".write(to: update.receipt, atomically: true, encoding: .utf8)
        }
    }

    enum LaunchResult { case confirmed, failed, stillRunning }
    enum InstallResult { case completed, cancelled, unchanged, restored, needsRecovery }

    private struct OriginalIdentity: Equatable {
        let bundleID: String
        let version: String
        let team: String?

        init?(_ url: URL) {
            guard UpdateInstaller.directory(url),
                  let id = UpdateInstaller.info(url, key: "CFBundleIdentifier"),
                  let version = UpdateInstaller.info(url, key: "CFBundleShortVersionString") else { return nil }
            self.bundleID = id
            self.version = version
            self.team = UpdateInstaller.signingTeam(url)
        }
    }

    private static func launchAndConfirm(_ update: PreparedUpdate) -> LaunchResult {
        let child = Process()
        child.executableURL = update.current.appendingPathComponent("Contents/MacOS/Zcreen")
        child.arguments = [confirmFlag, update.id.uuidString]
        do { try child.run() } catch { return .failed }
        return monitorLaunch(update, pid: child.processIdentifier, running: { child.isRunning },
                             terminate: { child.terminate() })
    }

    static func monitorLaunch(_ update: PreparedUpdate, pid: pid_t,
                              running: () -> Bool, terminate: () -> Void,
                              timeout: Double = 45, exitTimeout: Double = 5) -> LaunchResult {
        let expected = "\(pid) \(update.version)"
        let received = wait(seconds: timeout) {
            !running() || (try? String(contentsOf: update.receipt, encoding: .utf8)) == expected
        }
        if !running() { return .failed }
        if received { return .confirmed }
        // Never exchange an app underneath a live replacement or signal a process found by name.
        terminate()
        return wait(seconds: exitTimeout) { !running() } ? .failed : .stillRunning
    }

    private static func exchange(_ update: PreparedUpdate) -> Bool {
        renamex_np(update.current.path, update.replacement.path, UInt32(RENAME_SWAP)) == 0
    }

    /// The installed path is always occupied. Between the exchange and acknowledgement,
    /// Replacement.app holds the only recovery copy; never delete it on an uncertain outcome.
    func install(_ update: PreparedUpdate, waitForExit: () -> Bool,
                 reopenOriginal: () throws -> Void,
                 launch: (PreparedUpdate) -> LaunchResult) -> InstallResult {
        let fm = FileManager.default
        guard let original = OriginalIdentity(update.current),
              Self.directory(update.stagingDirectory), !fm.fileExists(atPath: update.backup.path),
              !fm.fileExists(atPath: update.phase.path) else { return .cancelled }
        do {
            try verify(update.replacement, current: update.current, target: update.version)
            try "waiting \(update.version)".write(to: update.phase, atomically: true, encoding: .utf8)
        } catch { return .cancelled }
        guard waitForExit() else {
            try? fm.removeItem(at: update.stagingDirectory)
            return .cancelled
        }

        // The parent is gone. Only reopen the same signed version we saw before it quit.
        func reopen(_ result: InstallResult) -> InstallResult {
            guard OriginalIdentity(update.current) == original else { return .needsRecovery }
            do {
                try validate(update.current, update.current)
                try reopenOriginal()
                return result
            } catch { return .needsRecovery }
        }

        guard OriginalIdentity(update.current) == original else { return .needsRecovery }
        do {
            guard Self.directory(update.stagingDirectory) else { return reopen(.unchanged) }
            try verify(update.replacement, current: update.current, target: update.version)
            try "swapping \(update.version)".write(to: update.phase, atomically: true, encoding: .utf8)
        } catch { return reopen(.unchanged) }
        guard Self.exchange(update) else { return reopen(.unchanged) }

        let result: LaunchResult
        do {
            try "launching \(update.version)".write(to: update.phase, atomically: true, encoding: .utf8)
            result = launch(update)
        } catch { result = .failed }
        switch result {
        case .confirmed:
            do {
                try fm.moveItem(at: update.replacement, to: update.backup)
                try fm.removeItem(at: update.phase)
                try? fm.removeItem(at: update.receipt)
                Self.pruneBackups(except: update)
                return .completed
            } catch { return .needsRecovery }
        case .stillRunning:
            return .needsRecovery
        case .failed:
            do {
                guard Self.directory(update.stagingDirectory),
                      OriginalIdentity(update.replacement) == original else { return .needsRecovery }
                try verify(update.current, current: update.replacement, target: update.version)
                guard Self.exchange(update) else { return .needsRecovery }
                let result = reopen(.restored)
                if result == .restored { try? fm.removeItem(at: update.stagingDirectory) }
                return result
            } catch { return .needsRecovery }
        }
    }

    private static func pruneBackups(except update: PreparedUpdate) {
        let fm = FileManager.default
        let parent = update.stagingDirectory.deletingLastPathComponent()
        let prefix = ".ZcreenUpdate-"
        guard let bundleID = info(update.current, key: "CFBundleIdentifier"),
              let entries = try? fm.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil) else { return }
        for entry in entries {
            let name = entry.lastPathComponent
            guard name.hasPrefix(prefix), let id = UUID(uuidString: String(name.dropFirst(prefix.count))),
                  id != update.id, directory(entry),
                  (try? fm.contentsOfDirectory(atPath: entry.path)) == ["Previous.app"] else { continue }
            let previous = entry.appendingPathComponent("Previous.app")
            guard directory(previous), info(previous, key: "CFBundleIdentifier") == bundleID else { continue }
            try? fm.removeItem(at: previous)
            _ = rmdir(entry.path)
        }
    }
}
