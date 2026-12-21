"""Move giant functions of slow generated files into files of their own, to compile in parallel.

usage: split_units.py <gendir> <unit>...
"""
import re
import sys
from pathlib import Path

GIANT = 6000  # lines
FUNCTION = re.compile(r"^void L_[0-9A-F]{12}\(CPU \*c_?\)\n\{\n.*?^\}\n", re.M | re.S)

gen = Path(sys.argv[1])
for unit in sys.argv[2:]:
    path = gen / f"{unit}.c"
    source = path.read_text()
    header = source[:FUNCTION.search(source).start()]
    giants = [m.group(0) for m in FUNCTION.finditer(source) if m.group(0).count("\n") > GIANT]
    for index, body in enumerate(giants):
        source = source.replace(body, "", 1)
        (gen / f"{unit}_{index:02}.c").write_text(header + body)
    path.write_text(source)
    print(f"{unit}: moved {len(giants)} giant functions")
