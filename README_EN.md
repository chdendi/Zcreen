# Zcreen

<p align="center">
  <a href="https://github.com/chdendi/Zcreen/releases/latest">
    <img src="https://img.shields.io/github/v/release/chdendi/Zcreen?style=flat-square&color=blue" alt="Latest Release">
  </a>
  <img src="https://img.shields.io/badge/platform-macOS%2013%2B-lightgrey?style=flat-square" alt="Platform">
  <img src="https://img.shields.io/badge/license-MIT-green?style=flat-square" alt="License">
  <a href="README.md">中文</a>
</p>

**Plug in your monitor, and your windows return to their last positions.** Zcreen remembers and restores layouts for each screen setup.

<p align="center">
  <a href="https://github.com/chdendi/Zcreen/releases/latest">
    <b>Download Latest DMG</b>
  </a>
</p>

---

## Features

### 1. Auto Save & Restore Window Layout

- Saves every window's exact position per screen combination
- Identifies physical monitors by display UUID, falling back to a hardware fingerprint when unavailable
- Restores the matching layout when displays reconnect
- Portrait displays, mixed resolutions, any arrangement
- Use **Restore Previous Layout** to recover the previous saved layout for the current display setup

### 2. Snap Bar — Drag to Layout

Drag a window and a floating layout bar appears at the top. Release to snap:

| Layout | Description |
|--------|-------------|
| **Full** | Entire screen |
| **Padded** | 80% centered with margins |
| **1/2** | Left / Right split |
| **1/3** | Left / Center / Right |
| **1/4** | Top-left / Top-right / Bottom-left / Bottom-right |

- Portrait screens automatically switch to vertical splits
- 6pt smart gaps between adjacent windows

### 3. Caffeinate — Keep Awake

Choose 1h / 2h / 4h from the menu bar to keep the display awake for that duration. Choose **∞** to keep it awake until you click **Stop** or quit Zcreen.

### 4. Low Disk Space Warning

When the local volume containing your Home folder has strictly less than **10%** available, the menu panel shows a warning and remaining capacity. It stays hidden at exactly 10%, above 10%, or when capacity is unknown. Capacity metadata refreshes at launch, on wake, when opening the panel, and every five minutes. The warning has no disk scanning or cleanup actions.

### 5. Feedback

Open the menu bar panel and click `Feedback`, or click the Zcreen icon at the top left **five times**, with no more than two seconds between clicks. Describe the problem and optionally attach logs from the last two days (up to 4 MB in total, taking the latest contents when truncated). Confirmation creates an email draft addressed to `hg.dendi@gmail.com`. Review the attachment, then click Send in your mail app.

Logs may contain app names and window titles. They are packaged only after confirmation. If no compatible mail account is available, use `Open Package` to send the ZIP manually. `Logs` still opens the original log directory.

Creating a feedback package removes local feedback packages older than seven days.

Zcreen checks for updates every 24 hours. You can also click **Check for Updates** in the menu bar. It verifies the new app's Bundle ID and Developer ID signing team before installing and rolls back if replacement or opening fails. A successful update keeps one previous version at `.ZcreenUpdate-*/Previous.app` beside the installed app. Ad-hoc signed source builds require manual updates.

## Install

**Download (recommended)**

Grab the DMG from [Releases](https://github.com/chdendi/Zcreen/releases/latest) → drag to Applications → launch → grant Accessibility permission.

**Build from source**

```bash
git clone https://github.com/chdendi/Zcreen.git && cd Zcreen
make install
```

## Requirements

- macOS 13+ (Ventura)
- Apple Silicon or Intel
- Accessibility permission (prompted on first launch)

## Troubleshooting

| Problem | Solution |
|---------|----------|
| Accessibility permission required | System Settings > Privacy & Security > Accessibility > add Zcreen |
| Permission lost after rebuild | Each build changes the code signature; re-add in Accessibility settings |
| Snap Bar not showing | Verify Accessibility permission is granted and restart the app |

## Reporting Issues

When filing an issue, please include:

- macOS version, Zcreen version, and your screen count / arrangement
- Reproduction steps, for example: "drag Xcode to the left 1/2 Snap Bar zone"
- Logs from the few minutes around the issue

Open logs from the menu bar: Zcreen → **Logs**. Log files live in `~/Library/Logs/Zcreen/` and are named like `zcreen-YYYYMMDD.log`.

If the issue involves rules or snapshots, use **Config File** or **Snapshots** in the menu bar to find the relevant files and attach them to the issue. Config and snapshot files live under `~/.config/zcreen/`.

## License

MIT
