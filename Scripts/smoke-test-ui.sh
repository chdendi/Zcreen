#!/usr/bin/env bash
set -euo pipefail

# Automated real-window UI smoke test for Zcreen's MenuBarExtra(.window).
# Compiles the live Sources/Zcreen UI into an isolated accessory app (separate
# temp directory & UserDefaults, no TCC prompt, no touch to any installed Zcreen)
# and verifies the actual MenuBarExtraWindow opens at expected geometry in both
# normal and height-constrained (scrolling) modes.

usage() {
    cat <<'EOF'
Usage:
  bash Scripts/smoke-test-ui.sh [--screenshot-dir <dir>] [--skip-unit-tests]

Options:
  --screenshot-dir <dir>  Save rendered PNG snapshots of the real MenuBarExtraWindow
                          (normal + constrained) for visual inspection.
  --skip-unit-tests       Skip running `swift test` before the live window check.
EOF
}

SCREENSHOT_DIR=""
SKIP_UNIT_TESTS=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        --screenshot-dir)
            SCREENSHOT_DIR="${2:?Missing directory for --screenshot-dir}"
            shift 2
            ;;
        --skip-unit-tests)
            SKIP_UNIT_TESTS=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            usage >&2
            exit 1
            ;;
    esac
done

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "${ROOT_DIR}"

if [[ "${SKIP_UNIT_TESTS}" != "1" ]]; then
    echo "==> Running unit & AppKit hosting layout tests (swift test)..."
    swift test
fi

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/zcreen-ui-smoke.XXXXXX")"
trap 'rm -rf "${WORK_DIR}"' EXIT

if [[ -n "${SCREENSHOT_DIR}" ]]; then
    mkdir -p "${SCREENSHOT_DIR}"
fi

HARNESS_SWIFT="${WORK_DIR}/MenuBarSmokeHarness.swift"
HARNESS_BIN="${WORK_DIR}/zcreen-ui-smoke"

cat > "${HARNESS_SWIFT}" <<'EOF'
import AppKit
import SwiftUI

private func fail(_ message: String) -> Never {
    fputs("FAIL: \(message)\n", stderr)
    fflush(stderr)
    exit(1)
}

@main
struct MenuBarSmokeHarnessApp: App {
    private let mode: String
    private let screenshotPath: String?
    private let fixtureDir: URL
    private let defaultsSuite: String
    private let orchestrator: Orchestrator
    private let diskSpace: DiskSpaceMonitor

    init() {
        let args = Array(CommandLine.arguments.dropFirst())
        let mode = args.first ?? "normal"
        let screenshotPath = args.count > 1 && !args[1].isEmpty ? args[1] : nil
        self.mode = mode
        self.screenshotPath = screenshotPath

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("zcreen-smoke-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        self.fixtureDir = tempDir

        let suite = "Zcreen.Smoke.\(UUID().uuidString)"
        self.defaultsSuite = suite
        let defaults = UserDefaults(suiteName: suite)!

        let screens: [ScreenInfo]
        if mode == "constrained" {
            screens = (0..<5).map { idx -> ScreenInfo in
                let position: ScreenPosition = idx == 0 ? .leftmost : .rightmost
                let id = UInt32(idx + 1)
                return ScreenInfo(
                    displayID: CGDirectDisplayID(200 + idx),
                    name: idx == 0 ? "Built-in Retina Display" : "External Display \(idx)",
                    frame: CGRect(x: CGFloat(idx) * 1920, y: 0, width: 1920, height: 1080),
                    isBuiltIn: idx == 0,
                    position: position,
                    vendorID: 1,
                    modelID: id,
                    serialNumber: id,
                    persistentID: "smoke-screen-\(idx)"
                )
            }
        } else {
            screens = [
                ScreenInfo(
                    displayID: 1,
                    name: "Built-in Retina Display",
                    frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
                    isBuiltIn: true,
                    position: .single,
                    vendorID: 1,
                    modelID: 1,
                    serialNumber: 1,
                    persistentID: "smoke-screen-0"
                )
            ]
        }

        let detector = ScreenDetector(shouldRegisterCallback: false)
        detector.setStateForTesting(screens: screens, profileKey: "smoke-\(mode)", profileLabel: "\(screens.count) display(s)")
        let config = ConfigManager(loadFromDisk: false, configDirectory: tempDir)
        let store = LayoutSnapshotStore(snapshotDirectory: tempDir, loadExisting: false)
        let wm = WindowManager()
        let snapBar = SnapBarController(windowManager: wm, shouldStartPolling: false, isAccessibilityTrusted: { true })
        let caf = CaffeinateManager(caffeinateExecutableURL: tempDir.appendingPathComponent("missing-caffeinate"))
        let updater = AutoUpdater(autoCheckOnLaunch: false, defaults: defaults, currentVersion: "1.2.8")

        self.orchestrator = Orchestrator(
            screenDetector: detector,
            configManager: config,
            windowManager: wm,
            snapshotStore: store,
            snapBarController: snapBar,
            caffeinateManager: caf,
            autoUpdater: updater,
            settingsStore: MenuSettingsStore(defaults: defaults),
            isAccessibilityTrusted: { true },
            requestAccessibilityAccess: {},
            scheduleAfter: { _, _ in },
            powerMonitor: PowerStateMonitor(observe: false),
            enableAppLaunchObserver: false,
            enableAutoSaveTimer: false
        )
        self.diskSpace = DiskSpaceMonitor(startMonitoring: false, load: { nil })

        let dirToClean = tempDir
        let suiteToClean = suite
        DispatchQueue.global().asyncAfter(deadline: .now() + 5.0) {
            UserDefaults(suiteName: suiteToClean)?.removePersistentDomain(forName: suiteToClean)
            try? FileManager.default.removeItem(at: dirToClean)
            fail("[\(mode)] Timed out waiting for MenuBarExtraWindow to open")
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
            NSApp.setActivationPolicy(.accessory)
            var opened = false
            for w in NSApp.windows {
                let cls = NSStringFromClass(type(of: w))
                guard cls.contains("StatusBar"),
                      let item = w.value(forKey: "statusItem") as? NSStatusItem else { continue }
                // macOS 26+ uses NSSceneStatusItem._requestExpandedInterfaceSession.
                let expandedSelector = Selector(("_requestExpandedInterfaceSession"))
                if item.responds(to: expandedSelector) {
                    _ = item.perform(expandedSelector)
                    opened = true
                    break
                }
                // macOS 13-15 uses NSStatusBarButton.
                if let button = item.button {
                    button.performClick(nil)
                    opened = true
                    break
                }
            }
            if !opened {
                UserDefaults(suiteName: suiteToClean)?.removePersistentDomain(forName: suiteToClean)
                try? FileManager.default.removeItem(at: dirToClean)
                fail("[\(mode)] Could not locate NSStatusItem to open MenuBarExtra")
            }
        }
    }

    var body: some Scene {
        let cap: CGFloat = mode == "constrained" ? 320 : 900
        let currentMode = mode
        let outPath = screenshotPath
        let dirToClean = fixtureDir
        let suiteToClean = defaultsSuite

        MenuBarExtra {
            MenuBarView(
                orchestrator: orchestrator,
                diskSpace: diskSpace,
                maxHeightProvider: { cap },
                isAccessibilityTrusted: { true },
                loginItemState: { (false, nil) }
            )
            .onAppear {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    defer {
                        UserDefaults(suiteName: suiteToClean)?.removePersistentDomain(forName: suiteToClean)
                        try? FileManager.default.removeItem(at: dirToClean)
                    }

                    guard let window = NSApp.windows.first(where: {
                        !NSStringFromClass(type(of: $0)).contains("StatusBar") && $0.isVisible
                    }) else {
                        fail("[\(currentMode)] No visible MenuBarExtraWindow found after open")
                    }

                    var hasScrollView = false
                    var documentHeight: CGFloat = 0
                    func inspect(_ view: NSView) {
                        if let sv = view as? NSScrollView {
                            hasScrollView = true
                            documentHeight = max(documentHeight, sv.documentView?.frame.height ?? 0)
                        }
                        for subview in view.subviews {
                            inspect(subview)
                        }
                    }
                    if let contentView = window.contentView {
                        inspect(contentView)
                    }

                    let frame = window.frame
                    print("PASS [\(currentMode)] frame=\(Int(frame.width))x\(Int(frame.height)) minSize=\(Int(window.minSize.width))x\(Int(window.minSize.height)) scrollView=\(hasScrollView) docHeight=\(Int(documentHeight))")

                    if abs(frame.width - MenuBarView.menuWidth) > 2 {
                        fail("[\(currentMode)] Expected width ~\(MenuBarView.menuWidth), got \(frame.width)")
                    }
                    if currentMode == "constrained" {
                        if abs(frame.height - cap) > 2 {
                            fail("[\(currentMode)] Expected constrained height ~\(cap), got \(frame.height)")
                        }
                        if !hasScrollView || documentHeight <= cap {
                            fail("[\(currentMode)] Expected active NSScrollView with documentHeight > \(cap), got scrollView=\(hasScrollView) docHeight=\(documentHeight)")
                        }
                    } else {
                        if frame.height < 300 || frame.height > cap {
                            fail("[\(currentMode)] Expected expanded height in 300...\(cap), got \(frame.height)")
                        }
                        if hasScrollView {
                            fail("[\(currentMode)] Unexpected NSScrollView when menu fits comfortably on screen")
                        }
                    }

                    if let outPath, let contentView = window.contentView {
                        let bounds = contentView.bounds
                        if let rep = contentView.bitmapImageRepForCachingDisplay(in: bounds) {
                            contentView.cacheDisplay(in: bounds, to: rep)
                            if let png = rep.representation(using: .png, properties: [:]) {
                                try? png.write(to: URL(fileURLWithPath: outPath))
                                print("  screenshot -> \(outPath)")
                            }
                        }
                    }

                    fflush(stdout)
                    exit(0)
                }
            }
        } label: {
            MenuBarStatusIconView(caffeinateManager: orchestrator.caffeinateManager)
        }
        .menuBarExtraStyle(.window)
    }
}
EOF

echo "==> Compiling isolated MenuBarExtra smoke-test harness..."
SOURCES=()
while IFS= read -r file; do
    SOURCES+=("${file}")
done < <(find Sources/Zcreen -name '*.swift' ! -name 'ZcreenApp.swift' | sort)

swiftc -parse-as-library "${SOURCES[@]}" "${HARNESS_SWIFT}" -o "${HARNESS_BIN}"

echo "==> Verifying real MenuBarExtraWindow (normal + constrained)..."
NORMAL_PNG=""
CONSTRAINED_PNG=""
if [[ -n "${SCREENSHOT_DIR}" ]]; then
    NORMAL_PNG="${SCREENSHOT_DIR}/menubar-normal.png"
    CONSTRAINED_PNG="${SCREENSHOT_DIR}/menubar-constrained.png"
fi

"${HARNESS_BIN}" normal "${NORMAL_PNG}"
"${HARNESS_BIN}" constrained "${CONSTRAINED_PNG}"

echo "==> MenuBarExtra UI smoke test passed!"
