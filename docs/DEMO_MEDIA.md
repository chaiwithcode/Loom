# Loom demo media & screenshots

This document tracks the provenance, privacy review, and limitations of Loom's README, website, and promotional media.

## Current v2.5.0 (build 12) assets

All v2.5.0 visual assets in `pages/assets/` and refreshed assets in `docs/` were captured on macOS `26.7.5` (`arm64`) using the installed Developer ID-signed `/Applications/Loom.app` `v2.5.0` (build `12`), except where explicitly noted as rendered widgets or exact-geometry illustrations.

| Asset | Source | Data shown | Notes |
| --- | --- | --- | --- |
| `pages/assets/loom-icon-144.png` | Derivative of untouched `Resources/LoomIconMaster.png` | Brand icon | `288×288` Retina copy for fast README loading |
| `pages/assets/loom-2.5-hero.png` | Installed `Loom.app --demo-mock` + real amber menu bar chip | Synthetic demo sessions | Prominent Loom branding, single amber badge above popover, concise `Demo session data shown` caption; T3 Code absent from `--demo-mock` |
| `pages/assets/loom-2.5-sessions-dark.png` | Installed `Loom.app --demo-mock` (Dark Mode) | Synthetic demo sessions | Codex tab selected (9 visible rows covering Waiting, Failed, Starting, Working, Idle, Unknown) |
| `pages/assets/loom-2.5-sessions-light.png` | Installed `Loom.app --demo-mock` (Light Mode over built-in bright macOS `Silver.png` wallpaper) | Synthetic demo sessions | Original wallpaper (`Tahoe_Dynamic_Day.heic`) and Dark Mode restored immediately after capture |
| `pages/assets/loom-2.5-dark-light.png` | Composite of the Dark and bright-wallpaper Light Sessions captures | Synthetic demo sessions | Side-by-side Dark and Light Mode comparison with crisp visual separation |
| `pages/assets/loom-2.5-usage.png` | Installed `Loom.app` (live, `hideProjectPaths = 1`) | Live redacted quota | Shows Codex `plus`, opt-in Antigravity `CLI` quota, and Claude Code `No local quota`; zero personal paths or account identifiers |
| `pages/assets/loom-2.5-storage.png` | Installed `Loom.app` (live, aggregate only) | Real local disk totals | Shows all four providers (Codex, T3 Code, Antigravity, Claude Code) with zero filesystem paths |
| `pages/assets/loom-2.5-menubar-attention.png` | Normal & waiting: real v2.5.0 captures. Failed (red): exact-geometry illustration | User-facing summary | Heading: *Know when your agents need you.* Red state is rendered from `LoomIcon.draw` geometry and `LoomIcon.attentionColor` (`>= 3.86:1` amber, `>= 4.11:1` red on light `#F2F4F7` and dark menu bars) — not live macOS badge output |
| `pages/assets/loom-2.5-settings.png` | Installed `Loom.app --demo-mock` Settings | Demo provider state | Shows `General → Menu Bar` toggles and `Providers → Allow Antigravity CLI quota (agy usage)` (note: screenshot shows user's existing opt-in enabled; default is off) |
| `pages/assets/loom-2.5-promo-landscape.png` | Composite of real Sessions, Usage, and amber chip | Demo sessions + live quota | `1600×900` landscape promo for X, Reddit, and `og:image`; concise `Demo session data shown` caption |
| `docs/widget-showcase.png` | `LoomWidget` SwiftUI views rendered at 2× Retina | Synthetic demo data | Fixes legacy `"1 need attention"` grammar bug to `"1 needs attention"`. T3 Code absent from demo snapshot |
| `docs/social-preview.png` | Composite of `LoomIconMaster.png` + real Sessions capture | Synthetic demo sessions | `1280×640` GitHub repository social preview with discreet `Demo session data shown` caption |

### Known demo-fixture limitations

- **Compact Sessions & header width:** With all three demo providers enabled, `--demo-mock` has 3 active + 3 attention sessions per provider (`9 active · 9 need attention`), which truncates to `9 active · 9 need att...` inside the 400pt popover header. Selecting the **Codex** pill shows 9 visible rows covering all 6 states (Waiting, Failed, Starting, Working, Idle, Unknown). Turning off **Include recent sessions** in Settings hides **Failed** sessions as well as Finished ones, so it is intentionally left enabled to preserve the representative state mix.
- **T3 Code** is not registered inside `MockAgentProvider.createDefaultProviders()` (`--demo-mock`), so live T3 Code appears in the real Storage capture and Settings provider list (`Not registered`), not in demo Sessions or Widgets.
- **Antigravity CLI quota (`CLI` badge)** is not populated by `--demo-mock`; `pages/assets/loom-2.5-usage.png` therefore uses a real, privacy-safe live capture.
- **Red failed menu bar badge** cannot be emitted by `--demo-mock` after launch because mock `.failed` sessions start at `-900s`, `-1100s`, and `-1400s` (exceeding the 15-minute `900s` active failure retention window in `MenuBarAttentionState`).
- **Menu bar contrast reference:** Non-template `LoomIcon.attentionColor` values were chosen for `>= 3.86:1` (amber) and `>= 4.11:1` (red) contrast on both light (`#F2F4F7`: amber `(0.76, 0.36, 0.00)`, red `(0.78, 0.12, 0.14)`) and dark (`amber (1.00, 0.62, 0.04)`, `red (1.00, 0.27, 0.23)`) macOS menu bars.

## Legacy Loom 2.0 trailer & historical captures

The historical [Loom 2.0 trailer](loom-2.0-trailer.mp4), [poster](loom-2.0-poster.png), [notification capture](loom-2.0-notifications.png), [English caption track](loom-2.0-captions.vtt), and `loom-2.0-desktop-*.png` / `loom-2.0-window-*.png` / `menu-navigation-*.png` assets are retained in `docs/` for historical documentation and website video playback compatibility. They reflect the v2.0.0 interface and are clearly labeled wherever still linked.

## Previewing notification examples

After building the app, run one scenario at a time:

```bash
open -n .build/Loom.app --args --demo-mock --demo-alert codex-warning
open -n .build/Loom.app --args --demo-mock --demo-alert codex-critical
open -n .build/Loom.app --args --demo-mock --demo-alert codex-reset
open -n .build/Loom.app --args --demo-mock --demo-alert antigravity-warning
open -n .build/Loom.app --args --demo-mock --demo-alert antigravity-critical
open -n .build/Loom.app --args --demo-mock --demo-alert antigravity-reset
```

Each demo alert is delayed by three seconds and requires macOS notification authorization. The scenarios only resolve with `--demo-mock`; normal production launches do not generate demo alerts.

## Attribution

- “Cipher” (used in the historical 2.0 trailer) by Kevin MacLeod ([incompetech.com](https://incompetech.com)), licensed under [Creative Commons Attribution 3.0 Unported](https://creativecommons.org/licenses/by/3.0/). Source recording: [Wikimedia Commons](https://commons.wikimedia.org/wiki/File:Cipher_(ISRC_USUAN1100844).oga). ISRC: USUAN1100844.
- MacBook Pro photo mockup (used in the historical 2.0 poster): [Plinth, Front / Silver](https://plinthmockups.com/?scene=macbook-11-silver). Commercial exports permitted without credit; blank scene not redistributed.
- Notification banners (`docs/loom-2.0-notifications.png`): genuine macOS captures from 24 October 2026 using explicit demo scenarios; illustrative values.
