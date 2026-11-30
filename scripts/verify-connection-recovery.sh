#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
EVIDENCE="${DROIDALLY_RECOVERY_EVIDENCE:-$PWD/verification/recovery-hardening-2026-11-07/fixture}"
mkdir -p "$EVIDENCE"
exec > >(tee "$EVIDENCE/run.log") 2>&1
QA_ROOT=$(mktemp -d /private/tmp/droidally-recovery.XXXXXX)
chmod 700 "$QA_ROOT"
trap 'rm -rf "$QA_ROOT"' EXIT
REAL_ADB="$PWD/dist/DroidAlly.app/Contents/Resources/Runtime/bin/adb"
printf '%s\n' 'COMMAND: swift build; swiftc shipping UI sources + real-emulator recovery fixture'
swift build
BIN=$(swift build --show-bin-path)
UI_SOURCES=()
while IFS= read -r SOURCE; do UI_SOURCES+=("$SOURCE"); done < <(rg --files Sources/DroidAlly | rg '\.swift$' | rg -v '/main\.swift$' | sort)
swiftc -parse-as-library -I "$BIN/Modules" "${UI_SOURCES[@]}" scripts/verify-connection-recovery.swift "$BIN"/DroidAllyCore.build/*.o "$BIN"/DroidAllyStreaming.build/*.o "$BIN"/AnonymousUsage.build/*.o -o "$QA_ROOT/verify-recovery"
cat > "$QA_ROOT/adb" <<'PY'
#!/usr/bin/env python3
import os, pathlib, sys, time
root = pathlib.Path(__file__).parent
if sys.argv[1:] == ['-s', 'emulator-5580', 'shell', 'dumpsys', 'power'] and (root/'delay-power').exists():
    (root/'power-reached').touch()
    time.sleep(0.8)
os.execv(os.environ['DROIDALLY_REAL_ADB'], [os.environ['DROIDALLY_REAL_ADB']] + sys.argv[1:])
PY
chmod +x "$QA_ROOT/adb"
printf '%s\n' 'COMMAND: real video fixture, isolated root, only emulator-5580; exact owned server termination and scoped sleep/wake'
DROIDALLY_REAL_ADB="$REAL_ADB" DROIDALLY_ADB="$QA_ROOT/adb" DROIDALLY_SCRCPY="$PWD/dist/DroidAlly.app/Contents/Resources/Runtime/Player.app/Contents/MacOS/scrcpy" DROIDALLY_SERVER="$PWD/dist/DroidAlly.app/Contents/Resources/Runtime/share/scrcpy/scrcpy-server" DROIDALLY_SUPERVISOR="$PWD/.build/debug/DroidAllySupervisor" DROIDALLY_RECOVERY_EVIDENCE="$EVIDENCE" "$QA_ROOT/verify-recovery" --companion-qa-root "$QA_ROOT" --serial emulator-5580 "$@"
