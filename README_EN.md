<div align="right">

[中文](./README.md) | **English**

</div>

<h1 align="center">Zcreen</h1>

<p align="center">
  <strong>Plug in your monitor, and your windows return to their last positions.</strong><br/>
  Zero-dependency native Swift macOS menu bar app for multi-screen window management.
</p>

<p align="center">
  <a href="https://github.com/chdendi/Zcreen/actions/workflows/test.yml">
    <img src="https://github.com/chdendi/Zcreen/actions/workflows/test.yml/badge.svg" alt="Tests">
  </a>
  <a href="https://github.com/chdendi/Zcreen/releases/latest">
    <img src="https://img.shields.io/github/v/release/chdendi/Zcreen?style=flat&color=blue" alt="Latest Release">
  </a>
  <img src="https://img.shields.io/badge/platform-macOS%2013%2B%20(Universal)-lightgrey?style=flat" alt="Platform">
  <img src="https://img.shields.io/badge/dependencies-0-2ea44f?style=flat" alt="Zero Dependencies">
  <a href="./LICENSE">
    <img src="https://img.shields.io/badge/license-MIT-green?style=flat" alt="License: MIT">
  </a>
</p>

<p align="center">
  <a href="https://github.com/chdendi/Zcreen/releases/latest"><strong>⬇️ Download Latest DMG (Signed & Notarized · Apple Silicon & Intel)</strong></a>
</p>

<!-- 📸 Add real product visuals under docs/img/ and uncomment:
<p align="center">
  <img src="docs/img/snap-bar-demo.gif" alt="Zcreen Snap Bar drag-to-snap demo" width="760" />
</p>
<p align="center">
  <img src="docs/img/menu-bar-panel.png" alt="Zcreen menu bar panel" width="420" />
</p>
-->

---

## Core Capabilities

| Feature | Details |
|---------|---------|
| **Auto Save & Restore Layouts** | Remembers exact window positions per physical screen combination using display UUIDs (with hardware fingerprint fallback); handles portrait screens, mixed resolutions, and arbitrary arrangements |
| **Snap Bar — Drag to Layout** | Floating layout bar pops up at the top of the screen while dragging a window: **Full / Padded (80%) / ½ / ⅓ / ¼**, auto-vertical splits on portrait displays, 6pt smart gaps |
| **Caffeinate** | One-click menu bar keep-awake (1h / 2h / 4h) with live countdown |
| **Low Disk Space Warning** | Displays remaining volume capacity when the Home volume drops strictly below **10%** free (metadata only — no scanning or cleanup) |
| **One-Click Feedback** | Open `Feedback` from the menu (or click the top-left Zcreen icon 5 times) to bundle the last 2 days of logs into a reviewable email draft |

---

## Engineering & Reliability Highlights

- **Pure Swift, zero third-party dependencies**: Built with Swift Package Manager (SwiftUI + AppKit + Accessibility API), distributed as a signed & Apple-notarized Universal Binary (`arm64` + `x86_64`).
- **Wake & display-reconfiguration guards**: Multi-pass restore retries and incomplete-inventory protection prevent transient wake states from overwriting saved layouts; unresponsive apps enter a timed `unresponsiveUntil` backoff so one hung process never stalls main-thread AX enumeration.
- **Signature-verified atomic auto-updates**: `UpdateInstaller` validates Bundle ID and Developer ID Team Identifier against the running app using Apple `SecRequirement` + strict all-architecture `SecStaticCodeCheckValidity`, staging replacements with automatic rollback.
- **23 regression test suites**: Dependency-injected orchestrator, coordinate conversion, window matching, restore retry, disk/power monitors, and update staging verified on `macos-15` CI.

```mermaid
flowchart LR
    EVT["Display Change / Wake<br/>(ScreenDetector + PowerStateMonitor)"]
    ORCH["Orchestrator<br/>Debounce · Reconfig Guard · Auto-Save"]
    WM["WindowManager (AXUIElement)<br/>Unresponsive Backoff · Completeness Check"]
    MATCH["WindowMatcher + CoordinateConverter<br/>Display UUID / Fingerprint + Coords"]
    STORE["LayoutSnapshotStore<br/>Per-Profile Layout Snapshots"]
    UPD["AutoUpdater + UpdateInstaller<br/>SecRequirement Verified Atomic Swap"]

    EVT --> ORCH
    ORCH --> WM --> MATCH --> STORE
    ORCH -.-> UPD
```

---

## Install

**Download (recommended)**: Grab the notarized DMG from [Releases](https://github.com/chdendi/Zcreen/releases/latest) → drag to `Applications` → launch → grant Accessibility permission.

**Build from source**:

```bash
git clone https://github.com/chdendi/Zcreen.git && cd Zcreen
make install
```

- **Requirements**: macOS 13+ (Ventura), Apple Silicon or Intel, Accessibility permission.
- **Run tests**: `swift test`

---

<details>
<summary><strong>Snap Bar Zones, Auto-Update Details & Troubleshooting</strong></summary>

### Snap Bar Zones

| Layout | Description |
|--------|-------------|
| **Full** | Entire screen |
| **Padded** | 80% centered with margins |
| **1/2** | Left / Right split |
| **1/3** | Left / Center / Right |
| **1/4** | Top-left / Top-right / Bottom-left / Bottom-right |

### Auto-Updates, Logs & Feedback

- **Auto-updates**: Verifies Bundle ID and Developer ID signing team before staging and swapping; rolls back on replacement or launch failure and keeps the previous bundle in `.ZcreenUpdate-*/Previous.app`. Ad-hoc source builds require manual updates.
- **Logs & Feedback**: Click `Feedback` in the menu or click the top-left Zcreen icon **5 times** (≤ 2 seconds between clicks) to compose a report with up to 4 MB of recent logs (packaged only after confirmation). Raw logs live in `~/Library/Logs/Zcreen/zcreen-YYYYMMDD.log`; config and snapshots live under `~/.config/zcreen`.

### Troubleshooting

| Problem | Solution |
|---------|----------|
| Accessibility permission required | System Settings → Privacy & Security → Accessibility → add Zcreen |
| Permission lost after rebuild | Rebuilding produces a new code signature; re-enable Zcreen in Accessibility |
| Snap Bar not showing | Confirm Accessibility permission is granted and restart Zcreen |

</details>

## License

[MIT](./LICENSE)
