#!/usr/bin/env python3
"""Build and inspect Tandy CoCo / Dragon .cas cassette images.

A .cas file stores the raw LSB-first bitstream bytes without start/stop bits.
Blocks are framed by 0x55 leader bytes, a 0x3C sync byte, a 3-byte header
(type, length, payload) and an 8-bit additive checksum of type + length + data.
"""

import argparse
from dataclasses import dataclass
from pathlib import Path
import struct


SYNC_BYTE = 0x55
BLOCK_MARK = 0x3C
TYPE_FILENAME = 0x00
TYPE_DATA = 0x01
TYPE_EOF = 0xFF
TYPE_NAMES = {TYPE_FILENAME: "filename", TYPE_DATA: "data", TYPE_EOF: "eof"}


@dataclass
class CasBlock:
    offset: int
    block_type: int
    payload: bytes

    @property
    def type_name(self):
        return TYPE_NAMES.get(self.block_type, f"0x{self.block_type:02x}")


def encode_block(block_type, payload=b""):
    if not 0 <= block_type <= 0xFF:
        raise ValueError("Block type must fit in one byte")
    if len(payload) > 255:
        raise ValueError("Block payload cannot exceed 255 bytes")
    checksum = (block_type + len(payload) + sum(payload)) & 0xFF
    return bytes([SYNC_BYTE, BLOCK_MARK, block_type, len(payload)]) + bytes(payload) + bytes([checksum])


def filename_payload(name, file_type=0, ascii_mode=False, gap=True, exec_addr=0, load_addr=0):
    encoded = name.encode("ascii")
    if not 1 <= len(encoded) <= 8 or any(c < 32 or c > 126 for c in encoded):
        raise ValueError("CoCo cassette names must be 1-8 printable ASCII characters")
    if not (0 <= file_type <= 2 and 0 <= exec_addr <= 0xFFFF and 0 <= load_addr <= 0xFFFF):
        raise ValueError("Invalid file type or address")
    return struct.pack(
        ">8sBBBHH",
        encoded.ljust(8, b" "),
        file_type,
        0xFF if ascii_mode else 0x00,
        0xFF if gap else 0x00,
        exec_addr,
        load_addr,
    )


def build_cas(blocks, leader=32, trailer=1):
    """Wrap (block_type, payload) pairs with sync leaders and an EOF block."""
    if leader < 0 or trailer < 0:
        raise ValueError("Leader and trailer counts must be non-negative")
    out = bytearray([SYNC_BYTE] * leader)
    for block_type, payload in blocks:
        out.extend(encode_block(block_type, payload))
        out.extend([SYNC_BYTE] * trailer)
    out.extend(encode_block(TYPE_EOF))
    out.extend([SYNC_BYTE] * trailer)
    return bytes(out)


def build_machine_cas(name, code, load_addr, exec_addr=None, leader=32, trailer=1, gap=True):
    if not code:
        raise ValueError("Machine code image is empty")
    if not 0 <= load_addr <= 0xFFFF or load_addr + len(code) > 0x10000:
        raise ValueError("Machine code image exceeds 64 KiB address space")
    if exec_addr is None:
        exec_addr = load_addr
    blocks = [
        (TYPE_FILENAME, filename_payload(name, file_type=2, gap=gap, exec_addr=exec_addr, load_addr=load_addr)),
    ]
    for offset in range(0, len(code), 255):
        blocks.append((TYPE_DATA, code[offset:offset + 255]))
    return build_cas(blocks, leader=leader, trailer=trailer)


def parse_cas(data):
    """Yield CasBlock entries from raw .cas bytes, verifying block checksums."""
    pos = 0
    size = len(data)
    while pos < size:
        while pos < size and data[pos] == SYNC_BYTE:
            pos += 1
        if pos >= size:
            break
        if pos + 4 > size or data[pos] != BLOCK_MARK:
            raise ValueError(f"Expected 0x3C block marker at offset {pos:#x}")
        block_type = data[pos + 1]
        length = data[pos + 2]
        end = pos + 3 + length
        if end >= size:
            raise ValueError(f"Truncated block at offset {pos:#x}")
        payload = data[pos + 3:end]
        checksum = data[end]
        expected = (block_type + length + sum(payload)) & 0xFF
        if checksum != expected:
            raise ValueError(f"Checksum mismatch at offset {pos:#x}: {checksum:#04x} != {expected:#04x}")
        yield CasBlock(pos, block_type, payload)
        pos = end + 1


def inspect_cas(data):
    blocks = list(parse_cas(data))
    leader = 0
    for byte in data:
        if byte != SYNC_BYTE:
            break
        leader += 1
    lines = [f"Size: {len(data)} bytes, leading 0x55 sync bytes: {leader}"]
    for block in blocks:
        summary = ""
        if block.block_type == TYPE_FILENAME and len(block.payload) == 15:
            name, file_type, ascii_flag, gap, exec_addr, load_addr = struct.unpack(">8sBBBHH", block.payload)
            summary = (f" name={name.decode('ascii').rstrip()!r} type={file_type}"
                       f" ascii={bool(ascii_flag)} gap={bool(gap)}"
                       f" exec=${exec_addr:04X} load=${load_addr:04X}")
        elif block.block_type == TYPE_DATA:
            summary = f" length={len(block.payload)}"
        lines.append(f"  @{block.offset:6d} {block.type_name:<8}{summary}")
    return "\n".join(lines)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="action", required=True)

    inspect = sub.add_parser("inspect", help="List blocks and verify checksums in a .cas file")
    inspect.add_argument("cas", type=Path)

    mkbin = sub.add_parser("build-bin", help="Wrap a binary into a machine-code .cas image")
    mkbin.add_argument("binary", type=Path)
    mkbin.add_argument("-o", "--output", type=Path, required=True)
    mkbin.add_argument("--name", default=None, help="1-8 character cassette name (default: file stem)")
    mkbin.add_argument("--load", type=lambda s: int(s, 0), required=True, help="Load address (e.g. 0x3F00)")
    mkbin.add_argument("--exec", type=lambda s: int(s, 0), default=None, help="Exec address (default: load address)")
    mkbin.add_argument("--leader", type=int, default=32, help="Leading 0x55 bytes (default: 32)")
    mkbin.add_argument("--trailer", type=int, default=1, help="0x55 bytes after each block (default: 1)")

    args = parser.parse_args()
    try:
        if args.action == "inspect":
            print(inspect_cas(args.cas.read_bytes()))
        else:
            code = args.binary.read_bytes()
            name = args.name or args.binary.stem[:8].upper()
            image = build_machine_cas(name, code, args.load, args.exec, args.leader, args.trailer)
            args.output.write_bytes(image)
            print(f"Wrote {len(image)} bytes to {args.output}")
    except (OSError, ValueError) as error:
        parser.error(str(error))


if __name__ == "__main__":
    main()
