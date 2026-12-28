[中文](./README.md) · **English**

# Zcreen

Zcreen is a macOS menu bar app that remembers window positions and sizes for each set of displays. Reconnect your displays to restore the layout, or drag a window to tile it.

**[Download the latest DMG](https://github.com/chdendi/Zcreen/releases/latest)** · macOS 13+ · Apple Silicon / Intel · Signed and notarized

[![Dragging a terminal window onto the right half of the Snap Bar and releasing it to tile the window](./docs/img/snap-bar.gif)](./docs/img/snap-bar.mp4)

**Snap Bar** — Drag a window by its title bar. Hover over a zone at the top of the screen to preview the layout, then release to snap. Press Esc or release outside the zones to cancel.

Fill the available space, center a window at 80% size, or split the screen into halves, thirds, or quarters. Portrait displays also support top and bottom halves.

## Quick start

1. Open the DMG, drag Zcreen into Applications, and launch it.
2. In System Settings → Privacy & Security → Accessibility, allow Zcreen to control windows.
3. Arrange your windows and select **Save Layout** from the Zcreen menu. The panel shows the save time at the top.
4. Move a window away and immediately click **Restore** to see it return.

**Auto-restore on screen change** is on by default. Enable **Launch at Login** to start Zcreen when you sign in.

## Layouts

| Action | What it does |
| --- | --- |
| **Save Layout** | Saves the layout for the connected displays. Autosave continues to update it. |
| **Restore** | Restores the latest layout for these displays. Reopen closed apps first. |
| **Undo** | Reverts the last snap, restore, or rule-based move. Skips windows you moved afterward. |
| **Previous** | Restores the previous distinct layout. |
| **History** | Browse previews, timestamps, and window counts. Click **Restore** on a version to use it. |

**Auto-restore** starts with the current set of displays. For missing windows, Zcreen checks other layouts from newest to oldest. It reuses relative positions and sizes on the same display if it’s still connected. Manual restores use only the selected layout.

**Undo** only moves windows. The undo record clears after a display change, sleep, or a successful manual save. Use **History** to switch saved versions.

## App rules

Open **Config File** to assign apps to displays. Zcreen reloads the file when you save it. Once you have a valid rule, open **Rules…** to preview matches and click **Apply Rules**.

Enable **Auto-apply on app launch** to run matching rules when an app starts.

<details>
<summary>Open Chrome on an external display</summary>

Replace `U2723QE` with a unique part of the display name shown in the menu. If you already have a configuration, add the entries to the existing arrays.

```json
{
  "version": 1,
  "screens": [
    { "alias": "desk", "nameContains": "U2723QE" }
  ],
  "rules": [
    { "app": { "bundleId": "com.google.Chrome" }, "targetScreen": "desk" }
  ]
}
```

A rule can match by bundle ID or app name. The first matching rule with a connected destination determines the display.

To use different destinations with two or three displays, see `profileOverrides` in the [full example](./config-example.json). Define only one profile per display count.

</details>

## Other features

- **Caffeinate** keeps the display awake for 1, 2, or 4 hours. Choose **∞** to keep it awake until you click **Stop** or quit Zcreen.
- **Low disk space warning** appears only when the local volume containing your home folder has less than 10% free space. Zcreen never scans or deletes files for this check.
- **Check for Updates** runs a manual update check. Zcreen verifies the version, bundle ID, and signing team before installation.

<details>
<summary>Troubleshooting</summary>

- **Snap Bar missing?** Check the **Snap Bar** toggle and Accessibility permission. You may need to grant access again after a local rebuild.
- **Can’t save after waking or changing displays?** Wait for the display list to settle, then click **Save Layout**.
- **Window missing after a restore?** Check the panel. `unmatched` means no matching window was found. `in closed apps` means the app isn’t running. Open or unminimize the window and try again.
- **Seeing `unconfirmed`?** Click **Retry Unconfirmed** to recheck window positions. Zcreen skips windows you’ve moved since the restore.
- **Update failed?** Check **Logs**. Keep the recovery copy at `.ZcreenUpdate-*/Previous.app` next to Zcreen if present. Ad hoc builds require a manual download.

</details>

<details>
<summary>Local data and feedback</summary>

Configuration and snapshots live in `~/.config/zcreen/`. Click **Snapshots** to open the folder. Snapshots include window titles. Review them before sharing.

Click **Logs** to open `~/Library/Logs/Zcreen/`. **Feedback** creates an email draft for you to review and send. Logs are optional and limited to 4 MiB from the past two days. They may include app names, display details, and window titles from older builds. Use **Open Package** to retrieve the ZIP without a mail client.

</details>

## Build from source

Requires Swift 5.9 or later. Built with SwiftUI and AppKit, with no third-party dependencies.

```bash
git clone https://github.com/chdendi/Zcreen.git
cd Zcreen
swift test
make install
open ~/Applications/Zcreen.app
```

`make install` replaces any existing copy of Zcreen in `~/Applications`. After changing the UI or app entry point, run `make smoke-ui` in a macOS desktop session.

[Layout restoration (Chinese)](./docs/architecture/layout-restoration-reference.md) · [CI](https://github.com/chdendi/Zcreen/actions/workflows/test.yml) · [MIT license](./LICENSE)
