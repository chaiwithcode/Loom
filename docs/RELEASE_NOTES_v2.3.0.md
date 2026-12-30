# Loom 2.3.0 Release Notes

**Build 9 · macOS 14+ · Apple Silicon (`arm64`)**

Loom 2.3.0 delivers trustworthy, libproc-powered local agent discovery across all four providers alongside an optimised CI/CD workflow and resilient local release pipeline.

## Discovery Correctness & Performance

- **Shared libproc process snapshot cache**: `SharedProcessSnapshotCache` (1.5s TTL, coalesced single-flight scans) uses Darwin `proc_listallpids`, `proc_pidinfo`, `KERN_PROCARGS2`, and `PROC_PIDVNODEPATHINFO`, eliminating redundant `/bin/ps` and `lsof -d cwd` spawns per 5-second refresh cycle (measured `14.06 ms` snapshot in sandboxed probe with zero subprocesses).
- **Phantom process & double-counting fixes**:
  - `CodexProvider` no longer re-injects unfiltered `CodexCLIDetector` results; node/deno/bun wrappers no longer bypass Chromium helper or `app-server` checks.
  - `AntigravityProvider` no longer attaches all running processes to every DB session, filters out T3-orchestrated child PIDs, narrows helper matching, and discovers `agy_acp_server` / `agy_*` consistently.
  - `T3CodeDetector` verifies server PID executable identity, `startedAt` drift, and loopback origins; prevents stale `pendingRequestsCount` from overriding terminal runs; checks provider compatibility before matching child CLIs; and preserves child `ProviderID` and `startedAt`.
- **Lifecycle, identity, & privacy safety**:
  - Unified `WorkspaceKey` normalization (trimming, `~` expansion, symlink resolution, root/home guards).
  - Propagated real `startedAt`, widened synthetic session ID guards, keyed transitions & reconciler by `providerQualifiedId`, and unseeded disabled providers in `SessionTransitionDetector` to eliminate false `.finished` alerts.
  - Removed non-atomic Antigravity DB+WAL temp copies and live-WAL `immutable=1` reads so real WAL updates stay visible.
  - Discovery failures propagate cleanly to preserve active sessions as `.unknown` rather than manufacturing `.finished`.
  - Fixed dotted model name truncation (`gemini-2.5-pro`), `turn_context` `sessionID` overwrite, small-file double decoding, and `ProcessTree` token/host/duplicate-PID edge cases.
  - Diagnostics stay accessible in **All** provider mode, display `0/0 resolved` when empty, include `lastDiscoveryAt`, and show allowlisted non-path lifecycle bullets even when **Hide project paths** is enabled.
- **Single transition evaluation & quieter widget reloads**: Connected `NotificationCoordinator` to `SessionStore.onMonitoringEvent` and skipped `WidgetCenter.shared.reloadAllTimelines()` when snapshot content is unchanged.

## CI/CD & Release Pipeline Reliability

- **CI optimisation**: Narrowed `push` triggers to `main` (eliminating duplicate PR-branch & tag macOS builds), added PR `concurrency` cancellation, added a ruleset-safe docs-only fast path while preserving the required `build-and-test` check name, removed the duplicate `Dedicated regression tests` step (all 21 regression tests continue running in `Portable tests`), gated artifact uploads to non-PR runs (`retention-days: 7`), added SwiftPM checkout caching, and added manual `workflow_dispatch` runner selection (`macos-15`, `macos-26`, `macos-15-intel`).
- **GitHub Pages fix**: Removed the broken `release: [published]` trigger rejected by `github-pages` environment branch protection rules; deployments now run cleanly on `main` via `workflow_dispatch` and `push`.
- **Resilient local release scripts**: Added `--publish --dry-run` and `--resume-post-release`, enforced `main`-only real publishing, cross-checked app/widget/pbxproj/`AppVersion.swift`/script versions and `arm64` architecture, verified archived ZIP bundle signatures/staples and `appcast.xml`/cask integrity, refused overwriting existing DMGs, fixed ZIP file mode (`0644`), and stopped dirtying tracked `homebrew-tap/`.

## Verification & Compatibility

- **macOS 14.0+** on Apple Silicon (`arm64`), signed with Developer ID (`K9UNF256S9`), Hardened Runtime, notarized, stapled, and verified via Sparkle EdDSA & Homebrew Cask.
- Live runtime verification notes: T3 Code and Claude Code were not actively running during the snapshot on this Mac; verification reflects live Antigravity/Codex runtime evidence plus comprehensive automated regression tests.
