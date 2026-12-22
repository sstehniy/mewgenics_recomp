#!/bin/bash
set -euo pipefail

if [[ $# -gt 1 || ${1:-} == "-h" || ${1:-} == "--help" ]]; then
    echo "Usage: ./setup.sh [path-to-Mewgenics-folder]"
    echo "Checks local files and builds the standalone tests. Does not translate the game."
    if [[ $# -gt 1 ]]; then exit 2; fi
    exit 0
fi
if [[ $(uname -s) != Darwin || $(uname -m) != arm64 ]]; then
    echo "Run setup in a native Apple Silicon terminal." >&2
    exit 1
fi
for tool in cmake ninja zig xcrun; do
    command -v "$tool" >/dev/null || { echo "Missing tool: $tool" >&2; exit 1; }
done
xcrun --sdk macosx --find clang >/dev/null

root=$(cd "$(dirname "$0")" && pwd)
python="$root/build/venv/bin/python"
if [[ ! -x "$python" ]]; then
    interpreter=${PYTHON:-$(command -v python3.11 || command -v python3)}
    "$interpreter" -c 'import sys; sys.version_info >= (3, 11) or sys.exit("Python 3.11+ required")'
    "$interpreter" -m venv "$root/build/venv"
fi
"$python" -c 'import platform, sys; platform.machine() == "arm64" or sys.exit("Use an arm64 Python")'
if [[ $# == 1 ]]; then
    "$python" "$root/tools/game.py" --full --link "$1"
else
    "$python" "$root/tools/game.py" --full
fi

cd "$root"
"$python" -m pip --disable-pip-version-check install --only-binary=:all: --require-hashes -r tools/requirements.txt
echo "Configuring ARM64, SDL3 and the shader compilers..."
cmake -S . -B build/native -G Ninja -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_POLICY_VERSION_MINIMUM=3.10 \
    -DFETCHCONTENT_FULLY_DISCONNECTED=OFF >build/configure.log 2>&1 || {
    tail -60 build/configure.log >&2
    exit 1
}
exec ./verify
