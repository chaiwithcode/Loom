# Architecture

## System Overview & Layers

Loom is architected as a lightweight, local-only macOS application built with Swift 5.9+, SwiftUI, and native AppKit/UserNotifications frameworks. It monitors autonomous and interactive AI coding agents across four decoupled architectural layers:

```text
+-----------------------------------------------------------------------------------+
|                                UI & PRESENTATION LAYER                            |
|  - AppKit: StatusItemController (4 MenuBarStatusMode options), DockController     |
|            NotificationDeepLinkResolver (Routes to popover or AppKit windows)     |
|  - SwiftUI: MenuBarRootView (Liquid Glass Container, Segmented Navigation)        |
|             SessionFilterBar, SessionRowView (waiting age), SessionActionsView    |
|             DiagnosticsDisclosureView, UsageBarView, SettingsView (7 tabs)        |
+-----------------------------------------------------------------------------------+
                                         ▲
                                         │ Single onMonitoringEvent Stream
+-----------------------------------------------------------------------------------+
|                                NOTIFICATION LAYER                                 |
|  - Coordinator: NotificationCoordinator (UNUserNotificationCenter Delivery)       |
|  - Policy: NotificationPolicy (Deduplication, Privacy Sanitization, Preferences)  |
|  - Evaluators: QuotaThresholdEvaluator, SessionTransitionDetector (shared w/Store)|
|  - Events: MonitoringEvent (Typed Quota & Transition Payloads)                    |
|  - History: NotificationHistoryStore (Cap=50, Metadata-Only Persisted Audit Log)  |
+-----------------------------------------------------------------------------------+
                                         ▲
                                         │ Event Emission (non-demo only)
+-----------------------------------------------------------------------------------+
|                                    CORE LAYER                                     |
|  - Store: SessionStore (Dual-Cadence Polling, Wake Sweep, Single Detector Owner)  |
|  - Discovery: SharedProcessSnapshotCache (1.5s TTL + in-flight coalescing)        |
|               ProcessTableSnapshot, ProcessTreeScanner (libproc + KERN_PROCARGS2) |
|               ProcessTree, WorkspaceResolver, SessionCorrelationEngine            |
|               SharedCLIDiscoveryCache, SessionLifecycleReconciler                 |
|  - Models: AgentSession, AgentProcess, AgentUsage, ProviderAvailability,          |
|            WorkspaceKey, ProviderDiscoveryDiagnostics                             |
|  - Storage: StorageScanner (Non-blocking, Capped Local Directory Measurement)     |
|  - Config: LoomSettings, SharedAppGroup (App Group Defaults & Widget Snapshot)    |
+-----------------------------------------------------------------------------------+
                                         ▲
                                         │ Provider Protocols
+-----------------------------------------------------------------------------------+
|                                  PROVIDERS LAYER                                  |
|  - T3CodeProvider (server-runtime.json + loopback HTTP + WAL-visible SQLite)      |
|  - CodexProvider (CLI Process Tree, Git Metadata, stdio App-Server IPC, WAL DB)   |
|  - ClaudeProvider (CLI Process Tree, libproc Open-FD Transcripts, Workspace Key)  |
|  - AntigravityProvider (Language Server / agy*, WAL-visible SQLite, Loopback TLS) |
|  - MockAgentProvider (Fixture Scenarios: mock, empty, failure)                    |
+-----------------------------------------------------------------------------------+
```

### Module Boundaries

- **`LoomCore` Target**: Encapsulates models (including `WorkspaceKey`), discovery engines (`ProcessTableSnapshot`, `SharedProcessSnapshotCache`, `ProcessTreeScanner`), lifecycle reconciliation, storage scanning, notification evaluation core, and provider adapters. Has zero third-party package dependencies.
- **`Loom` Executable Target**: Integrates the SwiftUI views, AppKit status item coordination, `UNUserNotificationCenter` desktop notification delivery, AppKit Settings/Deep-link windows, and official Sparkle 2 for signed local updates.
- **`LoomWidget` Extension Target**: Standalone WidgetKit extension reading shared cached snapshots from `SharedAppGroup` to render desktop and Notification Center widgets without launching the main application process.

---

## Data Flow & Shared Snapshot Polling Architecture

```text
                                [ OS Process Table ]
                                         │
                   +---------------------+---------------------+
                   │                                           │
         (Fast ~5s Liveness)                        (Slow ~30–300s Quota/IPC)
                   │                                           │
     SharedProcessSnapshotCache (1.5s TTL)          Provider Quota Fetcher
     - libproc proc_listallpids + PROC_PIDTBSDINFO  - Codex stdio JSON-RPC
     - PROC_PIDVNODEPATHINFO for candidate CWDs     - Antigravity Loopback HTTPS
     - sysctl KERN_PROCARGS2 (candidates+ancestors) - Claude/T3 Code unsupported
     - At most 1 /bin/ps fallback (LC_ALL=C)
                   │                                           │
                   ▼                                           ▼
  WorkspaceKey & SessionCorrelationEngine           Usage Snapshot Parser
  - Provider-specific discovery & tree collapse                │
  - T3 child attribution (no double counting)                  │
                   │                                           │
                   +---------------------+---------------------+
                                         │
                                         ▼
                           SessionLifecycleReconciler
                   - Keyed by providerQualifiedId
                   - Restart correlation guards (synthetic IDs & startedAt)
                   - Provider errors preserve state (no false .finished)
                                         │
                                         ▼
                                   SessionStore
                   - Single owner of SessionTransitionDetector &
                     QuotaThresholdEvaluator (wired from NotificationCoordinator)
                   - Widget snapshot skips reload when content is unchanged
                                         │
                   +---------------------+---------------------+
                   │                                           │
                   ▼                                           ▼
          store.onMonitoringEvent                      SwiftUI View Models
          (non-demo fixtures only)                     - MenuBarRootView
                   │                                   - SessionFilterBar
                   ▼                                   - SessionRowView
          NotificationCoordinator                      - UsageBarView
          - NotificationPolicy                                 │
          - UNUserNotificationCenter                           ▼
          - NotificationDeepLinkResolver               StatusItemController
          - NotificationHistoryStore (cap=50)          - iconOnly
                                                       - activeSessionCount
                                                       - needsAttentionCount
                                                       - lowestQuota
```

### 1. Separate Polling Cadences

Loom separates lightweight session monitoring from expensive usage/quota querying:
- **Fast Liveness Sweep (~5s)**:
  - Shares a single `ProcessTableSnapshot` per cycle via `SharedProcessSnapshotCache` (1.5s TTL + `inFlightTask` coalescing).
  - Resolves candidate CWDs (`PROC_PIDVNODEPATHINFO`), candidate/ancestor command lines (`KERN_PROCARGS2`), and Claude open transcript FDs (`PROC_PIDLISTFDS` + `PROC_PIDFDVNODEPATHINFO`) directly via libproc—zero `/bin/ps` or `lsof` spawns in the default path.
  - Falls back at most once to `/bin/ps -ax -o pid=,ppid=,lstart=,command=` with `LC_ALL=C` if libproc returns empty.
- **Slow Quota Polling (~30–300s, Configurable)**:
  - Communicates with provider daemon interfaces (Codex `stdio` app-server, Antigravity loopback HTTPS endpoint).
  - Parses rate-limit windows, remaining percentages, and reset deadlines.
  - Keeps quota querying bounded, cancellable, and non-blocking to preserve main thread responsiveness.
- **Wake Sweep**:
  - `SessionStore` listens for `NSWorkspace.didWakeNotification`.
  - Upon system wake, Loom immediately schedules an out-of-band refresh to clear stale sleep state.

---

## Notification Subsystem Architecture

`LoomApp.init()` passes `NotificationCoordinator.shared.transitionDetector` and `quotaEvaluator` directly into `SessionStore`. `SessionStore` evaluates transitions and quota thresholds exactly once (guarded by `!fixture.isDemo`) and emits typed `MonitoringEvent` values through `store.onMonitoringEvent`. `NotificationCoordinator` no longer runs a duplicate `withObservationTracking` evaluation loop; its observer only checks the one-shot GitHub star reminder and stops once `hasSentGitHubStarNotification == true`.

### Truthful Event Evaluation Rules

1. **Thresholds Represent Remaining Quota**: 15% and 5% alerts trigger when remaining quota falls below the threshold, not when 15% has been consumed.
2. **Window Identity Guard**: Deduplication is scoped to the provider's active quota window. A new window ID resets the deduplication state, enabling threshold alerts for the next cycle.
3. **No Countdown-Only Resets**: Quota replenishment is emitted *only* when a fresh observation confirms quota recovery to ~95%+ across a known reset boundary in a new window.
4. **No Initial Launch Alert Storm**: When Loom launches or wakes, existing running sessions seed the detector baseline without dispatching notifications.
5. **Inactivity Does Not Mean Waiting**: Inactivity timeouts never trigger a "Needs Input" notification. Waiting notifications require verifiable provider evidence.
6. **Provider Failure & Disable Isolation**: If a provider fails discovery or is cancelled, active sessions do not generate `Finished` alerts. Disabling a provider calls `transitionDetector.removeProvider(_:)` so no false `Finished` notification fires.
7. **Deep Linking**: `NotificationDeepLinkResolver` routes clicked notifications to the popover or appropriate AppKit windows (`Settings`, etc.).

---

## Liquid Glass UI & AppKit Status Bar Hierarchy

Loom adopts Apple's Liquid Glass visual language for macOS 26+ while providing material fallbacks on macOS 14/15:

- **`MenuBarRootView`**: Segmented navigation (`Sessions`, `Usage`, `Storage`), provider pills (`All` + per-provider), `SessionFilterBar`, and `DiagnosticsDisclosureView` (accessible in both single-provider and collapsed `"All"` mode).
- **`SessionRowView`**: Shows waiting age (`Waiting <1m` / `Waiting 5m` / etc.) derived from `ProviderSnapshot.waitingObservedSince`, expandable process tree, and privacy-safe discovery evidence allowlist (`LoomSettings.safeDiscoveryEvidence`).
- **`StatusItemController` (AppKit Bridge)**: Supports all 4 `MenuBarStatusMode` cases (`iconOnly`, `activeSessionCount`, `needsAttentionCount`, `lowestQuota`).

---

## Provider Registration & Lifecycle Contracts

In standard launch mode (`DemoFixture.standard`), Loom registers all four production providers:
1. **`T3CodeProvider`**: Reads `server-runtime.json` (verifying T3 executable and `startedAt` against PID reuse), probes loopback HTTP(S) origins only (`127.0.0.1`, `localhost`, `::1`), falls back to WAL-visible read-only `statev2.sqlite` (prod & `dev/userdata`), enforces provider compatibility when matching T3-orchestrated child CLIs, and excludes home directory paths via `WorkspaceKey`.
2. **`CodexProvider`**: Inspects local CLI processes via `SharedProcessSnapshotCache`, filters node/deno/bun wrappers and infrastructure subcommands (`app-server`, `exec-server`, `daemon`, `server`, `mcp`, `mcp-server`), opens `state_*.sqlite` directly with `mode=ro` and busy timeout (no `immutable=1` on live WAL DBs), resolves Git metadata, and fetches usage via stdio app-server IPC.
3. **`ClaudeProvider`**: Discovers running `claude` CLI processes, inspects open transcript FDs via libproc (`PROC_PIDLISTFDS` + `PROC_PIDFDVNODEPATHINFO`), enforces strict `.claude`/`claude-code` transcript path matching and `startedAt` correlation, and marks quota monitoring as unsupported.
4. **`AntigravityProvider`**: Uses a single process snapshot for liveness & discovery, excludes T3-orchestrated child PIDs, isolates multi-session DB records (no shared `runningProcesses.first?.pid`), queries `conversation_summaries.db` directly read-only with WAL visibility and `PRAGMA table_info` schema probing (never performing non-atomic DB+WAL temp copies), matches `agy` and `agy_*` (e.g. `agy_acp_server.par`), rejects Electron helpers & unrelated `language_server` binaries, and connects to loopback HTTPS endpoints with ephemeral tokens.

### Health vs Session Lifecycle Separation

- **Provider Availability** (`ProviderAvailability`): `.available`, `.degraded`, `.unavailable`, `.error`, `.unknown`. `metadataStatus == .unavailable` surfaces warnings in `ProviderSnapshot.hasWarning` and widget health.
- **Session Lifecycle** (`AgentState`): `.starting`, `.working`, `.waiting`, `.idle`, `.finished`, `.failed`, `.unknown`.

---

## Local-Only Security & Privacy Invariants

- **Read-Only Process Inspection**: Loom never executes `kill`, `SIGTERM`, or interactive shell commands against monitored agents.
- **No Temp DB+WAL Copies**: Live SQLite stores are opened directly read-only (`mode=ro`) with busy timeout so WAL writes stay visible without copying user databases.
- **Loopback Origin Validation**: T3 Code HTTP calls strictly require `http`/`https` schemes targeting `127.0.0.1`, `localhost`, or `::1`.
- **No Cloud Synchronization**: All monitoring, quota tracking, storage analysis, and notification evaluation occurs locally.
- **Path Concealment (`hideProjectPaths`)**: Masks filesystem paths in UI, tooltips, logs, copied metadata, and notifications. Discovery evidence retains only allowlisted non-path lifecycle entries (`Surface:`, `State:`, `Model:`, `Tokens:`, `Orchestrated child CLIs:`).
- **Ephemeral Token Handling**: Loopback communication tokens for Antigravity remain in memory only.
- **Metadata-Only Notification History**: `NotificationHistoryStore` persists event metadata only (capped at 50 records), never notification copy, paths, or transcripts.
