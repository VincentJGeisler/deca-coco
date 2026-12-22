# Changelog

## Unreleased

### Added
- Native cassette mounting, rewind, eject and status over a dedicated JTAG UART, with an 8 KiB image buffer.
- Cassette image inspection and machine-code image generation tools.
- Cassette transport, buffer, playback and integration regression checks.

### Fixed
- CoCo CPU slow and fast clock rates, with a divider wide enough for the slow clock.
- Machine-code cassette headers now use file type 2 for CLOADM.
- Explicit console UART selection and cassette server single-handle ownership.

### Verification
- Five cassette RTL checks, thirteen host tests and five native checks pass.
- Native CLOADM loads SG4 Fire on the DECA, returns OK, and places the expected bytes at $1000.
- User confirmed EXEC runs the loaded SG4 Fire program over HDMI and KEY0 resets the computer.

### Known issues
- Serial keyboard translation currently maps `=` to `-` and `:` to `*`.
- BASIC `CLOAD` and native DSK/disk loading are not yet verified; `BREAK` may not reliably stop loaded machine-code programs.

## 2026-12-21

### Added
- Native CoCo 3 Extended Color BASIC boot on the DECA MAX 10.
- Quartus GUI project with device, pin, I/O and timing settings.
- HDMI text display and JTAG keyboard input with a localhost TCP console.
- Local firmware preparation and bounded native regression tests.

### Fixed
- Reset-vector priority and low-memory RAM/ROM decoding.
- PIA and SAM address mirrors and SAM screen-offset bit selection.
- Video RAM port directions and video synchronization input wiring.
- False cartridge interrupts caused by resetting polarity-edge history.
- Compatibility video screen-bank addressing and vertical display limits.
- Repeated text columns, first-column placement and synchronous glyph timing.
- Character/attribute alignment and block cursor rendering.
- MC6847 character-to-ASCII conversion and terminal cursor-animation flooding.
- Font memory depth and a failing variable-divider video timing path.

### Verification
- Native BASIC banner and OK prompt in real-ROM simulation.
- PRINT 2+2 returns 4 and OK on the physical DECA.
- Corrected HDMI display confirmed on hardware; terminal remains quiet at idle.
- Four native regression checks pass.

### Pending
- Bind the completed cassette and disk host interfaces to the native system.
- Verify guest CLOAD/CLOADM and disk DIR/LOAD/LOADM commands.
