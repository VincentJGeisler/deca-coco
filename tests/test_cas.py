#!/usr/bin/env python3
"""Offline unit tests for CAS image framing, host protocol, and CasClient."""

from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "tools"))

from cas_image import (
    BLOCK_MARK,
    SYNC_BYTE,
    TYPE_DATA,
    TYPE_EOF,
    TYPE_FILENAME,
    build_cas,
    build_machine_cas,
    encode_block,
    filename_payload,
    inspect_cas,
    parse_cas,
)
from cas_protocol import (
    MAGIC,
    MAX_CHUNK,
    MSG_CAS_DATA,
    MSG_EJECT,
    MSG_HELLO,
    MSG_MOUNT,
    MSG_MOUNT_ACK,
    MSG_NACK,
    MSG_PING,
    MSG_REWIND,
    MSG_STATUS,
    MSG_STATUS_REQ,
    CasProtocolError,
    FrameDecoder,
    crc8,
    encode_cas_data,
    encode_frame,
    encode_mount,
    parse_mount_ack,
    parse_status,
)
from cas_server import CasClient


class CasImageTests(unittest.TestCase):
    def test_block_checksum_matches_stock_rom_sum(self):
        payload = bytes([1, 2, 3, 250])
        block = encode_block(TYPE_DATA, payload)
        self.assertEqual(block[:4], bytes([SYNC_BYTE, BLOCK_MARK, TYPE_DATA, 4]))
        self.assertEqual(block[4:-1], payload)
        self.assertEqual(block[-1], (TYPE_DATA + 4 + sum(payload)) & 0xFF)

    def test_machine_cas_roundtrip(self):
        code = bytes(range(64))
        image = build_machine_cas("TEST", code, load_addr=0x3F00, leader=16, trailer=1)
        blocks = list(parse_cas(image))
        self.assertEqual([b.block_type for b in blocks], [TYPE_FILENAME, TYPE_DATA, TYPE_EOF])
        self.assertEqual(blocks[0].payload[:8], b"TEST    ")
        self.assertEqual(blocks[0].payload[8], 2)  # CoCo machine-code file type
        exec_addr, load_addr = struct.unpack_from(">HH", blocks[0].payload, 11)
        self.assertEqual((exec_addr, load_addr), (0x3F00, 0x3F00))
        self.assertEqual(blocks[1].payload, code)
        text = inspect_cas(image)
        self.assertEqual(blocks[0].offset, 17)  # 16 leader bytes + 1 block sync byte
        self.assertIn("leading 0x55 sync bytes: 17", text)
        self.assertIn("name='TEST'", text)

    def test_rejects_bad_names_and_checksums(self):
        with self.assertRaises(ValueError):
            filename_payload("TOOLONGNAME")
        with self.assertRaises(ValueError):
            encode_block(TYPE_DATA, bytes(256))
        bad = bytearray(encode_block(TYPE_DATA, b"abc"))
        bad[-1] ^= 0xFF
        with self.assertRaises(ValueError):
            list(parse_cas(bytes(bad)))

    def test_rom_poll_fixture_generator(self):
        # Host-framing fixture only; tokenized BASIC bytes are not ROM-validated.
        script = ROOT / "tests" / "cas" / "gen_rom_poll_fixture.py"
        with tempfile.TemporaryDirectory() as tmp:
            subprocess.run(
                [sys.executable, str(script), "--out-dir", tmp],
                check=True, capture_output=True,
            )
            hex_path = Path(tmp) / "rom_poll_image.hex"
            params = (Path(tmp) / "rom_poll_params.vh").read_text()
            data = bytes(int(line, 16) for line in hex_path.read_text().splitlines())
            blocks = list(parse_cas(data))
            self.assertEqual([b.block_type for b in blocks],
                             [TYPE_FILENAME, TYPE_DATA, TYPE_FILENAME, TYPE_DATA, TYPE_EOF])
            self.assertEqual(blocks[0].payload[:8], b"HELLO   ")
            self.assertEqual(blocks[2].payload[:8], b"WORLD   ")
            self.assertIn(f"ROM_POLL_IMAGE_SIZE = {len(data)}", params)


class CasProtocolTests(unittest.TestCase):
    def test_crc8_smbus_check_vector(self):
        self.assertEqual(crc8(b"123456789"), 0xF4)

    def test_frame_roundtrip_and_resync(self):
        payload = bytes(range(32))
        raw = b"\x99\x88" + encode_frame(MSG_CAS_DATA, payload) + encode_frame(MSG_PING)
        decoder = FrameDecoder()
        frames = []
        for byte in raw:
            frames.extend(decoder.feed(bytes([byte])))
        self.assertEqual(len(frames), 2)
        self.assertEqual(frames[0].msg_type, MSG_CAS_DATA)
        self.assertEqual(frames[0].payload, payload)
        self.assertEqual(frames[1].msg_type, MSG_PING)
        self.assertEqual(decoder.resyncs, 2)
        self.assertEqual(decoder.bad_crc, 0)

    def test_bad_crc_dropped(self):
        raw = bytearray(encode_frame(MSG_MOUNT, b"\x01\x00\x01\x00\x00"))
        raw[-1] ^= 0x55
        decoder = FrameDecoder()
        self.assertEqual(decoder.feed(bytes(raw)), [])
        self.assertEqual(decoder.bad_crc, 1)

    def test_mount_and_chunk_encoding(self):
        frame = FrameDecoder().feed(encode_mount(238, name="HELLO.CAS", rewind=True))[0]
        self.assertEqual(frame.msg_type, MSG_MOUNT)
        size, flags, name_len = struct.unpack_from("<IBB", frame.payload, 0)
        self.assertEqual((size, flags, name_len), (238, 1, 9))
        self.assertEqual(frame.payload[6:], b"HELLO.CAS")

        chunk = bytes(range(256))
        data_frame = FrameDecoder().feed(encode_cas_data(512, chunk))[0]
        offset, length = struct.unpack_from("<IB", data_frame.payload, 0)
        self.assertEqual((offset, length), (512, 0))  # 0 encodes 256 bytes
        self.assertEqual(data_frame.payload[5:], chunk)
        with self.assertRaises(CasProtocolError):
            encode_cas_data(0, bytes(MAX_CHUNK + 1))
        with self.assertRaises(CasProtocolError):
            encode_mount(0)

    def test_mount_size_boundaries(self):
        with self.assertRaises(CasProtocolError):
            encode_mount(-1)
        with self.assertRaises(CasProtocolError):
            encode_mount(0)
        with self.assertRaises(CasProtocolError):
            encode_mount(0x100000000)
        frame = FrameDecoder().feed(encode_mount(1))[0]
        self.assertEqual(struct.unpack_from("<I", frame.payload, 0)[0], 1)
        frame = FrameDecoder().feed(encode_mount(0xFFFFFFFF))[0]
        self.assertEqual(struct.unpack_from("<I", frame.payload, 0)[0], 0xFFFFFFFF)

    def test_cas_data_offset_boundaries(self):
        with self.assertRaises(CasProtocolError):
            encode_cas_data(-1, b"\x00")
        with self.assertRaises(CasProtocolError):
            encode_cas_data(0x100000000, b"\x00")
        frame = FrameDecoder().feed(encode_cas_data(0, b"\x00"))[0]
        self.assertEqual(struct.unpack_from("<I", frame.payload, 0)[0], 0)
        frame = FrameDecoder().feed(encode_cas_data(0xFFFFFFFF, b"\x00"))[0]
        self.assertEqual(struct.unpack_from("<I", frame.payload, 0)[0], 0xFFFFFFFF)

    def test_status_parsing(self):
        status = parse_status(struct.pack("<BII", 0b0110_1001, 238, 128))
        self.assertTrue(status["mounted"])
        self.assertTrue(status["playing"])
        self.assertTrue(status["end_of_image"])
        self.assertTrue(status["motor_on"])
        self.assertFalse(status["underrun"])
        self.assertEqual((status["image_size"], status["byte_position"]), (238, 128))


class FakeCasLink:
    """In-memory model of coco_cas_transport for CasClient tests."""

    def __init__(self, max_bytes=256):
        self.max_bytes = max_bytes
        self.decoder = FrameDecoder()
        self.tx = bytearray(encode_frame(MSG_HELLO, struct.pack("<IH", max_bytes, 1)))
        self.mounted = False
        self.size = 0
        self.expected = 0
        self.data = bytearray()
        self.position = 0

    def send(self, raw):
        for frame in self.decoder.feed(raw):
            if frame.msg_type == MSG_HELLO:
                self.tx.extend(encode_frame(MSG_HELLO, struct.pack("<IH", self.max_bytes, 1)))
            elif frame.msg_type == MSG_PING:
                self.tx.extend(encode_frame(MSG_PING))
            elif frame.msg_type == MSG_MOUNT:
                size = struct.unpack_from("<I", frame.payload, 0)[0]
                status = 1 if size > self.max_bytes else (2 if size == 0 else 0)
                self.mounted = False
                self.size = size if status == 0 else 0
                self.expected = 0
                self.data.clear()
                self.tx.extend(encode_frame(MSG_MOUNT_ACK, struct.pack("<BBI", status, 0, size)))
            elif frame.msg_type == MSG_CAS_DATA:
                offset, length = struct.unpack_from("<IB", frame.payload, 0)
                length = 256 if length == 0 else length
                if offset != self.expected:
                    self.tx.extend(encode_frame(MSG_NACK, struct.pack("<BBI", 3, 0, self.expected)))
                else:
                    self.data.extend(frame.payload[5:5 + length])
                    self.expected += length
                    if self.expected == self.size:
                        self.mounted = True
                        self.tx.extend(encode_frame(MSG_MOUNT_ACK, struct.pack("<BBI", 0, 1, self.size)))
            elif frame.msg_type == MSG_EJECT:
                self.mounted = False
                self.size = 0
                self.tx.extend(encode_frame(MSG_MOUNT_ACK, struct.pack("<BBI", 0, 0, 0)))
            elif frame.msg_type == MSG_REWIND:
                self.position = 0
                self.tx.extend(self._status())
            elif frame.msg_type == MSG_STATUS_REQ:
                self.tx.extend(self._status())

    def _status(self):
        flags = (1 if self.mounted else 0) | 0x40
        return encode_frame(MSG_STATUS, struct.pack("<BII", flags, self.size, self.position))

    def receive(self):
        out = bytes(self.tx[:7])
        del self.tx[:7]
        return out


class CasClientTests(unittest.TestCase):
    def test_mount_rewind_status_eject(self):
        link = FakeCasLink(max_bytes=256)
        client = CasClient(link)
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "HELLO.CAS"
            image = build_machine_cas("HELLO", bytes(range(40)), 0x3F00)
            path.write_bytes(image)
            self.assertEqual(client.mount(path, chunk_size=64), len(image))
            self.assertEqual(bytes(link.data), image)
            self.assertTrue(client.status()["mounted"])
            self.assertEqual(client.rewind()["byte_position"], 0)
            self.assertEqual(client.eject(), (False, 0))

    def test_oversize_rejected_locally(self):
        link = FakeCasLink(max_bytes=32)
        client = CasClient(link)
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "BIG.CAS"
            path.write_bytes(bytes(100))
            with self.assertRaises(CasProtocolError):
                client.mount(path)


if __name__ == "__main__":
    unittest.main()
