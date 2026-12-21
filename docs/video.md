# SAM and MC6847 video implementation

The CoCo 1/2 uses two cooperating chips. The MC6883 SAM generates the addresses used to fetch video memory; the MC6847 VDG interprets those bytes as characters, semigraphics, or bitmap pixels. This implementation separates the SAM register and video address calculations from the VDG pixel decoder, while the ADV7513 receives scan-converted RGB over the DECA HDMI interface.

## Registers and memory

| Address | Function |
|---|---|
| $FFC0–$FFC5 | SAM V0–V2 mode switches, even clear and odd set |
| $FFC6–$FFD3 | SAM F0–F6 display offset, units of 512 bytes |
| $FFD4–$FFDF | Remaining SAM register bits retained for future system memory map and CPU timing |
| $FF22 | PIA port B data/direction register, VDG bits A/G (7), GM2–0 (6–4), CSS (3) |
| $FF23 | PIA port B control, bit 2 selects data vs direction register |
| $A003 | Phase 1 display select, 0 serial text mirror, 1 native VDG RAM |

Native video fetches from the first 64 KiB physical RAM page. The default display offset is $0400. The separate mirrored console buffer preserves serial BASIC's program memory, because the serial ROM does not reserve screen RAM at $0400. Writing SAM video switches or the VDG data port selects native video. `VIDTEST.BAS` reserves the RAM above $8000 using `CLEAR` before drawing there.

## Supported display decoding

| VDG mode | PIA $FF22 (CSS 0) | SAM V2:0 | Logical resolution |
|---|---:|---:|---|
| Alphanumeric / SG4 | $00 | 0 | 32×16 characters / 64×32 blocks |
| SG6 | $10 | 0 | 64×48 blocks (CoCo wiring limits colors) |
| SG8 / SG12 / SG24 | $00 | 2 / 4 / 6 | 64×64 / 64×96 / 64×192 blocks |
| CG1 | $80 | 1 | 64×64, 4 colors |
| RG1 | $90 | 1 | 128×64, 2 colors |
| CG2 | $A0 | 2 | 128×64, 4 colors |
| RG2 | $B0 | 3 | 128×96, 2 colors |
| CG3 | $C0 | 4 | 128×96, 4 colors |
| RG3 | $D0 | 5 | 128×192, 2 colors |
| CG6 | $E0 | 6 | 128×192, 4 colors |
| RG6 | $F0 | 6 | 256×192, 2 colors |

Set $FF22 bit 3 to select the alternate colorset. The HDMI RGB values approximate the original VDG colors (green, yellow, blue, red, buff, cyan, magenta and orange) with dark green/orange alphanumeric foregrounds on bright backgrounds. The original 64-character NTSC font ROM is sourced from the Apache-2.0-licensed [AtomGodilVideo project](https://github.com/hoglet67/AtomGodilVideo). The text mirror uses inverse uppercase glyphs for lowercase characters, matching the original MC6847's limited character generator.

## HDMI timing and configuration

The scan converter emits 640×480 active pixels inside 800×525 total timing, with a 25 MHz forwarded pixel clock derived from the 50 MHz DECA clock. The 256×192 logical CoCo screen is doubled and centered at 512×384. RGB and sync are launched on the falling edge of the forwarded clock. The ADV7513 configuration sequencer performs open-drain I2C writes based on the DECA reference, checks acknowledgements, retries failed writes and responds to the HDMI interrupt. LED2 illuminates after the register sequence is acknowledged; LED3 illuminates in native video mode.

## Compatibility remaining

The documented alphanumeric, semigraphics and graphics modes are decoded. The address generator computes scanline addresses for the documented SAM mode combinations. Exact DA0/HS counter transitions for unusual mismatched modes, mid-scanline register changes, mode 7 DMA side effects, composite NTSC artifact colors and the SAM's CPU timing/memory-size/map control remain to be modeled. The serial BASIC image lacks the native CoCo graphics commands (`SCREEN`, `PMODE`, `PSET`, etc.), so native memory modes are exercised using POKEs until the stock ROM/PIA integration is complete. The MC6847T1 and CoCo 3 GIME are future extensions.

References: [Tandy Color Computer technical reference manual mode table](https://colorcomputerarchive.com/repo/Documents/Manuals/Hardware/Color%20Computer%201%20Service%20Manual%20%2826-3001%20%26%2026-3002%29%20%28Tandy%29.pdf#page=23), [MC6883 and MC6847 interaction](https://www.6809.org.uk/dragon/sam-vdg-interaction.shtml), [DECA HDMI reference](https://github.com/DECAfpga/DECA_board/tree/main/Tutorials/Porting-Cores/HDMI).
