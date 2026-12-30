# Loom v2.5.0 — Opt-In Antigravity CLI Quota & Menu Bar Attention Indicators (Build 12)

Loom **v2.5.0** builds on v2.4.1 (all Liquid Glass, popover anchoring, Settings focus/sizing, and quota burn-rate fixes are included) with opt-in Antigravity CLI quota telemetry, separated discovery vs. quota diagnostics, and high-contrast menu bar attention indicators.

## Highlights

- **Opt-In Antigravity CLI Quota (`agy usage --json`)**:
  - Disabled by default (`allowAntigravityCLIQuota = false`) to preserve Loom's local-first default because `agy usage --json` contacts Google remote servers using your existing CLI login.
  - Enable in **Settings → Providers → Allow Antigravity CLI quota (`agy usage`)** or from the Antigravity Usage card.
  - Uses explicit executable resolution (`~/.local/bin/agy`, `/opt/homebrew/bin/agy`, `/usr/local/bin/agy`, then `PATH`), closed stdin, 10s bounded timeout, cancellation reaping, 1 MB output cap, single-flight request deduplication, 5-minute caching, and per-error backoff (`cliUnsupported`: 1h, `accountQuotaUnavailable`: 30m, `authenticationUnavailable`: 15m, `timeout`/`invalidResponse`/`commandFailed`: 5m).
  - Toggling opt-in off immediately cancels any in-flight CLI request, clears the CLI cache, and removes CLI-sourced observations from the UI.
- **Antigravity Desktop 2.43+ Loopback Limitation & Source Resolution**:
  - Antigravity Desktop 2.43+ launches `language_server` with `--read_host_bridge_token_from_stdin` instead of exposing `--csrf_token` in process arguments. Loom never extracts stdin tokens, cookies, or credentials; it reports an honest **Desktop loopback auth not exposed** capability instead of failing discovery or emitting misleading orange warnings.
  - Source resolution order: **Antigravity CLI** (when opted in) → **Antigravity Desktop** (legacy `--csrf_token` builds) → **Cached observation** (clearly marked stale) → honest unavailable state.
  - Cross-source protection prevents `observedPacing` burn rates and false reset alerts across different quota sources (potentially different accounts) while preserving `15%`/`5%` threshold deduplication for the same bucket and reset window.
- **Menu Bar Attention Indicators**:
  - Normal state retains the standard monochrome template Loom glyph.
  - Confirmed **waiting** sessions tint the menu bar icon **amber**; confirmed **failed** sessions tint it **red** using non-template `NSImage` rendering tuned for both dark and light macOS menu bars (`>= 3.8:1` contrast).
  - Optional compact counts (capped at `99+`) separate failed (`!`) and waiting (dot) states so status never depends on color alone.
  - Plays a brief subtle pulse once per newly confirmed attention transition (never on startup before initial liveness completes, never during repeated polling, and suppressed when Reduce Motion is enabled).
  - Historical failures older than 15 minutes and generic inactivity timeouts do not hold attention badges.
  - Configurable in **Settings → General → Menu Bar**.
  - Waiting and failed notifications group under `com.loom.attention` and deep-link directly by provider and session ID.

## Verification

- All **482+** tests (including live `testRealAntigravityDiscoverySmokeTest`, CLI quota backoff/opt-out/cross-source/sanitization tests, and attention lifecycle/contrast/deep-link tests) pass.
- Built with `--build-system native` and verified via `xcrun vtool -show-build` (`minos 14.0`, `sdk 27.2`) for both `Loom` and `LoomWidgetExtension`.
- Note: SwiftPM emits a deprecation warning for `--build-system native`; migrating packaging to `xcodebuild` is tracked as follow-up work.

## Compatibility

- Apple Silicon (`arm64`), macOS 14.0 or later.
- Signed with Developer ID, hardened runtime, notarized, stapled, and compatible with Sparkle updates from v2.4.1 (build 11) → v2.5.0 (build 12).
