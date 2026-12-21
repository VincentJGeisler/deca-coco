# Changelog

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
