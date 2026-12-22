# DECA CoCo

A TRS-80 Color Computer FPGA implementation for the Arrow/Terasic DECA board
with a MAX 10 **10M50DAF484C6G**.

The native CoCo 3 configuration boots Extended Color BASIC 2.0, displays text
through the onboard HDMI transmitter, and accepts keyboard input through a
JTAG-backed TCP console. Native BASIC arithmetic and the corrected HDMI display
have been verified on the physical board.

## Build

Use Quartus Prime Lite 25.1 with MAX 10 device support. Clone the pinned source
dependencies listed in [third_party/README.md](third_party/README.md), supply your
own CoCo 3 ROM, and prepare it with Python 3:

```powershell
python roms/prepare_native.py C:/path/to/coco3.rom
```

Open **quartus/deca_coco.qpf**, select revision **deca_coco_native**, and choose
**Processing > Start Compilation**. The device, source files, pins, I/O standards,
JTAG UART IP and timing constraints are already configured.

See the [build and verification guide](docs/native-build.md) for full steps.
Firmware images and generated bitstreams are not included.

## Console

After loading the native SOF through the DECA programming cable:

```powershell
python tools/jtag_tcp.py --bind 127.0.0.1 --port 6809
```

Connect PuTTY using **Raw** TCP to **127.0.0.1:6809**, then try `PRINT 2+2`.
The TCP console mirrors screen writes; it is not a full ANSI display terminal.
KEY0 resets the computer. Stop the console bridge before reprogramming.

## Status

Working: native BASIC boot, HDMI text, JTAG keyboard/console input, native
cassette mounting with `CLOADM` and `EXEC`, `KEY0` reset, and a saved Quartus
GUI build configuration. The original serial BASIC revision is retained. See
[cassette loading](docs/cassette.md) for the host mount/console workflow and
current limitations.

Native DSK mounting and guest disk commands such as `DIR`, `LOAD` and `LOADM`
remain pending; host commands beginning with a colon operate on PC files and do
not establish native disk support. BASIC `CLOAD`, USB keyboard, audio and SD
storage are also not yet verified or complete. A separate keyboard punctuation
mapping issue currently affects `=` and `:`.

## Tests and source notices

The [build guide](docs/native-build.md) describes five bounded native regression
checks (including CPU divider phase/switching), and
[cassette loading](docs/cassette.md) describes the cassette host and RTL checks.
See [CHANGELOG.md](CHANGELOG.md) for the current changes and retain the upstream
notices in the source. The WD1793 implementation is GPL-2.0-or-later; a copy of
that license is in [docs/licenses/GPL-2.0.txt](docs/licenses/GPL-2.0.txt).
