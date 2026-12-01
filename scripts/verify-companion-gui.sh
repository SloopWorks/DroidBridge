#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
swift build
BIN=$(swift build --show-bin-path)
UI_SOURCES=()
while IFS= read -r QA_SOURCE; do UI_SOURCES+=("$QA_SOURCE"); done < <(rg --files Sources/DroidAlly | rg '\.swift$' | rg -v '/main\.swift$' | sort)
swiftc -parse-as-library -I "$BIN/Modules" "${UI_SOURCES[@]}" scripts/verify-companion-gui.swift "$BIN"/DroidAllyCore.build/*.o "$BIN"/DroidAllyStreaming.build/*.o "$BIN"/AnonymousUsage.build/*.o -o .build/qa-companion-gui
DROIDALLY_ADB=/usr/bin/false DROIDALLY_SCRCPY=/usr/bin/false DROIDALLY_SERVER=/nonexistent/droidally-server .build/qa-companion-gui "$@"
