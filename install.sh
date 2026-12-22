#!/bin/bash
# Put a self-contained copy of the game in /Applications.
set -euo pipefail
cd "$(dirname "$0")"
target=/Applications/Mewgenics.app
if pgrep -f "^$target/" >/dev/null; then
    echo "Quit Mewgenics first." >&2
    exit 1
fi
new=$(mktemp -d /Applications/.mewgenics.XXXXXX)
trap 'rm -rf "$new"' EXIT
echo "Signing and checking the app. This takes about a minute."
tools/bundle.sh "$new"
rm -rf "$target"
mv "$new/Mewgenics.app" "$target"
# macOS scans a new app once, about 40 seconds for this one. Do it now instead of at the first launch.
"$target/Contents/MacOS/Mewgenics" --help >/dev/null 2>&1 || true
echo "Installed $target"
