#!/usr/bin/env python3
"""Extract the CoCo 3 character generator table from CoCo3_MiSTer into a Quartus MIF."""

import argparse
import re
from pathlib import Path


def extract(source: Path, destination: Path) -> int:
    text = source.read_text(encoding="ascii", errors="ignore")
    match = re.search(r"signal\s+RAM\s*:\s*RAM_ARRAY\s*:=\s*\((.*?)\);", text, re.S | re.I)
    if not match:
        raise ValueError(f"Character ROM initializer not found in {source}")
    values = [int(byte, 16) for byte in re.findall(r'x"([0-9A-Fa-f]{2})"', match.group(1))]
    if len(values) != 4096:
        raise ValueError(f"Expected 4096 font bytes, found {len(values)}")
    digits = 3
    with destination.open("w", encoding="ascii", newline="\n") as output:
        output.write("WIDTH=8;\nDEPTH=4096;\nADDRESS_RADIX=HEX;\nDATA_RADIX=HEX;\nCONTENT BEGIN\n")
        for index, value in enumerate(values):
            output.write(f"    {index:0{digits}X} : {value:02X};\n")
        output.write("END;\n")
    return len(values)


def main():
    root = Path(__file__).resolve().parent.parent
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "source",
        type=Path,
        nargs="?",
        default=root / "third_party/CoCo3_MiSTer/rtl/rom/coco3_char_rom.vhd",
    )
    parser.add_argument(
        "destination",
        type=Path,
        nargs="?",
        default=root / "roms/coco3_font.mif",
    )
    args = parser.parse_args()
    count = extract(args.source, args.destination)
    print(f"{args.destination}: {count} bytes")


if __name__ == "__main__":
    main()
