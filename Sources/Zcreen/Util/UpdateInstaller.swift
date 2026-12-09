import Foundation
import Security

struct UpdateInstaller {
    struct PreparedUpdate {
        let stagingDirectory: URL
        let replacement: URL
        let backup: URL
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
        guard let values = try? app.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              values.isDirectory == true, values.isSymbolicLink == false else {
            throw InstallerError.noAppFound
        }
        return app
    }

    func prepare(newApp: URL, currentApp: URL) throws -> PreparedUpdate {
        try validate(newApp, currentApp)
        let directory = currentApp.deletingLastPathComponent().appendingPathComponent(".ZcreenUpdate-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        do {
            let replacement = directory.appendingPathComponent("Replacement.app")
            try FileManager.default.copyItem(at: newApp, to: replacement)
            try validate(replacement, currentApp)
            return PreparedUpdate(stagingDirectory: directory, replacement: replacement,
                                  backup: directory.appendingPathComponent("Previous.app"))
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    static func validateSignature(_ newApp: URL, _ currentApp: URL) throws {
        guard let expectedID = Bundle(url: currentApp)?.bundleIdentifier,
              Bundle(url: newApp)?.bundleIdentifier == expectedID,
              expectedID.range(of: "^[A-Za-z0-9.-]+$", options: .regularExpression) != nil else {
            throw InstallerError.invalidIdentity
        }
        var currentCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(currentApp as CFURL, [], &currentCode) == errSecSuccess,
              let currentCode else { throw InstallerError.invalidSignature }
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(currentCode, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
              let info = information as? [String: Any],
              let team = info[kSecCodeInfoTeamIdentifier as String] as? String,
              team.range(of: "^[A-Z0-9]+$", options: .regularExpression) != nil else {
            throw InstallerError.unsignedCurrentApp
        }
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

    // Paths are passed as positional arguments, never interpolated into shell code.
    // Keep the previous signed app as a recovery copy and prune older copies after success.
    static let replacementScript = """
    #!/bin/bash
    set -euo pipefail
    export PATH=/usr/bin:/bin:/usr/sbin:/sbin
    pid="$1"
    current="$2"
    replacement="$3"
    backup="$4"
    downloads="$5"
    ready="$6"
    opener="$7"
    [[ "$pid" =~ ^[0-9]+$ && -d "$current" && -d "$replacement" && ! -e "$backup" ]] || exit 1
    staging="${backup%/*}"
    installing="$staging/Installing"
    moved_original=0
    rollback() {
      status=$?
      trap - EXIT
      if [[ "$moved_original" == 1 ]]; then
        rm -rf "$current"
        mv "$backup" "$current"
        "$opener" "$current" || true
      fi
      rm -f "$installing"
      exit "$status"
    }
    prune_backups() {
      local directory previous bundle_id previous_id
      bundle_id=$(/usr/bin/plutil -extract CFBundleIdentifier raw -expect string -o - "$current/Contents/Info.plist") || return 0
      for directory in "${staging%/*}"/.ZcreenUpdate-*; do
        [[ "$directory" != "$staging" && -d "$directory" && ! -L "$directory" ]] || continue
        [[ "${directory##*/}" =~ ^[.]ZcreenUpdate-[[:xdigit:]]{8}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{12}$ ]] || continue
        [[ ! -e "$directory/Installing" && ! -e "$directory/Replacement.app" ]] || continue
        previous="$directory/Previous.app"
        [[ -d "$previous" && ! -L "$previous" ]] || continue
        previous_id=$(/usr/bin/plutil -extract CFBundleIdentifier raw -expect string -o - "$previous/Contents/Info.plist") || continue
        [[ "$previous_id" == "$bundle_id" ]] || continue
        if rm -rf "$previous"; then
          rmdir "$directory" 2>/dev/null || true
        fi
      done
    }
    trap rollback EXIT
    : > "$installing"
    : > "$ready"
    attempts=0
    while kill -0 "$pid" 2>/dev/null; do
      attempts=$((attempts + 1))
      [[ "$attempts" -lt 300 ]] || exit 1
      sleep 0.1
    done
    mv "$current" "$backup"
    moved_original=1
    mv "$replacement" "$current"
    "$opener" "$current"
    trap - EXIT
    prune_backups
    rm -f "$installing"
    rm -rf "$downloads"
    """

    enum InstallerError: LocalizedError {
        case extractionFailed, noAppFound, invalidIdentity, invalidSignature, unsignedCurrentApp, helperFailed
        var errorDescription: String? {
            switch self {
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
