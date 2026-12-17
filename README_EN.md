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
| **History and undo** | Preview saved layouts in **History** or undo the last placement with **Undo** |
| **App rules** | Open **Rules…** to see which running apps match each destination before applying rules |
| **Snap Bar — Drag to Layout** | Floating layout bar pops up at the top of the screen while dragging a window: **Full / Padded (80%) / ½ / ⅓ / ¼**, auto-vertical splits on portrait displays, 6pt smart gaps |
| **Caffeinate** | Keep the display awake for 1h / 2h / 4h, or choose **∞** to keep it awake until you click **Stop** or quit Zcreen |
| **Low Disk Space Warning** | Displays remaining volume capacity when the Home volume drops strictly below **10%** free (metadata only — no scanning or cleanup) |
| **One-Click Feedback** | Open `Feedback` from the menu (or click the top-left Zcreen icon 5 times) to compose a reviewable email draft. Attaching logs is optional |

---

## Engineering & Reliability Highlights

- **Pure Swift, zero third-party dependencies**: Built with Swift Package Manager (SwiftUI + AppKit + Accessibility API), distributed as a signed & Apple-notarized Universal Binary (`arm64` + `x86_64`).
- **Wake & display-reconfiguration guards**: Multi-pass restore retries and incomplete-inventory protection prevent transient wake states from overwriting saved layouts; unresponsive apps enter a timed `unresponsiveUntil` backoff so one hung process never stalls main-thread AX enumeration.
- **Signature-verified atomic auto-updates**: `UpdateInstaller` validates Bundle ID and Developer ID Team Identifier against the running app using Apple `SecRequirement` + strict all-architecture `SecStaticCodeCheckValidity`, and waits for the replacement app to confirm that it started.
- **Regression tests** cover the orchestrator, coordinate conversion, window matching, restore retry, disk/power monitors, and update staging on `macos-15` CI.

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
- **Run tests** with `swift test`

### Save, restore and undo

- On display changes, the current layout takes priority. For missing windows, including on a first visit, Zcreen checks other layouts newest first and reuses relative positions and sizes on the same connected display. App rules still choose the destination. Manual **Restore** and history restores stay within the selected layout.
- **Save Layout** creates a checkpoint for the current displays. A successful save cancels earlier restore and rule retries. Wait for displays to settle after a change or wake.
- **Restore** reports confirmed, unconfirmed and unmatched windows separately from windows of closed apps and requested rule moves. It leaves closed apps closed. **Retry Unconfirmed** rechecks the original windows and skips ones you have since moved.
- **Undo** reverts the most recent snap, layout restore or rule placement, including automatic moves on app launch. It skips minimized windows and windows more than 2pt from their observed placement. Actions that move no windows preserve the previous undo record. Changing displays, sleeping or saving manually clears this in-memory action.
- **Previous** restores the last distinct layout. **History** shows previews, timestamps and window counts for the current displays. Choosing a version archives the current layout first. Undo moves windows. Use History to switch saved versions.
- **Config File** initially creates an empty configuration. See the [example](./config-example.json) for optional rules. The first matching rule with a connected destination wins. Either bundle ID or name can match. Use one profile per display count. If there is no saved layout, **Restore** leaves windows alone. Open **Rules…** and select **Apply Rules** to use rules independently.

---

<details>
<summary><strong>Snap Bar Zones, Auto-Update Details & Troubleshooting</strong></summary>

### Snap Bar Zones

Drag a title bar and hover over a zone to preview the placement. Release over a zone to snap, or press Esc or release outside the zones to cancel.

| Layout | Description |
|--------|-------------|
| **Full** | Entire screen |
| **Padded** | 80% centered with margins |
| **1/2** | Left / Right split |
| **1/3** | Left / Center / Right |
| **1/4** | Top-left / Top-right / Bottom-left / Bottom-right |

### Auto-Updates, Logs & Feedback

- **Update checks** run 24 hours after a successful check. Failures retry at increasing intervals from one minute to one hour. Use **Check for Updates** to check manually. Installation verifies the version, bundle ID and signing team again. Ad-hoc builds require a manual download.
- **Recovery** uses a same-volume swap. After the new app confirms startup, the previous app is kept in the adjacent `.ZcreenUpdate-*/Previous.app`. A failed launch triggers a verified rollback once the new process stops. If the installer cannot verify the original app or confirm process exit, it preserves both copies. Keep the recovery directory and consult **Logs**. Upgrades from older clients still use their original installer.
- **Feedback** opens from the menu or five clicks on the Zcreen icon within two seconds of each other. Logs are opt-in and limited to 4 MiB from the past two days. They may include app names, display details and window titles from older builds. Review the draft before sending. Use **Open Package** to retrieve the ZIP without a mail client. Creating a feedback package removes packages older than seven days.
- **Local files** live in `~/Library/Logs/Zcreen/` for logs and `~/.config/zcreen/` for settings and snapshots. Snapshots include window titles. Review before sharing.

### Troubleshooting

| Problem | Solution |
|---------|----------|
| Accessibility permission required | System Settings → Privacy & Security → Accessibility → add Zcreen |
| Permission lost after rebuild | Rebuilding produces a new code signature; re-enable Zcreen in Accessibility |
| Snap Bar not showing | Confirm Accessibility permission is granted and restart Zcreen |

</details>

## License

[MIT](./LICENSE)
