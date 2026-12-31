#!/usr/bin/env bash
set -euo pipefail

# Packages verified Skydive.app release artifacts for Apple silicon (arm64):
#   - Skydive-<version>-arm64.dmg       (Skydive.app + Applications symlink, UDZO)
#   - Skydive-<version>-arm64.zip       (ditto archive preserving resource forks)
#   - Skydive-<version>-arm64.dmg.sha256
#   - Skydive-<version>-arm64.zip.sha256
#   - SHA256SUMS.txt
#
# Checksum files strictly use basename-only entries (zero directory or home paths).

SCRIPT_PATH="${BASH_SOURCE[0]}"
SCRIPT_DIR=""
REPO_ROOT=""
SOURCE_INFO_PLIST=""

read_default_version() {
    local raw=""
    if [[ -f "${SOURCE_INFO_PLIST}" && -x /usr/libexec/PlistBuddy ]]; then
        raw="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "${SOURCE_INFO_PLIST}" 2>/dev/null || true)"
    fi
    raw="$(printf '%s' "${raw}" | tr -d '\r\n' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
    printf '%s\n' "${raw:-0.1.0}"
}

canonicalize_path() {
    python3 - "$1" <<'PY'
import os, sys
raw = sys.argv[1]
if "\n" in raw or "\r" in raw:
    sys.stderr.write("Invalid path: newline characters are not allowed\n")
    sys.exit(64)
real = os.path.realpath(raw)
if "\n" in real or "\r" in real:
    sys.stderr.write("Invalid resolved path: newline characters are not allowed\n")
    sys.exit(64)
print(real)
PY
}

is_path_equal_or_inside() {
    python3 - "$1" "$2" <<'PY'
import os, sys
cur, cont = os.path.realpath(sys.argv[1]), os.path.realpath(sys.argv[2])
while True:
    try:
        if os.path.samefile(cur, cont): sys.exit(0)
    except OSError: pass
    parent = os.path.dirname(cur)
    if parent == cur: sys.exit(1)
    cur = parent
PY
}

VERSION=""
VERSION_SET=0
OUTPUT_DIR=""
OUTPUT_DIR_SET=0
APP_DIR=""
SKIP_BUILD=0

usage() {
    cat <<'EOF'
Usage:
  Scripts/package-release-dmg.sh [options]

Options:
  --version <ver>       Release version string (default: BundleResources/Info.plist
                        CFBundleShortVersionString, fallback: 0.1.0)
  --output-dir <dir>    Destination directory for release artifacts
                        (default: .build/release-dist)
  -o <dir>              Short alias for --output-dir
  --app-dir <dir>       Existing directory containing Skydive.app (skips rebuild)
  --skip-build          Skip rebuilding Skydive.app; defaults --app-dir to
                        .build/adhoc-apps if not specified
  -h, --help            Show this help message

Outputs (written to --output-dir):
  Skydive-<version>-arm64.dmg
  Skydive-<version>-arm64.zip
  Skydive-<version>-arm64.dmg.sha256
  Skydive-<version>-arm64.zip.sha256
  SHA256SUMS.txt
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --version)
            [[ $# -ge 2 ]] || { echo "Missing value after $1" >&2; exit 64; }
            VERSION="$2"; VERSION_SET=1; shift 2 ;;
        --output-dir|-o)
            [[ $# -ge 2 ]] || { echo "Missing value after $1" >&2; exit 64; }
            OUTPUT_DIR="$2"; OUTPUT_DIR_SET=1; shift 2 ;;
        --app-dir)
            [[ $# -ge 2 ]] || { echo "Missing value after $1" >&2; exit 64; }
            APP_DIR="$2"; shift 2 ;;
        --skip-build) SKIP_BUILD=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *)
            echo "Unknown option: $1" >&2
            usage >&2
            exit 64
            ;;
    esac
done

if ! command -v python3 >/dev/null 2>&1; then
    echo "Error: python3 is required for safe release packaging" >&2
    exit 69
fi

if [[ "${SCRIPT_PATH}" == *$'\n'* || "${SCRIPT_PATH}" == *$'\r'* ]]; then
    echo "Invalid script path: path cannot contain newlines" >&2
    exit 64
fi
if [[ "${PWD:-}" == *$'\n'* || "${PWD:-}" == *$'\r'* ]]; then
    echo "Invalid working directory: path cannot contain newlines" >&2
    exit 64
fi
SCRIPT_REAL="$(canonicalize_path "${SCRIPT_PATH}")"
SCRIPT_DIR="$(dirname "${SCRIPT_REAL}")"
REPO_ROOT="$(canonicalize_path "${SCRIPT_DIR}/..")"
SOURCE_INFO_PLIST="${REPO_ROOT}/BundleResources/Info.plist"

if [[ "${VERSION_SET}" -eq 0 ]]; then
    VERSION="$(read_default_version)"
fi
if [[ "${OUTPUT_DIR_SET}" -eq 0 ]]; then
    OUTPUT_DIR="${REPO_ROOT}/.build/release-dist"
fi

if [[ ! "${VERSION}" =~ ^[A-Za-z0-9._+-]+$ || "${VERSION}" == *".."* ]]; then
    echo "Invalid --version value: ${VERSION}" >&2
    exit 64
fi
if [[ -z "${OUTPUT_DIR}" || "${OUTPUT_DIR}" == *$'\n'* || "${OUTPUT_DIR}" == *$'\r'* ]]; then
    echo "Invalid --output-dir value: path cannot be empty or contain newlines" >&2
    exit 64
fi
if [[ "${APP_DIR}" == *$'\n'* || "${APP_DIR}" == *$'\r'* ]]; then
    echo "Invalid --app-dir value: path cannot contain newlines" >&2
    exit 64
fi
if [[ "${TMPDIR:-}" == *$'\n'* || "${TMPDIR:-}" == *$'\r'* ]]; then
    echo "Invalid TMPDIR value: path cannot contain newlines" >&2
    exit 64
fi

OUTPUT_DIR_REAL="$(canonicalize_path "${OUTPUT_DIR}")"
if [[ -e "${OUTPUT_DIR_REAL}" && ! -d "${OUTPUT_DIR_REAL}" ]]; then
    echo "Invalid --output-dir value: ${OUTPUT_DIR_REAL} is not a directory" >&2
    exit 64
fi

TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/skydive-release-dmg.XXXXXX")"
PUBLISH_TMP_DIR=""
cleanup() {
    [[ -n "${PUBLISH_TMP_DIR:-}" && -d "${PUBLISH_TMP_DIR}" ]] && rm -rf "${PUBLISH_TMP_DIR}" || true
    [[ -n "${TMP_ROOT:-}" && -d "${TMP_ROOT}" ]] && rm -rf "${TMP_ROOT}" || true
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

APP_STAGE_DIR="${TMP_ROOT}/app-stage"
DMG_STAGE_DIR="${TMP_ROOT}/dmg-stage"
OUT_STAGE_DIR="${TMP_ROOT}/out-stage"

if [[ "${SKIP_BUILD}" -eq 0 && -z "${APP_DIR}" ]]; then
    PACKAGE_ADHOC="${REPO_ROOT}/Scripts/package-adhoc-apps.sh"
    if [[ ! -x "${PACKAGE_ADHOC}" ]]; then
        echo "Expected executable packaging script not found: ${PACKAGE_ADHOC}" >&2
        exit 66
    fi
    mkdir -p "${APP_STAGE_DIR}"
    "${PACKAGE_ADHOC}" --configuration release --output-dir "${APP_STAGE_DIR}"
    INPUT_APP_PATH="${APP_STAGE_DIR}/Skydive.app"
else
    if [[ -z "${APP_DIR}" ]]; then
        APP_DIR="${REPO_ROOT}/.build/adhoc-apps"
    fi
    if [[ ! -d "${APP_DIR}" ]]; then
        echo "App directory does not exist: ${APP_DIR}" >&2
        exit 66
    fi
    APP_DIR="$(canonicalize_path "${APP_DIR}")"
    INPUT_APP_PATH="${APP_DIR}/Skydive.app"
fi

if [[ ! -d "${INPUT_APP_PATH}" ]]; then
    echo "Verification failed: missing app bundle ${INPUT_APP_PATH}" >&2
    exit 66
fi
INPUT_APP_REAL="$(canonicalize_path "${INPUT_APP_PATH}")"
if is_path_equal_or_inside "${OUTPUT_DIR_REAL}" "${INPUT_APP_REAL}"; then
    echo "Refusing --output-dir equal to or inside input app bundle: ${OUTPUT_DIR_REAL}" >&2
    exit 64
fi

verify_app_bundle() {
    local app_path="$1"

    if [[ ! -d "${app_path}" ]]; then
        echo "Verification failed: missing app bundle ${app_path}" >&2
        exit 66
    fi

    local app_info_plist="${app_path}/Contents/Info.plist"
    if [[ ! -f "${app_info_plist}" ]]; then
        echo "Verification failed: missing Contents/Info.plist" >&2
        exit 66
    fi
    plutil -lint "${app_info_plist}" >/dev/null

    local bundle_exec=""
    bundle_exec="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "${app_info_plist}" 2>/dev/null || true)"
    bundle_exec="$(printf '%s' "${bundle_exec}" | tr -d '\r\n')"
    if [[ -z "${bundle_exec}" || "${bundle_exec}" == *"/"* ]]; then
        echo "Verification failed: invalid CFBundleExecutable in Info.plist" >&2
        exit 70
    fi

    local exec_path="${app_path}/Contents/MacOS/${bundle_exec}"
    if [[ ! -x "${exec_path}" ]]; then
        echo "Verification failed: executable missing or not executable: Contents/MacOS/${bundle_exec}" >&2
        exit 66
    fi

    local file_desc=""
    file_desc="$(file -b "${exec_path}")"
    if [[ "${file_desc}" != *"Mach-O"* || "${file_desc}" != *"arm64"* ]]; then
        echo "Verification failed: Contents/MacOS/${bundle_exec} is not Mach-O arm64 (${file_desc})" >&2
        exit 70
    fi

    if command -v lipo >/dev/null 2>&1; then
        local archs=""
        archs="$(lipo -archs "${exec_path}" 2>/dev/null || true)"
        if [[ " ${archs} " != *" arm64 "* ]]; then
            echo "Verification failed: lipo reports no arm64 slice (${archs})" >&2
            exit 70
        fi
    fi

    local resources_dir="${app_path}/Contents/Resources"
    local font_name=""
    for font_name in \
        "IBMPlexSansJP-Regular.otf" \
        "IBMPlexSansJP-Medium.otf" \
        "IBMPlexSansJP-SemiBold.otf" \
        "ShareTechMono-Regular.ttf"; do
        if [[ ! -f "${resources_dir}/Fonts/${font_name}" ]]; then
            echo "Verification failed: missing bundled font Contents/Resources/Fonts/${font_name}" >&2
            exit 66
        fi
        if [[ ! -f "${resources_dir}/Skydive_SkydiveUI.bundle/Fonts/${font_name}" ]]; then
            echo "Verification failed: missing module font Contents/Resources/Skydive_SkydiveUI.bundle/Fonts/${font_name}" >&2
            exit 66
        fi
    done

    codesign --verify --deep --strict "${app_path}"

    local dv_output=""
    if ! dv_output="$(codesign -dvv "${app_path}" 2>&1)"; then
        echo "Verification failed: codesign -dvv failed for ${app_path}" >&2
        exit 70
    fi
    if ! grep -Eq '^CodeDirectory .*flags=0x[0-9a-fA-F]+\(([^),]*,)*runtime(,[^)]*)?\)' <<< "${dv_output}"; then
        echo "Verification failed: Hardened Runtime flag missing on ${app_path}" >&2
        exit 70
    fi

    local entitlements_xml=""
    if ! entitlements_xml="$(codesign -d --entitlements - --xml "${app_path}" 2>/dev/null)"; then
        echo "Verification failed: unable to read entitlements for ${app_path}" >&2
        exit 70
    fi
    if [[ "${entitlements_xml}" == *"com.apple.security.app-sandbox"* ]]; then
        echo "Verification failed: forbidden com.apple.security.app-sandbox entitlement present" >&2
        exit 70
    fi
    if [[ "${entitlements_xml}" == *"com.apple.developer.private-cloud-compute"* ]]; then
        echo "Verification failed: forbidden com.apple.developer.private-cloud-compute entitlement present" >&2
        exit 70
    fi
}

mkdir -p "${DMG_STAGE_DIR}" "${OUT_STAGE_DIR}"
STAGED_APP_PATH="${DMG_STAGE_DIR}/Skydive.app"
ditto "${INPUT_APP_REAL}" "${STAGED_APP_PATH}"

verify_app_bundle "${STAGED_APP_PATH}"

DMG_NAME="Skydive-${VERSION}-arm64.dmg"
ZIP_NAME="Skydive-${VERSION}-arm64.zip"
DMG_SHA_NAME="${DMG_NAME}.sha256"
ZIP_SHA_NAME="${ZIP_NAME}.sha256"
SUMS_NAME="SHA256SUMS.txt"
ARTIFACTS=("${DMG_NAME}" "${ZIP_NAME}" "${DMG_SHA_NAME}" "${ZIP_SHA_NAME}" "${SUMS_NAME}")

ditto -c -k --sequesterRsrc --keepParent "${STAGED_APP_PATH}" "${OUT_STAGE_DIR}/${ZIP_NAME}"

ln -s /Applications "${DMG_STAGE_DIR}/Applications"
hdiutil create -volname "Skydive" -srcfolder "${DMG_STAGE_DIR}" \
    -ov -format UDZO "${OUT_STAGE_DIR}/${DMG_NAME}"

(
    cd "${OUT_STAGE_DIR}"
    shasum -a 256 "${DMG_NAME}" > "${DMG_SHA_NAME}"
    shasum -a 256 "${ZIP_NAME}" > "${ZIP_SHA_NAME}"
    shasum -a 256 "${DMG_NAME}" "${ZIP_NAME}" > "${SUMS_NAME}"
    shasum -a 256 -c "${DMG_SHA_NAME}"
    shasum -a 256 -c "${ZIP_SHA_NAME}"
    shasum -a 256 -c "${SUMS_NAME}"
)

for checksum_name in "${DMG_SHA_NAME}" "${ZIP_SHA_NAME}" "${SUMS_NAME}"; do
    checksum_path="${OUT_STAGE_DIR}/${checksum_name}"
    if grep -q '/' "${checksum_path}"; then
        echo "Verification failed: directory path detected in ${checksum_name}" >&2
        exit 70
    fi
    if grep -qEv '^[0-9a-f]{64}  [^/]+$' "${checksum_path}"; then
        echo "Verification failed: unexpected checksum line format in ${checksum_name}" >&2
        exit 70
    fi
done

mkdir -p "${OUTPUT_DIR_REAL}"
OUTPUT_DIR="$(canonicalize_path "${OUTPUT_DIR_REAL}")"
for artifact in "${ARTIFACTS[@]}"; do
    if [[ -d "${OUTPUT_DIR}/${artifact}" ]]; then echo "Refusing to publish: destination artifact is an existing directory: ${OUTPUT_DIR}/${artifact}" >&2; exit 73; fi
done
PUBLISH_TMP_DIR="$(mktemp -d "${OUTPUT_DIR}/.skydive-release-publish.XXXXXX")"
for artifact in "${ARTIFACTS[@]}"; do
    mv "${OUT_STAGE_DIR}/${artifact}" "${PUBLISH_TMP_DIR}/${artifact}"
done
for artifact in "${ARTIFACTS[@]}"; do
    python3 -c 'import os, sys; os.replace(sys.argv[1], sys.argv[2])' "${PUBLISH_TMP_DIR}/${artifact}" "${OUTPUT_DIR}/${artifact}"
done
rmdir "${PUBLISH_TMP_DIR}"
PUBLISH_TMP_DIR=""
for artifact in "${ARTIFACTS[@]}"; do
    [[ -f "${OUTPUT_DIR}/${artifact}" && ! -L "${OUTPUT_DIR}/${artifact}" ]] || { echo "Verification failed: published artifact is not a regular file: ${OUTPUT_DIR}/${artifact}" >&2; exit 70; }
done
(cd "${OUTPUT_DIR}" && shasum -a 256 -c "${SUMS_NAME}")

printf 'Packaged verified Skydive %s release artifacts in %s:\n' "${VERSION}" "${OUTPUT_DIR}"
printf '  - %s\n' "${ARTIFACTS[@]}"
