# Loom Release and Distribution Guide

This document describes the production-grade direct distribution pipeline for **Loom**:

```text
macOS Keychain
├── Developer ID certificate (K9UNF256S9)
├── Sparkle EdDSA private key (ed25519)
├── Apple notarization profile (AC_PASSWORD)
└── GitHub CLI credentials (gh)
        │
        ▼
scripts/release.sh
        │
        ├── --check     (Non-destructive prerequisite preflight audit)
        │
        ├── --prepare   (Build .build/Loom.app -> Sign -> Notarize -> Staple ->
        │                Gatekeeper verify -> Package canonical ZIP ->
        │                Package & Notarize & Staple DMG ->
        │                Compute SHA-256 (ZIP + DMG) -> Generate Sparkle appcast.xml ->
        │                Stage Homebrew cask -> Pre-publish summary)
        │
        ├── --publish   (Confirm -> Push Git tag vX.Y -> Create GitHub Release ->
        │                Upload ZIP, DMG, SHA256SUMS, appcast ->
        │                Verify uploaded checksums -> Synchronize Homebrew tap ->
        │                Dispatch fresh pages.yml on main & verify live feed)
        │
        └── --resume-post-release
                        (Interrupted-release recovery: verify existing remote
                         ZIP/DMG/appcast match local SHA256SUMS.txt ->
                         Synchronize Homebrew tap -> Dispatch fresh pages.yml)
```

---

## 1. Release Architecture & Immutability Contract

Loom enforces a strict release distribution model:

> **Dual Artifact Distribution**:
> - **`Loom-X.Y.dmg`**: The human-friendly disk image container published to GitHub Releases for direct installation. Signed, notarized, and stapled with custom Finder background and geometry.
> - **`Loom-X.Y-macOS.zip`**: The canonical machine/update payload used by **Sparkle 2 appcasts** and **Homebrew Cask**.
> - **`SHA256SUMS.txt`**: Deterministic SHA-256 checksums verifying both the ZIP and DMG artifacts.
>
> Re-building or mutating a published release archive is strictly prohibited, as it invalidates SHA-256 checksums and Sparkle EdDSA signatures.

### Versioning Contract

| Component | Format | Example |
| :--- | :--- | :--- |
| **Git Tag** | `vX.Y` or `vX.Y.Z` | `v1.0` |
| **Marketing Version** (`CFBundleShortVersionString`) | `X.Y` or `X.Y.Z` | `1.0` |
| **Bundle Version** (`CFBundleVersion`) | Monotonically increasing integer | `1`, `2`, `3`, `4` |
| **Manual Install Artifact** | `Loom-X.Y.dmg` | `Loom-1.0.dmg` |
| **Update / Machine Artifact** | `Loom-X.Y-macOS.zip` | `Loom-1.0-macOS.zip` |
| **Homebrew Cask Token** | `chaiwithcode-loom` | `Casks/chaiwithcode-loom.rb` |
| **Sparkle Feed URL** | Stable HTTPS GitHub Pages | `https://chaiwithcode.github.io/Loom/appcast.xml` |

---

## 2. Security Model: Keychain-Backed Local Release

To ensure maximum security and simplicity, **sensitive signing and notarization credentials never live in GitHub repository secrets**. Production builds, signing, and notarization are performed locally on the maintainer's trusted Mac.

### Credentials Summary

| Credential | Local Storage | Tool Usage |
| :--- | :--- | :--- |
| **Developer ID Application** | macOS login Keychain | `codesign --sign "Developer ID Application: ..."` (Auto-detected) |
| **Apple Notary Credentials** | Keychain profile `AC_PASSWORD` | `xcrun notarytool submit --keychain-profile "$NOTARY_PROFILE"` |
| **Sparkle EdDSA Private Key** | macOS Keychain account `ed25519` | `generate_appcast` (Auto-extracted from Keychain) |
| **GitHub Authentication** | GitHub CLI (`gh`) | `gh release create`, `gh repo ...` |

### Keychain Verification on Release Machine

1. **Apple Developer ID Certificate**:
   Ensure your Developer ID Application certificate and private key are installed in Keychain Access (auto-detected by release scripts).

2. **Apple Notary Profile**:
   The release pipeline uses the existing Keychain profile `AC_PASSWORD` by default (configurable via `NOTARY_PROFILE`).
   Validate it anytime with:
   ```bash
   xcrun notarytool history --keychain-profile "$NOTARY_PROFILE"
   ```

3. **Authenticate GitHub CLI**:
   Ensure `gh` is authenticated with repo write permissions:
   ```bash
   gh auth status
   ```

4. **Verify Sparkle Key**:
   The private EdDSA key is managed by Sparkle CLI tools in Keychain (service `https://sparkle-project.org`, account `ed25519`). Verify with:
   ```bash
   ./scripts/release.sh --check
   ```

---

## 3. Sparkle 2 Integration & Security

Loom integrates official **Sparkle 2.10.0** via Swift Package Manager.

### Isolation & Lifecycle
- Sparkle APIs are isolated under `Loom/Update/` (`UpdateController.swift`, `CheckForUpdatesView.swift`).
- A single long-lived `@MainActor` singleton (`UpdateController.shared`) manages the `SPUStandardUpdaterController` lifecycle across the full app run.
- Update checks respect `updater.canCheckForUpdates` to prevent invalid states.

### EdDSA Keypair Management
Sparkle archive validation uses the **EdDSA (Ed25519)** algorithm.
- **Public Key**: Embedded in `Resources/Info.plist` and `scripts/build-app.sh`:
  ```xml
  <key>SUFeedURL</key>
  <string>https://chaiwithcode.github.io/Loom/appcast.xml</string>
  <key>SUPublicEDKey</key>
  <string>jFxPCf9cSvpmuEc6U4EdjWlYwMzMVlTd6M8wPlvLZsE=</string>
  ```
- **Private Key**: Kept exclusively in macOS Keychain. Never committed to Git or CI secrets.

---

## 4. Local Release Execution Workflow

The canonical entry point for all releases is `scripts/release.sh`.

### Step 1: Preflight Audit
Verify your system toolchain, Keychain credentials, and Git status:
```bash
./scripts/release.sh --check
```

### Step 2: Prepare Release
Compiles release binary, signs inside-out with Developer ID and Hardened Runtime, submits for Apple notarization, staples the ticket, packages the canonical ZIP, packages and notarizes the DMG, generates dual SHA-256 checksums, signs `appcast.xml`, and stages the Homebrew cask:
```bash
./scripts/release.sh 1.0 --prepare
```
*(For local testing without Apple notarization credentials, append `--skip-notarization`)*.

### Step 3: Dry-Run & Publish Release
Run a zero-mutation dry-run first (validates all preflight gates, signatures, stapling, archived ZIP contents, `appcast.xml`, staged cask, and prints planned commands; warns if not yet on `main`):
```bash
./scripts/release.sh 1.0 --publish --dry-run
```

Once merged to `main` with a clean working tree, publish the release. Real `--publish` **requires branch `main`**, cross-checks app/widget/pbxproj/`AppVersion.swift`/`release-package.sh`/`Resources/Info.plist` versions, validates `dist/appcast.xml`, `dist/chaiwithcode-loom.rb`, and archived ZIP contents, pushes tag `v1.0`, creates the GitHub Release, verifies remote ZIP/DMG checksums, syncs `chaiwithcode/homebrew-tap` (without modifying Loom's tracked `homebrew-tap/` copy), and dispatches a fresh `pages.yml` run on `main`:
```bash
./scripts/release.sh 1.0 --publish
```

### Interrupted-Release Recovery
If GitHub Release `v1.0` was already created but Homebrew tap sync or GitHub Pages failed afterwards, `--publish` continues to refuse duplicate releases. Use `--resume-post-release` instead — it verifies the existing remote release's ZIP, DMG, and `appcast.xml` match your local `dist/` artifacts before retrying tap sync and dispatching a fresh `pages.yml` run on `main`:
```bash
./scripts/release.sh 1.0 --resume-post-release
```

---

## 5. GitHub Workflows Architecture

Loom uses a clean, zero-secret CI/CD model:

1. **`.github/workflows/ci.yml`**:
   - Runs on `pull_request` (`main`, `develop`), `push` to `main` (not PR branches or tags), and `workflow_dispatch` with a selectable macOS runner fallback (`macos-15`, `macos-26`, `macos-15-intel`).
   - Uses a ruleset-safe docs-only fast path so documentation/website-only PRs satisfy the required `build-and-test` check on Ubuntu without consuming macOS runner capacity.
   - Do **not** attach a developer's Mac as a persistent self-hosted runner for public PRs; keep signed/notarized releases locally verified.

2. **`.github/workflows/pages.yml`**:
   - Deploys `appcast.xml` and website assets to GitHub Pages (`https://chaiwithcode.github.io/Loom/appcast.xml`).
   - Runs via `workflow_dispatch` on `main` (triggered explicitly by `scripts/release.sh` after `gh release create`) and `push` to `main` when Pages sources change. Tag-ref `release: [published]` triggers are not used because the `github-pages` environment protection policy allows only `main` and `gh-pages`.
   - Uses standard `GITHUB_TOKEN` (`permissions: pages: write`). **Zero secrets required**.
   - Downloads the appcast from the latest published release and promotional videos from `PROMO_RELEASE_TAG` (default `v2.0.0`).
   - The website links downloads through GitHub's stable latest-release URLs. Demo-video context and attribution are maintained in [`docs/DEMO_MEDIA.md`](DEMO_MEDIA.md).

---

## 6. Homebrew Tap Maintenance

### Cask Specification
The official cask token is:
```text
chaiwithcode-loom
```

### Installation Command
```bash
brew install --cask chaiwithcode/tap/chaiwithcode-loom
```

### Automated Updates
The release orchestrator stages `dist/chaiwithcode-loom.rb` and synchronizes the remote `chaiwithcode/homebrew-tap` clone during `--publish` (leaving the tracked `homebrew-tap/` directory in this repository untouched) and handles existing `update-loom-<version>` PRs idempotently:
```bash
./scripts/release.sh <version> --publish
```
Or independently via:
```bash
./scripts/update-homebrew-tap.sh <version> [sha256] --sync
```
Verify the tap after sync/merge:
```bash
brew update && brew info --cask chaiwithcode/tap/chaiwithcode-loom
```

---

## 7. Verification Tooling & Regression Checks

Loom includes automated scripts to test each phase of the distribution pipeline:

| Script | Purpose |
| :--- | :--- |
| `scripts/release.sh --check` | Preflight audit of Keychain, tools, versions, and git hygiene. |
| `scripts/fetch-sparkle-tools.sh` | Downloads and verifies pinned Sparkle CLI tools (`generate_appcast`, `generate_keys`). |
| `scripts/generate-appcast.sh` | Generates and cryptographically validates `appcast.xml` item attributes. |
| `scripts/test-sparkle-upgrade.sh` | **End-to-end upgrade test**: spins up local HTTP server, tests update discovery, verifies EdDSA signature, downloads and extracts payload, and asserts tampered payload rejection. |
| `scripts/update-homebrew-tap.sh` | Generates verified Homebrew Cask ruby file and handles tap synchronization. |
| `scripts/verify-settings.sh` | Standalone probe verifying Settings UI, General/About tabs, and Sparkle update controls. |
| `scripts/verify-menu-sizing.sh` | Standalone probe verifying native menu sizing and layout constraints. |
| `swift test` | Full test suite across providers, models, UI state, and transport isolation. |
