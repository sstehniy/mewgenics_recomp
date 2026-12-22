"""Write the largest icon in Mewgenics.exe as a PNG file."""
import struct
import sys

import pefile

exe, output = sys.argv[1:]
pe = pefile.PE(exe, fast_load=True)
pe.parse_data_directories([pefile.DIRECTORY_ENTRY["IMAGE_DIRECTORY_ENTRY_RESOURCE"]])
icons = [
    pe.get_data(language.data.struct.OffsetToData, language.data.struct.Size)
    for kind in pe.DIRECTORY_ENTRY_RESOURCE.entries if kind.id == pefile.RESOURCE_TYPE["RT_ICON"]
    for icon in kind.directory.entries for language in icon.directory.entries
]
pngs = [icon for icon in icons if icon.startswith(b"\x89PNG")]
if not pngs:
    sys.exit("No PNG icon in the executable")
with open(output, "wb") as file:
    file.write(max(pngs, key=lambda png: struct.unpack(">I", png[16:20])))
