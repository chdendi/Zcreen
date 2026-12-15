# Zcreen Engineering & Release Guardrails

This file defines non-negotiable engineering rules for Zcreen (macOS SwiftUI + AppKit menu bar app). Follow these rules on every PR and release.

## 1. SwiftUI + AppKit Hosting Layout Rules

- **Never put a vertically collapsible container directly at the root of `MenuBarExtra(.window)` or `.popover`.**
  - `MenuBarExtraWindow` probes its root view with `height = 0` (`ProposedViewSize(width: ~298, height: 0)`) and clamps to a `10 pt` minimum floor.
  - A naked `ViewThatFits(in: .vertical)` with a `ScrollView` fallback, a naked `ScrollView` / `List`, or `.frame(maxHeight:)` without a non-collapsing layout container will collapse the entire menu to a `10 pt` sliver.
  - Use `ClampedVerticalLayout` (in `Sources/Zcreen/UI/MenuBarView.swift`) or an explicit fixed `.frame(height:)` for scrollable popover/menu containers.
- **Popovers must know their initial size on first layout pass.**
  - Do not leave `@State` lists empty until `.onAppear` when the initial data is already available synchronously (see `LayoutHistoryView.init`).
- **Multi-display sizing must not blindly trust `NSScreen.main`.**
  - For an accessory menu bar app, `NSScreen.main` can be a different display than the menu bar icon the user clicked (or `nil`). Derive screen bounds from the active pointer/window screen with safe fallback and minimum floor clamping.
- **Keep SwiftUI content geometry aligned with AppKit panels.**
  - Whenever an `NSPanel`/`NSWindow` computes hit-testing or window frames in AppKit (`SnapBarPanel`, `FeedbackController`), verify SwiftUI's `sizeThatFits(in: .zero)` matches the AppKit frame.

## 2. Mandatory Automated Checks

- **Every top-level UI surface (`Sources/Zcreen/UI/*.swift`) must have AppKit hosting contract tests** in `Tests/ZcreenTests/MenuBarViewTests.swift` or `Tests/ZcreenTests/UISurfaceLayoutTests.swift` probing `NSHostingController.sizeThatFits(in: .zero)` (and `MenuBarExtra` probes `298×0` / `300×10`).
  - `UISurfaceLayoutTests.testEveryTopLevelUIFileIsAccountedForInLayoutTests` enforces this in CI.
- **Any PR touching `Sources/Zcreen/UI/` or `Sources/Zcreen/App/` must run BOTH:**
  1. `swift test`
  2. `bash Scripts/smoke-test-ui.sh --screenshot-dir /tmp/zcreen-ui-smoke` (or `make smoke-ui`) on a macOS desktop session to open the **real `MenuBarExtraWindow`** and verify expanded height, constrained scrolling, and rendered visuals.
- Never claim a UI change or release is verified if the real menu bar UI was not actually opened and checked.

## 3. Release Safety Gate

- Pushing a `vX.Y.Z` tag triggers `.github/workflows/release.yml`, which publishes directly to GitHub Releases and is picked up immediately by `AutoUpdater` on users' Macs.
- **Before tagging any formal release:**
  1. Run `make smoke-ui` (includes `swift test` + live `MenuBarExtraWindow` geometry check) and visually inspect the rendered menu screenshot if UI changed.
  2. Run `swift build -c release` and verify the packaged bundle via `Scripts/verify-release-zip.sh`.
  3. Prefer running `.github/workflows/release.yml` via `workflow_dispatch` first to verify the notarized artifact on a real Mac before pushing the public `vX.Y.Z` tag.
