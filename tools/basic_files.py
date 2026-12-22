#!/usr/bin/env python3
"""Load and save numbered BASIC text over the DECA's USB-Blaster JTAG UART."""

import argparse
import ctypes
import os
from pathlib import Path
import re
import shutil
import time


PROMPT = b"OK\r\n"
ERROR = re.compile(rb"(?:^|\r\n)\?[A-Z0-9/]{2} ERROR(?: IN \d+)?\r\n")
LINE = re.compile(r"^\s*(\d{1,5})(?!\d)\s*(\S.*)$")


class JtagUart:
    """Windows wrapper for the JTAG Atlantic library supplied with Quartus."""

    def __init__(self, quartus_bin, instance=-1):
        self.instance = instance
        self.dll_directory = os.add_dll_directory(str(quartus_bin))
        self.library = ctypes.CDLL(str(quartus_bin / "jtag_atlantic.dll"))
        ptr = ctypes.c_void_p
        string = ctypes.c_char_p
        integer = ctypes.c_int
        count = ctypes.c_uint
        open_uart = self.bind("?jtagatlantic_open@@YAPEAUJTAGATLANTIC@@PEBDHH0@Z",
                              [string, integer, integer, string], ptr)
        self.read_uart = self.bind("?jtagatlantic_read@@YAHPEAUJTAGATLANTIC@@PEADI@Z",
                                   [ptr, ptr, count], integer)
        self.write_uart = self.bind("?jtagatlantic_write@@YAHPEAUJTAGATLANTIC@@PEBDI@Z",
                                    [ptr, string, count], integer)
        self.flush = self.bind("?jtagatlantic_flush@@YAHPEAUJTAGATLANTIC@@@Z", [ptr], integer)
        self.close_uart = self.bind("?jtagatlantic_close@@YAXPEAUJTAGATLANTIC@@@Z", [ptr], None)
        self.handle = open_uart(None, -1, instance, b"deca-coco-basic-files")
        if not self.handle:
            self.dll_directory.close()
            raise RuntimeError("Cannot open JTAG UART. Close nios2-terminal and check the DECA connection.")
        self.buffer = bytearray()

    def bind(self, name, arguments, result):
        function = getattr(self.library, name)
        function.argtypes = arguments
        function.restype = result
        return function

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.close_uart(self.handle)
        self.dll_directory.close()

    def send(self, data, timeout=10):
        until = time.monotonic() + timeout
        while data:
            if time.monotonic() >= until:
                raise RuntimeError("JTAG UART write timed out")
            written = self.write_uart(self.handle, data, len(data))
            if written < 0:
                raise RuntimeError("JTAG UART write failed")
            data = data[written:]
            if not written:
                time.sleep(0.01)
        self.flush(self.handle)

    def receive(self, marker, timeout=10, line_start=False):
        until = time.monotonic() + timeout
        while time.monotonic() < until:
            end = self.buffer.find(marker)
            while line_start and end > 0 and self.buffer[end - 2:end] != b"\r\n":
                end = self.buffer.find(marker, end + 1)
            if end >= 0:
                end += len(marker)
                result = bytes(self.buffer[:end])
                del self.buffer[:end]
                return result
            data = self.read_available()
            if data:
                self.buffer.extend(data)
            else:
                time.sleep(0.01)
        raise RuntimeError(f"Timed out waiting for BASIC output: {bytes(self.buffer[-200:])!r}")

    def read_available(self):
        scratch = ctypes.create_string_buffer(4096)
        size = self.read_uart(self.handle, scratch, len(scratch))
        if size < 0:
            raise RuntimeError("JTAG UART read failed")
        return scratch.raw[:size]

    def command(self, text, timeout=10):
        self.send(text.encode("ascii") + b"\r")
        # Match the command echo first, so an older OK banner is never reused.
        preceding = self.receive(text.encode("ascii") + b"\r\n", timeout)
        output = self.receive(PROMPT, timeout, line_start=True)
        if ERROR.search(b"\r\n" + preceding + output):
            raise RuntimeError(f"BASIC rejected {text!r}: {output.decode('ascii', errors='replace')}")
        return output[:-len(PROMPT)]


def source_lines(path):
    lines = []
    for number, line in enumerate(path.read_text(encoding="ascii").splitlines(), 1):
        if not line.strip():
            continue
        match = LINE.fullmatch(line)
        if not match or not 0 <= int(match.group(1)) < 64000:
            raise ValueError(f"Line {number} must begin with a valid BASIC line number")
        line = line.strip()
        if len(line) > 250 or any(not 32 <= ord(char) <= 122 for char in line):
            raise ValueError(f"Line {number} exceeds the interpreter's length or character range")
        lines.append(line)
    return lines


def load_program(uart, lines, replace):
    if replace:
        uart.command("NEW")
    for line in lines:
        uart.send(line.encode("ascii") + b"\r")
        # Numbered statements are stored without printing OK. A harmless direct
        # expression gives us a completion marker before sending the next line.
        uart.command("PRINT 0")


def save_program(uart, path):
    # Grant's ExBasROM stores output width at $0078. Avoid wrapping LIST lines.
    original_width = int(uart.command("PRINT PEEK(120)").strip())
    try:
        uart.command("POKE 120,255")
        listing = uart.command("LIST", timeout=60).decode("ascii")
    finally:
        uart.command(f"POKE 120,{original_width}")
    lines = [line for line in listing.splitlines() if line.strip()]
    if not all(LINE.fullmatch(line) for line in lines):
        raise RuntimeError("Unexpected LIST output; file was not written")
    # Exclusive creation protects existing programs, including files on SMB.
    with path.open("x", encoding="ascii", newline="\n") as output:
        output.write("\n".join(lines) + ("\n" if lines else ""))
    return len(lines)


def default_quartus_bin():
    quartus = shutil.which("quartus_sh")
    return Path(quartus).parent if quartus else Path(r"C:\altera_lite\25.1std\quartus\bin64")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--quartus-bin", type=Path, default=default_quartus_bin())
    commands = parser.add_subparsers(dest="action", required=True)
    load = commands.add_parser("load", help="Transfer an ASCII numbered BASIC program")
    load.add_argument("file", type=Path)
    load.add_argument("--replace", action="store_true", help="Clear the current BASIC program before loading")
    save = commands.add_parser("save", help="Save the current program as a new ASCII BASIC file")
    save.add_argument("file", type=Path)
    args = parser.parse_args()
    try:
        lines = source_lines(args.file) if args.action == "load" else None
        if args.action == "save" and args.file.exists():
            raise FileExistsError(f"File already exists: {args.file}")
        with JtagUart(args.quartus_bin) as uart:
            uart.command("PRINT 0")  # Verify the interpreter is at its command prompt.
            if args.action == "load":
                load_program(uart, lines, args.replace)
                print(f"Loaded {len(lines)} BASIC lines from {args.file}")
            else:
                count = save_program(uart, args.file)
                print(f"Saved {count} BASIC lines to {args.file}")
    except (OSError, RuntimeError, ValueError) as error:
        parser.error(str(error))


if __name__ == "__main__":
    main()
