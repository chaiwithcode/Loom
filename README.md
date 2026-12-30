<p align="center">
  <img src="pages/assets/loom-icon-144.png" width="96" height="96" alt="Loom app icon — three strands woven into one">
</p>

<h1 align="center">Loom</h1>

<p align="center">
  <strong>Know what your AI coding agents are doing — and which ones need your attention — without switching between terminals and apps.</strong><br>
  A free, open-source, native macOS menu bar app for monitoring Codex, Claude Code, Antigravity, and T3 Code.
</p>

<p align="center">
  <a href="https://github.com/chaiwithcode/Loom/releases/latest"><img src="https://img.shields.io/github/v/release/chaiwithcode/Loom?label=release&color=3b82f6" alt="Latest GitHub release"></a>
  <a href="https://github.com/chaiwithcode/Loom/actions/workflows/ci.yml"><img src="https://github.com/chaiwithcode/Loom/actions/workflows/ci.yml/badge.svg" alt="CI status"></a>
  <img src="https://img.shields.io/badge/macOS-14%2B-111827?logo=apple&logoColor=white" alt="Requires macOS 14 or later">
  <img src="https://img.shields.io/badge/Apple%20Silicon-arm64-111827" alt="Apple Silicon arm64">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-22c55e" alt="MIT License"></a>
</p>

<p align="center">
  <a href="https://github.com/chaiwithcode/Loom/releases/latest"><strong>Download v2.5.0</strong></a>
  &nbsp;·&nbsp; <a href="#installation">Installation</a>
  &nbsp;·&nbsp; <a href="https://chaiwithcode.github.io/Loom/">Website</a>
  &nbsp;·&nbsp; <a href="docs/RELEASE_NOTES_v2.5.0.md">Release Notes</a>
</p>

<p align="center">
  <img src="pages/assets/loom-2.5-hero.png" width="880" alt="Loom v2.5.0 Sessions view captured on macOS 26 with native Liquid Glass, amber menu bar attention badge showing 6 waiting sessions, and waiting, failed, starting, working, idle, and unknown demo sessions">
  <br>
  <sub>Real Loom v2.5.0 (build 12) macOS 26 capture with illustrative demo session data. T3 Code is not included in the <code>--demo-mock</code> fixture.</sub>
</p>

## Installation

### Homebrew

```bash
brew install --cask chaiwithcode/tap/chaiwithcode-loom
```

### Direct download

Download the latest signed, notarized **Loom** disk image from [GitHub Releases](https://github.com/chaiwithcode/Loom/releases/latest), open it, and drag **Loom.app** into **Applications**.

Built-in updates are delivered securely through Sparkle (**Loom menu → Check for Updates…** or **Settings → General**).

## Why Loom?

When several AI coding agents run across Terminal, Xcode, VS Code, Cursor, or desktop apps, it is easy to lose track of which one is waiting for your confirmation, which one failed, and how much quota is left.

Loom sits quietly in your menu bar and brings local session state, attention indicators, quota windows, notifications, storage breakdowns, and desktop widgets into one place — **without controlling your agents, sending prompts, or modifying your projects.**

## Agent monitoring and attention indicators

Waiting and failed sessions surface first, followed by active, idle, and unknown sessions. Recent completed runs collapse out of the way, and you can search by repository, branch, or host app, focus the host app, reveal a workspace in Finder, or inspect **Discovery Diagnostics** when local evidence needs a closer look.

<p align="center">
  <img src="pages/assets/loom-2.5-menubar-attention.png" width="860" alt="Know when your agents need you: Loom menu bar Normal, Waiting (amber), and Failed (red illustration) states">
  <br>
  <sub>Normal and waiting states are real v2.5.0 captures. The red failed state is an illustration; see <a href="docs/DEMO_MEDIA.md">DEMO_MEDIA.md</a> for details.</sub>
</p>

- **High-contrast attention states:** Normal stays monochrome; confirmed **waiting** sessions tint **amber** and confirmed **failed** sessions tint **red** on both light and dark macOS menu bars.
- **Shape + color clarity:** Optional compact counts cap at `99+` and separate failed (`!`) from waiting (`•`) so status never relies on color alone.
- **Calm defaults:** Plays a brief single pulse only on newly confirmed transitions (suppressed on startup, repeated polling, and when **Reduce Motion** is enabled). Historical failures older than 15 minutes and generic inactivity timeouts do not hold attention badges.
- **Native Dark & Light Mode:** Liquid Glass chrome on macOS 26 with native system-material fallbacks on macOS 14 and 15.

<p align="center">
  <img src="pages/assets/loom-2.5-dark-light.png" width="860" alt="Side-by-side comparison of Loom v2.5.0 Sessions view in Dark Mode and Light Mode using illustrative demo session data">
  <br>
  <sub>Real Loom v2.5.0 captures in Dark Mode and Light Mode · illustrative demo data.</sub>
</p>

## Provider capability comparison

| Provider | Session discovery | Local quota | Optional remote quota | Storage breakdown |
| --- | :---: | :---: | :---: | :---: |
| **OpenAI Codex** | Yes | Yes | — | Yes |
| **Claude Code** | Yes | Not exposed upstream | — | Yes |
| **Google Antigravity** | Yes | Legacy Desktop builds (`--csrf_token`) | Opt-in `agy usage --json` (off by default) | Yes |
| **T3 Code** | Yes | Not exposed upstream | — | Yes |

Discovery and workspace details depend on the local evidence each tool exposes. **Unknown** means Loom does not have enough evidence to determine a session's state.

- **Antigravity Desktop 2.43+ note:** Newer Desktop builds pass their loopback token privately over stdin (`--read_host_bridge_token_from_stdin`) instead of process arguments. Loom never extracts stdin tokens, cookies, or credentials, so Desktop loopback quota is unavailable on those builds unless a legacy `--csrf_token` flag is present.
- **Optional Antigravity CLI quota:** Disabled by default to preserve local-first operation because `agy usage --json` contacts Google's remote servers using your existing CLI login. Enable it in **Settings → Providers** if you want CLI quota readings; disabling it cancels in-flight requests and clears CLI data immediately.

*Loom is an independent open-source project and is not affiliated with or endorsed by OpenAI, Anthropic, Google, or T3 Code.*

## Usage, quotas, and storage

Track observed remaining quota windows and reset times alongside read-only local storage footprints. Quota alerts notify at **15%**, **5%**, and confirmed replenishment; session attention alerts group cleanly in Notification Center and deep-link straight back to the relevant provider and session.

<p align="center">
  <img src="pages/assets/loom-2.5-usage.png" width="380" alt="Real Loom v2.5.0 Usage view showing Codex plus quota windows, live Antigravity CLI quota badge, and honest Claude Code no local quota notice">
  &nbsp;&nbsp;
  <img src="pages/assets/loom-2.5-storage.png" width="380" alt="Real Loom v2.5.0 Storage view showing aggregate local disk usage across Codex, T3 Code, Antigravity, and Claude Code without filesystem paths">
  <br>
  <sub>Left: live redacted Usage capture with opt-in Antigravity <code>CLI</code> quota enabled. Right: live aggregate Storage capture across all four providers (no filesystem paths shown).</sub>
</p>

Configure menu bar behavior, provider ordering, opt-in CLI quota, refresh cadence, notifications, storage scans, and privacy inside **Settings** (`⌘,`):

<p align="center">
  <img src="pages/assets/loom-2.5-settings.png" width="840" alt="Loom v2.5.0 Settings General and Providers tabs showing Menu Bar attention toggles, all four monitored providers, and the opt-in Allow Antigravity CLI quota toggle">
  <br>
  <sub>Loom v2.5.0 Settings in <code>--demo-mock</code> (T3 Code appears honestly as Not registered outside live discovery).</sub>
</p>

## Desktop widgets

Glance at sessions, quotas, and overview metrics on your desktop or in Notification Center with three native WidgetKit widgets: **Sessions**, **Quotas**, and **Overview**. Widgets support deep links into Loom (`loom://open`, `loom://quotas`, `loom://provider/<id>`) and clearly label cached readings as **Saved data**.

<p align="center">
  <img src="docs/widget-showcase.png" width="860" alt="Loom desktop widget showcase showing Overview medium, Sessions small, and Quotas large widgets rendered from LoomWidget SwiftUI views with illustrative demo data">
  <br>
  <sub>Rendered from <code>LoomWidget</code> SwiftUI views · illustrative, privacy-safe demo data. See <a href="docs/WIDGETS.md">widget setup &amp; troubleshooting</a>.</sub>
</p>

## Privacy and local-first behavior

- **No account or backend:** Loom does not phone home, sync to the cloud, or collect analytics.
- **Read-only monitoring:** It observes local processes and provider metadata — it never sends prompts, approves commands, or edits your repositories.
- **Path privacy:** Enable **Hide project paths** in Settings (or the header eye toggle) to mask paths, branches, and raw path evidence across the UI, copied details, widgets, and notifications.
- **Optional remote access:** The only remote provider call is opt-in **Antigravity CLI quota** (`agy usage --json`), which is **disabled by default** and clearly labeled in Settings and Usage.

Read [SECURITY.md](SECURITY.md) and the [architecture overview](docs/ARCHITECTURE.md) for details.

## System requirements

- **macOS 14.0 (Sonoma) or later** (macOS 26 Tahoe recommended for native Liquid Glass; native system materials used on macOS 14 and 15)
- **Apple Silicon (`arm64`)**
- One or more supported coding tools installed separately (Codex, Claude Code, Antigravity, or T3 Code)

## Build instructions

Building from source requires **macOS 14+** and **Swift 5.9+ / Xcode 15+** (use **Xcode 26+ / Swift 6.2+** SDK with `--build-system native` to enable macOS 26 Liquid Glass).

```bash
bash scripts/build-app.sh
open .build/Loom.app
```

This creates an ad-hoc signed local app bundle, not a Developer ID-notarized release download. You can also open `Loom.xcodeproj`, select the **Loom** scheme and **My Mac**, and press **⌘R**.

Run the portable test suite with `swift test`.

<details>
<summary>Preview with built-in demo fixtures</summary>

Launch one scenario at a time after building (demo flags do not run on normal launches; note that `--demo-mock` currently includes Codex, Claude Code, and Antigravity, without T3 Code or CLI quota source labels):

```bash
open -n .build/Loom.app --args --demo-mock
open -n .build/Loom.app --args --demo-mock --show-settings
open -n .build/Loom.app --args --demo-empty
open -n .build/Loom.app --args --demo-failure
```

Preview quota notification scenarios (each fires after 3 seconds and requires macOS notification permission):

```bash
open -n .build/Loom.app --args --demo-mock --demo-alert codex-warning
open -n .build/Loom.app --args --demo-mock --demo-alert codex-critical
open -n .build/Loom.app --args --demo-mock --demo-alert codex-reset
open -n .build/Loom.app --args --demo-mock --demo-alert antigravity-warning
open -n .build/Loom.app --args --demo-mock --demo-alert antigravity-critical
open -n .build/Loom.app --args --demo-mock --demo-alert antigravity-reset
```

</details>

## Documentation and contributing

- [Release Notes (v2.5.0)](docs/RELEASE_NOTES_v2.5.0.md) &nbsp;·&nbsp; [Changelog](CHANGELOG.md)
- [Architecture](docs/ARCHITECTURE.md) &nbsp;·&nbsp; [Interface & Storage](docs/INTERFACE_AND_STORAGE.md) &nbsp;·&nbsp; [Widgets](docs/WIDGETS.md)
- [Product Direction](docs/PRODUCT.md) &nbsp;·&nbsp; [Releasing](docs/RELEASING.md) &nbsp;·&nbsp; [Security](SECURITY.md)
- [Demo Media & Attribution](docs/DEMO_MEDIA.md) &nbsp;·&nbsp; [Provider Assets](docs/provider-assets.md) &nbsp;·&nbsp; [Branding](BRANDING.md)
- [Contributing Guide](CONTRIBUTING.md)

## License

Created by [Deepak Sharma](https://github.com/chaiwithcode). Loom's source code and documentation are licensed under the [MIT License](LICENSE). Promotional media and third-party provider icons retain their respective terms; see [DEMO_MEDIA.md](docs/DEMO_MEDIA.md) and [provider-assets.md](docs/provider-assets.md).
