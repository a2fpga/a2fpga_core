// a2mega full core on the PSRAM spine, 60K SOM (1.0a5, GW5AT-60B): listed
// FIRST in a2mega.gprj.
//   A2MEGA_PSRAM_SPINE  framebuffer, Apple memory shadow and Ensoniq sound
//                       RAM in the PSRAM (U10) through hyperram_ctrl /
//                       hyperram_ports_if, the a2p25 arrangement.
//   A2MEGA_NO_DDR3      no DDR3 IP, no DDR3 or USB PLL: the DDR3 pins are
//                       tied idle with the memory held in reset.
//   A2MEGA_HR_PLL_PLLA  clocks from the board PLLA's 54 MHz through the
//                       HyperRAM PLLA (the 138K takes them from the DP
//                       quad's 135 MHz reference instead).
// CK comes from clk_mem_90 (hyperram_phy_gw5a CK_MODE 0), as in
// a2mega_psram_test, which passed on this SOM at CK 108 (2026-11-27).
`define A2MEGA_PSRAM_SPINE
`define A2MEGA_NO_DDR3
`define A2MEGA_HR_PLL_PLLA
// Audio output filter, as on the a2p25: audio_out + iir_filter_gw5a with the
// gain coefficient fixed so its constant pieces fold away (same value as
// boards/a2p25/hdl/dp_defines.v).
`define A2_FEATURE_AUDIO_FILTER 1
`define IIR_CX_FIXED 40'd4258969
