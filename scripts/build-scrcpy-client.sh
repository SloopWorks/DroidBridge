#!/bin/bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd -P)
pin=a60891aea193d92e7e5c3942700eca63f9d19a5f
cache="$root/Vendor/scrcpy"
if [[ $# != 2 ]]; then
    echo 'Usage: scripts/build-scrcpy-client.sh {audio|fallback} output-directory' >&2
    exit 2
fi
variant=$1
case "$variant" in
    audio) patch_name=audio-output-ready.patch; binary=DroidAllyAudioClient; usb=false ;;
    fallback) patch_name=fallback-wheel-position.patch; binary=scrcpy; usb=true ;;
    *) echo "Unknown scrcpy client variant: $variant" >&2; exit 2 ;;
esac
export PATH="/opt/homebrew/bin:$PATH"
for tool in git meson ninja pkg-config; do
    command -v "$tool" >/dev/null || { echo "Missing $tool; run brew install meson ninja pkg-config" >&2; exit 1; }
done
if [[ ! -d "$cache/.git" ]]; then
    mkdir -p "$(dirname "$cache")"
    git clone --depth 1 --branch v5.0.1 https://github.com/Genymobile/scrcpy.git "$cache"
fi
[[ "$(git -C "$cache" rev-parse 'v5.0.1^{commit}')" == "$pin" ]] || { echo 'Unexpected scrcpy tag identity' >&2; exit 1; }
mkdir -p "$2"
out=$(cd "$2" && pwd -P)
work=$(mktemp -d "$out/.client-build.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
mkdir "$work/source"
cp "$root/scripts/build-scrcpy-client.sh" "$work/build-scrcpy-client.sh"
cp "$root/scripts/patches/$patch_name" "$work/$patch_name"
git -C "$cache" archive "$pin" | tar -xf - -C "$work/source"
(cd "$work/source" && /usr/bin/patch -p1 -F 0 < "$work/$patch_name")
if [[ "$variant" == fallback ]]; then
    export MACOSX_DEPLOYMENT_TARGET=26.0
fi
meson setup "$work/build" "$work/source" --buildtype=release -Dcompile_server=false "-Dusb=$usb"
meson compile -C "$work/build"
client="$work/build/app/scrcpy"
"$client" --version
if [[ "$variant" == fallback ]]; then
    file_hash() { shasum -a 256 "$1" | cut -d ' ' -f 1; }
    cat > "$work/build-provenance.json" <<PROVENANCE
{
    "schema": 1,
    "variant": "fallback",
    "scrcpy_commit": "$pin",
    "recipe": {"path": "scripts/build-scrcpy-client.sh", "sha256": "$(file_hash "$work/build-scrcpy-client.sh")"},
    "patch": {"path": "scripts/patches/$patch_name", "sha256": "$(file_hash "$work/$patch_name")"},
    "built_binary_sha256": "$(file_hash "$client")"
}
PROVENANCE
    mv "$work/build-provenance.json" "$work/build-scrcpy-client.sh" "$out/"
fi
mv "$work/$patch_name" "$work/source/LICENSE" "$out/"
mv "$client" "$out/$binary"
printf 'Built %s client from pinned scrcpy %s with %s\n' "$variant" "$pin" "$patch_name"
