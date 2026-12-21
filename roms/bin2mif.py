#!/usr/bin/env python3
"""Convert binary or Intel HEX byte images into an 8-bit Quartus MIF."""

import argparse
from pathlib import Path


def read_hex(path):
    memory = {}
    upper = 0
    eof = False
    for number, line in enumerate(path.read_text(encoding="ascii").splitlines(), 1):
        line = line.strip()
        if not line:
            continue
        if eof or not line.startswith(":"):
            raise ValueError(f"Invalid record at line {number}")
        record = bytes.fromhex(line[1:])
        if len(record) < 5 or len(record) != record[0] + 5 or sum(record) % 256:
            raise ValueError(f"Invalid length or checksum at line {number}")
        count = record[0]
        offset = int.from_bytes(record[1:3], "big")
        kind = record[3]
        data = record[4:-1]
        if kind == 0:
            for index, value in enumerate(data):
                address = upper + offset + index
                if address in memory and memory[address] != value:
                    raise ValueError(f"Conflicting data at address {address:X}")
                memory[address] = value
        elif kind == 1 and count == 0 and offset == 0:
            eof = True
        elif kind in (2, 4) and count == 2 and offset == 0:
            upper = int.from_bytes(data, "big") << (4 if kind == 2 else 16)
        elif kind in (3, 5) and count == 4 and offset == 0:
            continue  # Execution entry point, not ROM contents.
        else:
            raise ValueError(f"Unsupported or malformed record at line {number}")
    if not eof:
        raise ValueError("Intel HEX is missing its EOF record")
    return memory


def convert(source, destination, base=None, depth=None, fill=0xFF):
    if source.suffix.lower() in (".hex", ".ihex"):
        memory = read_hex(source)
    else:
        memory = dict(enumerate(source.read_bytes(), start=base or 0))
    if not memory:
        raise ValueError("Empty ROM image")
    if base is None:
        base = min(memory)
    if depth is None:
        depth = max(memory) - base + 1
    if min(memory) < base or max(memory) >= base + depth or depth <= 0:
        raise ValueError("ROM data falls outside the requested address range")
    if not 0 <= fill <= 255:
        raise ValueError("Fill byte must be between 0 and 255")
    digits = max(1, len(f"{depth - 1:X}"))
    with destination.open("w", encoding="ascii", newline="\n") as output:
        output.write(f"WIDTH=8;\nDEPTH={depth};\nADDRESS_RADIX=HEX;\nDATA_RADIX=HEX;\nCONTENT BEGIN\n")
        for index in range(depth):
            output.write(f"    {index:0{digits}X} : {memory.get(base + index, fill):02X};\n")
        output.write("END;\n")
    return base, depth


def integer(value):
    return int(value, 0)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    parser.add_argument("destination", type=Path)
    parser.add_argument("--base", type=integer, help="CPU address mapped to MIF address zero")
    parser.add_argument("--depth", type=integer, help="ROM capacity in bytes")
    parser.add_argument("--fill", type=integer, default=0xFF, help="Value for unpopulated bytes")
    args = parser.parse_args()
    try:
        base, depth = convert(args.source, args.destination, args.base, args.depth, args.fill)
    except (OSError, ValueError) as error:
        parser.error(str(error))
    print(f"{args.destination}: {depth} bytes, base 0x{base:X}")


if __name__ == "__main__":
    main()
