# Upstream references

These are independent Git checkouts retained locally. To reproduce them, clone each URL into the indicated directory and check out the recorded commit. Review each upstream license before incorporating or redistributing source.

| Directory | Repository | Commit |
|---|---|---|
| DECA_board | https://github.com/DECAfpga/DECA_board | `bb1f188ee149d35e3ab5900db6c2801551d6d6c4` |
| CoCo3_MiSTer | https://github.com/MiSTer-devel/CoCo3_MiSTer | `8b8cf72d1fb4de1d05345de8d5b92ec2d500fcd2` |
| mc6809 | https://github.com/cavnex/mc6809 | `17e94a6ef163be8b79a9b15b2e814847b6062f0f` |
| multicomp6809 | https://github.com/nealcrook/multicomp6809 | `d9171db2fd616a4ef40adbcf11b3e82c2c36b047` |
| MultiComp_MiSTer | https://github.com/MiSTer-devel/MultiComp_MiSTer | `0f1b51ea64584aaa442cb51936aa8ff72cc4d033` |
| AtomGodilVideo | https://github.com/hoglet67/AtomGodilVideo | `52ded1fc09cfce55ac2949347cd037d077502d7e` |

CoCo3_MiSTer is the Quartus-based port of Gary Becker's CoCo3FPGA and contains GIME/video, MMU, and peripheral reference RTL. The cavnex CPU is cycle-accurate Verilog with author-specific license terms in `documentation/LICENSE.md`. For Phase 1, Neal Crook's `multicomp/Components/M6809p/cpu09p.vhd` and `multicomp/Components/UART/bufferedUART.vhd` provide a synchronous CPU and 6850-compatible ACIA reference. The latter is Grant Searle's work with Neal's modifications and requires attribution and permission for republication. Grant's original project is at [MultiComp](http://searle.x10host.com/Multicomp/).

The DECA checkout contains the Terasic user manual and schematic in `Documents/`, board pin assignments in `Templates/deca-template-full/deca_top.qsf`, and ADV7513 initialization examples in `Tutorials/Porting-Cores/rtl_deca/hdmi/`.
