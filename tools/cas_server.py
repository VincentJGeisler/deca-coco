#!/usr/bin/env python3
"""Mount, rewind, inspect, and eject .cas images on the DECA over a selectable JTAG UART.

Hardware enumeration on the current CAS build maps CAS to instance 0 and the
console to instance 1. The vendor UART (SLD_AUTO_INSTANCE_INDEX=YES) does not
guarantee an index from source order, so re-enumerate and pass --instance
explicitly on other builds. Default 0 matches the validated current build.
"""

import argparse
import ctypes
import os
from pathlib import Path
import queue
import shlex
import struct
import sys
import threading
import time

from basic_files import default_quartus_bin
from cas_image import inspect_cas
from cas_protocol import (
    MAX_CHUNK,
    MSG_EJECT,
    MSG_ERROR,
    MSG_HELLO,
    MSG_MOUNT_ACK,
    MSG_NACK,
    MSG_PING,
    MSG_REWIND,
    MSG_STATUS,
    MSG_STATUS_REQ,
    CasProtocolError,
    FrameDecoder,
    STATUS_NAMES,
    encode_cas_data,
    encode_frame,
    encode_mount,
    parse_mount_ack,
    parse_status,
)


class JtagCasLink:
    """Byte link to a Quartus JTAG UART instance (default 0: CAS on validated current build)."""

    def __init__(self, quartus_bin, instance=0):
        self.dll_directory = os.add_dll_directory(str(quartus_bin))
        self.library = ctypes.CDLL(str(quartus_bin / "jtag_atlantic.dll"))
        ptr = ctypes.c_void_p
        string = ctypes.c_char_p
        integer = ctypes.c_int
        count = ctypes.c_uint
        self.open_uart = self._bind(
            "?jtagatlantic_open@@YAPEAUJTAGATLANTIC@@PEBDHH0@Z",
            [string, integer, integer, string],
            ptr,
        )
        self.read_uart = self._bind(
            "?jtagatlantic_read@@YAHPEAUJTAGATLANTIC@@PEADI@Z", [ptr, ptr, count], integer
        )
        self.write_uart = self._bind(
            "?jtagatlantic_write@@YAHPEAUJTAGATLANTIC@@PEBDI@Z", [ptr, string, count], integer
        )
        self.flush_uart = self._bind(
            "?jtagatlantic_flush@@YAHPEAUJTAGATLANTIC@@@Z", [ptr], integer
        )
        self.close_uart = self._bind(
            "?jtagatlantic_close@@YAXPEAUJTAGATLANTIC@@@Z", [ptr], None
        )
        self.handle = self.open_uart(None, -1, instance, b"deca-coco-cas")
        if not self.handle:
            self.dll_directory.close()
            raise RuntimeError(
                f"Cannot open JTAG UART instance {instance}. "
                "Close System Console / nios2-terminal sessions for that instance."
            )
        self.instance = instance

    def _bind(self, name, arguments, result):
        function = getattr(self.library, name)
        function.argtypes = arguments
        function.restype = result
        return function

    def send(self, data, timeout=5):
        until = time.monotonic() + timeout
        while data:
            if time.monotonic() >= until:
                raise RuntimeError("JTAG cassette link write timed out")
            written = self.write_uart(self.handle, data, len(data))
            if written < 0:
                raise RuntimeError("JTAG cassette link write failed")
            data = data[written:]
            if not written:
                time.sleep(0.001)
        self.flush_uart(self.handle)

    def receive(self):
        scratch = ctypes.create_string_buffer(4096)
        size = self.read_uart(self.handle, scratch, len(scratch))
        if size < 0:
            raise RuntimeError("JTAG cassette link read failed")
        return scratch.raw[:size]

    def close(self):
        if self.handle:
            self.close_uart(self.handle)
            self.handle = None
            self.dll_directory.close()

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.close()


class CasClient:
    """Blocking request/response client for coco_cas_transport."""

    def __init__(self, link, log=None):
        self.link = link
        self.log = log or (lambda message: None)
        self.decoder = FrameDecoder()
        self.inbox = []
        self.max_image_bytes = None

    def _wait_frame(self, wanted, timeout=5.0):
        until = time.monotonic() + timeout
        while time.monotonic() < until:
            for frame in self.inbox:
                if frame.msg_type in wanted:
                    self.inbox.remove(frame)
                    return frame
            data = self.link.receive()
            if data:
                self.inbox.extend(self.decoder.feed(data))
            else:
                time.sleep(0.002)
        raise RuntimeError(f"Timed out waiting for CAS response {wanted}")

    def hello(self):
        self.link.send(encode_frame(MSG_HELLO))
        frame = self._wait_frame({MSG_HELLO})
        self.max_image_bytes, flags = struct.unpack_from("<IH", frame.payload, 0)
        return self.max_image_bytes, flags

    def ping(self):
        self.link.send(encode_frame(MSG_PING))
        self._wait_frame({MSG_PING})

    def status(self):
        self.link.send(encode_frame(MSG_STATUS_REQ))
        frame = self._wait_frame({MSG_STATUS})
        return parse_status(frame.payload)

    def rewind(self):
        self.link.send(encode_frame(MSG_REWIND))
        frame = self._wait_frame({MSG_STATUS})
        return parse_status(frame.payload)

    def eject(self):
        self.link.send(encode_frame(MSG_EJECT))
        frame = self._wait_frame({MSG_MOUNT_ACK})
        status, mounted, size = parse_mount_ack(frame.payload)
        if status != 0:
            raise RuntimeError(f"Eject failed: {STATUS_NAMES.get(status, status)}")
        return mounted, size

    def mount(self, path, chunk_size=256, rewind=True):
        data = Path(path).read_bytes()
        if not data:
            raise CasProtocolError("CAS image is empty")
        if self.max_image_bytes is None:
            self.hello()
        if len(data) > self.max_image_bytes:
            raise CasProtocolError(
                f"{path} is {len(data)} bytes; FPGA buffer holds {self.max_image_bytes} bytes"
            )
        chunk_size = max(1, min(MAX_CHUNK, chunk_size))
        self.link.send(encode_mount(len(data), name=Path(path).name, rewind=rewind))
        frame = self._wait_frame({MSG_MOUNT_ACK, MSG_NACK, MSG_ERROR})
        if frame.msg_type != MSG_MOUNT_ACK:
            raise RuntimeError(f"Mount rejected: {frame}")
        status, _, _ = parse_mount_ack(frame.payload)
        if status != 0:
            raise RuntimeError(f"Mount rejected: {STATUS_NAMES.get(status, status)}")

        sent = 0
        while sent < len(data):
            chunk = data[sent:sent + chunk_size]
            self.link.send(encode_cas_data(sent, chunk))
            sent += len(chunk)

        while True:
            frame = self._wait_frame({MSG_MOUNT_ACK, MSG_NACK, MSG_ERROR}, timeout=10.0)
            if frame.msg_type == MSG_MOUNT_ACK:
                status, mounted, size = parse_mount_ack(frame.payload)
                if status != 0 or not mounted or size != len(data):
                    raise RuntimeError(f"Mount failed: status={status} mounted={mounted} size={size}")
                self.log(f"Mounted {path} ({size} bytes, rewind={rewind})")
                return size
            if frame.msg_type == MSG_NACK:
                code, detail, expected = struct.unpack_from("<BBI", frame.payload, 0)
                raise RuntimeError(f"FPGA NACK code={code} detail={detail} expected_offset={expected}")
            raise RuntimeError(f"FPGA error: {frame.payload.hex()}")


def _stdin_reader(commands):
    for line in sys.stdin:
        commands.put(line.strip())
    commands.put("quit")


def _serve(args, link):
    commands = queue.Queue()
    client = CasClient(link, log=lambda message: print(message, flush=True))
    max_bytes, _ = client.hello()
    print(f"FPGA CAS buffer: {max_bytes} bytes", flush=True)
    if args.image:
        client.mount(args.image)
    threading.Thread(target=_stdin_reader, args=(commands,), daemon=True).start()
    print(
        f"Serving CAS on JTAG instance {args.instance}. "
        "Commands: mount <file.cas>, rewind, eject, status, quit",
        flush=True,
    )
    try:
        while True:
            try:
                line = commands.get(timeout=0.05)
            except queue.Empty:
                continue
            if not line:
                continue
            try:
                parts = shlex.split(line)
            except ValueError as error:
                print(f"Parse error: {error}", flush=True)
                continue
            command = parts[0].lower()
            if command in ("quit", "exit"):
                break
            try:
                if command == "mount" and len(parts) == 2:
                    client.mount(parts[1])
                elif command == "rewind":
                    client.rewind()
                    print("Rewound cassette to byte 0", flush=True)
                elif command == "eject":
                    client.eject()
                    print("Ejected cassette", flush=True)
                elif command == "status":
                    print(client.status(), flush=True)
                else:
                    print("Commands: mount <file.cas>, rewind, eject, status, quit", flush=True)
            except (OSError, RuntimeError, CasProtocolError) as error:
                print(f"Error: {error}", flush=True)
    except KeyboardInterrupt:
        pass


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)

    info = sub.add_parser("info", help="Validate a .cas file offline and list its blocks")
    info.add_argument("image", type=Path)

    serve = sub.add_parser("serve", help="Mount and manage a .cas image over JTAG")
    serve.add_argument("image", type=Path, nargs="?", help=".cas image to mount")
    serve.add_argument("--instance", type=int, default=0, help="JTAG UART instance (default 0: CAS on current build, console=1; enumerate on other builds)")
    serve.add_argument("--quartus-bin", type=Path, default=default_quartus_bin())

    for name, help_text in (
        ("mount", "Mount a .cas image and rewind to byte 0"),
        ("rewind", "Rewind the mounted .cas image to byte 0"),
        ("eject", "Eject the mounted .cas image"),
        ("status", "Print FPGA cassette status"),
    ):
        cmd = sub.add_parser(name, help=help_text)
        if name == "mount":
            cmd.add_argument("image", type=Path)
        cmd.add_argument("--instance", type=int, default=0, help="JTAG UART instance (default 0: CAS on current build, console=1; enumerate on other builds)")
        cmd.add_argument("--quartus-bin", type=Path, default=default_quartus_bin())

    args = parser.parse_args()
    try:
        if args.command == "info":
            print(inspect_cas(args.image.read_bytes()))
            return
        with JtagCasLink(args.quartus_bin, instance=args.instance) as link:
            if args.command == "serve":
                _serve(args, link)
            else:
                client = CasClient(link)
                if args.command == "mount":
                    client.mount(args.image)
                elif args.command == "rewind":
                    client.rewind()
                    print("Rewound cassette to byte 0")
                elif args.command == "eject":
                    client.eject()
                    print("Ejected cassette")
                elif args.command == "status":
                    status = client.status()
                    for key, value in status.items():
                        print(f"{key}: {value}")
    except (OSError, RuntimeError, ValueError, CasProtocolError) as error:
        parser.error(str(error))


if __name__ == "__main__":
    main()
