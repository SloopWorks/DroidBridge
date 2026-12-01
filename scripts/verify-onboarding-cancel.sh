#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077
QA_ROOT=$(mktemp -d /private/tmp/droidally-onboarding-cancel.XXXXXX)
trap 'rm -rf "$QA_ROOT"' EXIT
mkdir -m 700 "$QA_ROOT/scope"
printf '%s\n' 'COMMAND: build and run the pre-admission cancellation fixture using a private scope and synthetic readiness.'
cat > "$QA_ROOT/adb" <<'ADB'
#!/bin/sh
if [ "$#" -eq 5 ] && [ "$1" = -s ] && [ "$2" = emulator-5580 ] &&
   [ "$3" = shell ] && [ "$4" = getprop ] && [ "$5" = sys.boot_completed ]; then
    : > "$DROIDALLY_QA_MARKER"
    exec /bin/sleep 5
fi
printf '%s\n' 'Fixture declined an unexpected ADB operation.' >&2
exit 97
ADB
chmod +x "$QA_ROOT/adb"
swift build --scratch-path "$QA_ROOT/build"
BIN=$(swift build --scratch-path "$QA_ROOT/build" --show-bin-path)
UI_SOURCES=()
for source in Sources/DroidAlly/*.swift; do
    [[ "$source" == */main.swift ]] || UI_SOURCES+=("$source")
done
swiftc -parse-as-library -I "$BIN/Modules" "${UI_SOURCES[@]}" scripts/verify-onboarding-cancel.swift \
    "$BIN"/DroidAllyCore.build/*.o "$BIN"/DroidAllyStreaming.build/*.o "$BIN"/AnonymousUsage.build/*.o \
    -o "$QA_ROOT/verify-onboarding-cancel"
DROIDALLY_ADB="$QA_ROOT/adb" DROIDALLY_SCRCPY=/usr/bin/false DROIDALLY_SERVER="$QA_ROOT/no-server" \
    DROIDALLY_QA_MARKER="$QA_ROOT/ready" "$QA_ROOT/verify-onboarding-cancel" \
    --companion-qa-root "$QA_ROOT/scope" --serial emulator-5580
