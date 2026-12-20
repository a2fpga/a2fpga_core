// Build-configuration defines for the a2p25 core. Must be the FIRST entry in
// the .gprj file list so the defines apply to the whole compilation unit.
//
// DP_VENDOR_DPHY: dp_transmitter exports the symbol stream to the board's
// transceiver_bank_dphy (GW5A-25 hardened MIPI D-PHY as a raw serializer).
// GOWIN_PLL_IP:   the pixel clock comes from gowin_pixel_pll, fed by the
// 81 MHz symbol clock (DP synchronous clocking).
`define DP_VENDOR_DPHY
// IIR_CX_FIXED: the audio low-pass's gain coefficient (top.sv drives it on
// audio_out's cx port from this). Known at build time, the filter leaves out
// the multipliers for the pieces of it that are 0 or 1: 28 MULT12X12 (14 DSP
// blocks) not 32, which fit left of the centre of the one DSP row.
`define IIR_CX_FIXED 40'd4258969
`define GOWIN_PLL_IP
