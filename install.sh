#!/bin/bash
# Put a self-contained copy of the game in /Applications.
set -euo pipefail
cd "$(dirname "$0")"
built=build/native/Mewgenics.app
target=/Applications/Mewgenics.app
if [[ ! -d $built ]]; then
    echo "Run ./compile.sh first." >&2
    exit 1
fi
if pgrep -f "^$target/" >/dev/null; then
    echo "Quit Mewgenics first." >&2
    exit 1
fi
new=$(mktemp -d /Applications/.mewgenics.XXXXXX)
trap 'rm -rf "$new"' EXIT
app=$new/Mewgenics.app
cp -R "$built" "$app"
mkdir -p "$app/Contents/Resources/game"
# -c shares the data with the original on the same disk, so the copy takes no extra space.
for file in Mewgenics.exe resources.gpak; do
    cp -cL "game/$file" "$app/Contents/Resources/game/$file"
done
xattr -cr "$app"
build/venv/bin/python tools/icon.py game/Mewgenics.exe "$new/icon.png"
mkdir "$new/icon.iconset"
for size in 16 32 128 256; do
    sips -z $size $size "$new/icon.png" --out "$new/icon.iconset/icon_${size}x$size.png" >/dev/null
done
iconutil -c icns "$new/icon.iconset" -o "$app/Contents/Resources/icon.icns"
echo "Signing and checking the app. This takes about a minute."
codesign --force --sign - "$app" 2>/dev/null
rm -rf "$target"
mv "$app" "$target"
# macOS scans a new app once, about 40 seconds for this one. Do it now instead of at the first launch.
"$target/Contents/MacOS/Mewgenics" --help >/dev/null 2>&1 || true
echo "Installed $target"
