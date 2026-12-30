# Loom 2.2.1 Release Notes

**Build 8 · macOS 14+ · Apple Silicon (`arm64`)**

Loom 2.2.1 focuses on session reliability, truthful notification routing, privacy protection, and widget clarity.

## Highlights

- **Safer Codex & Claude standalone CLI enrichment**
  - Ignores inactive and T3-orchestrated history during standalone enrichment.
  - Matches exact session ID and PID evidence before any workspace path fallback.
  - Never assigns model, usage, or process metadata by shared path alone when multiple processes, sessions, transcripts, or worktrees collide.
  - Guards against PID reuse using actual kernel process start times where available without inventing start times.
- **Wired notification actions**
  - Clicking a session notification opens the matching session details inside Loom, matched strictly by provider and logical session ID.
  - Missing or stale notification targets display a safe "Session not found" state without focusing another host app or executing commands.
  - Usage and settings notification actions stay separate from session details.
- **Stronger privacy mode**
  - When **Hide project paths** is enabled, project paths, path-bearing session IDs, branches, and raw discovery evidence are protected across copied metadata, menus, widget snapshots, and UI.
- **Widget overflow & attention priority**
  - Eliminates silent `prefix(3)` truncation across Sessions, Quotas, and Overview widgets.
  - Shows up to four providers where space permits, prioritizes enabled waiting/failed providers in constrained sizes, and displays an explicit `+N more` overflow indicator (highlighted in orange when a hidden provider needs attention).
- **Included reliability fixes**
  - T3 Code completed-history filtering and deduplication.
  - Direct read-only WAL-visible Antigravity SQLite correlation without temp DB copies.
  - Truthful discovery-error handling (transitions active/idle sessions to `.unknown` and suppresses spurious failure/finished alerts).
  - Observed in-memory waiting duration (`Waiting <1m`, `Waiting 6m`, `Waiting 1h 30m`, etc.) in attention rows.
  - Stable-width Needs Attention menu bar badge, plist-safe notification `userInfo`, and T3 Code labeling in notification settings.

## Notes

- All local monitoring remains strictly read-only. No background services are installed beyond Loom itself.
- Update metadata targets marketing version `2.2.1`, build `8`.
