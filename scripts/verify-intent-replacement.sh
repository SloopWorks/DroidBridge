#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
QA_ROOT=$(mktemp -d /tmp/droidally-intent.XXXXXX)
QA_STATE="$HOME/Library/Application Support/DroidAlly/sessions-wrapper.json"
if [ -f "$QA_STATE" ]; then cp "$QA_STATE" "$QA_ROOT/prior-state"; fi
cleanup() {
 if [ -f "$QA_ROOT/prior-state" ]; then cp "$QA_ROOT/prior-state" "$QA_STATE"; else rm -f "$QA_STATE"; fi
 rm -rf "$QA_ROOT"
}
trap cleanup EXIT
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
swift build
BIN=$(swift build --show-bin-path)
UI_SOURCES=()
for source in Sources/DroidAlly/*.swift; do
    [[ "$source" == */main.swift ]] || UI_SOURCES+=("$source")
done
swiftc -parse-as-library -I "$BIN/Modules" "${UI_SOURCES[@]}" scripts/verify-intent-replacement.swift "$BIN"/DroidAllyCore.build/*.o "$BIN"/DroidAllyStreaming.build/*.o "$BIN"/AnonymousUsage.build/*.o -o .build/verify-intent-replacement
DROIDALLY_ADB="$QA_ROOT/adb" DROIDALLY_QA_MARKER="$QA_ROOT/ready" .build/verify-intent-replacement --wrapper
