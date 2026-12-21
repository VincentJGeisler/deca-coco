#!/usr/bin/env python3
"""Prepare local native CoCo firmware and simulator memory images."""
import argparse
from pathlib import Path
import re
from bin2mif import convert
from extract_coco3_font import extract

def main():
    root = Path(__file__).resolve().parent.parent
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("rom", nargs="?", type=Path, default=root / "roms/raw/coco3.rom")
    args = parser.parse_args()
    if not args.rom.is_file() or args.rom.stat().st_size != 32768:
        parser.error("Provide a local 32768-byte CoCo 3 ROM image")
    font = root / "third_party/CoCo3_MiSTer/rtl/rom/coco3_char_rom.vhd"
    if not font.is_file():
        parser.error("Clone the pinned CoCo3_MiSTer dependency first; see third_party/README.md")
    convert(args.rom, root / "roms/coco3.mif", depth=32768)
    extract(font, root / "roms/coco3_font.mif")
    for name in ("coco3", "coco3_font"):
        mif = root / "roms" / (name + ".mif")
        values = re.findall(r"^\s*([0-9A-Fa-f]+)\s*:\s*([0-9A-Fa-f]{2})\s*;", mif.read_text(), re.M)
        mif.with_suffix(".ver").write_text("".join("@%s\n%s\n" % (a, b) for a, b in values), encoding="ascii")
    print("Prepared native ROM, character font and simulator memory files (local, ignored by Git)")

if __name__ == "__main__":
    main()
