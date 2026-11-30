#!/bin/bash
set -euo pipefail
if [ "$#" -ne 1 ]; then
    echo "Usage: $0 <evidence directory>" >&2
    exit 2
fi
mkdir -p "$1"
EVIDENCE=$(cd "$1" && pwd)
cd "$(dirname "$0")/.."
: "${DROIDALLY_QUICK_HOST:?Set packaged shipping DroidAlly.app path}"
QA_ROOT=$(mktemp -d /private/tmp/droidally-quick-open.XXXXXX)
chmod 700 "$QA_ROOT"
QA_RESULT=failed
cleanup() {
    if [ -d "$QA_ROOT/Logs" ]; then ditto "$QA_ROOT/Logs" "$EVIDENCE/session-logs-$QA_RESULT"; fi
    rm -rf "$QA_ROOT"
}
trap cleanup EXIT
exec > >(tee "$EVIDENCE/runtime.log") 2>&1
printf '%s\n' 'COMMAND: swift build'
swift build
BIN=$(swift build --show-bin-path)
UI_SOURCES=()
while IFS= read -r QA_SOURCE; do UI_SOURCES+=("$QA_SOURCE"); done < <(rg --files Sources/DroidAlly | rg '\.swift$' | rg -v '/main\.swift$' | sort)
printf '%s\n' 'COMMAND: swiftc -parse-as-library shipping UI + verify-quick-access.swift'
ditto "$DROIDALLY_QUICK_HOST" "$QA_ROOT/QuickAccessQA.app"
QA_EXEC="$QA_ROOT/QuickAccessQA.app/Contents/MacOS/VerifyQuickAccess"
swiftc -parse-as-library -I "$BIN/Modules" "${UI_SOURCES[@]}" scripts/verify-quick-access.swift "$BIN"/DroidAllyCore.build/*.o "$BIN"/DroidAllyStreaming.build/*.o "$BIN"/AnonymousUsage.build/*.o -o "$QA_EXEC"
/usr/libexec/PlistBuddy -c 'Set :CFBundleExecutable VerifyQuickAccess' "$QA_ROOT/QuickAccessQA.app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier com.sloopworks.droidally.qa.quickaccess' "$QA_ROOT/QuickAccessQA.app/Contents/Info.plist"
printf 'COMMAND: %s --companion-qa-root %s --serial emulator-5580\n' "$QA_EXEC" "$QA_ROOT"
DROIDALLY_GUI_EVIDENCE="$EVIDENCE" DROIDALLY_QUICK_HOST="$DROIDALLY_QUICK_HOST" "$QA_EXEC" --companion-qa-root "$QA_ROOT" --serial emulator-5580
QA_RESULT=passed
