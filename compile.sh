#!/bin/bash
# Compile the translated game code for ARM64. There is no launchable game yet.
set -euo pipefail
cd "$(dirname "$0")"
if [[ ! -f build/game/gen/recomp_dispatch.c || ! -f build/native/build.ninja ]]; then
    echo "Run ./setup.sh and ./translate.sh first." >&2
    exit 1
fi
log=build/game/compile.log
echo "Compiling the game code. See $log for progress."
# Reconfigure so that a first translation is picked up.
if ! { cmake -S . -B build/native && cmake --build build/native --target mewgenics_guest --parallel "${JOBS:-6}"; } >"$log" 2>&1; then
    grep -E 'error:|FAILED:' "$log" | head -40 >&2
    tail -20 "$log" >&2
    exit 1
fi
echo "Compiled $(find build/native/CMakeFiles/mewgenics_guest.dir -name '*.o' | wc -l | tr -d ' ') object files."
