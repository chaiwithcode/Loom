# Loom 2.4.0 Release Notes

**Build 10 · macOS 14+ · Apple Silicon (`arm64`)**

Loom 2.4.0 polishes everyday usability, cross-surface consistency, notification accuracy, widget navigation, privacy redaction, and macOS accessibility across the menu bar, windows, Settings, and widgets.

## Highlights

- **Clearer "All" mode & attention visibility**
  - Compact provider headers appear in the default **All** view so every session clearly identifies its provider.
  - Degraded, errored, or unavailable providers with zero sessions stay visible when unfiltered.
  - **Failed** rows now use red attention accents, visually distinct from orange **waiting** rows.
  - Same-name repositories in different parent folders display parent-directory disambiguation cues (when project paths are visible).
  - Empty single-provider views keep the **Open \<App\>** recovery button reachable, and the **Unknown** state explanation appears in All mode too.
- **Working widget deep links**
  - `loom://quotas` opens the Usage window.
  - `loom://provider/<id>` opens provider Usage (with clear disabled/unsupported states and an **Open Settings…** action).
  - `loom://open` presents a visible Loom surface even when running menu-bar-only (`showInDock == false`).
- **Cleaner, deduplicated notifications**
  - A single drop across `15% → ≤5%` sends only the critical `5%` alert while recording both dedup keys.
  - Deterministic notification identifiers prevent duplicate banners, and copy accurately says `"is at or below"`.
  - Notification permission status refreshes when returning from System Settings, history includes **Clear History**, and **Restore Defaults** now asks for confirmation.
- **Cross-surface consistency & widgets**
  - Shared `900s` staleness threshold, muted `"Saved data"` styling, unified session counts, and corrected singular/plural grammar (`"1 needs attention"` vs `"2 need attention"`).
  - Quota widgets respect your custom provider order, surface `"Saved"` both visually and for VoiceOver on small multi-provider tiles, keep attention counts visible when stale, and clarify `"+N more provider(s)"` overflow.
- **Privacy, keyboard & VoiceOver polish**
  - Branch search respects **Hide project paths**; `LoomSettings.containsPath(_:)` is reused consistently across Settings, menu bar, diagnostics, and notifications (including `file://` and backslash paths).
  - Mode-aware Menu Bar VoiceOver labels no longer mislabel `.failed` sessions as `"waiting"` or repeat attention counts.
  - Settings custom tabs support `.isSelected` and Left/Right arrow navigation; Refresh binds `⌘R`; search clears on `Escape`; Storage Finder reveal buttons include VoiceOver labels and failure states.
  - Single-pass session filtering, paused hidden-tab timers, static regex/formatter reuse, and cached `NSWorkspace`/`FileManager` checks trim redundant render work.

## Verification & Compatibility

- **macOS 14.0+** on Apple Silicon (`arm64`), Developer ID signed (`K9UNF256S9`), Hardened Runtime, notarized, stapled, Sparkle EdDSA & Homebrew Cask.
- All local monitoring remains strictly read-only. No background services, accounts, or remote control added.
