# Changelog

All notable changes to Loom are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [2.5.0] - 2026-12-30

### Added
- **Opt-In Antigravity CLI Quota (`agy usage --json`)**: Added `AntigravityCLIUsageParser` and `AntigravityCLIUsageFetcher` with explicit executable URL resolution, non-interactive execution, bounded timeout/cancellation reaping, 1 MB response cap, single-flight deduplication, 5-minute caching, and per-error backoff to prevent subprocess storms (`cliUnsupported`: 1h, `accountQuotaUnavailable`: 30m, `authenticationUnavailable`: 15m, `timeout`/`invalidResponse`/`commandFailed`: 5m). Disabled by default (`allowAntigravityCLIQuota = false`) because `agy usage` contacts Google remote servers; disabling mid-flight cancels pending work and clears CLI-sourced observations immediately.
- **Separated Quota Capability & Diagnostics**: Introduced `QuotaSource` (`Antigravity CLI`, `Antigravity Desktop`, `Cached observation`) and `ProviderQuotaCapability` so expected quota limitations (CLI opt-in off, desktop closed, CLI unsupported, Antigravity Desktop 2.43+ loopback auth not exposed) never trigger misleading orange provider-health warnings when discovery is healthy.
- **Menu Bar Attention Experience**: Added `MenuBarAttentionModel` / `MenuBarAttentionTracker` with high-contrast amber (waiting) and red (failed) non-template `NSImage` icons tuned for both dark and light macOS menu bars (>= 3.8:1), compact numeric badges (`99+` cap) with shape differentiation (`!` vs dot), single brief pulse on newly confirmed transitions (suppressed on startup, repeated polling, and Reduce Motion), `com.loom.attention` notification thread grouping, and General settings toggles (`Highlight icon when attention is needed`, `Show attention count`, `Animate new attention events`).

### Fixed
- **Antigravity Desktop 2.43+ Loopback Auth Handling**: Detected `language_server` processes launched with `--read_host_bridge_token_from_stdin` (without `--csrf_token`) and surfaced an honest `.desktopLoopbackAuthUnavailable` capability without extracting stdin tokens or credentials.
- **Cross-Source Quota & Pacing Isolation**: Prevented `withObservedPacing` from computing burn rates across different quota sources (`.cli` vs `.desktop`), blocked cross-source false replenishment alerts across potentially different accounts, while preserving source-independent threshold deduplication (`15%`/`5%`) for matching bucket/window IDs.
- **Diagnostics Redaction & Stale Display**: Sanitized non-success JSON `status` tokens before surfacing errors and labeled stale quota observations `(stale)` inside Discovery Diagnostics.

## [2.4.1] - 2026-12-30

### Fixed
- **macOS 26 Native Liquid Glass Regression (Linked SDK)**: Forced SwiftPM's `--build-system native` backend in `scripts/build-app.sh` and added `xcrun vtool -show-build` SDK preflight gates in `scripts/build-app.sh`, `scripts/release-package.sh`, and CI. Xcode 27.2 / Swift 6.4.2's default `swiftbuild` backend had stamped `LC_BUILD_VERSION.sdk = 14.0` from `Package.swift` on v2.2.1–v2.4.0, forcing macOS 26 into pre-Tahoe compatibility mode and disabling native Liquid Glass, rounded popover corners, segmented control styling, and glass header buttons.
- **Popover Anchoring & Sizing**: Prevented inactive `ZStack` tabs from propagating taller heights inside `MenuBarExtra(.window)` (eliminating blank vertical gaps above/below shorter tabs such as Sessions), raised minimum popover width to `400pt` (`420pt` ideal) to stop narrow 320pt wrapping, prioritized single-row provider pills in `ViewThatFits`, and left-aligned wrapped filter pills.
- **Settings Appearance, Focus & Sizing**: Replaced `.hudWindow` + transparent window chrome with native `windowBackground` material and clean non-nested card surfaces, fixed tab-bar keyboard focus so focus follows selection (removing the stuck blue ring on `General` when another tab is selected) without disabling focus rings or VoiceOver, tightened default window height from `710pt` to `500pt`, and constrained trailing pickers with `.fixedSize()`.
- **Usage Burn-Rate Noise & Availability Semantics**: Raised `ProviderUsageSnapshot.withObservedPacing` minimum sample interval from `30s` to `300s` (5 minutes) and suppressed sub-2% positive deltas so 1% integer-percent ticks no longer emit bogus ~59%/h spikes; hid `0%/h` badge clutter; and distinguished local provider availability from quota availability in Usage headers (`No local quota`, `Quota unavailable`, `Quota error`).

## [2.4.0] - 2026-12-30

### Fixed
- **Privacy-Mode Branch Search Leak**: Guarded branch matching in `SessionFilterEngine` when **Hide project paths** is enabled; reused `LoomSettings.containsPath(_:)` across `SettingsView`, `ProviderSectionView`, `DiagnosticsDisclosureView`, and `NotificationPolicy`, and sanitized quota `bucket` labels.
- **Widget & Deep-Link Navigation**: Added `loom://quotas` handling (`showUsage`), routed `loom://provider/<id>` to the Usage window (with clear disabled/unsupported messaging and `"Open Settings…"`), made `loom://open` open a visible surface when `showInDock == false`, and added `"Open Settings…"` alongside `"Close"` on `"Session not found"`.
- **Quota Alert Deduplication & Copy**: Single drop from `>15%` straight to `<=5%` emits only `.fivePercent` while recording both dedup keys; passed deterministic notification identifiers into `UNUserNotificationCenter`; updated copy to `"is at or below"`; checked authorization and submission success before marking the GitHub star reminder sent.
- **Default "All" Mode Clarity & Selection Sync**: Added compact provider headers (`showsHeader: true`) in All mode, kept degraded/errored 0-session providers visible when unfiltered, synced pill selection with `resolvedSelectedProviderID`, restored the reachable `"Open <App>"` empty-provider button, showed the `"Unknown means…"` footnote in All mode, and disambiguated same-name repositories via `PathDisambiguationHelper`.
- **Cross-Surface Consistency & Widgets**: Styled `.failed` rows in red (distinct from orange `.waiting`), aligned staleness threshold (`900s`) and `"Saved data"` wording/muted bar fill across Menu Bar and Widgets, unified session counting and singular/plural `"1 needs attention"` grammar, preserved user provider order in quota widgets, added visible/VoiceOver `"Saved"` cues on small multi-provider quota pills, kept attention counts visible alongside stale indicators, surfaced `.allDisabled`/`.degraded` status messages, and clarified `"+N more provider(s)"` overflow copy.

### Improved
- **Accessibility & Keyboard Support**: Consolidated mode-aware Menu Bar VoiceOver labels (fixing `.failed` mislabeled as `"waiting"` and duplicate counts), added `.isSelected` and arrow-key switching to Settings tabs, added dynamic privacy toggle VO label, wired `⌘R` on Refresh and `Escape` to clear search, disabled hidden `ZStack` tab controls, fixed shadowed waiting row VoiceOver labels, combined widget VO elements, hid decorative icons/dots/handles, added Storage Finder reveal VO labels + per-provider failure state, added `"Clear History"` with confirmation and `didBecomeActive` permission refresh in Notifications settings, moved `"Minimum working time"` under `"Session finished"`, and added a `"Restore Defaults"` confirmation dialog.
- **Layout & Lightweight Performance**: Added `ViewThatFits` / horizontal scroll fallback for narrow 320pt provider pills, truncation/compression bounds on branches/action buttons/reset strings/widget counts, adaptive About links, single-pass `SessionFilterEngine.evaluate`, paused hidden-tab `TimelineView`s, static `DateFormatter` & regex caching, and cached `NSWorkspace`/`FileManager` checks in `SessionActionsView`.
- **Settings**: Moved `defaultToAllProviders` onto `LoomSettings` (persisted under `"com.loom.defaultToAllProviders"` and reset by **Restore Defaults**).

## [2.3.0] - 2026-12-30

### Added
- **Shared Libproc Process Snapshot Cache**: Added `ProcessTableSnapshot`, `ProcessSnapshotProviding`, and `SharedProcessSnapshotCache` (1.5s TTL, coalesced single-flight scans) using Darwin `proc_listallpids` / `proc_pidinfo` / `KERN_PROCARGS2` / `PROC_PIDVNODEPATHINFO`, eliminating redundant `/bin/ps` and `lsof -d cwd` subprocesses per 5s refresh cycle.
- **Unified `WorkspaceKey` Normalization**: Single canonical path normalizer across detectors, `SharedCLIDiscoveryCache`, `T3CodeProvider`, `WorkspaceResolver`, and `ProjectGroup` (trimming, `~` expansion, symlink resolution, root/home policies).
- **Resilient Local Release Tooling**: Added `--publish --dry-run`, `--resume-post-release`, `main`-only publishing gate, `arm64`/widget version parity checks, archived ZIP bundle verification, `appcast.xml`/cask validation, `CANONICAL_DMG` overwrite protection, `chmod 0644` ZIP mode, and immutable tracked `homebrew-tap/` handling.
- **Diagnostics & Safe Privacy Evidence**: Added `AllProvidersDiagnosticsDisclosure` in "All" mode, `lastDiscoveryAt` on `ProviderDiscoveryDiagnostics`, `0/0 resolved` display when empty, and allowlisted non-path lifecycle evidence bullets when **Hide project paths** is enabled.

### Fixed
- **Double-Counting & Phantom Process Filtering**: Stopped `CodexProvider` from re-injecting unfiltered `CodexCLIDetector` results (`appendUnmatchedLiveCLI: false`); fixed `CodexParser` node/deno/bun helper & `app-server` bypasses; rejected `daemon`/`server`/`mcp` on role tokens only; stopped `AntigravityProvider` from attaching all running processes to every DB session; matched `agy_acp_server` / `agy_*` in `AntigravityCLIDetector`; excluded active T3-orchestrated child PIDs (including `associatedProcesses`) across providers.
- **PID Reuse, Lifecycle Truthfulness & Error Safety**: Propagated `startedAt` and true child `ProviderID` in `SharedCLIDiscoveryCache.toAgentSession`; widened synthetic session ID checks; guarded T3 `server-runtime.json` PID reuse and loopback origins; prevented terminal T3 runs from being overridden by stale pending requests; stopped fabricating `Date()` for missing timestamps; removed non-atomic Antigravity DB+WAL temp copies and live-WAL `immutable=1` reads; prevented `SessionCorrelationEngine` from collapsing sibling sessions via shared wrappers or misreading `-i` (`--image`) as `--interactive`; fixed `SessionTransitionDetector` false `.finished` alerts when disabling providers; keyed reconciler & transitions by `providerQualifiedId`; propagated discovery errors as `.unknown` instead of `.finished`.
- **Parser & Performance Fixes**: Fixed `extractAntigravityModel` dotted model truncation (`gemini-2.5-pro`), `parseCodex` `turn_context` `sessionID` overwrite, `parseClaude` small-file double decode, `ProcessTree` empty `=` / unclosed quote / `"cursor"` substring / duplicate PID / unquoted `.app` spaces, single transition & quota evaluation via `store.onMonitoringEvent`, and skipped redundant `WidgetCenter` reloads when snapshots are unchanged.
- **CI/CD Optimisation**: Narrowed `ci.yml` `push` to `main`, added PR `concurrency` cancellation, added ruleset-safe docs-only fast path while preserving required check `build-and-test`, removed duplicate `Dedicated regression tests` step (all 21 regression tests remain in `Portable tests`), gated artifact uploads to non-PR runs, added SwiftPM source caching, added `workflow_dispatch` runner choice (`macos-15`, `macos-26`, `macos-15-intel`), and removed broken `release: [published]` tag trigger from `pages.yml`.
- **Documentation**: Aligned `docs/ARCHITECTURE.md`, `docs/PRODUCT.md`, `docs/INTERFACE_AND_STORAGE.md`, and `docs/RELEASING.md` with actual v2.3.0 architecture, 4 providers, 7 Settings tabs, 4 menu bar status modes, and resilient release workflow.

## [2.2.1] - 2026-12-29

### Fixed
- **Standalone CLI Enrichment (Codex & Claude)**: Ignore inactive and T3-orchestrated history during enrichment. Resolve exact session ID and PID evidence before any workspace path fallback, guard PID reuse using real kernel process start times where available (never inventing start times), and refuse ambiguous path-only assignment when multiple processes, sessions, or transcripts share a repository path.
- **Notification Deep-Link Routing**: Wired `NotificationCoordinator` deep links to an app consumer in `DockController`. Session clicks open the matching session details strictly by provider and session ID with a safe missing-session state. Usage and settings routes stay separate without auto-execution or incorrect host-app focus.
- **Privacy Mode Redaction**: Protected project paths, path-bearing session IDs, branches, and raw evidence in copied metadata, menus, widget snapshots, and session detail UI when **Hide project paths** is enabled.
- **Widget Overflow & Attention Priority**: Removed silent `prefix(3)` truncation across widget families. Fits up to four providers where space permits, prioritizes enabled waiting/failed providers first in constrained layouts, and explicitly signals overflow counts (highlighting attention-needing hidden providers in orange).
- **Reliability & Waiting Age**: Carried forward T3 Code completed-history filtering, direct read-only WAL-visible Antigravity SQLite correlation, truthful discovery-error transitions to `.unknown` with spurious alert suppression, observed waiting age (`Waiting <1m` / `Waiting 6m`), stable-width Needs Attention menu bar badge, plist-safe notification `userInfo`, and T3 Code settings labeling.

## [1.2.0] - Unreleased

### Added
- **Session Productivity Quick Actions**: Safe, local, read-only utilities directly accessible on session cards: Focus Terminal/IDE host application, Copy Process PID, Copy Repository Path, Copy Provider Session ID, and Reveal in Finder.
- **Session Search & Filter Bar**: Real-time filtering bar with search input and filter chips (`All`, `Needs Attention`, `Working`, `Recent`) without disrupting scroll state or background polling.
- **Enhanced Provider Diagnostics**: Expanded health disclosure displaying discovery duration in milliseconds, workspace resolution ratios, process count breakdowns, and distinct isolation between process discovery errors and quota IPC failures.
- **Configurable Menu Bar Status Modes**: Added `Icon Only` (default), `Active Sessions count` (e.g. `⎇ 2`), and `Lowest Quota percentage` (e.g. `⎇ 18%`) status item modes in Settings, designed with minimal width for notched MacBook displays.
- **Privacy Quick Action Toggle**: One-click popover header toggle to immediately flip the `hideProjectPaths` privacy setting without opening Settings.
- **Notification History & Audit Log**: Bounded, local history log in Settings (capped at 100 recent events) storing event types, timestamps, and delivery status without sensitive transcripts or credentials.

## [1.1.0] - Unreleased

### Added
- **Liquid Glass Visual Redesign**: Native macOS 26+ popover UI adopting Apple's Liquid Glass styling (`.glassEffect` and `GlassEffectContainer`) with graceful, high-craft material fallbacks (`.ultraThinMaterial`) on macOS 14 and 15.
- **Unified Segmented Navigation**: Integrated native segmented control across `Sessions`, `Usage`, and `Storage` views, eliminating competing navigation bars.
- **Attention-First Session Prioritization**: Deterministic ordering surfacing sessions requiring human decision-making (`waiting` for user input, `failed`) at the top of the popover.
- **Collapsible Recent Sessions**: Completed tasks tuck cleanly into a collapsible disclosure section, eliminating popover clutter.
- **Truthful Quota Pacing & Reset Timestamps**: Quota velocity indicators based strictly on verifiable delta observations and window duration, accompanied by exact reset timestamps when reported by providers.
- **Native macOS Notifications**: Comprehensive desktop alerts via `UNUserNotificationCenter` for quota exhaustion thresholds (15% and 5% remaining), verified quota replenishment, and confirmed session transitions (`waiting`, `finished`, `failed`).
- **Persistent Notification Deduplication**: Cross-restart deduplication keyed by provider, bucket, window ID, and rule to prevent alert storms and duplicate notifications.
- **Notification Privacy Concealment**: Automatically conceals repository filesystem paths in notification banners and logs when `hideProjectPaths` is active.
- **Contextual Notification Permissions**: Seamless permission handling requesting macOS authorization only when notifications are enabled in Settings, complete with a test notification affordance.

### Changed
- **Decoupled Polling Architecture**: Separated fast in-memory process liveness sweeps (~5–10s) from slow provider quota IPC queries (~30–120s), eliminating false-positive waiting states caused by inactivity timeouts.
- **Updated Provider Registration Documentation**: Formally aligned architecture and product documentation with standard launch registration of OpenAI Codex, Anthropic Claude Code, and Google Antigravity.

## [1.0] - 2026-10-17

### Added
- **Multi-Provider Loom Quotas Widget**: Desktop widgets across Small, Medium, and Large families supporting Codex, Claude Code, and Antigravity with live quota windows, remaining percentages, and reset timestamps.
- **Provider-Level Storage Monitoring**: Native compact menu-bar Storage view and detailed drill-down in Settings displaying local disk footprint for agent directories, caches, and logs.
- **Verified Provider Brand Assets**: Official marks for Codex, Claude, and Antigravity with fallback resilience.

### Changed
- **Visual Hierarchy Polish**: Primary remaining percentages and clean desktop chrome across widgets and menu bar.
- **Settings Window Layout**: Enforced robust minimum dimensions and fixed vertical sizing bug across all Settings tabs.

## [0.1.1] - 2026-10-13

### Fixed
- **Software Update Experience**: Embed release notes directly in the Sparkle update dialog and link version history directly to GitHub Releases.
- **Update Feed Generation**: Improved update-feed generation and validation, guarding against broken release-notes links.

## [0.1.0] - 2026-10-12

### Added
- **Native macOS Menu Bar App**: Built with Swift 5.9+ and SwiftUI for macOS 14+, utilizing `MenuBarExtra` for lightweight status monitoring.
- **Multi-Provider Session Discovery**: Local, read-only discovery of active coding sessions across OpenAI Codex, Anthropic Claude Code, and Google Antigravity.
- **Process Tree Correlation**: Groups parent processes, language servers, subagents, and child workers into a single logical session per repository task.
- **Normalized Lifecycle States**: Truthful state categorization (`starting`, `working`, `waiting`, `finished`, `failed`, `idle`, `unknown`) without synthetic state guessing.
- **Usage & Quotas Dashboard**: Polling snapshot tracking of remaining quota, reset timestamps, and model limits across supported providers.
- **Fixed Provider Navigation**: Fixed provider selector below the Sessions view showing live counts and guaranteeing direct reachability even with long session lists.
- **Settings Management**: Persisted preferences for enabling/disabling provider monitoring, default provider selection, session retention (active only vs keep recent, configurable expiration: Never, 1h, 24h, 7d; default Never), Dock visibility, and background refresh intervals.
- **Conservative Session Retention**: Sessions in uncertain or unknown states are conservatively retained and never filtered out by retention cutoffs solely due to unconfirmed state.
- **Privacy Protections**: "Hide project paths" toggle masks filesystem paths and evidence in the menu UI and inspector while preserving the "Reveal in Finder" disk action.
- **Local-First Architecture**: Strictly local operation with zero cloud backend, user accounts, analytics SDKs, or third-party package dependencies.
- **Atomic Local Packaging & App-Bundle Signing**: Replaces executables atomically using temporary siblings to preserve active running inodes and ad-hoc signs the full `.app` bundle, sealing `Info.plist` and resource assets for local development launch.
- **Provider Cancellation & Process Management**: Cooperative cancellation and robust subprocess lifecycle repair in `Foundation.waitUntilExit` using prelaunch `terminationHandler`, single Foundation reap ownership, bounded SIGTERM to SIGKILL escalation, and truthful error propagation during provider disablement and app lifecycle changes.
- **Verification Suite**: Comprehensive deterministic unit and integration test suite, SIGTERM-resistant cancellation regression tests, and native AppKit menu sizing probes.
