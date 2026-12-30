#!/usr/bin/env bash
set -euo pipefail

# Loom — Canonical Release CLI Entry Point
# Production-grade local-first release orchestrator using macOS Keychain, notarytool,
# Sparkle 2, GitHub CLI, and Homebrew tap.
#
# Usage:
#   ./scripts/release.sh --check
#   ./scripts/release.sh <version> --prepare [--skip-notarization]
#   ./scripts/release.sh <version> --publish [--yes] [--dry-run]
#   ./scripts/release.sh <version> --resume-post-release [--yes]

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT_DIR}"

# Load optional local release configuration
if [[ -f "${ROOT_DIR}/.release.local" ]]; then
    # shellcheck source=/dev/null
    source "${ROOT_DIR}/.release.local"
fi

# Default notarization profile
NOTARY_PROFILE="${NOTARY_PROFILE:-${NOTARY_KEYCHAIN_PROFILE:-AC_PASSWORD}}"
export NOTARY_PROFILE

print_header() {
    echo "=========================================================="
    echo "Loom Release Orchestrator — Local-First Pipeline"
    echo "=========================================================="
}

print_usage() {
    echo "Usage:"
    echo "  $0 --check"
    echo "      Inspect all prerequisites non-destructively."
    echo ""
    echo "  $0 <version> --prepare [--skip-notarization]"
    echo "      Build, sign, notarize, staple, package canonical ZIP,"
    echo "      compute SHA-256, sign Sparkle appcast, and stage Homebrew cask."
    echo ""
    echo "  $0 <version> --publish [--yes] [--dry-run]"
    echo "      Prompt for confirmation, create & push Git tag v<version>,"
    echo "      publish GitHub Release, verify uploaded asset checksum,"
    echo "      synchronize Homebrew tap, and deploy Sparkle update feed."
    echo "      Pass --dry-run to validate and print planned actions with zero mutations."
    echo ""
    echo "  $0 <version> --resume-post-release [--yes]"
    echo "      Recover an interrupted release after GitHub Release v<version> exists:"
    echo "      verify remote ZIP/DMG/appcast match local artifacts, sync Homebrew tap,"
    echo "      dispatch a fresh pages.yml run on main, and verify the public feed."
    echo "=========================================================="
}

# -----------------------------------------------------------------------------
# Mode 1: Check / Preflight Audit
# -----------------------------------------------------------------------------
run_check() {
    print_header
    echo "==> Running non-destructive prerequisite preflight audit..."
    echo ""

    local pass_count=0
    local warn_count=0
    local fail_count=0

    # 1. Git branch & working tree
    echo -n "Checking Git status... "
    local current_branch
    current_branch="$(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo "unknown")"
    local git_status_dirty
    git_status_dirty="$(git status --porcelain 2>/dev/null || true)"

    if [[ "${current_branch}" != "main" ]]; then
        echo "[WARN] (on branch '${current_branch}', recommended 'main')"
        warn_count=$((warn_count + 1))
    elif [[ -n "${git_status_dirty}" ]]; then
        echo "[WARN] (working tree has uncommitted changes)"
        warn_count=$((warn_count + 1))
    else
        echo "[PASS] (branch: main, clean working tree)"
        pass_count=$((pass_count + 1))
    fi

    # 2. Version configuration in scripts/build-app.sh
    echo -n "Checking marketing version... "
    local build_ver
    build_ver="$(grep -A 1 'CFBundleShortVersionString' scripts/build-app.sh 2>/dev/null | grep '<string>' | sed -E 's/.*<string>(.*)<\/string>.*/\1/' || true)"
    if [[ -n "${build_ver}" ]]; then
        echo "[PASS] (scripts/build-app.sh specifies ${build_ver})"
        pass_count=$((pass_count + 1))
    else
        echo "[FAIL] (unable to read CFBundleShortVersionString from scripts/build-app.sh)"
        fail_count=$((fail_count + 1))
    fi

    # 3. Required CLI Tools
    local tools=("swift" "codesign" "xcrun" "ditto" "shasum" "gh" "brew")
    for tool in "${tools[@]}"; do
        echo -n "Checking tool '${tool}'... "
        if command -v "${tool}" >/dev/null 2>&1; then
            echo "[PASS]"
            pass_count=$((pass_count + 1))
        else
            echo "[FAIL] ('${tool}' command not found in PATH)"
            fail_count=$((fail_count + 1))
        fi
    done

    # 4. Developer ID in macOS Keychain
    echo -n "Checking Developer ID in macOS Keychain... "
    local dev_id
    dev_id="$(security find-identity -v -p codesigning 2>/dev/null | grep "Developer ID Application:" | head -n 1 | sed -E 's/.*"([^"]+)".*/\1/' || true)"
    if [[ -n "${dev_id}" ]]; then
        echo "[PASS] (${dev_id})"
        pass_count=$((pass_count + 1))
    else
        echo "[FAIL] (No 'Developer ID Application' certificate found in login Keychain)"
        echo "       Ensure your Apple Developer ID certificate is installed in Keychain Access."
        fail_count=$((fail_count + 1))
    fi

    # 5. Apple Notary Profile
    echo -n "Checking notarytool profile '${NOTARY_PROFILE}'... "
    if xcrun notarytool history --keychain-profile "${NOTARY_PROFILE}" >/dev/null 2>&1; then
        echo "[PASS] (Keychain profile '${NOTARY_PROFILE}' validated via notarytool history)"
        pass_count=$((pass_count + 1))
    else
        echo "[WARN] (Failed to validate notary profile '${NOTARY_PROFILE}')"
        echo "       Ensure credentials profile exists in Keychain or override via NOTARY_PROFILE."
        warn_count=$((warn_count + 1))
    fi

    # 6. Sparkle 2 Ed25519 Private Key in Keychain
    echo -n "Checking Sparkle Ed25519 key in Keychain... "
    local sparkle_bin
    sparkle_bin="$("${ROOT_DIR}/scripts/fetch-sparkle-tools.sh" 2>/dev/null || true)"
    if [[ -x "${sparkle_bin}/generate_keys" ]]; then
        local extracted_pubkey
        extracted_pubkey="$("${sparkle_bin}/generate_keys" -p 2>/dev/null || true)"
        local expected_pubkey
        expected_pubkey="$(grep -A 1 'SUPublicEDKey' Resources/Info.plist 2>/dev/null | grep '<string>' | sed -E 's/.*<string>(.*)<\/string>.*/\1/' || true)"
        if [[ -n "${extracted_pubkey}" && "${extracted_pubkey}" == "${expected_pubkey}" ]]; then
            echo "[PASS] (public key matches Info.plist: ${extracted_pubkey:0:12}...)"
            pass_count=$((pass_count + 1))
        elif [[ -n "${extracted_pubkey}" ]]; then
            echo "[WARN] (key found but differs from Info.plist: ${extracted_pubkey} vs ${expected_pubkey})"
            warn_count=$((warn_count + 1))
        else
            echo "[FAIL] (No Ed25519 key found in Keychain under https://sparkle-project.org)"
            fail_count=$((fail_count + 1))
        fi
    else
        echo "[FAIL] (Sparkle tooling not available)"
        fail_count=$((fail_count + 1))
    fi

    # 7. GitHub CLI Authentication
    echo -n "Checking GitHub CLI authentication... "
    if command -v gh >/dev/null 2>&1; then
        if gh auth status >/dev/null 2>&1; then
            local gh_user
            gh_user="$(gh api user -q .login 2>/dev/null || echo "authenticated")"
            echo "[PASS] (logged in as '${gh_user}')"
            pass_count=$((pass_count + 1))
        else
            echo "[FAIL] (gh CLI is not authenticated. Run 'gh auth login')"
            fail_count=$((fail_count + 1))
        fi
    else
        echo "[FAIL] (gh CLI not installed)"
        fail_count=$((fail_count + 1))
    fi

    echo ""
    echo "----------------------------------------------------------"
    echo "Audit Summary: ${pass_count} passed, ${warn_count} warnings, ${fail_count} failures."
    if [[ "${fail_count}" -eq 0 ]]; then
        echo "Status: System is READY for local release operations."
    else
        echo "Status: BLOCKING ERRORS detected. Please address failures above."
        exit 1
    fi
    echo "=========================================================="
}

# -----------------------------------------------------------------------------
# Mode 2: Prepare Release
# -----------------------------------------------------------------------------
run_prepare() {
    local version="$1"
    shift
    local skip_notarization=0
    for arg in "$@"; do
        if [[ "${arg}" == "--skip-notarization" ]]; then
            skip_notarization=1
        fi
    done

    print_header
    echo "==> Preparing release v${version}..."
    echo ""

    # Validate version format (e.g. 1.0 or 0.2.0)
    if [[ ! "${version}" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?(-[a-zA-Z0-9.]+)?$ ]]; then
        echo "ERROR: Invalid version format: '${version}' (expected X.Y or X.Y.Z)" >&2
        exit 1
    fi

    local existing_zip="${ROOT_DIR}/dist/Loom-${version}-macOS.zip"
    if [[ -e "${existing_zip}" ]]; then
        echo "ERROR: Canonical ZIP already exists: ${existing_zip}" >&2
        echo "Refusing to replace an immutable versioned artifact." >&2
        exit 1
    fi

    # Check git tag collision
    if git rev-parse "v${version}" >/dev/null 2>&1; then
        echo "WARNING: Git tag 'v${version}' already exists locally." >&2
        echo "         Local preparation proceeding (publishing will enforce tag uniqueness)." >&2
    fi

    if command -v gh >/dev/null 2>&1; then
        if gh release view "v${version}" --repo chaiwithcode/Loom >/dev/null 2>&1; then
            echo "WARNING: GitHub Release 'v${version}' already exists remotely." >&2
            echo "         Local preparation proceeding (publishing will enforce release uniqueness)." >&2
        fi
    fi

    # Run tests first
    echo "==> Step 1: Running automated test suite..."
    swift test --disable-sandbox --skip 'testRealAntigravityDiscoverySmokeTest'

    echo "==> Step 1.1: Running release pipeline & Pages staging verification..."
    bash "${ROOT_DIR}/scripts/verify-release-pipeline.sh"
    bash "${ROOT_DIR}/scripts/verify-pages-staging.sh"

    # Build and package
    echo "==> Step 2: Executing release packager pipeline..."
    local pkg_args=("${version}")
    if [[ "${skip_notarization}" -eq 1 ]]; then
        pkg_args+=("--skip-notarization")
    fi
    bash "${ROOT_DIR}/scripts/release-package.sh" "${pkg_args[@]}"

    local canonical_zip="${ROOT_DIR}/dist/Loom-${version}-macOS.zip"
    local canonical_dmg="${ROOT_DIR}/dist/Loom-${version}.dmg"
    local sums_file="${ROOT_DIR}/dist/SHA256SUMS.txt"
    local appcast_file="${ROOT_DIR}/dist/appcast.xml"
    local cask_file="${ROOT_DIR}/dist/chaiwithcode-loom.rb"

    if [[ ! -f "${canonical_zip}" || ! -f "${canonical_dmg}" || ! -f "${sums_file}" ]]; then
        echo "ERROR: Packaging failed to produce canonical release artifacts (ZIP, DMG, or SHA256SUMS.txt)!" >&2
        exit 1
    fi

    local zip_sha
    zip_sha="$(grep "Loom-${version}-macOS.zip" "${sums_file}" 2>/dev/null | awk '{print $1}' || true)"
    local dmg_sha
    dmg_sha="$(grep "Loom-${version}.dmg" "${sums_file}" 2>/dev/null | awk '{print $1}' || true)"

    if [[ -z "${zip_sha}" || -z "${dmg_sha}" ]]; then
        echo "ERROR: SHA256SUMS.txt missing ZIP or DMG entry for version ${version}!" >&2
        exit 1
    fi

    local zip_size
    zip_size="$(wc -c < "${canonical_zip}" | tr -d ' ')"
    local dmg_size
    dmg_size="$(wc -c < "${canonical_dmg}" | tr -d ' ')"

    echo ""
    echo "=========================================================="
    echo "PRE-PUBLISH VERIFICATION SUMMARY"
    echo "=========================================================="
    echo "Version:         ${version}"
    echo "Tag to create:   v${version}"
    echo "Canonical ZIP:   ${canonical_zip}"
    echo "ZIP Size:        ${zip_size} bytes"
    echo "ZIP SHA:         ${zip_sha}"
    echo "Canonical DMG:   ${canonical_dmg}"
    echo "DMG Size:        ${dmg_size} bytes"
    echo "DMG SHA:         ${dmg_sha}"
    if [[ -f "${appcast_file}" ]]; then
        local expected_build
        expected_build="$(read_expected_build_version)"
        if verify_appcast_xml "${appcast_file}" "${version}" "${expected_build}" "${zip_size}" >/dev/null 2>&1; then
            echo "Sparkle Appcast: ${appcast_file} (signed)"
        else
            echo "Sparkle Appcast: ${appcast_file} (WARNING: signature/metadata verification failed)"
        fi
    fi
    if [[ -f "${cask_file}" ]]; then
        echo "Homebrew Cask:   ${cask_file} (staged)"
    fi
    echo ""
    echo "Next Action:"
    echo "  To publish this release to GitHub, Sparkle, and Homebrew, run:"
    echo "    ./scripts/release.sh ${version} --publish"
    echo "=========================================================="
}

# -----------------------------------------------------------------------------
# Verification & Recovery Helpers
# -----------------------------------------------------------------------------
read_expected_build_version() {
    grep -A 1 'CFBundleVersion' "${ROOT_DIR}/scripts/build-app.sh" | grep '<string>' | head -n 1 | sed -E 's/.*<string>(.*)<\/string>.*/\1/'
}

verify_version_consistency() {
    local version="$1"
    local app_bundle="${2:-}"

    local build_short_ver build_num
    build_short_ver="$(grep -A 1 'CFBundleShortVersionString' "${ROOT_DIR}/scripts/build-app.sh" | grep '<string>' | head -n 1 | sed -E 's/.*<string>(.*)<\/string>.*/\1/')"
    build_num="$(read_expected_build_version)"
    if [[ "${build_short_ver}" != "${version}" ]]; then
        echo "ERROR: Requested version ${version} does not match scripts/build-app.sh (${build_short_ver})." >&2
        return 1
    fi
    if [[ -z "${build_num}" || ! "${build_num}" =~ ^[0-9]+$ ]]; then
        echo "ERROR: Invalid CFBundleVersion in scripts/build-app.sh: '${build_num}'." >&2
        return 1
    fi

    local widget_plist="${ROOT_DIR}/LoomWidget/Info.plist"
    if [[ ! -f "${widget_plist}" ]]; then
        echo "ERROR: Missing ${widget_plist}." >&2
        return 1
    fi
    local widget_short_ver widget_build_num
    widget_short_ver="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "${widget_plist}")"
    widget_build_num="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "${widget_plist}")"
    if [[ "${widget_short_ver}" != "${version}" || "${widget_build_num}" != "${build_num}" ]]; then
        echo "ERROR: LoomWidget/Info.plist (${widget_short_ver} / build ${widget_build_num}) does not match expected (${version} / build ${build_num})." >&2
        return 1
    fi

    local pbxproj="${ROOT_DIR}/Loom.xcodeproj/project.pbxproj"
    if [[ ! -f "${pbxproj}" ]]; then
        echo "ERROR: Missing ${pbxproj}." >&2
        return 1
    fi
    local pbx_marketing pbx_build
    pbx_marketing="$(sed -nE 's/^[[:space:]]*MARKETING_VERSION = ([^;]+);$/\1/p' "${pbxproj}" | tr -d ' "' | sort -u)"
    pbx_build="$(sed -nE 's/^[[:space:]]*CURRENT_PROJECT_VERSION = ([^;]+);$/\1/p' "${pbxproj}" | tr -d ' "' | sort -u)"
    if [[ "${pbx_marketing}" != "${version}" || "${pbx_build}" != "${build_num}" ]]; then
        echo "ERROR: Loom.xcodeproj/project.pbxproj versions (MARKETING_VERSION='${pbx_marketing}', CURRENT_PROJECT_VERSION='${pbx_build}') do not match (${version} / build ${build_num})." >&2
        return 1
    fi

    local app_version_swift="${ROOT_DIR}/Loom/Core/Models/AppVersion.swift"
    if [[ ! -f "${app_version_swift}" ]]; then
        echo "ERROR: Missing ${app_version_swift}." >&2
        return 1
    fi
    local swift_fallback
    swift_fallback="$(sed -nE 's/^[[:space:]]*public static let fallbackMarketingVersion = "([^"]+)"$/\1/p' "${app_version_swift}" | head -n 1)"
    if [[ "${swift_fallback}" != "${version}" ]]; then
        echo "ERROR: AppVersion.swift fallbackMarketingVersion (${swift_fallback}) does not match ${version}." >&2
        return 1
    fi

    local pkg_script="${ROOT_DIR}/scripts/release-package.sh"
    if [[ ! -f "${pkg_script}" ]]; then
        echo "ERROR: Missing ${pkg_script}." >&2
        return 1
    fi
    local pkg_default_ver
    pkg_default_ver="$(sed -nE 's/^VERSION="\$\{1:-\$\{VERSION:-([^}]+)\}\}"$/\1/p' "${pkg_script}" | head -n 1)"
    if [[ "${pkg_default_ver}" != "${version}" ]]; then
        echo "ERROR: scripts/release-package.sh default VERSION (${pkg_default_ver}) does not match ${version}." >&2
        return 1
    fi

    local resources_plist="${ROOT_DIR}/Resources/Info.plist"
    if [[ ! -f "${resources_plist}" ]]; then
        echo "ERROR: Missing ${resources_plist}." >&2
        return 1
    fi
    local res_feed res_key build_feed build_key
    res_feed="$(/usr/libexec/PlistBuddy -c 'Print :SUFeedURL' "${resources_plist}")"
    res_key="$(/usr/libexec/PlistBuddy -c 'Print :SUPublicEDKey' "${resources_plist}")"
    build_feed="$(grep -A 1 'SUFeedURL' "${ROOT_DIR}/scripts/build-app.sh" | grep '<string>' | head -n 1 | sed -E 's/.*<string>(.*)<\/string>.*/\1/')"
    build_key="$(grep -A 1 'SUPublicEDKey' "${ROOT_DIR}/scripts/build-app.sh" | grep '<string>' | head -n 1 | sed -E 's/.*<string>(.*)<\/string>.*/\1/')"
    if [[ -z "${res_feed}" || "${res_feed}" != "${build_feed}" || -z "${res_key}" || "${res_key}" != "${build_key}" ]]; then
        echo "ERROR: Resources/Info.plist Sparkle keys do not match scripts/build-app.sh." >&2
        return 1
    fi

    if [[ -n "${app_bundle}" && -d "${app_bundle}" ]]; then
        local app_plist="${app_bundle}/Contents/Info.plist"
        local built_widget_plist="${app_bundle}/Contents/PlugIns/LoomWidgetExtension.appex/Contents/Info.plist"
        if [[ ! -f "${app_plist}" || ! -f "${built_widget_plist}" ]]; then
            echo "ERROR: Missing Info.plist in built app or embedded widget bundle." >&2
            return 1
        fi
        local built_app_short built_app_build built_widget_short built_widget_build
        built_app_short="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "${app_plist}")"
        built_app_build="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "${app_plist}")"
        built_widget_short="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "${built_widget_plist}")"
        built_widget_build="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "${built_widget_plist}")"
        if [[ "${built_app_short}" != "${version}" || "${built_app_build}" != "${build_num}" ]]; then
            echo "ERROR: Built Loom.app plist (${built_app_short} / build ${built_app_build}) does not match (${version} / build ${build_num})." >&2
            return 1
        fi
        if [[ "${built_widget_short}" != "${version}" || "${built_widget_build}" != "${build_num}" ]]; then
            echo "ERROR: Built embedded widget plist (${built_widget_short} / build ${built_widget_build}) does not match (${version} / build ${build_num})." >&2
            return 1
        fi
    fi
}

verify_appcast_xml() {
    local appcast_path="$1"
    local expected_version="$2"
    local expected_build="${3:-}"
    local expected_size="${4:-}"

    if [[ ! -f "${appcast_path}" ]]; then
        echo "ERROR: Missing appcast XML at ${appcast_path}." >&2
        return 1
    fi

    python3 - "${appcast_path}" "${expected_version}" "${expected_build}" "${expected_size}" <<'EOF'
import sys
import xml.etree.ElementTree as ET

appcast_path, expected_version, expected_build, expected_size = sys.argv[1:5]
expected_url = f"https://github.com/chaiwithcode/Loom/releases/download/v{expected_version}/Loom-{expected_version}-macOS.zip"
sparkle_ns = "http://www.andymatuschak.org/xml-namespaces/sparkle"

try:
    tree = ET.parse(appcast_path)
    root = tree.getroot()
except Exception as exc:
    sys.exit(f"ERROR: Invalid appcast XML ({appcast_path}): {exc}")

channel = root.find("channel")
if channel is None:
    sys.exit(f"ERROR: Missing <channel> in {appcast_path}")

items = channel.findall("item")
if not items:
    sys.exit(f"ERROR: No <item> entries found in {appcast_path}")

for item in items:
    enclosure = item.find("enclosure")
    if enclosure is None:
        continue
    url = enclosure.get("url", "")
    if not url.endswith(f"Loom-{expected_version}-macOS.zip"):
        continue
    if url != expected_url:
        sys.exit(f"ERROR: Appcast enclosure URL mismatch: got {url}, expected {expected_url}")

    length_raw = enclosure.get("length", "")
    try:
        length_val = int(length_raw)
    except ValueError:
        sys.exit(f"ERROR: Invalid appcast enclosure length: {length_raw!r}")
    if length_val <= 0:
        sys.exit(f"ERROR: Appcast enclosure length must be positive: {length_val}")
    if expected_size and length_val != int(expected_size):
        sys.exit(f"ERROR: Appcast enclosure length mismatch: got {length_val}, expected {expected_size}")

    ed_sig = enclosure.get(f"{{{sparkle_ns}}}edSignature", "")
    if not ed_sig:
        sys.exit("ERROR: Missing sparkle:edSignature attribute on appcast enclosure")

    short_ver = enclosure.get(f"{{{sparkle_ns}}}shortVersionString", "")
    if not short_ver:
        short_elem = item.find(f"{{{sparkle_ns}}}shortVersionString")
        if short_elem is not None and short_elem.text:
            short_ver = short_elem.text.strip()

    ver = enclosure.get(f"{{{sparkle_ns}}}version", "")
    if not ver:
        ver_elem = item.find(f"{{{sparkle_ns}}}version")
        if ver_elem is not None and ver_elem.text:
            ver = ver_elem.text.strip()

    if short_ver != expected_version:
        sys.exit(f"ERROR: Appcast shortVersionString mismatch: got {short_ver!r}, expected {expected_version!r}")
    if expected_build and ver != expected_build:
        sys.exit(f"ERROR: Appcast version/build mismatch: got {ver!r}, expected {expected_build!r}")
    sys.exit(0)

sys.exit(f"ERROR: No appcast item found for version {expected_version} ({expected_url})")
EOF
}

verify_cask_file() {
    local cask_path="$1"
    local expected_version="$2"
    local expected_zip_sha="$3"

    if [[ ! -f "${cask_path}" ]]; then
        echo "ERROR: Missing staged Homebrew cask at ${cask_path}." >&2
        return 1
    fi
    if ! grep -Fq "version \"${expected_version}\"" "${cask_path}"; then
        echo "ERROR: Homebrew cask ${cask_path} does not match version ${expected_version}." >&2
        return 1
    fi
    if ! grep -Fq "sha256 \"${expected_zip_sha}\"" "${cask_path}"; then
        echo "ERROR: Homebrew cask ${cask_path} SHA-256 does not match canonical ZIP (${expected_zip_sha})." >&2
        return 1
    fi
}

verify_archived_zip_bundle() {
    local zip_path="$1"
    local expected_version="$2"
    local expected_build="$3"

    (
        local extract_dir
        extract_dir="$(mktemp -d "${TMPDIR:-/tmp}/loom-zip-verify.XXXXXX")"
        trap 'rm -rf "${extract_dir}"' EXIT INT TERM

        ditto -x -k "${zip_path}" "${extract_dir}" || {
            echo "ERROR: Failed to extract ${zip_path} for verification." >&2
            exit 1
        }
        local extracted_app="${extract_dir}/Loom.app"
        if [[ ! -d "${extracted_app}" ]]; then
            echo "ERROR: Extracted archive ${zip_path} does not contain Loom.app." >&2
            exit 1
        fi
        local zip_app_details
        zip_app_details="$(codesign -dv --verbose=4 "${extracted_app}" 2>&1)" || {
            echo "ERROR: Signature unavailable for Loom.app inside ${zip_path}." >&2
            exit 1
        }
        if ! grep -q 'Authority=Developer ID Application:' <<<"${zip_app_details}"; then
            echo "ERROR: Loom.app inside ${zip_path} is not signed with a Developer ID Application identity." >&2
            exit 1
        fi
        if ! grep -Eq 'flags=.*runtime' <<<"${zip_app_details}"; then
            echo "ERROR: Loom.app inside ${zip_path} does not enable hardened runtime." >&2
            exit 1
        fi
        codesign --verify --deep --strict --verbose=2 "${extracted_app}" || exit 1
        xcrun stapler validate "${extracted_app}" || {
            echo "ERROR: Loom.app inside ${zip_path} does not have a valid stapled notarization ticket." >&2
            exit 1
        }
        local app_plist="${extracted_app}/Contents/Info.plist"
        local widget_plist="${extracted_app}/Contents/PlugIns/LoomWidgetExtension.appex/Contents/Info.plist"
        local app_short app_build widget_short widget_build
        app_short="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "${app_plist}")"
        app_build="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "${app_plist}")"
        widget_short="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "${widget_plist}")"
        widget_build="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "${widget_plist}")"
        if [[ "${app_short}" != "${expected_version}" || "${app_build}" != "${expected_build}" ]]; then
            echo "ERROR: Archived Loom.app version (${app_short} / build ${app_build}) does not match (${expected_version} / build ${expected_build})." >&2
            exit 1
        fi
        if [[ "${widget_short}" != "${expected_version}" || "${widget_build}" != "${expected_build}" ]]; then
            echo "ERROR: Archived LoomWidgetExtension version (${widget_short} / build ${widget_build}) does not match (${expected_version} / build ${expected_build})." >&2
            exit 1
        fi
        local host_sdk host_sdk_major vtool_out minos_ver linked_sdk linked_sdk_major
        host_sdk="$(xcrun --sdk macosx --show-sdk-version 2>/dev/null || true)"
        host_sdk_major="${host_sdk%%.*}"
        vtool_out="$(xcrun vtool -show-build "${extracted_app}/Contents/MacOS/Loom" 2>/dev/null || true)"
        minos_ver="$(awk '/^[[:space:]]*minos[[:space:]]+/ { print $2; exit }' <<<"${vtool_out}")"
        linked_sdk="$(awk '/^[[:space:]]*sdk[[:space:]]+/ { print $2; exit }' <<<"${vtool_out}")"
        linked_sdk_major="${linked_sdk%%.*}"
        if [[ "${minos_ver}" != "14.0" ]]; then
            echo "ERROR: Archived Loom minos (${minos_ver:-unknown}) must be 14.0." >&2
            exit 1
        fi
        if [[ -z "${linked_sdk}" ]]; then
            echo "ERROR: Could not read linked macOS SDK version from archived Loom executable." >&2
            exit 1
        fi
        if [[ "${host_sdk_major}" =~ ^[0-9]+$ && "${host_sdk_major}" -ge 26 ]]; then
            if [[ ! "${linked_sdk_major}" =~ ^[0-9]+$ || "${linked_sdk_major}" -lt 26 ]]; then
                echo "ERROR: Archived Loom linked SDK (${linked_sdk}) < 26.0 on host SDK ${host_sdk}; native Liquid Glass would be disabled." >&2
                exit 1
            fi
        fi
    )
}

verify_remote_release_assets() {
    local version="$1"
    local expected_zip_sha="$2"
    local expected_dmg_sha="$3"

    local zip_download_url="https://github.com/chaiwithcode/Loom/releases/download/v${version}/Loom-${version}-macOS.zip"
    local dmg_download_url="https://github.com/chaiwithcode/Loom/releases/download/v${version}/Loom-${version}.dmg"

    (
        local verify_zip_tmp verify_dmg_tmp
        verify_zip_tmp="$(mktemp "${TMPDIR:-/tmp}/loom-verify-zip.XXXXXX.zip")"
        verify_dmg_tmp="$(mktemp "${TMPDIR:-/tmp}/loom-verify-dmg.XXXXXX.dmg")"
        trap 'rm -f "${verify_zip_tmp}" "${verify_dmg_tmp}"' EXIT INT TERM

        echo "    Downloading and verifying ZIP asset..."
        curl -fsSL "${zip_download_url}" -o "${verify_zip_tmp}"
        local uploaded_zip_sha
        uploaded_zip_sha="$(shasum -a 256 "${verify_zip_tmp}" | awk '{print $1}')"
        if [[ "${uploaded_zip_sha}" != "${expected_zip_sha}" ]]; then
            echo "FATAL: Uploaded ZIP SHA-256 does not match canonical ZIP SHA-256!" >&2
            echo "Canonical: ${expected_zip_sha}" >&2
            echo "Uploaded:  ${uploaded_zip_sha}" >&2
            exit 1
        fi
        echo "==> Verified uploaded ZIP artifact checksum: ${uploaded_zip_sha} (MATCH)"

        echo "    Downloading and verifying DMG asset..."
        curl -fsSL "${dmg_download_url}" -o "${verify_dmg_tmp}"
        local uploaded_dmg_sha
        uploaded_dmg_sha="$(shasum -a 256 "${verify_dmg_tmp}" | awk '{print $1}')"
        if [[ "${uploaded_dmg_sha}" != "${expected_dmg_sha}" ]]; then
            echo "FATAL: Uploaded DMG SHA-256 does not match canonical DMG SHA-256!" >&2
            echo "Canonical: ${expected_dmg_sha}" >&2
            echo "Uploaded:  ${uploaded_dmg_sha}" >&2
            exit 1
        fi
        echo "==> Verified uploaded DMG artifact checksum: ${uploaded_dmg_sha} (MATCH)"
    )
}

dispatch_and_verify_pages() {
    local version="$1"
    local expected_build="$2"
    local appcast_url="$3"
    local pages_workflow="pages.yml"
    local pages_failed=0

    echo "==> Triggering a fresh '${pages_workflow}' run on main and verifying Sparkle Appcast..."
    if ! gh workflow view "${pages_workflow}" --repo chaiwithcode/Loom >/dev/null 2>&1; then
        echo "ERROR: Workflow '${pages_workflow}' not found or inaccessible in GitHub Actions." >&2
        return 1
    fi

    if ! gh workflow view "${pages_workflow}" --repo chaiwithcode/Loom --yaml 2>/dev/null | grep -q "workflow_dispatch"; then
        echo "ERROR: Workflow '${pages_workflow}' does not configure 'workflow_dispatch' trigger." >&2
        return 1
    fi

    # Snapshot existing workflow_dispatch run IDs so we never watch an unrelated pre-release run.
    local prior_ids
    prior_ids="$(gh run list --repo chaiwithcode/Loom --workflow "${pages_workflow}" --event workflow_dispatch --branch main --limit 20 --json databaseId -q '.[].databaseId' 2>/dev/null || true)"

    echo "    Dispatching GitHub Pages workflow '${pages_workflow}' on ref 'main'..."
    if ! gh workflow run "${pages_workflow}" --repo chaiwithcode/Loom --ref main; then
        echo "ERROR: Failed to dispatch '${pages_workflow}' via gh CLI." >&2
        pages_failed=1
    else
        local run_id=""
        local poll=1
        local max_polls=12
        while [[ "${poll}" -le "${max_polls}" ]]; do
            local candidate_ids candidate
            candidate_ids="$(gh run list --repo chaiwithcode/Loom --workflow "${pages_workflow}" --event workflow_dispatch --branch main --limit 10 --json databaseId -q '.[].databaseId' 2>/dev/null || true)"
            for candidate in ${candidate_ids}; do
                if ! grep -qx "${candidate}" <<<"${prior_ids}"; then
                    run_id="${candidate}"
                    break
                fi
            done
            if [[ -n "${run_id}" ]]; then
                break
            fi
            sleep 3
            poll=$((poll + 1))
        done

        if [[ -z "${run_id}" ]]; then
            echo "ERROR: Could not locate the newly dispatched '${pages_workflow}' run on main." >&2
            pages_failed=1
        else
            echo "    Watching newly dispatched Pages deployment run ${run_id}..."
            if ! gh run watch "${run_id}" --repo chaiwithcode/Loom --exit-status; then
                echo "ERROR: Pages workflow run ${run_id} failed!" >&2
                pages_failed=1
            fi
        fi
    fi

    echo "==> Verifying public Sparkle Appcast feed at ${appcast_url}..."
    local feed_verified=0
    local max_attempts=12
    local attempt=1
    local feed_tmp
    feed_tmp="$(mktemp "${TMPDIR:-/tmp}/loom-feed-verify.XXXXXX.xml")"

    while [[ "${attempt}" -le "${max_attempts}" ]]; do
        echo "    Checking public feed (attempt ${attempt}/${max_attempts})..."
        if curl -fsSL --max-time 10 "${appcast_url}" -o "${feed_tmp}" 2>/dev/null && \
           verify_appcast_xml "${feed_tmp}" "${version}" "${expected_build}" >/dev/null 2>&1; then
            feed_verified=1
            echo "==> Public Sparkle feed successfully verified for v${version}."
            break
        fi
        sleep 5
        attempt=$((attempt + 1))
    done
    rm -f "${feed_tmp}"

    if [[ "${feed_verified}" -eq 0 ]]; then
        echo "ERROR: Public Sparkle feed did not advertise valid v${version} within timeout." >&2
        pages_failed=1
    fi

    return "${pages_failed}"
}

# Read-only validation required before any public release mutation.
public_release_preflight() {
    local version="$1"
    local is_dry_run="${2:-0}"
    local tag="v${version}"

    local current_branch
    current_branch="$(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo "unknown")"
    if [[ "${current_branch}" != "main" ]]; then
        if [[ "${is_dry_run}" -eq 1 ]]; then
            echo "[WARN] Dry-run is running on branch '${current_branch}' (real --publish requires 'main')." >&2
        else
            echo "ERROR: Public release requires branch 'main' (currently on '${current_branch}')." >&2
            return 1
        fi
    fi

    local dirty
    dirty="$(git status --porcelain)"
    if [[ -n "${dirty}" ]]; then
        echo "ERROR: Public release requires a clean working tree." >&2
        return 1
    fi

    local app_bundle="${ROOT_DIR}/.build/Loom.app"
    local dmg="${ROOT_DIR}/dist/Loom-${version}.dmg"
    local zip="${ROOT_DIR}/dist/Loom-${version}-macOS.zip"
    local sums="${ROOT_DIR}/dist/SHA256SUMS.txt"
    local appcast="${ROOT_DIR}/dist/appcast.xml"
    local cask="${ROOT_DIR}/dist/chaiwithcode-loom.rb"
    [[ -d "${app_bundle}" && -f "${dmg}" && -f "${zip}" && -f "${sums}" && -f "${appcast}" && -f "${cask}" ]] || {
        echo "ERROR: Public release requires prepared app, ZIP, DMG, SHA256SUMS.txt, appcast.xml, and chaiwithcode-loom.rb." >&2
        return 1
    }

    verify_version_consistency "${version}" "${app_bundle}" || return 1
    local expected_build
    expected_build="$(read_expected_build_version)"

    local app_details dmg_details
    app_details="$(codesign -dv --verbose=4 "${app_bundle}" 2>&1)" || { echo "ERROR: App signature is unavailable." >&2; return 1; }
    dmg_details="$(codesign -dv --verbose=4 "${dmg}" 2>&1)" || { echo "ERROR: DMG signature is unavailable." >&2; return 1; }
    if ! grep -q 'Authority=Developer ID Application:' <<<"${app_details}" || ! grep -q 'Authority=Developer ID Application:' <<<"${dmg_details}"; then
        echo "ERROR: App and DMG must be signed with a Developer ID Application identity." >&2
        return 1
    fi
    if ! grep -Eq 'flags=.*runtime' <<<"${app_details}"; then
        echo "ERROR: App signature does not enable the hardened runtime." >&2
        return 1
    fi
    codesign --verify --deep --strict --verbose=2 "${app_bundle}" || return 1
    codesign --verify --strict --verbose=2 "${dmg}" || return 1
    xcrun stapler validate "${app_bundle}" || { echo "ERROR: App notarization ticket is not stapled and valid." >&2; return 1; }
    xcrun stapler validate "${dmg}" || { echo "ERROR: DMG notarization ticket is not stapled and valid." >&2; return 1; }
    spctl --assess -vv --type execute "${app_bundle}" || { echo "ERROR: Gatekeeper rejected the app." >&2; return 1; }
    spctl --assess -vv --type open --context context:primary-signature "${dmg}" || { echo "ERROR: Gatekeeper rejected the DMG." >&2; return 1; }

    local expected_zip expected_dmg actual_zip actual_dmg zip_size
    expected_zip="$(awk -v name="Loom-${version}-macOS.zip" '$2 == name {print $1}' "${sums}")"
    expected_dmg="$(awk -v name="Loom-${version}.dmg" '$2 == name {print $1}' "${sums}")"
    actual_zip="$(shasum -a 256 "${zip}" | awk '{print $1}')"
    actual_dmg="$(shasum -a 256 "${dmg}" | awk '{print $1}')"
    if [[ -z "${expected_zip}" || "${expected_zip}" != "${actual_zip}" || -z "${expected_dmg}" || "${expected_dmg}" != "${actual_dmg}" ]]; then
        echo "ERROR: Prepared ZIP/DMG checksums do not match SHA256SUMS.txt." >&2
        return 1
    fi

    zip_size="$(wc -c < "${zip}" | tr -d ' ')"
    verify_archived_zip_bundle "${zip}" "${version}" "${expected_build}" || return 1
    verify_appcast_xml "${appcast}" "${version}" "${expected_build}" "${zip_size}" || return 1
    verify_cask_file "${cask}" "${version}" "${actual_zip}" || return 1

    local head_sha local_tag_sha local_tag_object_sha remote_tag_sha remote_tag_object_sha remote_refs
    head_sha="$(git rev-parse HEAD^{commit})"
    if git rev-parse "${tag}^{commit}" >/dev/null 2>&1; then
        local_tag_sha="$(git rev-parse "${tag}^{commit}")"
        local_tag_object_sha="$(git rev-parse "${tag}")"
        if [[ "${local_tag_sha}" != "${head_sha}" ]]; then
            echo "ERROR: Local tag ${tag} does not point at HEAD." >&2
            return 1
        fi
    fi
    remote_refs="$(git ls-remote origin "refs/tags/${tag}" "refs/tags/${tag}^{}")" || { echo "ERROR: Unable to verify remote tag ${tag}." >&2; return 1; }
    remote_tag_object_sha="$(awk -v ref="refs/tags/${tag}" '$2 == ref {print $1}' <<<"${remote_refs}")"
    remote_tag_sha="$(awk -v ref="refs/tags/${tag}^{}" '$2 == ref {print $1}' <<<"${remote_refs}")"
    if [[ -z "${remote_tag_sha}" ]]; then
        remote_tag_sha="${remote_tag_object_sha}"
    fi
    if [[ -n "${remote_tag_sha}" && "${remote_tag_sha}" != "${head_sha}" ]]; then
        echo "ERROR: Remote tag ${tag} does not point at HEAD (${head_sha})." >&2
        return 1
    fi
    if [[ -n "${remote_tag_object_sha}" && -z "${local_tag_object_sha:-}" ]]; then
        echo "ERROR: Remote tag ${tag} exists but is missing locally; fetch it before publishing." >&2
        return 1
    fi
    if [[ -n "${local_tag_object_sha:-}" && -n "${remote_tag_object_sha}" && "${local_tag_object_sha}" != "${remote_tag_object_sha}" ]]; then
        echo "ERROR: Local and remote tag ${tag} have different object SHAs." >&2
        return 1
    fi

    if gh release view "${tag}" --repo chaiwithcode/Loom >/dev/null 2>&1; then
        echo "ERROR: GitHub Release ${tag} already exists; refusing to replace immutable assets." >&2
        return 1
    fi
}

# -----------------------------------------------------------------------------
# Mode 3: Publish Release
# -----------------------------------------------------------------------------
run_publish() {
    local version="$1"
    shift
    local auto_yes=0
    local dry_run=0
    for arg in "$@"; do
        case "${arg}" in
            --yes|-y)
                auto_yes=1
                ;;
            --dry-run)
                dry_run=1
                ;;
            *)
                echo "ERROR: Unknown option for --publish: '${arg}'" >&2
                exit 1
                ;;
        esac
    done

    print_header
    if [[ "${dry_run}" -eq 1 ]]; then
        echo "==> Initiating DRY-RUN publish validation for release v${version}..."
    else
        echo "==> Initiating publish workflow for release v${version}..."
    fi
    echo ""

    public_release_preflight "${version}" "${dry_run}" || exit 1

    local dist_dir="${ROOT_DIR}/dist"
    local canonical_zip="${dist_dir}/Loom-${version}-macOS.zip"
    local canonical_dmg="${dist_dir}/Loom-${version}.dmg"
    local sums_file="${dist_dir}/SHA256SUMS.txt"
    local appcast_file="${dist_dir}/appcast.xml"
    local expected_build
    expected_build="$(read_expected_build_version)"

    # Verify artifacts exist
    if [[ ! -f "${canonical_zip}" || ! -f "${canonical_dmg}" || ! -f "${sums_file}" ]]; then
        echo "ERROR: Prepared release artifacts not found for version ${version}!" >&2
        echo "Required: ${canonical_zip}, ${canonical_dmg}, and ${sums_file}" >&2
        echo "Please run './scripts/release.sh ${version} --prepare' first." >&2
        exit 1
    fi

    # Verify SHA-256 integrity for BOTH ZIP and DMG
    echo "==> Verifying artifact checksum integrity..."
    local expected_zip_sha
    expected_zip_sha="$(grep "Loom-${version}-macOS.zip" "${sums_file}" 2>/dev/null | awk '{print $1}' || true)"
    local computed_zip_sha
    computed_zip_sha="$(shasum -a 256 "${canonical_zip}" | awk '{print $1}')"

    if [[ -z "${expected_zip_sha}" || "${expected_zip_sha}" != "${computed_zip_sha}" ]]; then
        echo "FATAL: Checksum mismatch for ${canonical_zip}!" >&2
        echo "Expected: ${expected_zip_sha}" >&2
        echo "Actual:   ${computed_zip_sha}" >&2
        echo "Artifact may have been corrupted or rebuilt. Aborting publish!" >&2
        exit 1
    fi

    local expected_dmg_sha
    expected_dmg_sha="$(grep "Loom-${version}.dmg" "${sums_file}" 2>/dev/null | awk '{print $1}' || true)"
    local computed_dmg_sha
    computed_dmg_sha="$(shasum -a 256 "${canonical_dmg}" | awk '{print $1}')"

    if [[ -z "${expected_dmg_sha}" || "${expected_dmg_sha}" != "${computed_dmg_sha}" ]]; then
        echo "FATAL: Checksum mismatch for ${canonical_dmg}!" >&2
        echo "Expected: ${expected_dmg_sha}" >&2
        echo "Actual:   ${computed_dmg_sha}" >&2
        echo "Artifact may have been corrupted or rebuilt. Aborting publish!" >&2
        exit 1
    fi

    local release_assets=("${canonical_zip}" "${canonical_dmg}" "${sums_file}")
    if [[ -f "${appcast_file}" ]]; then
        release_assets+=("${appcast_file}")
    fi
    local notes_file="${dist_dir}/RELEASE_NOTES_v${version}.md"
    local appcast_url="https://chaiwithcode.github.io/Loom/appcast.xml"

    echo ""
    echo "----------------------------------------------------------"
    echo "Target Release:   v${version} (build ${expected_build})"
    echo "Artifact (ZIP):   ${canonical_zip}"
    echo "ZIP SHA:          ${computed_zip_sha}"
    echo "Artifact (DMG):   ${canonical_dmg}"
    echo "DMG SHA:          ${computed_dmg_sha}"
    echo "Destination:      GitHub Releases, Sparkle Pages, Homebrew Tap"
    echo "----------------------------------------------------------"
    echo ""

    if [[ "${dry_run}" -eq 1 ]]; then
        echo "==> DRY-RUN: Preflight and checksum validation PASSED. Planned commands (none executed):"
        if ! git rev-parse "v${version}" >/dev/null 2>&1; then
            echo "  1. git tag -a \"v${version}\" -m \"Release v${version}\""
        else
            echo "  1. (skip) Local tag v${version} already exists at HEAD"
        fi
        if ! git ls-remote --tags origin "refs/tags/v${version}" | grep -q "refs/tags/v${version}"; then
            echo "  2. git push origin \"v${version}\""
        else
            echo "  2. (skip) Remote tag v${version} already exists on origin at HEAD"
        fi
        if [[ -f "${notes_file}" ]]; then
            echo "  3. gh release create \"v${version}\" ${release_assets[*]} --repo chaiwithcode/Loom --verify-tag --title \"v${version}\" --notes-file \"${notes_file}\""
        else
            echo "  3. gh release create \"v${version}\" ${release_assets[*]} --repo chaiwithcode/Loom --verify-tag --title \"v${version}\" --generate-notes"
        fi
        echo "  4. Verify downloaded GitHub Release assets match ZIP/DMG SHA-256 checksums"
        echo "  5. bash \"${ROOT_DIR}/scripts/update-homebrew-tap.sh\" \"${version}\" \"${computed_zip_sha}\" --sync"
        echo "  6. gh workflow run pages.yml --repo chaiwithcode/Loom --ref main (watch new run & verify ${appcast_url})"
        echo "  7. Verify Homebrew cask: brew update && brew info --cask chaiwithcode/tap/chaiwithcode-loom"
        echo "=========================================================="
        exit 0
    fi

    # Confirmation prompt
    if [[ "${auto_yes}" -eq 0 ]]; then
        read -r -p "Are you sure you want to publish Loom v${version}? (Type 'yes' to proceed): " confirmation
        if [[ "${confirmation}" != "yes" && "${confirmation}" != "y" ]]; then
            echo "Publish aborted by user."
            exit 0
        fi
    fi

    # Step 1: Create and push git tag if needed
    echo "==> Step 1: Checking Git tag v${version}..."
    if ! git rev-parse "v${version}" >/dev/null 2>&1; then
        echo "    Creating local git tag v${version}..."
        git tag -a "v${version}" -m "Release v${version}"
    fi
    if ! git ls-remote --tags origin "refs/tags/v${version}" | grep -q "refs/tags/v${version}"; then
        echo "    Pushing git tag v${version} to origin..."
        git push origin "v${version}"
    else
        echo "    Git tag v${version} already exists on origin."
    fi

    # Step 2: Publish canonical assets to GitHub Release
    echo "==> Step 2: Publishing release assets to GitHub Release v${version}..."
    if gh release view "v${version}" --repo chaiwithcode/Loom >/dev/null 2>&1; then
        echo "ERROR: GitHub Release v${version} appeared after preflight; refusing to attach or replace assets." >&2
        exit 1
    else
        echo "    Creating new GitHub Release v${version}..."
        if [[ -f "${notes_file}" ]]; then
            gh release create "v${version}" "${release_assets[@]}" \
                --repo chaiwithcode/Loom \
                --verify-tag \
                --title "v${version}" \
                --notes-file "${notes_file}"
        else
            gh release create "v${version}" "${release_assets[@]}" \
                --repo chaiwithcode/Loom \
                --verify-tag \
                --title "v${version}" \
                --generate-notes
        fi
    fi

    # Step 3: Verify uploaded assets on GitHub
    echo "==> Step 3: Verifying uploaded assets on GitHub..."
    verify_remote_release_assets "${version}" "${computed_zip_sha}" "${computed_dmg_sha}"

    # Step 4: Synchronize Homebrew Tap (strictly with ZIP SHA)
    echo "==> Step 4: Updating Homebrew tap chaiwithcode/homebrew-tap..."
    bash "${ROOT_DIR}/scripts/update-homebrew-tap.sh" "${version}" "${computed_zip_sha}" --sync
    echo "    Note: After tap update merges, verify with: brew update && brew info --cask chaiwithcode/tap/chaiwithcode-loom"

    # Step 5 & 6: Dispatch a fresh Pages run on main and verify public Sparkle Appcast feed
    echo "==> Step 5: Deploying Sparkle Appcast update on GitHub Pages..."
    local pages_failed=0
    if ! dispatch_and_verify_pages "${version}" "${expected_build}" "${appcast_url}"; then
        pages_failed=1
    fi

    # Report final publish outcome
    if [[ "${pages_failed}" -ne 0 ]]; then
        echo ""
        echo "=========================================================="
        echo "PARTIAL FAILURE: Release v${version} partially published!"
        echo "  • GitHub Release: SUCCESS (https://github.com/chaiwithcode/Loom/releases/tag/v${version})"
        echo "  • Homebrew Tap:   SUCCESS (chaiwithcode/homebrew-tap)"
        echo "  • Sparkle Pages:  FAILED (Update feed did not update or failed verification)"
        echo ""
        echo "Recovery Steps:"
        echo "  1. Re-run post-release steps: ./scripts/release.sh ${version} --resume-post-release"
        echo "  2. Inspect workflow:          gh run list --repo chaiwithcode/Loom --workflow pages.yml"
        echo "  3. Verify public feed:        curl -sSL ${appcast_url} | grep '${version}'"
        echo "=========================================================="
        exit 1
    fi

    echo ""
    echo "=========================================================="
    echo "SUCCESS: Loom v${version} successfully published!"
    echo "Release:   https://github.com/chaiwithcode/Loom/releases/tag/v${version}"
    echo "Appcast:   ${appcast_url}"
    echo "Homebrew:  brew install --cask chaiwithcode/tap/chaiwithcode-loom"
    echo "Verify:    brew update && brew info --cask chaiwithcode/tap/chaiwithcode-loom"
    echo "=========================================================="
}

# -----------------------------------------------------------------------------
# Mode 4: Resume Post-Release Steps (Interrupted Release Recovery)
# -----------------------------------------------------------------------------
run_resume_post_release() {
    local version="$1"
    shift
    local auto_yes=0
    for arg in "$@"; do
        case "${arg}" in
            --yes|-y)
                auto_yes=1
                ;;
            *)
                echo "ERROR: Unknown option for --resume-post-release: '${arg}'" >&2
                exit 1
                ;;
        esac
    done

    print_header
    echo "==> Resuming post-release steps for existing release v${version}..."
    echo ""

    if [[ ! "${version}" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?(-[a-zA-Z0-9.]+)?$ ]]; then
        echo "ERROR: Invalid version format: '${version}' (expected X.Y or X.Y.Z)" >&2
        exit 1
    fi

    local dist_dir="${ROOT_DIR}/dist"
    local canonical_zip="${dist_dir}/Loom-${version}-macOS.zip"
    local canonical_dmg="${dist_dir}/Loom-${version}.dmg"
    local sums_file="${dist_dir}/SHA256SUMS.txt"
    local appcast_file="${dist_dir}/appcast.xml"
    local cask_file="${dist_dir}/chaiwithcode-loom.rb"
    local appcast_url="https://chaiwithcode.github.io/Loom/appcast.xml"

    if [[ ! -f "${canonical_zip}" || ! -f "${canonical_dmg}" || ! -f "${sums_file}" || ! -f "${appcast_file}" || ! -f "${cask_file}" ]]; then
        echo "ERROR: Resume requires local ZIP, DMG, SHA256SUMS.txt, appcast.xml, and chaiwithcode-loom.rb in dist/." >&2
        exit 1
    fi

    verify_version_consistency "${version}" "${ROOT_DIR}/.build/Loom.app" || exit 1
    local expected_build
    expected_build="$(read_expected_build_version)"

    local expected_zip_sha expected_dmg_sha computed_zip_sha computed_dmg_sha zip_size
    expected_zip_sha="$(awk -v name="Loom-${version}-macOS.zip" '$2 == name {print $1}' "${sums_file}")"
    expected_dmg_sha="$(awk -v name="Loom-${version}.dmg" '$2 == name {print $1}' "${sums_file}")"
    computed_zip_sha="$(shasum -a 256 "${canonical_zip}" | awk '{print $1}')"
    computed_dmg_sha="$(shasum -a 256 "${canonical_dmg}" | awk '{print $1}')"
    if [[ -z "${expected_zip_sha}" || "${expected_zip_sha}" != "${computed_zip_sha}" || -z "${expected_dmg_sha}" || "${expected_dmg_sha}" != "${computed_dmg_sha}" ]]; then
        echo "ERROR: Local ZIP/DMG checksums do not match dist/SHA256SUMS.txt." >&2
        exit 1
    fi

    zip_size="$(wc -c < "${canonical_zip}" | tr -d ' ')"
    verify_appcast_xml "${appcast_file}" "${version}" "${expected_build}" "${zip_size}" || exit 1
    verify_cask_file "${cask_file}" "${version}" "${computed_zip_sha}" || exit 1

    if ! gh release view "v${version}" --repo chaiwithcode/Loom >/dev/null 2>&1; then
        echo "ERROR: Remote GitHub Release v${version} does not exist. Use --publish instead." >&2
        exit 1
    fi

    echo "==> Verifying remote GitHub Release v${version} assets match local SHA256SUMS.txt..."
    verify_remote_release_assets "${version}" "${computed_zip_sha}" "${computed_dmg_sha}"

    (
        local remote_appcast_dir
        remote_appcast_dir="$(mktemp -d "${TMPDIR:-/tmp}/loom-remote-appcast.XXXXXX")"
        trap 'rm -rf "${remote_appcast_dir}"' EXIT INT TERM
        gh release download "v${version}" --repo chaiwithcode/Loom --pattern "appcast.xml" --dir "${remote_appcast_dir}" || {
            echo "ERROR: Failed to download appcast.xml from GitHub Release v${version}." >&2
            exit 1
        }
        verify_appcast_xml "${remote_appcast_dir}/appcast.xml" "${version}" "${expected_build}" "${zip_size}" || exit 1
    ) || exit 1

    echo "==> Remote release v${version} ZIP, DMG, and appcast verified against local artifacts."

    if [[ "${auto_yes}" -eq 0 ]]; then
        read -r -p "Proceed with Homebrew tap sync and fresh Pages dispatch for v${version}? (Type 'yes' to proceed): " confirmation
        if [[ "${confirmation}" != "yes" && "${confirmation}" != "y" ]]; then
            echo "Post-release resume aborted by user."
            exit 0
        fi
    fi

    echo "==> Step 1: Updating Homebrew tap chaiwithcode/homebrew-tap..."
    bash "${ROOT_DIR}/scripts/update-homebrew-tap.sh" "${version}" "${computed_zip_sha}" --sync
    echo "    Note: After tap update merges, verify with: brew update && brew info --cask chaiwithcode/tap/chaiwithcode-loom"

    echo "==> Step 2: Deploying Sparkle Appcast update on GitHub Pages..."
    if ! dispatch_and_verify_pages "${version}" "${expected_build}" "${appcast_url}"; then
        echo ""
        echo "=========================================================="
        echo "PARTIAL FAILURE: Post-release resume failed on Sparkle Pages for v${version}."
        echo "Inspect workflow: gh run list --repo chaiwithcode/Loom --workflow pages.yml"
        echo "=========================================================="
        exit 1
    fi

    echo ""
    echo "=========================================================="
    echo "SUCCESS: Post-release steps completed for Loom v${version}!"
    echo "Release:   https://github.com/chaiwithcode/Loom/releases/tag/v${version}"
    echo "Appcast:   ${appcast_url}"
    echo "Verify:    brew update && brew info --cask chaiwithcode/tap/chaiwithcode-loom"
    echo "=========================================================="
}

# -----------------------------------------------------------------------------
# Main CLI Dispatcher
# -----------------------------------------------------------------------------
main() {
    if [[ $# -eq 0 ]]; then
        print_usage
        exit 1
    fi

    case "$1" in
        --check|check)
            run_check
            ;;
        --help|-h|help)
            print_usage
            ;;
        *)
            local ver="$1"
            shift
            if [[ $# -eq 0 ]]; then
                echo "ERROR: Missing action for version ${ver}. Specify --prepare, --publish, or --resume-post-release." >&2
                print_usage
                exit 1
            fi
            case "$1" in
                --prepare|prepare)
                    shift
                    run_prepare "${ver}" "$@"
                    ;;
                --publish|publish)
                    shift
                    run_publish "${ver}" "$@"
                    ;;
                --resume-post-release|resume-post-release)
                    shift
                    run_resume_post_release "${ver}" "$@"
                    ;;
                *)
                    echo "ERROR: Unknown command '$1'" >&2
                    print_usage
                    exit 1
                    ;;
            esac
            ;;
    esac
}

main "$@"
