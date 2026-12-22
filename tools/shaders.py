"""Copy the game's shaders out of its archive for the shader test."""

import struct
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / "build/game/shaders"

# The archive starts with a file count and a list of names and sizes. The contents follow in the same order.
with (ROOT / "game/resources.gpak").open("rb") as archive:
    (count,) = struct.unpack("<I", archive.read(4))
    files = []
    for _ in range(count):
        (length,) = struct.unpack("<H", archive.read(2))
        name = archive.read(length).decode()
        files.append((name, *struct.unpack("<I", archive.read(4))))
    OUT.mkdir(parents=True, exist_ok=True)
    offset = archive.tell()
    found = 0
    for name, size in files:
        if name.startswith("shaders/") and name.endswith(".shader"):
            archive.seek(offset)
            (OUT / Path(name).name).write_bytes(archive.read(size))
            found += 1
        offset += size
if not found:
    raise SystemExit("No shaders in the archive.")
print(f"{found} shader files copied to {OUT.relative_to(ROOT)}")
