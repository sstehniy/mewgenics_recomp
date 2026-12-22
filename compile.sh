#!/bin/bash
# Compile the translated game code and link it with the macOS host.
set -euo pipefail
cd "$(dirname "$0")"
if [[ ! -f build/game/gen/recomp_dispatch.c || ! -f build/native/build.ninja ]]; then
    echo "Run ./setup.sh and ./translate.sh first." >&2
    exit 1
fi
log=build/game/compile.log
echo "Building the game. See $log for progress."
# Reconfigure so that a first translation is picked up.
if ! { cmake -S . -B build/native && cmake --build build/native --target mewgenics --parallel "${JOBS:-6}"; } >"$log" 2>&1; then
    grep -E 'error:|FAILED:' "$log" | head -40 >&2
    tail -20 "$log" >&2
    exit 1
fi
echo "Built build/native/Mewgenics.app"
