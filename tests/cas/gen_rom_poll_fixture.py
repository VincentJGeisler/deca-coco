#!/usr/bin/env python3
"""Generate a two-file .cas fixture for tb_coco_cas_rom_poll.sv.

Host framing fixture only. The tokenized BASIC bytes have not been
ROM-validated; this fixture does not establish guest CLOAD/CLOADM success.

File 1 ("HELLO") is a 32-byte machine-code program; file 2 ("WORLD") is a
tokenized BASIC program followed by the EOF block. Both share one 128-byte
0x55 leader, as on a real multi-file cassette.
"""

import argparse
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tools"))

from cas_image import (  # noqa: E402
    SYNC_BYTE,
    TYPE_DATA,
    TYPE_FILENAME,
    build_cas,
    filename_payload,
)


def generate(out_dir):
    out_dir = Path(out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)
    machine_code = bytes(
        [0x86, 0x48, 0xB7, 0x04, 0x00, 0x86, 0x49, 0xB7, 0x04, 0x01]  # LDA #'H / STA $0400 / LDA #'I / STA $0401
    ) + bytes(range(0x20, 0x36))
    assert len(machine_code) == 32

    # Tokenized BASIC: 10 PRINT "CAS OK" : END
    # Line: [next_line_offset_lo, next_line_offset_hi, 10, 0x87, '"CAS OK"', 0x3A, 0x7F, 0x00]
    basic_line = bytes([0x00, 0x0E, 0x00, 0x0A, 0x87, 0x22]) + b"CAS OK" + bytes([0x22, 0x3A, 0x7F, 0x00, 0x00])
    basic_line = bytes([len(basic_line) & 0xFF, len(basic_line) >> 8]) + basic_line[2:]

    cas = bytearray([SYNC_BYTE] * 128)
    cas.extend([SYNC_BYTE])
    cas.extend(
        build_cas(
            [
                (TYPE_FILENAME, filename_payload("HELLO", file_type=1, gap=False, exec_addr=0x3F00, load_addr=0x3F00)),
                (TYPE_DATA, machine_code),
            ],
            leader=0,
            trailer=1,
        )[:-6]  # drop EOF block + trailer from the first file
    )
    cas.extend(
        build_cas(
            [
                (TYPE_FILENAME, filename_payload("WORLD", file_type=0, gap=True)),
                (TYPE_DATA, basic_line),
            ],
            leader=0,
            trailer=1,
        )
    )

    (out_dir / "rom_poll_image.hex").write_text("".join(f"{b:02x}\n" for b in cas), encoding="ascii")
    (out_dir / "rom_poll_params.vh").write_text(
        f"localparam integer ROM_POLL_IMAGE_SIZE = {len(cas)};\n"
        f"localparam integer ROM_POLL_BASIC_LEN = {len(basic_line)};\n",
        encoding="ascii",
    )
    return len(cas), len(basic_line)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out-dir", type=Path, required=True,
                        help="Directory to write rom_poll_image.hex and rom_poll_params.vh")
    args = parser.parse_args()
    size, basic_len = generate(args.out_dir)
    print(f"Generated {size}-byte two-file CAS fixture (HELLO 32B BIN, WORLD {basic_len}B BAS)")


if __name__ == "__main__":
    main()
