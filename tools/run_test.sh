#!/bin/bash
# Launch the game for a limited time with test saves and frame captures.
# usage: tools/run_test.sh NAME SECONDS [VAR=value ...]   (output: build/run/NAME-<time>/)
set -euo pipefail
cd "$(dirname "$0")/.."
name=$1 seconds=$2
shift 2
out="$PWD/build/run/$name-$(date +%H%M%S)"
mkdir -p "$out/shots"
env W64_SHOT_DIR="$out/shots" W64_SHOT_EVERY=4 "$@" \
    build/native/Mewgenics.app/Contents/MacOS/Mewgenics --user "${USER_DIR:-$PWD/build/run/user}" >"$out/log.txt" 2>&1 &
pid=$!
for ((i = 0; i < seconds; i++)); do
    kill -0 $pid 2>/dev/null || break
    sleep 1
done
if kill -0 $pid 2>/dev/null; then
    echo "Still running after ${seconds}s, CPU% and RSS KB: $(ps -o %cpu=,rss= -p $pid)"
    kill -9 $pid
else
    code=0; wait $pid || code=$?
    echo "Exited with $code after about ${i}s"
fi
echo "$out"
