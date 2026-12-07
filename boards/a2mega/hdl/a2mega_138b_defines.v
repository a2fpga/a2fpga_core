// a2mega full core on the PSRAM spine with the S7 ACCELERATOR on the DDR3,
// the BOTH FAR MEMORIES IN BLOCK RAM (1.0a5, GW5AST-138B): listed FIRST in
// a2mega_138B.gprj.  As a2mega_psram_spine_accel_defines.v
// (A2MEGA_PSRAM_SPINE + A2MEGA_GS_ACCEL + F65C816_MCODE_ROM), plus:
//   A2MEGA_GS_ACCEL_FAR_BRAM  gs_accel FAR_DDR 0: both far memories stay in block
//                             RAM, the ROM 01 image (64 blocks) and banks 00/01
//                             (64 blocks), as the accelerator-only card had them;
//                             the expansion banks and E0/E1 on the DDR3.  The
//                             benchmax variant (2026-11-29): 248 of 340 blocks.
//   A2MEGA_HR_CK_SINGLE_CLOCK PSRAM CK from clk_mem + a static output delay of
//                             A2MEGA_HR_CK_DLY taps (hyperram_phy_gw5a CK_MODE 1):
//                             CK and data on one clock tree, so the write-pin
//                             timing no longer depends on where placement puts
//                             the controller (two-quadrant clk_mem, 2026-11-29).
//                             Gate: tools/hr_pin_check.py (run by build.sh).
`define A2MEGA_PSRAM_SPINE
`define A2MEGA_GS_ACCEL
`define A2MEGA_GS_ACCEL_FAR_BRAM
`define F65C816_MCODE_ROM
`define A2MEGA_HR_CK_SINGLE_CLOCK
// 164 taps, as the rb core: the 2026-12-04 build measured 184 taps as 3.120 ns
// (slow) / 2.080 ns (fast); 164 centres the CK-to-data offset in tDS..T/2-tDH
// (1.1..3.53 ns) at both corners, about 0.75 ns each side.
`define A2MEGA_HR_CK_DLY 164
