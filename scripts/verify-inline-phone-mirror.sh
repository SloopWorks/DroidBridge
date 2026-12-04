#!/bin/bash
set -euo pipefail
if [[ $# != 1 ]]; then
    echo "Usage: $0 <evidence directory>" >&2
    exit 2
fi
mkdir -p "$1"
EVIDENCE=$(cd "$1" && pwd -P)
cd "$(dirname "$0")/.."

QA_ROOT=$(mktemp -d /private/tmp/droidally-inline-phone.XXXXXX)
chmod 700 "$QA_ROOT"
cleanup() {
    if [[ -d "$QA_ROOT/Logs" ]]; then ditto "$QA_ROOT/Logs" "$EVIDENCE/session-logs"; fi
    rm -rf "$QA_ROOT"
}
trap cleanup EXIT
exec > >(tee "$EVIDENCE/run.log") 2>&1

SDK=${ANDROID_HOME:-$HOME/Library/Android/sdk}
ADB="$SDK/platform-tools/adb"
SERIAL=emulator-5580
ANDROID_CLI=$(command -v android)
printf 'COMMAND: %s -s %s emu avd name\n' "$ADB" "$SERIAL"
AVD=$("$ADB" -s "$SERIAL" emu avd name | tr -d '\r' | sed -n '1p')
printf '%s\n' "$AVD"
if [[ "$AVD" != DroidBridge_API35 ]]; then
    echo "Expected DroidBridge_API35 on $SERIAL" >&2
    exit 1
fi
if [[ -n "${DROIDALLY_MIRROR_BIN:-}" ]]; then
    BIN=$(cd "$DROIDALLY_MIRROR_BIN" && pwd -P)
    printf 'Reuse existing Swift build products: %s\n' "$BIN"
else
    printf '%s\n' 'COMMAND: swift build'
    swift build
    BIN=$(swift build --show-bin-path)
fi
UI_SOURCES=()
for SOURCE in Sources/DroidAlly/*.swift; do
    [[ "$SOURCE" == */main.swift ]] || UI_SOURCES+=("$SOURCE")
done
printf '%s\n' 'COMMAND: swiftc shipping AppKit sources + live inline phone mirror fixture'
QA_APP="$QA_ROOT/VerifyInlinePhoneMirror.app"
mkdir -p "$QA_APP/Contents/MacOS"
swiftc -parse-as-library -I "$BIN/Modules" "${UI_SOURCES[@]}" scripts/verify-inline-phone-mirror.swift "$BIN"/DroidAllyCore.build/*.o "$BIN"/DroidAllyStreaming.build/*.o "$BIN"/AnonymousUsage.build/*.o -o "$QA_APP/Contents/MacOS/VerifyInlinePhoneMirror"
cat > "$QA_APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
    <key>CFBundleIdentifier</key><string>com.sloopworks.droidally.qa.inlinephonemirror</string>
    <key>CFBundleExecutable</key><string>VerifyInlinePhoneMirror</string>
    <key>CFBundleName</key><string>DroidAlly Phone Screen QA</string>
    <key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
PLIST
codesign --force --sign - "$QA_APP"

printf '%s\n' 'COMMAND: DROIDALLY_TEST_PACKAGE=dev.droidally.testapp126 DROIDALLY_TEST_SERIAL=emulator-5580 scripts/android-build-testapp.sh'
DROIDALLY_TEST_PACKAGE=dev.droidally.testapp126 DROIDALLY_TEST_SERIAL="$SERIAL" DROIDALLY_TEST_OUTPUT="$PWD/.build/inline-phone-mirror-android" scripts/android-build-testapp.sh
printf 'COMMAND: open -n -W %s --args --companion-qa-root %s --serial %s\n' "$QA_APP" "$QA_ROOT" "$SERIAL"
open -n -W --stdout "$QA_ROOT/app.log" --stderr "$QA_ROOT/app-stderr.log" \
    --env "DROIDALLY_SUPERVISOR=$BIN/DroidAllySupervisor" --env "DROIDALLY_ADB=$ADB" \
    --env "DROIDALLY_ANDROID_CLI=$ANDROID_CLI" --env "DROIDALLY_MIRROR_EVIDENCE=$EVIDENCE" \
    "$QA_APP" --args --companion-qa-root "$QA_ROOT" --serial "$SERIAL"
cat "$QA_ROOT/app.log" "$QA_ROOT/app-stderr.log"
rg -q '^PASS: automatic inline display-0 video' "$QA_ROOT/app.log"
