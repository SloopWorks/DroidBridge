#!/bin/bash
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
cd "$ROOT"
clang -dynamiclib -Wall -Wextra -I/opt/homebrew/include -undefined dynamic_lookup scripts/fixtures/desktop-mode/desktop-sdl.c -o .build/desktop-sdl.dylib
codesign --force --sign - .build/desktop-sdl.dylib
DROIDALLY_TEST_SERIAL=${DROIDALLY_TEST_SERIAL:-emulator-5580} python3 scripts/fixtures/desktop-mode/verify-external.py
