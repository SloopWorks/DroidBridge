#!/bin/bash
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
cd "$ROOT"
swift build
BIN=$(swift build --show-bin-path)
swiftc -parse-as-library -I "$BIN/Modules" scripts/fixtures/desktop-mode/VerifyDesktopNative.swift "$BIN"/DroidAllyCore.build/*.o "$BIN"/DroidAllyStreaming.build/*.o -o .build/verify-desktop-native
DROIDALLY_TEST_SERIAL=${DROIDALLY_TEST_SERIAL:-emulator-5580} .build/verify-desktop-native
