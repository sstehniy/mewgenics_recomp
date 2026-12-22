#!/bin/bash
# Pack a self-contained copy of the game into a disk image. It includes the game files, so keep it private.
set -euo pipefail
cd "$(dirname "$0")"
image=build/Mewgenics.dmg
new=$(mktemp -d build/package.XXXXXX)
trap 'rm -rf "$new"' EXIT
mkdir "$new/root"
echo "Packing about 5 GB. This takes several minutes."
tools/bundle.sh "$new/root"
ln -s /Applications "$new/root/Applications"
hdiutil create -quiet -volname Mewgenics -srcfolder "$new/root" -fs APFS -format ULMO "$new/Mewgenics.dmg"
hdiutil verify -quiet "$new/Mewgenics.dmg"
mv -f "$new/Mewgenics.dmg" "$image"
echo "Created $image ($(du -h "$image" | cut -f1 | tr -d ' '))"
