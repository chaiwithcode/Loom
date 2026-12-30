#!/usr/bin/env bash
set -euo pipefail

# Loom — Automated Release Pipeline Verification Probe
# Asserts structural invariants across release scripts without requiring Apple notarization credentials.

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT_DIR}"

PASS_COUNT=0
FAIL_COUNT=0

check() {
    local desc="$1"
    local condition="$2"
    echo -n "Checking ${desc}... "
    if eval "${condition}"; then
        echo "[PASS]"
        PASS_COUNT=$((PASS_COUNT + 1))
    else
        echo "[FAIL]"
        FAIL_COUNT=$((FAIL_COUNT + 1))
    fi
}

echo "=========================================================="
echo "Loom Release Pipeline Structural Verification"
echo "=========================================================="

# 1. Syntax validations
check "release.sh syntax" "bash -n scripts/release.sh"
check "release-package.sh syntax" "bash -n scripts/release-package.sh"
check "build-app.sh syntax" "bash -n scripts/build-app.sh"
check "package-dmg.sh syntax" "bash -n scripts/package-dmg.sh"
check "update-homebrew-tap.sh syntax" "bash -n scripts/update-homebrew-tap.sh"
check "generate-appcast.sh syntax" "bash -n scripts/generate-appcast.sh"
check "verify-pages-staging.sh syntax" "bash -n scripts/verify-pages-staging.sh"

# 2. Release Packager pipeline invariants
check "release.sh preflight counters avoid set-e postincrement"     "! grep -Eq '\\(\\((pass_count|warn_count|fail_count|attempt)\+\+\)\\)' scripts/release.sh && grep -q 'pass_count=\$((pass_count + 1))' scripts/release.sh"
check "publish readiness gate runs before release mutations" \
    "[[ \$(grep -c 'public_release_preflight' scripts/release.sh) -eq 2 ]] && grep -q -- '--verify-tag' scripts/release.sh && ! grep -q -- '--clobber' scripts/release.sh"
check "GitHub release commands target chaiwithcode/Loom explicitly" \
    "awk '/gh release (view|create|upload|edit)/ { if (\$0 ~ /--repo chaiwithcode\/Loom/) next; if (\$0 ~ /gh release create/) { pending=3; next } bad=1 } pending > 0 { if (\$0 ~ /--repo chaiwithcode\/Loom/) pending=0; else pending-- } END { exit bad || pending }' scripts/release.sh"
check "release-package calls package-dmg.sh" \
    "grep -q 'scripts/package-dmg.sh' scripts/release-package.sh"

check "release-package defines CANONICAL_DMG" \
    "grep -q 'CANONICAL_DMG=' scripts/release-package.sh"

check "release-package notarizes DMG" \
    "grep -q 'xcrun notarytool submit \"\${CANONICAL_DMG}\"' scripts/release-package.sh"

check "release-package staples DMG" \
    "grep -q 'xcrun stapler staple \"\${CANONICAL_DMG}\"' scripts/release-package.sh"

check "release-package validates stapled DMG" \
    "grep -q 'xcrun stapler validate \"\${CANONICAL_DMG}\"' scripts/release-package.sh"

check "release-package writes dual SHA256SUMS (ZIP and DMG)" \
    "grep -B 5 'SUMS_FILE' scripts/release-package.sh | grep -q 'Loom-.*macOS\.zip' && grep -B 5 'SUMS_FILE' scripts/release-package.sh | grep -q 'Loom-.*\.dmg'"

check "release-package preserves ZIP for Homebrew tap sync" \
    "grep -q 'scripts/update-homebrew-tap.sh.*ZIP_SHA' scripts/release-package.sh"
check "build-app asserts arm64 for app and widget" \
    "grep -q 'lipo -archs' scripts/build-app.sh && grep -q 'assert_arm64_binary \"\${MACOS_DIR}/Loom\"' scripts/build-app.sh && grep -q 'assert_arm64_binary \"\${WIDGET_APPEX}/Contents/MacOS/LoomWidgetExtension\"' scripts/build-app.sh"
check "build-app verifies embedded widget version parity" \
    "grep -q 'WIDGET_SHORT_VER.*APP_SHORT_VER' scripts/build-app.sh && grep -q 'WIDGET_BUILD_VER.*APP_BUILD_VER' scripts/build-app.sh"
check "build-app forces native build system and checks linked SDK via vtool" \
    "grep -q -- '--build-system native' scripts/build-app.sh && grep -q 'assert_macos_sdk_version \"\${MACOS_DIR}/Loom\"' scripts/build-app.sh && grep -q 'assert_macos_sdk_version \"\${WIDGET_APPEX}/Contents/MacOS/LoomWidgetExtension\"' scripts/build-app.sh"
check "release-package verifies linked SDK via vtool without hardcoding 27.2" \
    "grep -q 'xcrun vtool -show-build' scripts/release-package.sh && grep -q -- '-lt 26' scripts/release-package.sh && ! grep -q '27\.2' scripts/release-package.sh"
check "release.sh verifies archived app minos 14.0 and linked SDK >= 26" \
    "grep -q 'xcrun vtool -show-build' scripts/release.sh && grep -q 'minos_ver' scripts/release.sh && grep -q -- '-lt 26' scripts/release.sh && ! grep -q '27\.2' scripts/release.sh"
check "release-package refuses to overwrite a canonical ZIP" \
    "grep -q 'Canonical ZIP already exists' scripts/release-package.sh"
check "release-package refuses to overwrite a canonical DMG" \
    "grep -q 'Canonical DMG already exists' scripts/release-package.sh"
check "release-package normalizes canonical ZIP permissions" \
    "grep -q 'chmod 0644 \"\${CANONICAL_ZIP}\"' scripts/release-package.sh"
check "Homebrew sync requires explicit --sync, not token presence" \
    "grep -q '^SYNC_TAP=0' scripts/update-homebrew-tap.sh && awk '/^if \\[\\[.*SYNC_TAP/ { if (\$0 ~ /HOMEBREW_TAP_TOKEN/) bad=1 } END { exit bad }' scripts/update-homebrew-tap.sh"
check "Homebrew sync never writes tracked homebrew-tap Cask" \
    "! grep -q 'homebrew-tap/Casks/chaiwithcode-loom.rb' scripts/update-homebrew-tap.sh && ! grep -q 'LOCAL_REPO_TAP.*/Casks/chaiwithcode-loom.rb' scripts/update-homebrew-tap.sh"
check "Homebrew sync checks existing PR before gh pr create" \
    "grep -q 'gh pr list --repo' scripts/update-homebrew-tap.sh"

# 3. Release orchestrator prepare & publish invariants
check "release.sh prepare requires both ZIP and DMG" \
    "grep -q '! -f \"\${canonical_zip}\" || ! -f \"\${canonical_dmg}\"' scripts/release.sh"

check "release.sh publish requires both ZIP and DMG" \
    "grep -q 'Required: \${canonical_zip}, \${canonical_dmg}' scripts/release.sh"

check "release.sh publish verifies both ZIP and DMG checksums" \
    "grep -q 'expected_zip_sha=' scripts/release.sh && grep -q 'expected_dmg_sha=' scripts/release.sh"

check "release.sh publish includes DMG in release_assets" \
    "grep -q 'release_assets=(\"\${canonical_zip}\" \"\${canonical_dmg}\"' scripts/release.sh"

check "release.sh publish verifies both uploaded ZIP and DMG" \
    "grep -q 'zip_download_url=' scripts/release.sh && grep -q 'dmg_download_url=' scripts/release.sh"

check "release.sh publish passes ZIP SHA to Homebrew tap" \
    "grep -q 'update-homebrew-tap.sh.*computed_zip_sha' scripts/release.sh"
check "release.sh supports --dry-run and --resume-post-release" \
    "grep -q -- '--dry-run)' scripts/release.sh && grep -q -- '--resume-post-release' scripts/release.sh"
check "release.sh removes stale existing-release attach message" \
    "! grep -q 'canonical assets will be published/attached' scripts/release.sh"
check "release.sh prepare runs pipeline and pages verification" \
    "grep -q 'scripts/verify-release-pipeline.sh' scripts/release.sh && grep -q 'scripts/verify-pages-staging.sh' scripts/release.sh"
check "release.sh dispatches fresh pages.yml run on main" \
    "grep -q 'gh workflow run \"\${pages_workflow}\" --repo chaiwithcode/Loom --ref main' scripts/release.sh && ! grep -q 'Detected running Pages workflow' scripts/release.sh"

# 4. Mock checksum generation and verification logic
TEST_TMP="$(mktemp -d "${TMPDIR:-/tmp}/loom-pipeline-probe.XXXXXX")"
trap 'rm -rf "${TEST_TMP}"' EXIT INT TERM

echo "mock zip content" > "${TEST_TMP}/Loom-9.9-macOS.zip"
echo "mock dmg content" > "${TEST_TMP}/Loom-9.9.dmg"

MOCK_ZIP_SHA="$(shasum -a 256 "${TEST_TMP}/Loom-9.9-macOS.zip" | awk '{print $1}')"
MOCK_DMG_SHA="$(shasum -a 256 "${TEST_TMP}/Loom-9.9.dmg" | awk '{print $1}')"

{
    echo "${MOCK_ZIP_SHA}  Loom-9.9-macOS.zip"
    echo "${MOCK_DMG_SHA}  Loom-9.9.dmg"
} > "${TEST_TMP}/SHA256SUMS.txt"

check "dual SHA256SUMS format matches ZIP entry" \
    "[[ \$(grep 'Loom-9.9-macOS.zip' \"${TEST_TMP}/SHA256SUMS.txt\" | awk '{print \$1}') == \"${MOCK_ZIP_SHA}\" ]]"

check "dual SHA256SUMS format matches DMG entry" \
    "[[ \$(grep 'Loom-9.9.dmg' \"${TEST_TMP}/SHA256SUMS.txt\" | awk '{print \$1}') == \"${MOCK_DMG_SHA}\" ]]"

check "dual SHA256SUMS validates via shasum -c" \
    "(cd \"${TEST_TMP}\" && shasum -a 256 -c SHA256SUMS.txt >/dev/null 2>&1)"

# 4. Run the real --check path with mocked tools to prove counters reach the summary under set -e.
CHECK_FIXTURE="${TEST_TMP}/check-fixture"
CHECK_BIN="${TEST_TMP}/check-bin"
mkdir -p "${CHECK_FIXTURE}/scripts" "${CHECK_FIXTURE}/Resources" "${CHECK_BIN}"
cp scripts/release.sh "${CHECK_FIXTURE}/scripts/release.sh"
cp scripts/build-app.sh "${CHECK_FIXTURE}/scripts/build-app.sh"
cp Resources/Info.plist "${CHECK_FIXTURE}/Resources/Info.plist"
cat > "${CHECK_FIXTURE}/scripts/fetch-sparkle-tools.sh" <<'MOCK'
#!/bin/sh
printf '%s/mock-bin\n' "$(cd "$(dirname "$0")/.." && pwd)"
MOCK
chmod +x "${CHECK_FIXTURE}/scripts/fetch-sparkle-tools.sh"
mkdir -p "${CHECK_FIXTURE}/mock-bin"
cat > "${CHECK_FIXTURE}/mock-bin/generate_keys" <<'MOCK'
#!/bin/sh
printf 'jFxPCf9cSvpmuEc6U4EdjWlYwMzMVlTd6M8wPlvLZsE=\n'
MOCK
chmod +x "${CHECK_FIXTURE}/mock-bin/generate_keys"
cat > "${CHECK_BIN}/security" <<'MOCK'
#!/bin/sh
if [ "$1" = find-identity ]; then echo '1) ABC "Developer ID Application: Probe (TEAMID)"'; fi
exit 0
MOCK
cat > "${CHECK_BIN}/gh" <<'MOCK'
#!/bin/sh
if [ "$1" = api ]; then echo probe; fi
exit 0
MOCK
for tool in swift codesign xcrun ditto shasum brew; do
    cat > "${CHECK_BIN}/${tool}" <<'MOCK'
#!/bin/sh
exit 0
MOCK
    chmod +x "${CHECK_BIN}/${tool}"
done
chmod +x "${CHECK_BIN}/security" "${CHECK_BIN}/gh"
git -c init.defaultBranch=main init -q "${CHECK_FIXTURE}/repo"
git -C "${CHECK_FIXTURE}/repo" config user.email probe@example.invalid
git -C "${CHECK_FIXTURE}/repo" config user.name probe
cp -R "${CHECK_FIXTURE}/scripts" "${CHECK_FIXTURE}/repo/"
cp -R "${CHECK_FIXTURE}/Resources" "${CHECK_FIXTURE}/repo/"
cp -R "${CHECK_FIXTURE}/mock-bin" "${CHECK_FIXTURE}/repo/"
git -C "${CHECK_FIXTURE}/repo" add .
git -C "${CHECK_FIXTURE}/repo" commit -qm fixture
if (cd "${CHECK_FIXTURE}/repo" && PATH="${CHECK_BIN}:${PATH}" bash scripts/release.sh --check) >"${TEST_TMP}/check-output.log" 2>&1 && \
   grep -q '0 failures' "${TEST_TMP}/check-output.log" && grep -q 'Status: System is READY' "${TEST_TMP}/check-output.log"; then
    echo "Checking mocked --check reaches its full audit summary... [PASS]"
    PASS_COUNT=$((PASS_COUNT + 1))
else
    echo "Checking mocked --check reaches its full audit summary... [FAIL]"
    FAIL_COUNT=$((FAIL_COUNT + 1))
fi

# Prove an inherited tap token cannot cause Homebrew sync or tracked Cask edits.
TAP_FIXTURE="${TEST_TMP}/tap-fixture"
mkdir -p "${TAP_FIXTURE}/scripts" "${TAP_FIXTURE}/homebrew-tap/Casks" "${TAP_FIXTURE}/dist" "${TAP_FIXTURE}/bin"
cat > "${TAP_FIXTURE}/bin/gh" <<'MOCK'
#!/bin/sh
printf '%s\n' "$*" >> "${GH_LOG}"
exit 0
MOCK
chmod +x "${TAP_FIXTURE}/bin/gh"
cp scripts/update-homebrew-tap.sh "${TAP_FIXTURE}/scripts/update-homebrew-tap.sh"
printf 'tracked cask before prepare\n' > "${TAP_FIXTURE}/homebrew-tap/Casks/chaiwithcode-loom.rb"
TAP_BEFORE="$(shasum -a 256 "${TAP_FIXTURE}/homebrew-tap/Casks/chaiwithcode-loom.rb" | awk '{print $1}')"
if (cd "${TAP_FIXTURE}" && HOMEBREW_TAP_TOKEN=probe GH_LOG="${TEST_TMP}/tap-gh.log" PATH="${TAP_FIXTURE}/bin:${PATH}" bash scripts/update-homebrew-tap.sh 9.9 "${MOCK_ZIP_SHA}") >"${TEST_TMP}/tap-token.out" 2>&1 && \
   [[ "${TAP_BEFORE}" == "$(shasum -a 256 "${TAP_FIXTURE}/homebrew-tap/Casks/chaiwithcode-loom.rb" | awk '{print $1}')" ]] && \
   [[ -f "${TAP_FIXTURE}/dist/chaiwithcode-loom.rb" ]] && [[ ! -s "${TEST_TMP}/tap-gh.log" ]]; then
    echo "Checking token-only Homebrew preparation stays local... [PASS]"
    PASS_COUNT=$((PASS_COUNT + 1))
else
    echo "Checking token-only Homebrew preparation stays local... [FAIL]"
    FAIL_COUNT=$((FAIL_COUNT + 1))
fi

# Prove tracked homebrew-tap Cask stays untouched even when --sync runs against a mocked remote.
TAP_SYNC_FIXTURE="${TEST_TMP}/tap-sync-fixture"
mkdir -p "${TAP_SYNC_FIXTURE}/scripts" "${TAP_SYNC_FIXTURE}/homebrew-tap/Casks" "${TAP_SYNC_FIXTURE}/dist" "${TAP_SYNC_FIXTURE}/bin"
cp scripts/update-homebrew-tap.sh "${TAP_SYNC_FIXTURE}/scripts/update-homebrew-tap.sh"
printf 'tracked cask untouched\n' > "${TAP_SYNC_FIXTURE}/homebrew-tap/Casks/chaiwithcode-loom.rb"
TAP_SYNC_BEFORE="$(shasum -a 256 "${TAP_SYNC_FIXTURE}/homebrew-tap/Casks/chaiwithcode-loom.rb" | awk '{print $1}')"
cat > "${TAP_SYNC_FIXTURE}/bin/gh" <<'MOCK'
#!/bin/sh
if [ "$1" = repo ] && [ "$2" = view ]; then exit 0; fi
if [ "$1" = pr ] && [ "$2" = list ]; then echo ""; exit 0; fi
exit 0
MOCK
cat > "${TAP_SYNC_FIXTURE}/bin/git" <<'MOCK'
#!/bin/sh
case "$1" in
  clone)
    mkdir -p "$3/Casks"
    exit 0
    ;;
  diff)
    # Force update path
    exit 1
    ;;
  push)
    # Simulate direct push to main failing, PR branch push succeeding
    if [ "$2" = origin ] && [ "$3" = main ]; then exit 1; fi
    exit 0
    ;;
  ls-remote)
    exit 1
    ;;
  *)
    exit 0
    ;;
esac
MOCK
chmod +x "${TAP_SYNC_FIXTURE}/bin/gh" "${TAP_SYNC_FIXTURE}/bin/git"
if (cd "${TAP_SYNC_FIXTURE}" && PATH="${TAP_SYNC_FIXTURE}/bin:${PATH}" bash scripts/update-homebrew-tap.sh 9.9 "${MOCK_ZIP_SHA}" --sync) >"${TEST_TMP}/tap-sync.out" 2>&1 && \
   [[ "${TAP_SYNC_BEFORE}" == "$(shasum -a 256 "${TAP_SYNC_FIXTURE}/homebrew-tap/Casks/chaiwithcode-loom.rb" | awk '{print $1}')" ]] && \
   [[ -f "${TAP_SYNC_FIXTURE}/dist/chaiwithcode-loom.rb" ]]; then
    echo "Checking Homebrew --sync keeps tracked Cask immutable... [PASS]"
    PASS_COUNT=$((PASS_COUNT + 1))
else
    echo "Checking Homebrew --sync keeps tracked Cask immutable... [FAIL]"
    FAIL_COUNT=$((FAIL_COUNT + 1))
fi

# 5. Offline refusal scenarios: existing canonical ZIP/DMG, existing public release, dry-run, and resume.
PACKAGE_FIXTURE="${TEST_TMP}/package-fixture"
mkdir -p "${PACKAGE_FIXTURE}/scripts" "${PACKAGE_FIXTURE}/dist"
cp scripts/release-package.sh "${PACKAGE_FIXTURE}/scripts/release-package.sh"
printf 'original immutable artifact\n' > "${PACKAGE_FIXTURE}/dist/Loom-9.9-macOS.zip"
if bash "${PACKAGE_FIXTURE}/scripts/release-package.sh" 9.9 >"${TEST_TMP}/immutable.out" 2>&1; then
    echo "Checking existing canonical ZIP refusal... [FAIL]"
    FAIL_COUNT=$((FAIL_COUNT + 1))
elif grep -q 'Refusing to replace an immutable versioned artifact' "${TEST_TMP}/immutable.out" && \
     grep -q 'original immutable artifact' "${PACKAGE_FIXTURE}/dist/Loom-9.9-macOS.zip"; then
    echo "Checking existing canonical ZIP refusal... [PASS]"
    PASS_COUNT=$((PASS_COUNT + 1))
else
    echo "Checking existing canonical ZIP refusal... [FAIL]"
    FAIL_COUNT=$((FAIL_COUNT + 1))
fi

DMG_PACKAGE_FIXTURE="${TEST_TMP}/dmg-package-fixture"
mkdir -p "${DMG_PACKAGE_FIXTURE}/scripts" "${DMG_PACKAGE_FIXTURE}/dist"
cp scripts/release-package.sh "${DMG_PACKAGE_FIXTURE}/scripts/release-package.sh"
printf 'original immutable dmg\n' > "${DMG_PACKAGE_FIXTURE}/dist/Loom-9.9.dmg"
if bash "${DMG_PACKAGE_FIXTURE}/scripts/release-package.sh" 9.9 >"${TEST_TMP}/immutable-dmg.out" 2>&1; then
    echo "Checking existing canonical DMG refusal... [FAIL]"
    FAIL_COUNT=$((FAIL_COUNT + 1))
elif grep -q 'Canonical DMG already exists' "${TEST_TMP}/immutable-dmg.out" && \
     grep -q 'original immutable dmg' "${DMG_PACKAGE_FIXTURE}/dist/Loom-9.9.dmg"; then
    echo "Checking existing canonical DMG refusal... [PASS]"
    PASS_COUNT=$((PASS_COUNT + 1))
else
    echo "Checking existing canonical DMG refusal... [FAIL]"
    FAIL_COUNT=$((FAIL_COUNT + 1))
fi

PUBLISH_FIXTURE="${TEST_TMP}/publish-fixture"
MOCK_BIN="${TEST_TMP}/mock-bin"
mkdir -p "${PUBLISH_FIXTURE}/repo/scripts" \
         "${PUBLISH_FIXTURE}/repo/LoomWidget" \
         "${PUBLISH_FIXTURE}/repo/Loom.xcodeproj" \
         "${PUBLISH_FIXTURE}/repo/Loom/Core/Models" \
         "${PUBLISH_FIXTURE}/repo/Resources" \
         "${PUBLISH_FIXTURE}/repo/.build/Loom.app/Contents/PlugIns/LoomWidgetExtension.appex/Contents" \
         "${PUBLISH_FIXTURE}/repo/dist" \
         "${MOCK_BIN}"

cat > "${PUBLISH_FIXTURE}/repo/scripts/build-app.sh" <<'FIXTURE'
<key>CFBundleShortVersionString</key>
<string>9.9</string>
<key>CFBundleVersion</key>
<string>42</string>
<key>SUFeedURL</key>
<string>https://chaiwithcode.github.io/Loom/appcast.xml</string>
<key>SUPublicEDKey</key>
<string>MOCKKEY=</string>
FIXTURE
cat > "${PUBLISH_FIXTURE}/repo/scripts/release-package.sh" <<'FIXTURE'
VERSION="${1:-${VERSION:-9.9}}"
FIXTURE
cat > "${PUBLISH_FIXTURE}/repo/LoomWidget/Info.plist" <<'FIXTURE'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleShortVersionString</key><string>9.9</string>
<key>CFBundleVersion</key><string>42</string>
</dict></plist>
FIXTURE
cat > "${PUBLISH_FIXTURE}/repo/Resources/Info.plist" <<'FIXTURE'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>SUFeedURL</key><string>https://chaiwithcode.github.io/Loom/appcast.xml</string>
<key>SUPublicEDKey</key><string>MOCKKEY=</string>
</dict></plist>
FIXTURE
cat > "${PUBLISH_FIXTURE}/repo/Loom.xcodeproj/project.pbxproj" <<'FIXTURE'
				CURRENT_PROJECT_VERSION = 42;
				MARKETING_VERSION = 9.9;
FIXTURE
cat > "${PUBLISH_FIXTURE}/repo/Loom/Core/Models/AppVersion.swift" <<'FIXTURE'
    public static let fallbackMarketingVersion = "9.9"
FIXTURE
cp "${PUBLISH_FIXTURE}/repo/LoomWidget/Info.plist" "${PUBLISH_FIXTURE}/repo/.build/Loom.app/Contents/Info.plist"
cp "${PUBLISH_FIXTURE}/repo/LoomWidget/Info.plist" "${PUBLISH_FIXTURE}/repo/.build/Loom.app/Contents/PlugIns/LoomWidgetExtension.appex/Contents/Info.plist"
cp scripts/release.sh "${PUBLISH_FIXTURE}/repo/scripts/release.sh"

(cd "${PUBLISH_FIXTURE}/repo/.build" && ditto -c -k --keepParent Loom.app "${PUBLISH_FIXTURE}/repo/dist/Loom-9.9-macOS.zip")
printf 'mock dmg\n' > "${PUBLISH_FIXTURE}/repo/dist/Loom-9.9.dmg"
ZIP_HASH="$(shasum -a 256 "${PUBLISH_FIXTURE}/repo/dist/Loom-9.9-macOS.zip" | awk '{print $1}')"
DMG_HASH="$(shasum -a 256 "${PUBLISH_FIXTURE}/repo/dist/Loom-9.9.dmg" | awk '{print $1}')"
ZIP_SIZE="$(wc -c < "${PUBLISH_FIXTURE}/repo/dist/Loom-9.9-macOS.zip" | tr -d ' ')"
printf '%s  Loom-9.9-macOS.zip\n%s  Loom-9.9.dmg\n' "${ZIP_HASH}" "${DMG_HASH}" > "${PUBLISH_FIXTURE}/repo/dist/SHA256SUMS.txt"
cat > "${PUBLISH_FIXTURE}/repo/dist/appcast.xml" <<EOF
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <item>
      <enclosure url="https://github.com/chaiwithcode/Loom/releases/download/v9.9/Loom-9.9-macOS.zip"
                 length="${ZIP_SIZE}"
                 sparkle:version="42"
                 sparkle:shortVersionString="9.9"
                 sparkle:edSignature="mockEdSig==" />
    </item>
  </channel>
</rss>
EOF
cat > "${PUBLISH_FIXTURE}/repo/dist/chaiwithcode-loom.rb" <<EOF
cask "chaiwithcode-loom" do
  version "9.9"
  sha256 "${ZIP_HASH}"
end
EOF

git -c init.defaultBranch=main init -q "${PUBLISH_FIXTURE}/repo"
git -C "${PUBLISH_FIXTURE}/repo" config user.email probe@example.invalid
git -C "${PUBLISH_FIXTURE}/repo" config user.name probe
git -C "${PUBLISH_FIXTURE}/repo" remote add origin "${PUBLISH_FIXTURE}/remote.git"
git init --bare -q "${PUBLISH_FIXTURE}/remote.git"
git -C "${PUBLISH_FIXTURE}/repo" add .
git -C "${PUBLISH_FIXTURE}/repo" commit -qm fixture

cat > "${MOCK_BIN}/codesign" <<'MOCK'
#!/bin/sh
case "$1" in
  -dv) echo 'Authority=Developer ID Application: Probe (TEAMID)' >&2; echo 'flags=0x10000(runtime)' >&2 ;;
esac
exit 0
MOCK
cat > "${MOCK_BIN}/xcrun" <<'MOCK'
#!/bin/sh
if [ "$1" = "--sdk" ] && [ "$3" = "--show-sdk-version" ]; then
  echo "${MOCK_HOST_SDK:-27.2}"
elif [ "$1" = "vtool" ] && [ "$2" = "-show-build" ]; then
  echo "Load command 11"
  echo " platform MACOS"
  echo "    minos ${MOCK_MINOS:-14.0}"
  echo "      sdk ${MOCK_LINKED_SDK:-27.2}"
fi
exit 0
MOCK
cat > "${MOCK_BIN}/spctl" <<'MOCK'
#!/bin/sh
exit 0
MOCK
cat > "${MOCK_BIN}/gh" <<'MOCK'
#!/bin/sh
printf '%s\n' "$*" >> "${GH_LOG}"
if [ "${MOCK_GH_RELEASE_EXISTS:-1}" = "1" ] && [ "$1" = release ] && [ "$2" = view ]; then
    exit 0
fi
if [ "$1" = release ] && [ "$2" = view ]; then
    exit 1
fi
exit 0
MOCK
chmod +x "${MOCK_BIN}/"*

if (cd "${PUBLISH_FIXTURE}/repo" && MOCK_GH_RELEASE_EXISTS=1 GH_LOG="${TEST_TMP}/gh.log" PATH="${MOCK_BIN}:${PATH}" bash scripts/release.sh 9.9 --publish --yes) >"${TEST_TMP}/publish-refusal.out" 2>&1; then
    echo "Checking existing GitHub release refusal before tag mutation... [FAIL]"
    FAIL_COUNT=$((FAIL_COUNT + 1))
elif grep -q 'GitHub Release v9.9 already exists' "${TEST_TMP}/publish-refusal.out" && \
     [[ -z "$(git -C "${PUBLISH_FIXTURE}/repo" tag --list)" ]] && \
     [[ -z "$(git --git-dir="${PUBLISH_FIXTURE}/remote.git" show-ref)" ]]; then
    echo "Checking existing GitHub release refusal before tag mutation... [PASS]"
    PASS_COUNT=$((PASS_COUNT + 1))
else
    echo "Checking existing GitHub release refusal before tag mutation... [FAIL]"
    FAIL_COUNT=$((FAIL_COUNT + 1))
fi

# Dry-run on non-main branch should warn (not abort on branch), validate artifacts, and perform zero mutations.
git -C "${PUBLISH_FIXTURE}/repo" checkout -q -b release/v9.9
: > "${TEST_TMP}/gh-dryrun.log"
if (cd "${PUBLISH_FIXTURE}/repo" && MOCK_GH_RELEASE_EXISTS=0 GH_LOG="${TEST_TMP}/gh-dryrun.log" PATH="${MOCK_BIN}:${PATH}" bash scripts/release.sh 9.9 --publish --dry-run) >"${TEST_TMP}/publish-dryrun.out" 2>&1 && \
   grep -q '\[WARN\] Dry-run is running on branch' "${TEST_TMP}/publish-dryrun.out" && \
   grep -q 'DRY-RUN: Preflight and checksum validation PASSED' "${TEST_TMP}/publish-dryrun.out" && \
   [[ -z "$(git -C "${PUBLISH_FIXTURE}/repo" tag --list)" ]] && \
   [[ -z "$(git --git-dir="${PUBLISH_FIXTURE}/remote.git" show-ref)" ]] && \
   ! grep -Eq '^release create|^workflow run' "${TEST_TMP}/gh-dryrun.log"; then
    echo "Checking --publish --dry-run performs zero mutations... [PASS]"
    PASS_COUNT=$((PASS_COUNT + 1))
else
    echo "Checking --publish --dry-run performs zero mutations... [FAIL]"
    FAIL_COUNT=$((FAIL_COUNT + 1))
fi

# --resume-post-release must fail cleanly if remote GitHub Release does not exist.
: > "${TEST_TMP}/gh-resume.log"
if (cd "${PUBLISH_FIXTURE}/repo" && MOCK_GH_RELEASE_EXISTS=0 GH_LOG="${TEST_TMP}/gh-resume.log" PATH="${MOCK_BIN}:${PATH}" bash scripts/release.sh 9.9 --resume-post-release --yes) >"${TEST_TMP}/resume-missing.out" 2>&1; then
    echo "Checking --resume-post-release rejects missing remote release... [FAIL]"
    FAIL_COUNT=$((FAIL_COUNT + 1))
elif grep -q 'Remote GitHub Release v9.9 does not exist' "${TEST_TMP}/resume-missing.out" && \
     ! grep -Eq '^workflow run' "${TEST_TMP}/gh-resume.log"; then
    echo "Checking --resume-post-release rejects missing remote release... [PASS]"
    PASS_COUNT=$((PASS_COUNT + 1))
else
    echo "Checking --resume-post-release rejects missing remote release... [FAIL]"
    FAIL_COUNT=$((FAIL_COUNT + 1))
fi

check "pages staging simulation and invariants" \
    "bash scripts/verify-pages-staging.sh >/dev/null 2>&1"

# Behavioral regression test for linked SDK guard logic (minos 14.0 + sdk >= 26 without hardcoding 27.2).
sdk_guard_probe() {
    local host_sdk="$1"
    local minos_ver="$2"
    local linked_sdk="$3"
    local host_major="${host_sdk%%.*}"
    local linked_major="${linked_sdk%%.*}"
    [[ "${minos_ver}" == "14.0" ]] || return 1
    [[ -n "${linked_sdk}" ]] || return 1
    if [[ "${host_major}" =~ ^[0-9]+$ && "${host_major}" -ge 26 ]]; then
        [[ "${linked_major}" =~ ^[0-9]+$ && "${linked_major}" -ge 26 ]] || return 1
    fi
    return 0
}
check "SDK guard rejects linked sdk 14.0 on host sdk 27.2" \
    "! sdk_guard_probe 27.2 14.0 14.0"
check "SDK guard rejects drifted minos 15.0" \
    "! sdk_guard_probe 27.2 15.0 27.2"
check "SDK guard accepts sdk 26.5, 27.2, and future 28.0" \
    "sdk_guard_probe 26.5 14.0 26.5 && sdk_guard_probe 27.2 14.0 27.2 && sdk_guard_probe 28.0 14.0 28.0"
check "SDK guard rejects legacy sdk 15.5 on host sdk 26.0" \
    "! sdk_guard_probe 26.0 14.0 15.5"

# End-to-end negative test: release.sh must refuse an archived app linked against sdk 14.0 on host sdk 27.2.
if (cd "${PUBLISH_FIXTURE}/repo" && MOCK_GH_RELEASE_EXISTS=0 MOCK_HOST_SDK=27.2 MOCK_LINKED_SDK=14.0 GH_LOG="${TEST_TMP}/gh-sdk.log" PATH="${MOCK_BIN}:${PATH}" bash scripts/release.sh 9.9 --publish --dry-run) >"${TEST_TMP}/publish-bad-sdk.out" 2>&1; then
    echo "Checking release.sh rejects archived sdk 14.0 end-to-end... [FAIL]"
    FAIL_COUNT=$((FAIL_COUNT + 1))
elif grep -q 'linked SDK (14.0) < 26.0' "${TEST_TMP}/publish-bad-sdk.out"; then
    echo "Checking release.sh rejects archived sdk 14.0 end-to-end... [PASS]"
    PASS_COUNT=$((PASS_COUNT + 1))
else
    echo "Checking release.sh rejects archived sdk 14.0 end-to-end... [FAIL]"
    FAIL_COUNT=$((FAIL_COUNT + 1))
fi

# Also verify the real packaged RC ZIP if present in dist/.
if [[ -f "dist/Loom-2.4.1-macOS.zip" ]]; then
    RC_EXTRACT="${TEST_TMP}/rc-sdk-check"
    mkdir -p "${RC_EXTRACT}"
    ditto -x -k "dist/Loom-2.4.1-macOS.zip" "${RC_EXTRACT}"
    RC_VTOOL="$(xcrun vtool -show-build "${RC_EXTRACT}/Loom.app/Contents/MacOS/Loom" 2>/dev/null || true)"
    RC_MINOS="$(awk '/^[[:space:]]*minos[[:space:]]+/ { print $2; exit }' <<<"${RC_VTOOL}")"
    RC_SDK="$(awk '/^[[:space:]]*sdk[[:space:]]+/ { print $2; exit }' <<<"${RC_VTOOL}")"
    HOST_SDK_NOW="$(xcrun --sdk macosx --show-sdk-version 2>/dev/null || true)"
    check "packaged dist/Loom-2.4.1-macOS.zip passes SDK guard (${RC_MINOS} / ${RC_SDK})" \
        "sdk_guard_probe '${HOST_SDK_NOW}' '${RC_MINOS}' '${RC_SDK}'"
fi

rm -rf "${TEST_TMP}"
trap - EXIT INT TERM

echo ""
echo "----------------------------------------------------------"
echo "Probe Summary: ${PASS_COUNT} passed, ${FAIL_COUNT} failed."
echo "=========================================================="

if [[ "${FAIL_COUNT}" -gt 0 ]]; then
    exit 1
fi
