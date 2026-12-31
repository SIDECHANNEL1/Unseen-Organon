#!/usr/bin/env bash
set -euo pipefail

# Packages ad-hoc Hardened Runtime macOS .app bundles for Milestone 1, Milestone 2 & Milestone 3 (WS-7 / WS-M2-6 / WS-M3-6):
#   1. Skydive.app (app.skydive.macos, with bundled SwiftPM Skydive_SkydiveUI.bundle & ATSApplicationFontsPath=Fonts)
#   2. SkydiveGridFixture.app (app.skydive.grid-fixture; separate target-app PID for T4 / M1a live text->click gates)
#   3. SkydiveChartFixture.app (app.skydive.chart-fixture; separate target-app PID for T1 / T1-Voice / T9 chart gates)
#   4. SkydiveEditorFixture.app (app.skydive.editor-fixture; separate target-app PID for T3 / T3-Voice 5-shape & M9 gate)
#   5. SkydiveCanvasFixture.app (app.skydive.canvas-fixture; T7 non-AX bundled-font canvas renderer)
#   6. SkydiveNoteFixtureA.app (app.skydive.note-fixture-a; T2 negation safety & T9 Global default note app)
#   7. SkydiveNoteFixtureB.app (app.skydive.note-fixture-b; T9 competing note app)
#   +  SkydiveHIDInjector (separate non-nonce HID injector helper binary)
#
# Enforces:
#   - Ad-hoc code signing (--sign -) with Hardened Runtime (--options runtime)
#   - Zero App Sandbox entitlement (com.apple.security.app-sandbox forbidden)
#   - Zero Private Cloud Compute entitlement (com.apple.developer.private-cloud-compute forbidden)
#   - Conditional libFoundationModelsMacros.dylib plugin flag on all swift build invocations
#   - Read-only M1/M2 BundleResources/{Info.plist,Skydive.entitlements,SkydiveGridFixture-Info.plist} and Milestone 0 SkydiveProbe untouched

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

CONFIGURATION="${SKYDIVE_BUILD_CONFIGURATION:-release}"
OUTPUT_DIR="${SKYDIVE_APP_OUTPUT_DIR:-${REPO_ROOT}/.build/adhoc-apps}"
BIN_DIR=""
SKIP_BUILD=0
REQUIRE_ALL_APPS=0
REQUIRE_ALL_M3_APPS=0

usage() {
    cat <<'EOF'
Usage:
  Scripts/package-adhoc-apps.sh [--configuration release|debug] [--output-dir <dir>] [--skip-build --bin-dir <dir>] [--require-all-apps] [--require-all-m3-apps]

Options:
  --configuration <cfg>  SwiftPM build configuration (default: release)
  --output-dir <dir>     Destination directory for .app bundles and SkydiveHIDInjector
  --bin-dir <dir>        Explicit SwiftPM binary output directory (used with --skip-build)
  --skip-build           Skip swift build and package existing binaries from --bin-dir
  --require-all-apps     Require all 5 M1/M2 .app executables (opportunistically packages NoteFixtureA/B if present)
  --require-all-m3-apps  Require all 7 M3 .app bundles (incl. SkydiveNoteFixtureA.app & SkydiveNoteFixtureB.app) + SkydiveHIDInjector
  -h, --help             Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --configuration|-c)
            [[ $# -ge 2 ]] || { echo "Missing value after $1" >&2; exit 64; }
            CONFIGURATION="$2"
            shift 2
            ;;
        --output-dir|-o)
            [[ $# -ge 2 ]] || { echo "Missing value after $1" >&2; exit 64; }
            OUTPUT_DIR="$2"
            shift 2
            ;;
        --bin-dir)
            [[ $# -ge 2 ]] || { echo "Missing value after $1" >&2; exit 64; }
            BIN_DIR="$2"
            shift 2
            ;;
        --skip-build)
            SKIP_BUILD=1
            shift
            ;;
        --require-all-apps)
            REQUIRE_ALL_APPS=1
            shift
            ;;
        --require-all-m3-apps)
            REQUIRE_ALL_M3_APPS=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            usage >&2
            exit 64
            ;;
    esac
done

resolve_foundation_models_macro_plugin() {
    if [[ -n "${SKYDIVE_FM_MACROS_PLUGIN:-}" ]]; then
        if [[ -f "${SKYDIVE_FM_MACROS_PLUGIN}" ]]; then
            printf '%s\n' "${SKYDIVE_FM_MACROS_PLUGIN}"
            return 0
        fi
        echo "SKYDIVE_FM_MACROS_PLUGIN does not exist: ${SKYDIVE_FM_MACROS_PLUGIN}" >&2
        return 1
    fi

    local dev_dir=""
    dev_dir="$(xcode-select -p 2>/dev/null || true)"
    local sdk_dir=""
    sdk_dir="$(xcrun --sdk macosx --show-sdk-path 2>/dev/null || true)"
    local platform_dir=""
    platform_dir="$(xcrun --sdk macosx --show-sdk-platform-path 2>/dev/null || true)"

    local swift_bin=""
    swift_bin="$(xcrun --find swift 2>/dev/null || command -v swift 2>/dev/null || true)"
    local swift_usr_dir=""
    local swift_toolchain_dev_dir=""
    if [[ -n "${swift_bin}" && -x "${swift_bin}" ]]; then
        swift_usr_dir="$(cd "$(dirname "${swift_bin}")/.." 2>/dev/null && pwd || true)"
        if [[ "${swift_usr_dir}" == *".xctoolchain/usr" ]]; then
            swift_toolchain_dev_dir="$(cd "${swift_usr_dir}/../../.." 2>/dev/null && pwd || true)"
        fi
    fi

    local candidates=(
        "${dev_dir}/Platforms/MacOSX.platform/Developer/usr/lib/swift/host/plugins/libFoundationModelsMacros.dylib"
        "${dev_dir}/usr/lib/swift/host/plugins/libFoundationModelsMacros.dylib"
        "${dev_dir}/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift/host/plugins/libFoundationModelsMacros.dylib"
        "${swift_usr_dir}/lib/swift/host/plugins/libFoundationModelsMacros.dylib"
        "${swift_toolchain_dev_dir}/Platforms/MacOSX.platform/Developer/usr/lib/swift/host/plugins/libFoundationModelsMacros.dylib"
        "${platform_dir}/Developer/usr/lib/swift/host/plugins/libFoundationModelsMacros.dylib"
        "${sdk_dir}/usr/lib/swift/host/plugins/libFoundationModelsMacros.dylib"
        "${DEVELOPER_DIR:-}/Platforms/MacOSX.platform/Developer/usr/lib/swift/host/plugins/libFoundationModelsMacros.dylib"
        "${DEVELOPER_DIR:-}/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift/host/plugins/libFoundationModelsMacros.dylib"
        "${DEVELOPER_DIR:-}/usr/lib/swift/host/plugins/libFoundationModelsMacros.dylib"
        "/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/usr/lib/swift/host/plugins/libFoundationModelsMacros.dylib"
        "/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift/host/plugins/libFoundationModelsMacros.dylib"
        "/Applications/Xcode.app/Contents/Developer/usr/lib/swift/host/plugins/libFoundationModelsMacros.dylib"
        "/Applications/Xcode-beta.app/Contents/Developer/Platforms/MacOSX.platform/Developer/usr/lib/swift/host/plugins/libFoundationModelsMacros.dylib"
        "/Applications/Xcode-beta.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift/host/plugins/libFoundationModelsMacros.dylib"
        "/Applications/Xcode-beta.app/Contents/Developer/usr/lib/swift/host/plugins/libFoundationModelsMacros.dylib"
        "/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/libFoundationModelsMacros.dylib"
    )

    local candidate
    for candidate in "${candidates[@]}"; do
        if [[ -n "${candidate}" && -f "${candidate}" ]]; then
            printf '%s\n' "${candidate}"
            return 0
        fi
    done

    local xcode_app_dev
    for xcode_app_dev in /Applications/Xcode*.app/Contents/Developer; do
        if [[ -d "${xcode_app_dev}" ]]; then
            local extra_candidate="${xcode_app_dev}/Platforms/MacOSX.platform/Developer/usr/lib/swift/host/plugins/libFoundationModelsMacros.dylib"
            if [[ -f "${extra_candidate}" ]]; then
                printf '%s\n' "${extra_candidate}"
                return 0
            fi
        fi
    done

    local search_roots=()
    if [[ -n "${dev_dir}" && -d "${dev_dir}" ]]; then
        search_roots+=("${dev_dir}")
    fi
    if [[ -d "/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer" ]]; then
        search_roots+=("/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer")
    fi
    if [[ -d "/Applications/Xcode.app/Contents/Developer" ]]; then
        search_roots+=("/Applications/Xcode.app/Contents/Developer")
    fi
    if [[ -d "/Applications/Xcode-beta.app/Contents/Developer" ]]; then
        search_roots+=("/Applications/Xcode-beta.app/Contents/Developer")
    fi
    if [[ -d "/Library/Developer/CommandLineTools" ]]; then
        search_roots+=("/Library/Developer/CommandLineTools")
    fi

    if [[ ${#search_roots[@]} -gt 0 ]]; then
        local discovered=""
        discovered="$(find "${search_roots[@]}" -maxdepth 8 -name 'libFoundationModelsMacros.dylib' -print -quit 2>/dev/null || true)"
        if [[ -n "${discovered}" && -f "${discovered}" ]]; then
            printf '%s\n' "${discovered}"
            return 0
        fi
    fi

    return 1
}

write_generated_fixture_info_plist() {
    local dst_plist="$1"
    local exec_name="$2"
    local bundle_id="$3"
    local include_fonts_key="$4"

    local fonts_xml=""
    if [[ "${include_fonts_key}" -eq 1 ]]; then
        fonts_xml=$'    <key>ATSApplicationFontsPath</key>\n    <string>Fonts</string>\n'
    fi

    cat > "${dst_plist}" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
${fonts_xml}    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>${exec_name}</string>
    <key>CFBundleExecutable</key>
    <string>${exec_name}</string>
    <key>CFBundleIdentifier</key>
    <string>${bundle_id}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>${exec_name}</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.1.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSArchitecturePriority</key>
    <array>
        <string>arm64</string>
    </array>
    <key>LSMinimumSystemVersion</key>
    <string>27.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSSupportsAutomaticTermination</key>
    <false/>
    <key>NSSupportsSuddenTermination</key>
    <false/>
</dict>
</plist>
EOF
    plutil -lint "${dst_plist}" >/dev/null
}

populate_and_verify_bundled_fonts() {
    local app_bundle="$1"
    local resources_dir="${app_bundle}/Contents/Resources"
    mkdir -p "${resources_dir}/Fonts"

    if [[ -d "${UI_RESOURCE_BUNDLE}" ]]; then
        cp -R "${UI_RESOURCE_BUNDLE}" "${resources_dir}/Skydive_SkydiveUI.bundle"
        if [[ -d "${UI_RESOURCE_BUNDLE}/Fonts" ]]; then
            cp -R "${UI_RESOURCE_BUNDLE}/Fonts/." "${resources_dir}/Fonts/"
        fi
    fi

    if [[ -d "${FONTS_SOURCE_DIR}" ]]; then
        cp -R "${FONTS_SOURCE_DIR}/." "${resources_dir}/Fonts/"
        if [[ ! -d "${resources_dir}/Skydive_SkydiveUI.bundle/Fonts" ]]; then
            mkdir -p "${resources_dir}/Skydive_SkydiveUI.bundle/Fonts"
            cp -R "${FONTS_SOURCE_DIR}/." "${resources_dir}/Skydive_SkydiveUI.bundle/Fonts/"
        fi
    fi

    local required_font
    for required_font in \
        "IBMPlexSansJP-Regular.otf" \
        "IBMPlexSansJP-Medium.otf" \
        "IBMPlexSansJP-SemiBold.otf" \
        "ShareTechMono-Regular.ttf"; do
        if [[ ! -f "${resources_dir}/Fonts/${required_font}" ]]; then
            echo "Missing required bundled font: ${resources_dir}/Fonts/${required_font}" >&2
            exit 66
        fi
        if [[ ! -f "${resources_dir}/Skydive_SkydiveUI.bundle/Fonts/${required_font}" ]]; then
            echo "Missing required module-bundle font: ${resources_dir}/Skydive_SkydiveUI.bundle/Fonts/${required_font}" >&2
            exit 66
        fi
    done
}

INFO_PLIST="${REPO_ROOT}/BundleResources/Info.plist"
FIXTURE_INFO_PLIST="${REPO_ROOT}/BundleResources/SkydiveGridFixture-Info.plist"
NOTE_FIXTURE_A_INFO_PLIST="${REPO_ROOT}/BundleResources/SkydiveNoteFixtureA-Info.plist"
NOTE_FIXTURE_B_INFO_PLIST="${REPO_ROOT}/BundleResources/SkydiveNoteFixtureB-Info.plist"
ENTITLEMENTS_PLIST="${REPO_ROOT}/BundleResources/Skydive.entitlements"
FONTS_SOURCE_DIR="${REPO_ROOT}/Sources/SkydiveUI/Resources/Fonts"

for required_file in \
    "${INFO_PLIST}" \
    "${FIXTURE_INFO_PLIST}" \
    "${NOTE_FIXTURE_A_INFO_PLIST}" \
    "${NOTE_FIXTURE_B_INFO_PLIST}" \
    "${ENTITLEMENTS_PLIST}"; do
    if [[ ! -f "${required_file}" ]]; then
        echo "Required bundle resource missing: ${required_file}" >&2
        exit 66
    fi
    plutil -lint "${required_file}" >/dev/null
done

# Pre-flight static check on source entitlements plist: forbid App Sandbox and PCC before signing.
if grep -q "com.apple.security.app-sandbox" "${ENTITLEMENTS_PLIST}"; then
    echo "Policy violation: BundleResources/Skydive.entitlements must not declare com.apple.security.app-sandbox" >&2
    exit 65
fi
if grep -q "com.apple.developer.private-cloud-compute" "${ENTITLEMENTS_PLIST}"; then
    echo "Policy violation: BundleResources/Skydive.entitlements must not declare com.apple.developer.private-cloud-compute" >&2
    exit 65
fi

if [[ "${SKIP_BUILD}" -eq 0 ]]; then
    if [[ -n "${SKYDIVE_FM_MACROS_PLUGIN:-}" && ! -f "${SKYDIVE_FM_MACROS_PLUGIN}" ]]; then
        echo "SKYDIVE_FM_MACROS_PLUGIN points to a non-existent file: ${SKYDIVE_FM_MACROS_PLUGIN}" >&2
        exit 66
    fi

    SWIFTC_PLUGIN_FLAGS=()
    if FM_PLUGIN_PATH="$(resolve_foundation_models_macro_plugin)"; then
        printf 'Resolved FoundationModels macro plugin: %s\n' "${FM_PLUGIN_PATH}"
        SWIFTC_PLUGIN_FLAGS=(-Xswiftc -load-plugin-library -Xswiftc "${FM_PLUGIN_PATH}")
    fi

    (
        cd "${REPO_ROOT}"
        swift build -c "${CONFIGURATION}" ${SWIFTC_PLUGIN_FLAGS[@]+"${SWIFTC_PLUGIN_FLAGS[@]}"}
    )

    if [[ -z "${BIN_DIR}" ]]; then
        BIN_DIR="$(
            cd "${REPO_ROOT}" && \
            swift build -c "${CONFIGURATION}" --show-bin-path ${SWIFTC_PLUGIN_FLAGS[@]+"${SWIFTC_PLUGIN_FLAGS[@]}"}
        )"
    fi
else
    if [[ -z "${BIN_DIR}" ]]; then
        echo "--skip-build requires --bin-dir <path>" >&2
        exit 64
    fi
fi

SKYDIVE_EXEC="${BIN_DIR}/SkydiveApp"
GRID_FIXTURE_EXEC="${BIN_DIR}/SkydiveGridFixture"
CHART_FIXTURE_EXEC="${BIN_DIR}/SkydiveChartFixture"
EDITOR_FIXTURE_EXEC="${BIN_DIR}/SkydiveEditorFixture"
CANVAS_FIXTURE_EXEC="${BIN_DIR}/SkydiveCanvasFixture"
NOTE_FIXTURE_EXEC="${BIN_DIR}/SkydiveNoteFixture"
INJECTOR_EXEC="${BIN_DIR}/SkydiveHIDInjector"
UI_RESOURCE_BUNDLE="${BIN_DIR}/Skydive_SkydiveUI.bundle"

for built_bin in "${SKYDIVE_EXEC}" "${GRID_FIXTURE_EXEC}" "${INJECTOR_EXEC}"; do
    if [[ ! -x "${built_bin}" ]]; then
        echo "Expected executable product not found: ${built_bin}" >&2
        exit 66
    fi
done

PACKAGE_M2_FIXTURES=0
if [[ "${SKIP_BUILD}" -eq 0 || "${REQUIRE_ALL_APPS}" -eq 1 || "${REQUIRE_ALL_M3_APPS}" -eq 1 ]]; then
    PACKAGE_M2_FIXTURES=1
elif [[ -e "${CHART_FIXTURE_EXEC}" || -e "${EDITOR_FIXTURE_EXEC}" || -e "${CANVAS_FIXTURE_EXEC}" ]]; then
    PACKAGE_M2_FIXTURES=1
fi

if [[ "${PACKAGE_M2_FIXTURES}" -eq 1 ]]; then
    for m2_bin in "${CHART_FIXTURE_EXEC}" "${EDITOR_FIXTURE_EXEC}" "${CANVAS_FIXTURE_EXEC}"; do
        if [[ ! -x "${m2_bin}" ]]; then
            echo "Expected M2 fixture executable product not found: ${m2_bin}" >&2
            exit 66
        fi
    done
fi

PACKAGE_M3_NOTE_FIXTURES=0
if [[ "${SKIP_BUILD}" -eq 0 || "${REQUIRE_ALL_M3_APPS}" -eq 1 ]]; then
    PACKAGE_M3_NOTE_FIXTURES=1
elif [[ -e "${NOTE_FIXTURE_EXEC}" ]]; then
    PACKAGE_M3_NOTE_FIXTURES=1
fi

if [[ "${PACKAGE_M3_NOTE_FIXTURES}" -eq 1 ]]; then
    if [[ ! -x "${NOTE_FIXTURE_EXEC}" ]]; then
        echo "Expected M3 note fixture executable product not found: ${NOTE_FIXTURE_EXEC}" >&2
        exit 66
    fi
fi

mkdir -p "${OUTPUT_DIR}"
OUTPUT_DIR="$(cd "${OUTPUT_DIR}" && pwd)"

SKYDIVE_APP="${OUTPUT_DIR}/Skydive.app"
GRID_FIXTURE_APP="${OUTPUT_DIR}/SkydiveGridFixture.app"
CHART_FIXTURE_APP="${OUTPUT_DIR}/SkydiveChartFixture.app"
EDITOR_FIXTURE_APP="${OUTPUT_DIR}/SkydiveEditorFixture.app"
CANVAS_FIXTURE_APP="${OUTPUT_DIR}/SkydiveCanvasFixture.app"
NOTE_FIXTURE_A_APP="${OUTPUT_DIR}/SkydiveNoteFixtureA.app"
NOTE_FIXTURE_B_APP="${OUTPUT_DIR}/SkydiveNoteFixtureB.app"
INJECTOR_OUT="${OUTPUT_DIR}/SkydiveHIDInjector"

rm -rf \
    "${SKYDIVE_APP}" \
    "${GRID_FIXTURE_APP}" \
    "${CHART_FIXTURE_APP}" \
    "${EDITOR_FIXTURE_APP}" \
    "${CANVAS_FIXTURE_APP}" \
    "${NOTE_FIXTURE_A_APP}" \
    "${NOTE_FIXTURE_B_APP}" \
    "${INJECTOR_OUT}"

# 1. Assemble Skydive.app
mkdir -p \
    "${SKYDIVE_APP}/Contents/MacOS" \
    "${SKYDIVE_APP}/Contents/Resources/Fonts"

cp "${INFO_PLIST}" "${SKYDIVE_APP}/Contents/Info.plist"
printf 'APPL????' > "${SKYDIVE_APP}/Contents/PkgInfo"
cp "${SKYDIVE_EXEC}" "${SKYDIVE_APP}/Contents/MacOS/SkydiveApp"
chmod 0755 "${SKYDIVE_APP}/Contents/MacOS/SkydiveApp"
populate_and_verify_bundled_fonts "${SKYDIVE_APP}"

# 2. Assemble SkydiveGridFixture.app
mkdir -p \
    "${GRID_FIXTURE_APP}/Contents/MacOS" \
    "${GRID_FIXTURE_APP}/Contents/Resources"

cp "${FIXTURE_INFO_PLIST}" "${GRID_FIXTURE_APP}/Contents/Info.plist"
printf 'APPL????' > "${GRID_FIXTURE_APP}/Contents/PkgInfo"
cp "${GRID_FIXTURE_EXEC}" "${GRID_FIXTURE_APP}/Contents/MacOS/SkydiveGridFixture"
chmod 0755 "${GRID_FIXTURE_APP}/Contents/MacOS/SkydiveGridFixture"

BUNDLES_TO_SIGN=("${SKYDIVE_APP}" "${GRID_FIXTURE_APP}")

# 3. Assemble M2 fixtures (SkydiveChartFixture.app, SkydiveEditorFixture.app, SkydiveCanvasFixture.app)
if [[ "${PACKAGE_M2_FIXTURES}" -eq 1 ]]; then
    # 3a. SkydiveChartFixture.app
    mkdir -p \
        "${CHART_FIXTURE_APP}/Contents/MacOS" \
        "${CHART_FIXTURE_APP}/Contents/Resources"
    write_generated_fixture_info_plist \
        "${CHART_FIXTURE_APP}/Contents/Info.plist" \
        "SkydiveChartFixture" \
        "app.skydive.chart-fixture" \
        0
    printf 'APPL????' > "${CHART_FIXTURE_APP}/Contents/PkgInfo"
    cp "${CHART_FIXTURE_EXEC}" "${CHART_FIXTURE_APP}/Contents/MacOS/SkydiveChartFixture"
    chmod 0755 "${CHART_FIXTURE_APP}/Contents/MacOS/SkydiveChartFixture"

    # 3b. SkydiveEditorFixture.app
    mkdir -p \
        "${EDITOR_FIXTURE_APP}/Contents/MacOS" \
        "${EDITOR_FIXTURE_APP}/Contents/Resources"
    write_generated_fixture_info_plist \
        "${EDITOR_FIXTURE_APP}/Contents/Info.plist" \
        "SkydiveEditorFixture" \
        "app.skydive.editor-fixture" \
        0
    printf 'APPL????' > "${EDITOR_FIXTURE_APP}/Contents/PkgInfo"
    cp "${EDITOR_FIXTURE_EXEC}" "${EDITOR_FIXTURE_APP}/Contents/MacOS/SkydiveEditorFixture"
    chmod 0755 "${EDITOR_FIXTURE_APP}/Contents/MacOS/SkydiveEditorFixture"

    # 3c. SkydiveCanvasFixture.app (with Skydive_SkydiveUI.bundle & ATSApplicationFontsPath=Fonts)
    mkdir -p \
        "${CANVAS_FIXTURE_APP}/Contents/MacOS" \
        "${CANVAS_FIXTURE_APP}/Contents/Resources/Fonts"
    write_generated_fixture_info_plist \
        "${CANVAS_FIXTURE_APP}/Contents/Info.plist" \
        "SkydiveCanvasFixture" \
        "app.skydive.canvas-fixture" \
        1
    printf 'APPL????' > "${CANVAS_FIXTURE_APP}/Contents/PkgInfo"
    cp "${CANVAS_FIXTURE_EXEC}" "${CANVAS_FIXTURE_APP}/Contents/MacOS/SkydiveCanvasFixture"
    chmod 0755 "${CANVAS_FIXTURE_APP}/Contents/MacOS/SkydiveCanvasFixture"
    populate_and_verify_bundled_fonts "${CANVAS_FIXTURE_APP}"

    BUNDLES_TO_SIGN+=("${CHART_FIXTURE_APP}" "${EDITOR_FIXTURE_APP}" "${CANVAS_FIXTURE_APP}")
fi

# 3d/3e. Assemble M3 competing note fixtures (SkydiveNoteFixtureA.app & SkydiveNoteFixtureB.app)
if [[ "${PACKAGE_M3_NOTE_FIXTURES}" -eq 1 ]]; then
    # SkydiveNoteFixtureA.app (app.skydive.note-fixture-a)
    mkdir -p \
        "${NOTE_FIXTURE_A_APP}/Contents/MacOS" \
        "${NOTE_FIXTURE_A_APP}/Contents/Resources"
    cp "${NOTE_FIXTURE_A_INFO_PLIST}" "${NOTE_FIXTURE_A_APP}/Contents/Info.plist"
    printf 'APPL????' > "${NOTE_FIXTURE_A_APP}/Contents/PkgInfo"
    cp "${NOTE_FIXTURE_EXEC}" "${NOTE_FIXTURE_A_APP}/Contents/MacOS/SkydiveNoteFixture"
    chmod 0755 "${NOTE_FIXTURE_A_APP}/Contents/MacOS/SkydiveNoteFixture"

    # SkydiveNoteFixtureB.app (app.skydive.note-fixture-b)
    mkdir -p \
        "${NOTE_FIXTURE_B_APP}/Contents/MacOS" \
        "${NOTE_FIXTURE_B_APP}/Contents/Resources"
    cp "${NOTE_FIXTURE_B_INFO_PLIST}" "${NOTE_FIXTURE_B_APP}/Contents/Info.plist"
    printf 'APPL????' > "${NOTE_FIXTURE_B_APP}/Contents/PkgInfo"
    cp "${NOTE_FIXTURE_EXEC}" "${NOTE_FIXTURE_B_APP}/Contents/MacOS/SkydiveNoteFixture"
    chmod 0755 "${NOTE_FIXTURE_B_APP}/Contents/MacOS/SkydiveNoteFixture"

    BUNDLES_TO_SIGN+=("${NOTE_FIXTURE_A_APP}" "${NOTE_FIXTURE_B_APP}")
fi

# 4. Stage SkydiveHIDInjector sibling helper
cp "${INJECTOR_EXEC}" "${INJECTOR_OUT}"
chmod 0755 "${INJECTOR_OUT}"

# Strip extended attributes so codesign --strict succeeds deterministically.
xattr -cr "${BUNDLES_TO_SIGN[@]}" "${INJECTOR_OUT}" 2>/dev/null || true

# 5. Ad-hoc sign (--sign -) with Hardened Runtime (--options runtime) and verified zero-sandbox/zero-PCC entitlements
for app_bundle in "${BUNDLES_TO_SIGN[@]}"; do
    codesign --force --sign - --options runtime --entitlements "${ENTITLEMENTS_PLIST}" "${app_bundle}"
done
codesign --force --sign - --options runtime --entitlements "${ENTITLEMENTS_PLIST}" --identifier "app.skydive.hid-injector" "${INJECTOR_OUT}"

# 6. Verify signatures, Hardened Runtime flag, and zero App Sandbox / zero PCC entitlements
verify_signed_target() {
    local target_path="$1"
    local is_bundle="$2"

    if [[ "${is_bundle}" -eq 1 ]]; then
        codesign --verify --deep --strict "${target_path}"
    else
        codesign --verify --strict "${target_path}"
    fi

    local dv_output=""
    dv_output="$(codesign -dv --verbose=4 "${target_path}" 2>&1)"
    if [[ "${dv_output}" != *"runtime"* ]]; then
        echo "Verification failed: Hardened Runtime flag missing on ${target_path}" >&2
        exit 70
    fi

    local embedded_entitlements=""
    embedded_entitlements="$(codesign -d --entitlements - --xml "${target_path}" 2>/dev/null || true)"
    if [[ "${embedded_entitlements}" == *"com.apple.security.app-sandbox"* ]]; then
        echo "Verification failed: Forbidden App Sandbox entitlement present on ${target_path}" >&2
        exit 70
    fi
    if [[ "${embedded_entitlements}" == *"com.apple.developer.private-cloud-compute"* ]]; then
        echo "Verification failed: Forbidden PCC entitlement present on ${target_path}" >&2
        exit 70
    fi
}

for app_bundle in "${BUNDLES_TO_SIGN[@]}"; do
    verify_signed_target "${app_bundle}" 1
done
verify_signed_target "${INJECTOR_OUT}" 0

printf 'Packaged ad-hoc Hardened Runtime bundles in %s:\n' "${OUTPUT_DIR}"
for app_bundle in "${BUNDLES_TO_SIGN[@]}"; do
    printf '  - %s\n' "${app_bundle}"
done
printf '  - %s\n' "${INJECTOR_OUT}"
