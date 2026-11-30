#!/bin/bash
set -euo pipefail
if [ "$#" -ne 1 ]; then
    echo "Usage: $0 <evidence directory from verify-telemetry-runtime.py>" >&2
    exit 2
fi
EVIDENCE=$(cd "$1" && pwd)
cd "$(dirname "$0")/.."
RUNTIME_ENV=$(python3 - "$EVIDENCE/runtime-state.json" <<'PY'
import json,shlex
import sys
from pathlib import Path
s=json.loads(Path(sys.argv[1]).read_text())
for key,value in {'QA_SCOPE':s['scope'],'HOST_APP':s['app'],'MAIN_PID':s['main_pid'],'LOOPBACK_PORT':s['proxy_port']}.items():
 print(key+'='+shlex.quote(str(value)))
PY
)
eval "$RUNTIME_ENV"
exec > >(tee "$EVIDENCE/appkit-runtime.log") 2>&1
swift build
BIN=$(swift build --show-bin-path)
QA_APP="$QA_SCOPE/TelemetryFixture.app"
ditto "$HOST_APP" "$QA_APP"
/usr/libexec/PlistBuddy -c 'Set :CFBundleExecutable VerifyTelemetry' "$QA_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier com.sloopworks.droidally.qa.telemetry' "$QA_APP/Contents/Info.plist"
UI_SOURCES=()
while IFS= read -r source; do UI_SOURCES+=("$source"); done < <(rg --files Sources/DroidAlly | rg '\.swift$' | rg -v '/main\.swift$' | sort)
swiftc -parse-as-library -I "$BIN/Modules" "${UI_SOURCES[@]}" scripts/verify-telemetry-appkit.swift "$BIN"/DroidAllyCore.build/*.o "$BIN"/DroidAllyStreaming.build/*.o "$BIN"/AnonymousUsage.build/*.o -o "$QA_APP/Contents/MacOS/VerifyTelemetry"
DROIDALLY_GUI_EVIDENCE="$EVIDENCE" DROIDALLY_TELEMETRY_HOST="$HOST_APP" DROIDALLY_TELEMETRY_MAIN_PID="$MAIN_PID" "$QA_APP/Contents/MacOS/VerifyTelemetry" --companion-qa-root "$QA_SCOPE" --serial emulator-5580 --usage-loopback-port "$LOOPBACK_PORT"
