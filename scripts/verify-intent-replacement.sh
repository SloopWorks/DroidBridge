#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
QA_ROOT=$(mktemp -d /private/tmp/droidally-intent.XXXXXX)
chmod 700 "$QA_ROOT"
trap 'rm -rf "$QA_ROOT"' EXIT
cat > "$QA_ROOT/adb" <<'ADB'
#!/bin/sh
if [ "$4" = getprop ]; then
 touch "$DROIDALLY_QA_MARKER"
 sleep 0.4
 echo 1
else
 echo package:/system/framework/framework-res.apk
fi
ADB
chmod +x "$QA_ROOT/adb"
swift build --scratch-path "$QA_ROOT/build"
BIN=$(swift build --scratch-path "$QA_ROOT/build" --show-bin-path)
UI_SOURCES=()
for source in Sources/DroidAlly/*.swift; do
    [[ "$source" == */main.swift ]] || UI_SOURCES+=("$source")
done
swiftc -parse-as-library -I "$BIN/Modules" "${UI_SOURCES[@]}" scripts/verify-intent-replacement.swift "$BIN"/DroidAllyCore.build/*.o "$BIN"/DroidAllyStreaming.build/*.o "$BIN"/AnonymousUsage.build/*.o -o "$QA_ROOT/verify-intent-replacement"
DROIDALLY_ADB="$QA_ROOT/adb" DROIDALLY_SCRCPY=/usr/bin/false DROIDALLY_QA_MARKER="$QA_ROOT/ready" \
 "$QA_ROOT/verify-intent-replacement" --wrapper --companion-qa-root "$QA_ROOT" --serial emulator-5580
