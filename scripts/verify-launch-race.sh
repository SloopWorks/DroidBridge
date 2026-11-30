#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
QA_ROOT=$(mktemp -d /tmp/droidally-launch-race.XXXXXX)
QA_STATE="$HOME/Library/Application Support/DroidAlly/sessions-wrapper.json"
if [ -f "$QA_STATE" ]; then cp "$QA_STATE" "$QA_ROOT/prior-state"; fi
cleanup() {
  if [ -f "$QA_ROOT/prior-state" ]; then cp "$QA_ROOT/prior-state" "$QA_STATE"; else rm -f "$QA_STATE"; fi
  rm -rf "$QA_ROOT"
}
trap cleanup EXIT
cat > "$QA_ROOT/adb" <<'ADB'
#!/bin/sh
case "$4" in
getprop) if [ "$5" = ro.build.version.sdk ]; then echo 35; else echo 1; fi ;;
cmd)
  if [ "$6" = resolve-activity ]; then
    touch "$DROIDALLY_QA_MARKER"
    sleep 0.6
    echo com.sloopworks.droidally.testapp/.MainActivity
  else
    echo package:/system/framework/framework-res.apk
  fi ;;
esac
ADB
cat > "$QA_ROOT/scrcpy" <<'SCRCPY'
#!/bin/sh
echo scrcpy 5.0.1
SCRCPY
chmod +x "$QA_ROOT/adb" "$QA_ROOT/scrcpy"
touch "$QA_ROOT/server"
swift build
BIN=$(swift build --show-bin-path)
UI_SOURCES=()
for source in Sources/DroidAlly/*.swift; do
    [[ "$source" == */main.swift ]] || UI_SOURCES+=("$source")
done
swiftc -parse-as-library -I "$BIN/Modules" "${UI_SOURCES[@]}" scripts/verify-launch-race.swift "$BIN"/DroidAllyCore.build/*.o "$BIN"/DroidAllyStreaming.build/*.o "$BIN"/AnonymousUsage.build/*.o -o .build/qa-launch-race
QA_OUT="${DROIDALLY_QA_OUTPUT:-verification/review/launch-race}"
mkdir -p "$QA_OUT"
DROIDALLY_ADB="$QA_ROOT/adb" DROIDALLY_SCRCPY="$QA_ROOT/scrcpy" DROIDALLY_SERVER="$QA_ROOT/server" DROIDALLY_QA_MARKER="$QA_ROOT/started" .build/qa-launch-race --wrapper 2>&1 | tee "$QA_OUT/run.log"
