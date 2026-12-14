#!/bin/bash
set -euo pipefail

APP_BUNDLE="Zcreen.app"
INSTALL_DIR="$HOME/Applications"
if [[ ! -d "${APP_BUNDLE}" || -L "${APP_BUNDLE}" ]]; then
    echo "Error: ${APP_BUNDLE} not found. Run 'make bundle' first." >&2
    exit 1
fi

mkdir -p "${INSTALL_DIR}"
staging=$(mktemp -d "${INSTALL_DIR}/.ZcreenInstall.XXXXXXXX")
trap 'rm -rf "$staging"' EXIT
ditto "${APP_BUNDLE}" "${staging}/${APP_BUNDLE}"
codesign --verify --deep --strict "${staging}/${APP_BUNDLE}"

# Only request a graceful quit from the instance at this exact destination.
# Exchange on the same volume so that a failed copy or rename leaves the old app intact.
swift - "${staging}/${APP_BUNDLE}" "${INSTALL_DIR}/${APP_BUNDLE}" <<'SWIFT'
import AppKit

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

let source = URL(fileURLWithPath: CommandLine.arguments[1])
let target = URL(fileURLWithPath: CommandLine.arguments[2])
let identifier = "com.zcreen.app"
let fm = FileManager.default
guard Bundle(url: source)?.bundleIdentifier == identifier,
      fm.isExecutableFile(atPath: source.appendingPathComponent("Contents/MacOS/Zcreen").path)
else { fail("The staged application is not a valid Zcreen build.") }

if fm.fileExists(atPath: target.path) {
    guard let values = try? target.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey]),
          values.isDirectory == true, values.isSymbolicLink == false,
          Bundle(url: target)?.bundleIdentifier == identifier
    else { fail("Refusing to replace an unrelated application.") }
    let instances = NSRunningApplication.runningApplications(withBundleIdentifier: identifier).filter {
        $0.bundleURL?.resolvingSymlinksInPath().path == target.resolvingSymlinksInPath().path
    }
    for app in instances { app.terminate() }
    let deadline = ContinuousClock.now + .seconds(10)
    while instances.contains(where: { !$0.isTerminated }) {
        guard ContinuousClock.now < deadline else { fail("Quit the existing Zcreen instance and try again.") }
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
    }
    guard renamex_np(source.path, target.path, UInt32(RENAME_SWAP)) == 0
    else { fail("Cannot replace Zcreen. The current app was preserved.") }
} else {
    try fm.moveItem(at: source, to: target)
}
SWIFT

echo "==> Installed to ${INSTALL_DIR}/${APP_BUNDLE}"
echo "    Launch: open ${INSTALL_DIR}/${APP_BUNDLE}"
