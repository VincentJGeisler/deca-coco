#!/usr/bin/env python3
"""Framing for the DECA host-backed cassette link (protocol v1).

Uses the same header and CRC-8/SMBUS framing as the DSK link (magic 0xD5),
with magic 0xCA so CAS and DSK traffic are never confused. The host selects
the JTAG UART instance explicitly after hardware enumeration (tools/cas_server.py
--instance N); it is not a fixed source-order index.
"""

from dataclasses import dataclass
import struct

MAGIC = 0xCA
VERSION = 0x01
HEADER_SIZE = 6
MAX_PAYLOAD = 261
MAX_CHUNK = 256

MSG_HELLO = 0x01
MSG_PING = 0x02
MSG_MOUNT = 0x10
MSG_EJECT = 0x11
MSG_MOUNT_ACK = 0x12
MSG_CAS_DATA = 0x13
MSG_REWIND = 0x14
MSG_STATUS_REQ = 0x15
MSG_STATUS = 0x16
MSG_NACK = 0x22
MSG_ERROR = 0x7F

FLAG_REWIND_ON_MOUNT = 0x01

ERR_BAD_FRAME = 0x01
ERR_BAD_STATE = 0x02
ERR_OFFSET = 0x03

STATUS_NAMES = {
    0: "ok",
    1: "image exceeds FPGA buffer",
    2: "zero-length image",
    3: "bad mount payload",
}


class CasProtocolError(ValueError):
    pass


@dataclass(frozen=True)
class Frame:
    msg_type: int
    unit: int
    payload: bytes


def crc8(data):
    crc = 0
    for byte in data:
        crc ^= byte
        for _ in range(8):
            crc = ((crc << 1) ^ 0x07) & 0xFF if crc & 0x80 else (crc << 1) & 0xFF
    return crc


def encode_frame(msg_type, payload=b"", unit=0):
    if not 0 <= unit <= 255:
        raise CasProtocolError(f"Unit out of range: {unit}")
    if len(payload) > MAX_PAYLOAD:
        raise CasProtocolError(f"Payload too large: {len(payload)} bytes")
    header = bytes((MAGIC, VERSION, msg_type, unit)) + struct.pack("<H", len(payload))
    body = header[1:] + payload
    return header + payload + bytes((crc8(body),))


def encode_mount(size, name="", rewind=True, unit=0):
    if size <= 0 or size >= 0x100000000:
        raise CasProtocolError(f"CAS image size out of range: {size}")
    encoded_name = name.encode("ascii", errors="replace")[:64]
    flags = FLAG_REWIND_ON_MOUNT if rewind else 0
    payload = struct.pack("<IBB", size, flags, len(encoded_name)) + encoded_name
    return encode_frame(MSG_MOUNT, payload, unit=unit)


def encode_cas_data(offset, data, unit=0):
    if offset < 0 or offset >= 0x100000000:
        raise CasProtocolError(f"CAS data offset out of range: {offset}")
    if not 1 <= len(data) <= MAX_CHUNK:
        raise CasProtocolError(f"Chunk must be 1..{MAX_CHUNK} bytes, got {len(data)}")
    length_byte = 0 if len(data) == MAX_CHUNK else len(data)
    payload = struct.pack("<IB", offset, length_byte) + bytes(data)
    return encode_frame(MSG_CAS_DATA, payload, unit=unit)


def parse_mount_ack(payload):
    if len(payload) < 6:
        raise CasProtocolError("Short MOUNT_ACK payload")
    status, mounted, size = struct.unpack_from("<BBI", payload, 0)
    return status, bool(mounted), size


def parse_status(payload):
    if len(payload) < 9:
        raise CasProtocolError("Short STATUS payload")
    flags, image_size, byte_position = struct.unpack_from("<BII", payload, 0)
    return {
        "mounted": bool(flags & 0x01),
        "intake_busy": bool(flags & 0x02),
        "intake_error": bool(flags & 0x04),
        "playing": bool(flags & 0x08),
        "underrun": bool(flags & 0x10),
        "end_of_image": bool(flags & 0x20),
        "motor_on": bool(flags & 0x40),
        "image_size": image_size,
        "byte_position": byte_position,
    }


class FrameDecoder:
    """Incremental decoder that resynchronizes on the 0xCA magic byte."""

    def __init__(self):
        self.buffer = bytearray()
        self.bad_crc = 0
        self.resyncs = 0

    def feed(self, data):
        self.buffer.extend(data)
        frames = []
        while True:
            if not self.buffer:
                break
            if self.buffer[0] != MAGIC:
                self.buffer.pop(0)
                self.resyncs += 1
                continue
            if len(self.buffer) < HEADER_SIZE:
                break
            if self.buffer[1] != VERSION:
                self.buffer.pop(0)
                self.resyncs += 1
                continue
            length = self.buffer[4] | (self.buffer[5] << 8)
            if length > MAX_PAYLOAD:
                self.buffer.pop(0)
                self.resyncs += 1
                continue
            total = HEADER_SIZE + length + 1
            if len(self.buffer) < total:
                break
            raw = bytes(self.buffer[:total])
            del self.buffer[:total]
            if crc8(raw[1:-1]) != raw[-1]:
                self.bad_crc += 1
                continue
            frames.append(Frame(raw[2], raw[3], raw[6:-1]))
        return frames
