#!/bin/bash
set -euo pipefail
if [[ $# != 2 || ( "$1" != --build-only && "$1" != --run && "$1" != --run-virtual ) ]]; then
    echo "Usage: $0 [--build-only | --run | --run-virtual] <evidence directory>" >&2
    exit 2
fi
MODE=$1
mkdir -p "$2"
EVIDENCE=$(cd "$2" && pwd -P)
cd "$(dirname "$0")/.."

QA_ROOT=$(mktemp -d /private/tmp/droidally-image-clipboard.XXXXXX)
chmod 700 "$QA_ROOT"
cleanup() {
    if [[ -d "$QA_ROOT/Logs" ]]; then ditto "$QA_ROOT/Logs" "$EVIDENCE/session-logs"; fi
    rm -rf "$QA_ROOT"
}
trap cleanup EXIT
exec > >(tee "$EVIDENCE/run.log") 2>&1

SDK=${ANDROID_HOME:-$HOME/Library/Android/sdk}
JAVA_HOME=${DROIDALLY_JAVA_HOME:-/opt/homebrew/opt/openjdk@21/libexec/openjdk.jdk/Contents/Home}
export JAVA_HOME
ADB="$SDK/platform-tools/adb"
BUILD_TOOLS="$SDK/build-tools/35.0.0"
PLATFORM="$SDK/platforms/android-35/android.jar"
SERIAL=emulator-5580
FIXTURE=android/image-clipboard-fixture
APK_BUILD="$PWD/.build/image-clipboard-fixture"
mkdir -p "$APK_BUILD"
mkdir -p "$QA_ROOT/classes" "$QA_ROOT/dex"

printf '%s\n' 'COMMAND: aapt2 link + javac + d8 + apksigner (image clipboard fixture)'
"$BUILD_TOOLS/aapt2" link --manifest "$FIXTURE/AndroidManifest.xml" -I "$PLATFORM" -o "$QA_ROOT/unsigned.apk"
"$JAVA_HOME/bin/javac" --release 8 -classpath "$PLATFORM" -d "$QA_ROOT/classes" "$FIXTURE/MainActivity.java"
CLASSES=()
while IFS= read -r -d '' CLASS_FILE; do CLASSES+=("$CLASS_FILE"); done < <(find "$QA_ROOT/classes" -name '*.class' -print0)
"$BUILD_TOOLS/d8" --lib "$PLATFORM" --min-api 33 --output "$QA_ROOT/dex" "${CLASSES[@]}"
(cd "$QA_ROOT/dex" && zip -q "$QA_ROOT/unsigned.apk" classes.dex)
if [[ ! -f "$APK_BUILD/debug.jks" ]]; then
    "$JAVA_HOME/bin/keytool" -genkeypair -keystore "$APK_BUILD/debug.jks" -storepass android \
        -keypass android -alias androiddebugkey -dname 'CN=DroidAlly Image Clipboard Fixture' -keyalg RSA -validity 3650
fi
APK="$APK_BUILD/ImageClipboardFixture.apk"
"$BUILD_TOOLS/apksigner" sign --ks "$APK_BUILD/debug.jks" --ks-pass pass:android --out "$APK" "$QA_ROOT/unsigned.apk"
"$BUILD_TOOLS/apksigner" verify --verbose "$APK"

if [[ -n "${DROIDALLY_CLIPBOARD_BIN:-}" ]]; then
    BIN=$(cd "$DROIDALLY_CLIPBOARD_BIN" && pwd -P)
    printf 'Using Swift build products at %s\n' "$BIN"
else
    printf '%s\n' 'COMMAND: swift build'
    swift build
    BIN=$(swift build --show-bin-path)
fi
UI_SOURCES=()
for SOURCE in Sources/DroidAlly/*.swift; do
    [[ "$SOURCE" == */main.swift ]] || UI_SOURCES+=("$SOURCE")
done
# Compile the production menu and launch delegate without the top-level executable entry point.
awk '/^MainActor\.assumeIsolated \{/ { exit } { print }' Sources/DroidAlly/main.swift > "$QA_ROOT/AppDelegate.swift"
QA_APP="$QA_ROOT/VerifyImageClipboard.app"
mkdir -p "$QA_APP/Contents/MacOS"
printf '%s\n' 'COMMAND: swiftc shipping AppKit sources and AppDelegate + image clipboard verification entry point'
swiftc -parse-as-library -I "$BIN/Modules" "${UI_SOURCES[@]}" "$QA_ROOT/AppDelegate.swift" \
    scripts/verify-image-clipboard.swift "$BIN"/DroidAllyCore.build/*.o "$BIN"/DroidAllyStreaming.build/*.o \
    "$BIN"/AnonymousUsage.build/*.o -o "$QA_APP/Contents/MacOS/VerifyImageClipboard"
cat > "$QA_APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
    <key>CFBundleIdentifier</key><string>com.sloopworks.droidally.qa.imageclipboard</string>
    <key>CFBundleExecutable</key><string>VerifyImageClipboard</string>
    <key>CFBundleName</key><string>DroidAlly Image Clipboard QA</string>
    <key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
PLIST
codesign --force --sign - "$QA_APP"

if [[ "$MODE" == --build-only ]]; then
    printf '%s\n' 'PASS: verification fixtures compiled without touching Android devices or the Mac pasteboard'
    exit
fi

printf 'COMMAND: %s -s %s emu avd name\n' "$ADB" "$SERIAL"
AVD=$("$ADB" -s "$SERIAL" emu avd name | tr -d '\r' | sed -n '1p')
printf '%s\n' "$AVD"
if [[ "$AVD" != DroidBridge_API35 ]]; then
    echo "Expected DroidBridge_API35 on $SERIAL" >&2
    exit 1
fi
printf 'COMMAND: %s -s %s install -r %s\n' "$ADB" "$SERIAL" "$APK"
"$ADB" -s "$SERIAL" install -r "$APK"
printf 'COMMAND: open -n -W %s --args --companion-qa-root %s --serial %s\n' "$QA_APP" "$QA_ROOT" "$SERIAL"
open -n -W --stdout "$QA_ROOT/app.log" --stderr "$QA_ROOT/app-stderr.log" \
    --env "DROIDALLY_SUPERVISOR=$BIN/DroidAllySupervisor" --env "DROIDALLY_ADB=$ADB" \
    --env "DROIDALLY_CLIPBOARD_EVIDENCE=$EVIDENCE" --env "DROIDALLY_CLIPBOARD_TEST_MODE=$MODE" \
    "$QA_APP" --args --companion-qa-root "$QA_ROOT" --serial "$SERIAL" &
APP_WAIT=$!
DRIVER_STATUS=0
if [[ "$MODE" == --run-virtual ]]; then
    "$QA_APP/Contents/MacOS/VerifyImageClipboard" --drive-hardware "$QA_ROOT" || DRIVER_STATUS=$?
fi
wait "$APP_WAIT"
cat "$QA_ROOT/app.log" "$QA_ROOT/app-stderr.log"
[[ "$DRIVER_STATUS" == 0 ]]
rg -q '^PASS: normal AppKit Paste delivered exact fixture pixels' "$QA_ROOT/app.log"
