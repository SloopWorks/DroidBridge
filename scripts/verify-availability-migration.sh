#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
swift build --target DroidAllyCore
BIN=$(swift build --show-bin-path)
swiftc -parse-as-library -I "$BIN/Modules" Sources/DroidAlly/DeviceOnboardingAgent.swift scripts/verify-availability-migration.swift "$BIN"/DroidAllyCore.build/*.o -o .build/qa-availability-migration
.build/qa-availability-migration "$@"
