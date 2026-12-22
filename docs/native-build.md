# Native CoCo 3 build checkpoint

The `deca_coco_native` revision boots a user-supplied CoCo 3 ROM on the DECA,
displays native BASIC over HDMI, and accepts keyboard events through JTAG UART.
The original `deca_coco` serial Extended BASIC revision remains available.

## Requirements and local firmware

Validated with Quartus Prime Lite 25.1, MAX 10 device support, and a DECA
`10M50DAF484C6G`. Use Python 3 for firmware preparation and the host TCP bridge.

Clone the pinned `CoCo3_MiSTer` and `AtomGodilVideo` checkouts listed in
[third_party/README.md](../third_party/README.md) into their matching directories.
The project references their CPU09 and MC6847 font VHDL using relative paths.

Supply a local 32768-byte `coco3.rom`, then run from the repository root:

```powershell
python roms/prepare_native.py C:/path/to/coco3.rom
```

Without an argument, preparation reads `roms/raw/coco3.rom`. It creates
`roms/coco3.mif`, `roms/coco3_font.mif`, and simulator `.ver` memory files.
These generated files and the raw firmware are intentionally ignored by Git.
No ROM download or simulator license is included in this repository.

## Build in the Quartus GUI

1. Open `quartus/deca_coco.qpf`.
2. Under **Project > Revisions**, select **deca_coco_native** as the current revision.
3. Under **Assignments > Device**, the selected device is **10M50DAF484C6G**, family **MAX 10**.
4. Choose **Processing > Start Compilation**.
5. Review the fitter and Timing Analyzer results. The SOF is
   `quartus/output_files/native/deca_coco_native.sof`.

The saved QSF includes top-level/source files, pin locations, I/O standards,
native-build macros, JTAG UART IP and the SDC timing constraints. No Platform
Designer generation or manual pin entry is required. The JTAG QIP resolves the
vendor UART sources from the installed Quartus directory.

The equivalent command from `quartus/` is:

```powershell
quartus_sh --flow compile deca_coco -c deca_coco_native
```

## Volatile programming and console

Stop the JTAG console bridge before using the Programmer. Select the Arrow MAX
10 DECA programming cable and load the native SOF into FPGA configuration RAM.
This checkpoint does not program flash. Power loss requires loading the SOF again.

From the repository root, start the console after programming:

```powershell
python tools/jtag_tcp.py --bind 127.0.0.1 --port 6809
```

Connect PuTTY using **Raw** TCP at **127.0.0.1**, port **6809**. Native BASIC should
show `EXTENDED COLOR BASIC 2.0` and `OK` on HDMI. `PRINT 2+2` returns `4`.
The TCP output mirrors screen writes; it is not a full ANSI screen terminal.
Non-text cursor animation is filtered. Leading-colon commands such as `:DIR`
operate on the PC host drive and are separate from guest disk commands.

## Regression checks

Configure the installed Questa license and prepare local firmware first. Run:

```powershell
powershell -ExecutionPolicy Bypass -File tests/run_native_sim.ps1
```

`-QuestaBin` and `-QuartusRoot` select other installation paths. `-SkipBoot` runs
the short divider, PIA, video-fetch and serial-output regressions. The runner
owns an exclusive temporary simulator lock, keeps outputs under ignored
`sim/work/`, and rejects simulator errors even when the executable returns zero.

Checks cover CPU divider phase/timing and speed switching, inactive cartridge
polarity changes, real cartridge interrupt edges and clearing, distinct video
columns, blank glyphs and a block cursor, suppression of terminal cursor noise,
and a bounded real-ROM BASIC banner/OK smoke test. The boot smoke test uses
accelerated CPU enables and synthetic raster sync; it does not substitute for
HDMI or keyboard hardware verification. The UART model is used for transmit-side
checks, not to establish native command-input fidelity.

Hardware verification on 2026-12-21: HDMI text and the cursor correction were
confirmed by the user. JTAG `PRINT 2+2` returned `4` and `OK`; idle output remained
quiet after filtering cursor writes. The later clock-fix build had zero errors
and 63 warnings, used 12,543 LEs (25%) and 1,398,800 memory bits (83%), and
closed timing at slow 85 C with setup slack +0.861 ns and hold slack +0.197 ns.
Its programmed SOF checksum was `00E4B17E`.

## Media integration status

The cassette host interface is bound with an 8192-byte image buffer. Native
`CLOADM` loaded the 1556-byte SG4 Fire cassette on hardware after correcting CPU
clock dividers to 56/28 (about 0.893/1.786 MHz). The ROM returned OK, stopped the
motor, and the first bytes at $1000 matched the cassette. The user confirmed
`EXEC` runs the program over HDMI and `KEY0` resets the computer. BASIC `CLOAD`
remains unverified. `BREAK` may not reliably stop a loaded machine-code program,
and a separate keyboard translation issue currently maps `=` to `-` and `:` to
`*`. See [cassette loading](cassette.md) for host commands and limits.

The disk host mount interface and guest `DIR`, `LOAD` and `LOADM` remain pending.
Disk BASIC firmware is a separate input; the CoCo 3 ROM startup region is not a
Disk BASIC cartridge ROM.
USB keyboard, audio and SD storage are outside this checkpoint.

## Source attribution

The PIA/GIME adaptation retains Gary Becker's notice from CoCo3_MiSTer.
`rtl/coco_fdc.sv` retains its upstream notice. `rtl/coco_wd1793.sv` is derived
from the GPL-2.0-or-later WD1793 core; its notices remain in that file and a
copy of [GPL version 2](licenses/GPL-2.0.txt) is included. CPU/font dependencies
retain their upstream notices and are obtained at the pinned revisions above.
