#!/bin/bash
# Create a self-contained, signed Mewgenics.app in the given empty directory. Used by install.sh and package.sh.
set -euo pipefail
dir=$(cd "$1" && pwd)
cd "$(dirname "$0")/.."
built=build/native/Mewgenics.app
if [[ ! -d $built ]]; then
    echo "Run ./compile.sh first." >&2
    exit 1
fi
app=$dir/Mewgenics.app
cp -R "$built" "$app"
mkdir -p "$app/Contents/Resources/game"
# -c shares the data with the original on the same disk, so the copy takes no extra space.
for file in Mewgenics.exe resources.gpak; do
    cp -cL "game/$file" "$app/Contents/Resources/game/$file"
done
xattr -cr "$app"
icon=$(mktemp -d)
trap 'rm -rf "$icon"' EXIT
build/venv/bin/python tools/icon.py game/Mewgenics.exe "$icon/icon.png"
mkdir "$icon/icon.iconset"
for size in 16 32 128 256; do
    sips -z $size $size "$icon/icon.png" --out "$icon/icon.iconset/icon_${size}x$size.png" >/dev/null
done
iconutil -c icns "$icon/icon.iconset" -o "$app/Contents/Resources/icon.icns"
codesign --force --sign - "$app" 2>/dev/null
