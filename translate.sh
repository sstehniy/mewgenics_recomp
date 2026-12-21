#!/bin/bash
# Translate game/Mewgenics.exe into C under build/game/gen. Does not compile it.
set -euo pipefail
cd "$(dirname "$0")"
python="$PWD/build/venv/bin/python"
port="$PWD/build/native/_deps/port-src"
if [[ ! -x "$python" || ! -d "$port" ]]; then
    echo "Run ./setup.sh with your Mewgenics folder first." >&2
    exit 1
fi
"$python" tools/game.py

out=build/game
log="$out/translate.log"
mkdir -p "$out/gen"
rm -rf "$out/gen.new"
echo "Translating the game. See $log for details."
{
    "$python" "$port/tools/pdata_catalog.py" game/Mewgenics.exe "$out/functions.txt"
    "$python" "$port/third_party/pcrecomp/tools/lift/generate64.py" game/Mewgenics.exe "$out/functions.txt" "$out/gen.new"
    "$python" "$port/tools/directcalls.py" "$out/gen.new" "$port/config/keep_dispatch.txt"
    "$python" "$port/tools/shadowcpu.py" "$out/gen.new" "$port/config/o0_units.txt"
    "$python" tools/split_units.py "$out/gen.new" recomp_funcs_0099
} >"$log" 2>&1 || { tail -30 "$log" >&2; exit 1; }

"$python" - "$out/gen.new/recomp_meta.json" <<'PY'
import json, sys
meta = json.load(open(sys.argv[1]))
print(f"{meta['functions']} functions, {meta['translation_units']} files, "
      f"{meta['lift_errors']} lift errors, {meta['recomp_todo_sites']} untranslated sites")
if meta["lift_errors"]:
    sys.exit("Translation reported errors. Keeping the previous output.")
PY

# Keep timestamps of unchanged files so that only changed code is recompiled.
rsync -rc --delete "$out/gen.new/" "$out/gen/"
rm -rf "$out/gen.new"
