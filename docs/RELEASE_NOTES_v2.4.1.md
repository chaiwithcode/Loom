# Loom v2.4.1 — macOS 26 Liquid Glass, Popover, Settings & Usage Hotfix (Build 11)

Loom **v2.4.1** is a corrective release addressing visual, layout, and quota-pacing regressions discovered in v2.4.0 (build 10) on macOS 26.

## Fixed

- **Native macOS 26 Liquid Glass Restored**: Forced SwiftPM's `--build-system native` backend in `scripts/build-app.sh` and added `xcrun vtool -show-build` SDK preflight validation to `scripts/build-app.sh`, `scripts/release-package.sh`, and CI. Under Xcode 27.2 / Swift 6.4.2, the default `swiftbuild` backend stamped `LC_BUILD_VERSION.sdk = 14.0` from `Package.swift` (affecting v2.2.1–v2.4.0), causing macOS 26 to run Loom in legacy compatibility mode without native Liquid Glass chrome, rounded popover corners, Tahoe segmented navigation, or glass header buttons.
- **Popover Anchoring & Width**: Prevented inactive `ZStack` tabs from holding taller heights inside `MenuBarExtra(.window)` (removing blank gaps above/below shorter tabs like Sessions), raised popover minimum width to `400pt` (`420pt` ideal), placed single-row provider pills first in `ViewThatFits`, and left-aligned wrapped filter pills.
- **Settings Contrast, Focus & Window Size**: Replaced `.hudWindow` + transparent window chrome with native `windowBackground` material and clean non-nested cards, synced tab-bar `@FocusState` with selection (fixing the blue focus ring stranded on `General` when another tab is active while preserving keyboard focus and VoiceOver), tightened default height from `710pt` to `500pt`, and constrained trailing pickers with `.fixedSize()`.
- **Quota Burn-Rate & Availability Clarity**: Raised the minimum `observedPacing` sample window from `30s` to `300s` (5 minutes) and suppressed sub-2% positive deltas so 1% integer-percent ticks no longer display ~59%/h spikes; hid `0%/h` badge clutter; and updated Usage headers to clearly distinguish local provider monitoring from quota availability (`No local quota`, `Quota unavailable`, `Quota error`).

## Discovery Verification

Live runtime inspection confirmed that when no Codex, T3 Code, or Claude Code coding sessions are active, background desktop servers (`codex app-server` / `exec-server`) are accurately excluded rather than inflated as sessions, while active `agy --server` sessions are discovered accurately.

## Verification

- Verified linked SDK via `xcrun vtool -show-build` (`minos 14.0`, `sdk 27.2`) for both `Loom` and `LoomWidgetExtension`.
- Full portable Swift test suite (including new burn-rate noise regression coverage) and release pipeline checks pass.
- Visual verification conducted on macOS 26.7.5 across Sessions, Usage, Storage, Settings tabs, tab switching, and popover anchoring.
