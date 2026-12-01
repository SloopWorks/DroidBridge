#!/bin/bash
set -euo pipefail
# Capture the caller's Python before adding Homebrew tools. Some Homebrew
# Python installations have incompatible extension-library dependencies.
PACKAGE_PYTHON="$(command -v python3)"
case "$PACKAGE_PYTHON" in /*) ;; *) PACKAGE_PYTHON="$PWD/$PACKAGE_PYTHON" ;; esac
[ -f "$PACKAGE_PYTHON" ] && [ -x "$PACKAGE_PYTHON" ] || { echo "A working caller python3 is required" >&2; exit 1; }
"$PACKAGE_PYTHON" -c 'import argparse, hashlib, json, os, pathlib, plistlib, re, secrets, shutil, stat, subprocess, sys, zipfile, zlib, xml.parsers.expat; print("Package Python:", sys.executable, sys.version.split()[0])'
export PATH="$(dirname "$PACKAGE_PYTHON"):/opt/homebrew/bin:$PATH"
cd "$(dirname "$0")/.."
PREPARE_SIGNED=0
if [[ $# -eq 2 && "$1" == --resume ]]; then
    exec "$PACKAGE_PYTHON" scripts/release_packaging.py --stage "$2" --resume
elif [[ $# -eq 5 && "$1" == --resume && "$3" == --recover-submission ]]; then
    exec "$PACKAGE_PYTHON" scripts/release_packaging.py --stage "$2" --resume --recover-submission "$4" "$5"
elif [[ $# -eq 1 && "$1" == --prepare-signed ]]; then
    PREPARE_SIGNED=1
elif [[ $# -ne 0 ]]; then
    echo 'Usage: scripts/package.sh [--prepare-signed | --resume STAGE [--recover-submission {app|dmg} UUID]]' >&2
    exit 2
fi
VERSION="${DROIDALLY_VERSION:-0.2.0}"
BUILD_NUMBER="${DROIDALLY_BUILD_NUMBER:-1}"
[[ "$VERSION" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]] || { echo "Use a three-part numeric release version such as 0.2.0, without leading zeroes." >&2; exit 1; }
[[ "$BUILD_NUMBER" =~ ^[1-9][0-9]*$ ]] || { echo "Invalid build number" >&2; exit 1; }
SIGNING_MODE="${DROIDALLY_SIGNING_MODE:-adhoc}"
RELEASE_LANE="${DROIDALLY_RELEASE_LANE:-local}"
case "$RELEASE_LANE" in
    local) ;;
    controlled-beta)
        [ "$SIGNING_MODE" = developer-id ] || {
            echo 'The controlled beta requires Developer ID signing.' >&2
            exit 1
        }
        ;;
    *) echo 'Unsupported DROIDALLY_RELEASE_LANE' >&2; exit 1 ;;
esac
if [[ "$PREPARE_SIGNED" == 1 && "$SIGNING_MODE" != developer-id ]]; then
    echo '--prepare-signed requires DROIDALLY_SIGNING_MODE=developer-id' >&2
    exit 1
fi
USAGE_LANE="${DROIDALLY_USAGE_LANE:-off}"
case "$USAGE_LANE" in
    off) ;;
    production-v1)
        USAGE_ENDPOINT="${DROIDALLY_USAGE_ENDPOINT:-}"
        # The explicit release lane can select only the named consent recipient.
        [[ "$USAGE_ENDPOINT" == "https://usage.sloopworks.com/v1/droidally/usage" ]] || { echo "Invalid production usage endpoint" >&2; exit 1; }
        ;;
    *) echo "Unsupported DROIDALLY_USAGE_LANE" >&2; exit 1 ;;
esac
SOURCE_COMMIT=""
COMPANION_APK="${DROIDALLY_COMPANION_APK:-}"
SOURCE_DEPS="${DROIDALLY_CORRESPONDING_SOURCES:-$PWD/.build/corresponding-source}"
if [ "$SIGNING_MODE" = developer-id ]; then
    [ -z "${SCRCPY_PATH:-}" ] || {
        echo 'Developer ID packaging builds the pinned fallback client. Unset SCRCPY_PATH to continue.' >&2
        exit 1
    }
    SOURCE_COMMIT="$("$PACKAGE_PYTHON" scripts/release_signing.py source-revision)"
    "$PACKAGE_PYTHON" scripts/release_artifacts.py check-companion-approval
    [ -f "$SOURCE_DEPS/MANIFEST.json" ] || {
        echo 'Developer ID packaging requires the reviewed corresponding-source inputs. Set DROIDALLY_CORRESPONDING_SOURCES to the directory containing MANIFEST.json.' >&2
        exit 1
    }
elif [ "$SIGNING_MODE" != adhoc ]; then
    echo 'DROIDALLY_SIGNING_MODE must be adhoc or developer-id' >&2
    exit 1
fi
sign_code() (
    # codesign writes bundle signature resources using the process umask.
    umask 022
    local sign_target="$1"
    shift
    local signing_attempt
    for signing_attempt in 1 2 3; do
        if "$PACKAGE_PYTHON" scripts/release_signing.py sign --path "$sign_target" "$@"; then return 0; fi
        [ "$signing_attempt" -eq 3 ] || sleep 0.2
    done
    return 1
)
OUT="${DROIDALLY_OUTPUT_DIR:-$PWD/dist}"
mkdir -p "$PWD/.build"
BUILD_STAGE=$(mktemp -d "$PWD/.build/droidally-package.XXXXXX")
if [ "$SIGNING_MODE" = developer-id ]; then
    printf 'Private signing stage %s\n' "$BUILD_STAGE"
fi
COHORT="$BUILD_STAGE/cohort"
EVIDENCE="$COHORT/release-evidence-$VERSION-$BUILD_NUMBER"
mkdir -p "$EVIDENCE"
# Assemble all mutable resources outside an application bundle. Publish once.
APP="$BUILD_STAGE/DroidAlly.bundle"
SDK="${ANDROID_HOME:-$HOME/Library/Android/sdk}"
if [ -z "$COMPANION_APK" ]; then
    android_signing_properties="${DROIDALLY_ANDROID_SIGNING:-$(AndroidCompanion/prepare-local-signing.py)}"
    DROIDALLY_ANDROID_SIGNING="$android_signing_properties" AndroidCompanion/build.sh -PsloopworksInternalTools=false :app:assembleRelease
    COMPANION_APK="$PWD/AndroidCompanion/app/build/outputs/apk/release/app-release.apk"
fi
[ -f "$COMPANION_APK" ] || { echo "Missing release companion APK: $COMPANION_APK" >&2; exit 1; }
# All subsequent reads, including notices and embedded APK, use the verified copy.
cp "$COMPANION_APK" "$BUILD_STAGE/companion-input.apk"
COMPANION_APK="$BUILD_STAGE/companion-input.apk"
APK_ARGS=(--apk "$COMPANION_APK" --build-tools "$SDK/build-tools/35.0.0")
if [ "$SIGNING_MODE" = developer-id ]; then APK_ARGS+=(--require-approved); fi
"$PACKAGE_PYTHON" scripts/release_artifacts.py verify-companion "${APK_ARGS[@]}" > "$EVIDENCE/companion-input.json"
if [[ "$PREPARE_SIGNED" == 1 ]]; then
    "$PACKAGE_PYTHON" scripts/release_signing.py preflight-signing
else
    "$PACKAGE_PYTHON" scripts/release_signing.py preflight
fi
if [ -z "${ADB_PATH:-}" ]; then
    ADB_RECIPE_ID=$(shasum -a 256 scripts/build-adb-runtime.py scripts/patches/android-tools-*.patch | shasum -a 256 | awk '{print $1}')
    scripts/build-adb-runtime.sh --work "$PWD/.build/adb-runtime-work-$ADB_RECIPE_ID"
fi
ADB="${ADB_PATH:-$PWD/.build/adb-runtime/adb}"
"$PACKAGE_PYTHON" scripts/stage-adb-runtime.py --adb "$ADB" --require-current-source
if [ "$SIGNING_MODE" = developer-id ]; then
    # Keep source/build provenance beside this independently signed release cohort.
    SIGNED_ADB_ROOT=$(mktemp -d "$PWD/.build/release-adb-$VERSION-$BUILD_NUMBER.XXXXXX")
    "$PACKAGE_PYTHON" scripts/release_signing.py prepare-adb --source "$(dirname "$ADB")" --destination "$SIGNED_ADB_ROOT/adb-runtime"
    ADB="$SIGNED_ADB_ROOT/adb-runtime/adb"
fi
SERVER="${SCRCPY_SERVER_PATH:-/opt/homebrew/share/scrcpy/scrcpy-server}"
[ -x "$ADB" ] || { echo "Missing adb: $ADB" >&2; exit 1; }
[ -f "$SERVER" ] || { echo "Missing scrcpy server: $SERVER" >&2; exit 1; }
SCRCPY="${SCRCPY_PATH:-}"
FALLBACK_BUILD=""
if [ -z "$SCRCPY" ]; then
    FALLBACK_BUILD="$BUILD_STAGE/fallback-client"
    scripts/build-scrcpy-client.sh fallback "$FALLBACK_BUILD"
    SCRCPY="$FALLBACK_BUILD/scrcpy"
fi
SCRCPY_VERSION="$("$SCRCPY" --version | head -n 1)"
[[ "$SCRCPY_VERSION" == "scrcpy 5.0.1 "* ]] || { echo "Pinned scrcpy 5.0.1 required, got $SCRCPY_VERSION" >&2; exit 1; }
AUDIO_BUILD="$BUILD_STAGE/audio-client"
scripts/build-scrcpy-client.sh audio "$AUDIO_BUILD"
if [ "$RELEASE_LANE" = controlled-beta ]; then
    swift build -c release -Xswiftc -DDROIDALLY_CONTROLLED_BETA
    .build/release/DroidAllyCompanionBroker --check-beta-package "$BUILD_NUMBER" || {
        echo 'Controlled beta build number or verification keys do not match the release pins.' >&2
        exit 1
    }
else
    swift build -c release
fi
scripts/build-icon-helper.sh
RUNTIME_STAGE=$(mktemp -d "$PWD/.build/droidally-runtime.XXXXXX")
RUNTIME="$RUNTIME_STAGE/Runtime"
# Relocate Mach-O files outside an application bundle, then assemble and sign.
mkdir -p "$APP/Contents/MacOS" "$RUNTIME/bin" "$RUNTIME/share/scrcpy" "$RUNTIME/lib" "$APP/Contents/Resources/licenses"
cp .build/release/DroidAlly "$APP/Contents/MacOS/"
cp .build/release/DroidAllySupervisor "$RUNTIME/bin/"
cp .build/release/DroidAllyAvailability "$RUNTIME/bin/"
cp .build/release/DroidAllyCompanionBroker "$RUNTIME/bin/"
mkdir -p "$APP/Contents/Resources/Companion"
cp "$COMPANION_APK" "$APP/Contents/Resources/Companion/DroidAllyCompanion.apk"
"$PACKAGE_PYTHON" scripts/collect-companion-notices.py "$COMPANION_APK" "$APP/Contents/Resources/licenses/android-companion"
shasum -a 256 "$COMPANION_APK" | awk '{print $1 "  DroidAllyCompanion.apk"}' > "$APP/Contents/Resources/Companion/APK-SHA256.txt"
"$PACKAGE_PYTHON" scripts/stage-adb-runtime.py --adb "$ADB" --destination "$RUNTIME/bin" --notices-destination "$APP/Contents/Resources/licenses/adb-source-runtime"
cp "$SCRCPY" "$RUNTIME/bin/scrcpy"
cp "$AUDIO_BUILD/DroidAllyAudioClient" "$RUNTIME/bin/"
STAGED_SCRCPY_SERVER="$RUNTIME/share/scrcpy/scrcpy-server"
cp "$SERVER" "$STAGED_SCRCPY_SERVER"
# Published asset from https://github.com/Genymobile/scrcpy/releases/tag/v5.0.1
SCRCPY_SERVER_SHA256="$(shasum -a 256 "$STAGED_SCRCPY_SERVER" | awk '{print $1}')"
[[ "$SCRCPY_SERVER_SHA256" == "764eb6f79811d5211fe9df341120882ba9994c7a61b897d7bf3fb662e53bc536" ]] || {
    echo "Pinned upstream scrcpy 5.0.1 server required. Set SCRCPY_SERVER_PATH to the v5.0.1 release asset." >&2
    exit 1
}
mkdir -p "$RUNTIME/share/droidally"
mkdir -p "$APP/Contents/Resources/licenses/droidally-audio-client"
cp "$AUDIO_BUILD/audio-output-ready.patch" "$AUDIO_BUILD/LICENSE" "$APP/Contents/Resources/licenses/droidally-audio-client/"
printf 'Modified pinned scrcpy 5.0.1 source a60891aea193d92e7e5c3942700eca63f9d19a5f: output readiness, supervised audio identity, unique staged server path and non-rebinding forward lifecycle. Build: scripts/build-audio-client.sh in SloopWorks/DroidBridge.\n' > "$APP/Contents/Resources/licenses/droidally-audio-client/NOTICE.txt"
if [ -n "$FALLBACK_BUILD" ]; then
    SCRCPY_BUILD_INPUTS="$APP/Contents/Resources/licenses/scrcpy-host-build"
    mkdir -p "$SCRCPY_BUILD_INPUTS"
    cp "$FALLBACK_BUILD/build-provenance.json" "$FALLBACK_BUILD/build-scrcpy-client.sh" \
        "$FALLBACK_BUILD/fallback-wheel-position.patch" "$FALLBACK_BUILD/LICENSE" "$SCRCPY_BUILD_INPUTS/"
    printf '%s\n' 'DroidAlly modifies scrcpy 5.0.1 app/src/input_manager.c to use the wheel event’s recorded pointer position. Build from the pinned upstream revision with scripts/build-scrcpy-client.sh and scripts/patches/fallback-wheel-position.patch.' > "$SCRCPY_BUILD_INPUTS/NOTICE.txt"
    "$PACKAGE_PYTHON" - "$SCRCPY_BUILD_INPUTS/build-provenance.json" "$RUNTIME/bin/scrcpy" <<'PYHASH'
import json
from pathlib import Path
import sys
sys.path.insert(0, 'scripts')
from release_signing import digest

provenance, client = map(Path, sys.argv[1:])
if digest(client) != json.loads(provenance.read_text())['built_binary_sha256']:
    raise SystemExit('The staged scrcpy binary differs from the pinned fallback build.')
PYHASH
fi
cp .build/icon-helper/icon-helper.jar "$RUNTIME/share/droidally/icon-helper.jar"
"$PACKAGE_PYTHON" scripts/bundle-dylibs.py "$RUNTIME"
mv "$RUNTIME" "$APP/Contents/Resources/Runtime"
if [ -d "$RUNTIME_STAGE/licenses" ]; then ditto "$RUNTIME_STAGE/licenses" "$APP/Contents/Resources/licenses"; fi
rm -rf "$RUNTIME_STAGE"
RUNTIME="$APP/Contents/Resources/Runtime"

if [ -f Resources/DroidAlly.icns ]; then cp Resources/DroidAlly.icns "$APP/Contents/Resources/"; fi
cp Resources/SidebarIcons/*.png "$APP/Contents/Resources/"
for file in README.md PRIVACY.md SUPPORT.md SECURITY.md ARCHITECTURE.md BUILD.md TESTING.md COMPATIBILITY.md KNOWN_ISSUES.md PIXEL_VERIFICATION.md THIRD_PARTY.md WRAPPER_DESIGN.md APP_ONBOARDING_DESIGN.md LAUNCHER_UX_DESIGN.md AUDIO_DESIGN.md; do
    if [ -f "$file" ]; then cp "$file" "$APP/Contents/Resources/"; fi
done
if [ -d Resources/licenses ]; then cp -R Resources/licenses/. "$APP/Contents/Resources/licenses/"; fi
"$PACKAGE_PYTHON" scripts/collect-licenses.py "$RUNTIME"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?><!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd"><plist version="1.0"><dict>
<key>CFBundleName</key><string>DroidAlly</string><key>CFBundleDisplayName</key><string>DroidAlly</string><key>CFBundleIdentifier</key><string>com.sloopworks.droidally</string><key>CFBundleExecutable</key><string>DroidAlly</string><key>CFBundlePackageType</key><string>APPL</string><key>CFBundleShortVersionString</key><string>$VERSION</string><key>CFBundleVersion</key><string>$BUILD_NUMBER</string><key>DroidAllyManagedNamingVersion</key><integer>2</integer><key>CFBundleIconFile</key><string>DroidAlly</string><key>LSMinimumSystemVersion</key><string>26.0</string><key>NSHighResolutionCapable</key><true/><key>NSLocalNetworkUsageDescription</key><string>Connect to your Android phone over Wi-Fi when you choose a wireless connection in DroidAlly.</string><key>NSBonjourServices</key><array><string>_adb-tls-pairing._tcp</string><string>_adb-tls-connect._tcp</string></array><key>NSCameraUsageDescription</key><string>Scan the pairing QR code shown on your Android phone to connect it to this Mac.</string><key>NSHumanReadableCopyright</key><string>Copyright © 2026 DroidAlly contributors</string></dict></plist>
PLIST
/usr/libexec/PlistBuddy -c 'Add :DroidAllyStartupObserverVersion integer 1' "$APP/Contents/Info.plist"
if [ "$RELEASE_LANE" = controlled-beta ]; then
    /usr/libexec/PlistBuddy -c 'Add :DroidAllyReleaseLane string controlled-beta' "$APP/Contents/Info.plist"
fi
if [ "$USAGE_LANE" = production-v1 ]; then
    /usr/libexec/PlistBuddy -c "Add :DroidAllyUsageEndpoint string $USAGE_ENDPOINT" "$APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c "Add :DroidAllyUsageLane string production-v1" "$APP/Contents/Info.plist"
fi
if [ -n "$SOURCE_COMMIT" ]; then
    /usr/libexec/PlistBuddy -c "Add :DroidAllySourceCommit string $SOURCE_COMMIT" "$APP/Contents/Info.plist"
fi
find "$RUNTIME" -type f \( -name '*.dylib' -o -name adb -o -name scrcpy -o -name DroidAllySupervisor -o -name DroidAllyAvailability -o -name DroidAllyCompanionBroker -o -name DroidAllyAudioClient \) -print0 | while IFS= read -r -d '' item; do
    if [ -f "$RUNTIME/bin/adb-runtime.json" ] && [ "$(dirname "$item")" = "$RUNTIME/bin" ]; then
        case "$(basename "$item")" in adb|adb-lib*.dylib) continue ;; esac
    fi
    sign_code "$item"
done
"$PACKAGE_PYTHON" scripts/stage-adb-runtime.py --adb "$RUNTIME/bin/adb"
"$RUNTIME/bin/adb" version > "$RUNTIME/versions.txt"
"$RUNTIME/bin/scrcpy" --version >> "$RUNTIME/versions.txt"
printf '%s  share/scrcpy/scrcpy-server\n' "$SCRCPY_SERVER_SHA256" >> "$RUNTIME/versions.txt"
PLAYER="$RUNTIME/Player.app"
mkdir -p "$PLAYER/Contents/MacOS" "$PLAYER/Contents/Resources"
cp "$RUNTIME/bin/scrcpy" "$PLAYER/Contents/MacOS/scrcpy"
# A nested signed application must own its libraries; an escaping symlink makes
# standalone strict signature verification fail even when the outer app passes.
"$PACKAGE_PYTHON" scripts/verify-package.py "$PLAYER" --stage-player-libraries-from "$RUNTIME" --output "$BUILD_STAGE/player-libraries.json"
cp "$APP/Contents/Resources/DroidAlly.icns" "$PLAYER/Contents/Resources/"
cat > "$PLAYER/Contents/Info.plist" <<'PLAYERPLIST'
<?xml version="1.0" encoding="UTF-8"?><!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd"><plist version="1.0"><dict><key>CFBundleIdentifier</key><string>com.sloopworks.droidally.player</string><key>CFBundleName</key><string>DroidAlly Player</string><key>CFBundleExecutable</key><string>scrcpy</string><key>CFBundlePackageType</key><string>APPL</string><key>CFBundleShortVersionString</key><string>5.0.1</string><key>CFBundleVersion</key><string>1</string><key>CFBundleIconFile</key><string>DroidAlly</string><key>LSMinimumSystemVersion</key><string>26.0</string><key>NSHighResolutionCapable</key><true/><key>NSLocalNetworkUsageDescription</key><string>Connect to your Android phone over Wi-Fi when you choose a wireless connection in DroidAlly.</string></dict></plist>
PLAYERPLIST
"$PACKAGE_PYTHON" scripts/release_artifacts.py normalize-app-permissions --app "$APP"
sign_code "$PLAYER"
"$PACKAGE_PYTHON" scripts/verify-package.py "$PLAYER" --player-only --output "$BUILD_STAGE/player-verification.json"
if [ -n "$FALLBACK_BUILD" ]; then
    "$PACKAGE_PYTHON" - "$APP/Contents/Resources" <<'PYBIND'
import json
from pathlib import Path
import sys
sys.path.insert(0, 'scripts')
from release_signing import digest

resources = Path(sys.argv[1])
provenance = resources / 'licenses/scrcpy-host-build/build-provenance.json'
data = json.loads(provenance.read_text())
binaries = ('Runtime/bin/scrcpy', 'Runtime/Player.app/Contents/MacOS/scrcpy')
data['bundled_binaries'] = {name: digest(resources / name) for name in binaries}
provenance.write_text(json.dumps(data, indent=2) + '\n')
PYBIND
fi
mv "$APP" "$COHORT/DroidAlly.app"
APP="$COHORT/DroidAlly.app"
sign_code "$APP" --entitlements "$PWD/Resources/Release.entitlements"
"$PACKAGE_PYTHON" scripts/verify-package.py "$APP" --signatures-only --output "$EVIDENCE/signature-verification.json"
codesign --verify --deep --strict "$APP"
if [ "$SIGNING_MODE" = developer-id ]; then
    [ "$("$PACKAGE_PYTHON" scripts/release_signing.py source-revision)" = "$SOURCE_COMMIT" ] || { echo "Source revision changed during packaging" >&2; exit 1; }
    "$PACKAGE_PYTHON" scripts/release_signing.py verify --path "$APP" > "$EVIDENCE/developer-id.json"
    cp "$COMPANION_APK" "$COHORT/DroidAllyCompanion.apk"
    SOURCE_ARCHIVE="DroidAlly-$VERSION-corresponding-source.tar.gz"
    "$PACKAGE_PYTHON" scripts/package-corresponding-source.py --commit "$SOURCE_COMMIT" --app "$APP" \
        --adb-runtime "$(dirname "$ADB")" --dependencies "$SOURCE_DEPS" --output "$COHORT/$SOURCE_ARCHIVE"
    "$PACKAGE_PYTHON" scripts/verify-companion-source-archive.py --expected-commit "$SOURCE_COMMIT" --app "$APP" \
        --archive "$COHORT/$SOURCE_ARCHIVE" --output "$EVIDENCE/corresponding-source.json"
    # Staple the app before creating any final delivery archive.
    ditto -c -k --sequesterRsrc --keepParent "$APP" "$BUILD_STAGE/notarization.zip"
fi
PACKAGE_ARGS=(--stage "$BUILD_STAGE" --output "$OUT" --version "$VERSION" --build "$BUILD_NUMBER"
              --adb "$ADB" --source-commit "$SOURCE_COMMIT")
if [[ "$PREPARE_SIGNED" == 1 ]]; then PACKAGE_ARGS+=(--prepare-signed); fi
exec "$PACKAGE_PYTHON" scripts/release_packaging.py "${PACKAGE_ARGS[@]}"
