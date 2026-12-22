#!/usr/bin/env python3
"""Expose the DECA JTAG UART as a raw TCP terminal on the Windows PC."""

import argparse
from pathlib import Path
import re
import select
import shlex
import socket

from basic_files import JtagUart, default_quartus_bin, load_program, save_program, source_lines


def drive_file(drive, name):
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_. -]{0,63}", name):
        raise ValueError("Use a BASIC filename in the drive folder")
    filename = Path(name)
    if not filename.suffix:
        filename = filename.with_suffix(".BAS")
    if filename.suffix.lower() != ".bas" or filename.is_reserved():
        raise ValueError("Use a .BAS filename")
    target = drive / filename
    if target.resolve().parent != drive:
        raise ValueError("Filename is outside the drive folder")
    return target


def file_command(uart, drive, command):
    args = shlex.split(command.decode("ascii"))
    if not args or args[0].upper() == "HELP":
        return (":DIR                 List the drive\r\n"
                ":SAVE NAME.BAS       Save current program to a new file\r\n"
                ":LOAD NAME.BAS       Replace program with a file\r\n"
                ":MERGE NAME.BAS      Merge numbered lines from a file\r\n")
    action = args[0].upper()
    if action == "DIR" and len(args) == 1:
        entries = sorted(path for path in drive.iterdir()
                         if path.is_file() and path.suffix.lower() == ".bas")
        listing = "".join(f"{path.name:<24} {path.stat().st_size:>8} bytes\r\n" for path in entries)
        return f"{drive}\r\n" + (listing or "(empty)\r\n")
    if action not in ("LOAD", "MERGE", "SAVE") or len(args) != 2:
        raise ValueError("Use :HELP for file commands")
    path = drive_file(drive, args[1])
    if action == "SAVE":
        if path.exists():
            raise FileExistsError(f"{path.name} already exists")
        uart.command("PRINT 0")
        count = save_program(uart, path)
        return f"Saved {count} BASIC lines to {path.name}\r\n"
    lines = source_lines(path)
    uart.command("PRINT 0")
    load_program(uart, lines, replace=action == "LOAD")
    return f"Loaded {len(lines)} BASIC lines from {path.name}\r\n"


def bridge(uart, client, drive):
    client.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    client.settimeout(5)
    client.sendall(b"\r\nDECA host drive: :DIR, :LOAD, :SAVE, :MERGE, :HELP\r\n")
    at_line_start = True
    command = None
    while True:
        data = uart.read_available()
        if data:
            client.sendall(data)
        ready, _, _ = select.select([client], [], [], 0.02)
        if ready:
            data = client.recv(32)
            if not data:
                return
            pending = bytearray()
            for char in data:
                if command is None:
                    if char == ord(":") and at_line_start:
                        if pending:
                            uart.send(bytes(pending))
                            pending.clear()
                        client.sendall(b":")
                        command = bytearray()
                    else:
                        pending.append(char)
                        at_line_start = char in (3, 10, 13)
                elif char in (10, 13):
                    client.sendall(b"\r\n")
                    try:
                        result = file_command(uart, drive, command)
                    except (OSError, RuntimeError, ValueError) as error:
                        result = f"Host error: {error}\r\n"
                    client.sendall(result.encode("ascii", errors="replace") + b"OK\r\n")
                    command = None
                    at_line_start = True
                elif char in (3, 27):
                    command = None
                    at_line_start = True
                    client.sendall(b"\r\n")
                elif char in (8, 127):
                    if command:
                        command.pop()
                        client.sendall(b"\b \b")
                elif 32 <= char <= 126 and len(command) < 128:
                    command.append(char)
                    client.sendall(bytes([char]))
            if pending:
                uart.send(bytes(pending))


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--bind", default="127.0.0.1", help="Local IP address to listen on")
    ap.add_argument("--port", type=int, default=6809)
    ap.add_argument("--instance", type=int, default=1,
                    help="JTAG UART instance (default 1: console on current CAS build; CAS=0; enumerate on other builds)")
    ap.add_argument("--quartus-bin", type=Path, default=default_quartus_bin())
    ap.add_argument("--drive", type=Path, default=Path(__file__).resolve().parent.parent / "basic_drive",
                    help="Folder containing BASIC programs (local or SMB path)")
    args = ap.parse_args()

    try:
        drive = args.drive.resolve()
        drive.mkdir(parents=True, exist_ok=True)
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as server:
            server.bind((args.bind, args.port))
            server.listen(1)
            with JtagUart(args.quartus_bin, instance=args.instance) as uart:
                print(f"DECA raw TCP terminal listening on {args.bind}:{args.port}", flush=True)
                print(f"Host BASIC drive: {drive}", flush=True)
                while True:
                    client, address = server.accept()
                    with client:
                        print(f"Terminal connected: {address[0]}:{address[1]}", flush=True)
                        try:
                            bridge(uart, client, drive)
                        except (ConnectionError, socket.timeout) as error:
                            print(f"Terminal disconnected: {error}", flush=True)
    except KeyboardInterrupt:
        pass
    except (OSError, RuntimeError) as error:
        ap.error(str(error))


if __name__ == "__main__":
    main()
