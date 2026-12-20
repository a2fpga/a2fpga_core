// a2mega (1.0a3) timing constraints — DisplayPort output build.
// History: the HDMI-era file constrained clk_pixel_x5 (TMDS) and clk_usb;
// both domains are gone on 1.0a3 (DP over USB-C, no USB-A host).

// Board crystal -- 50 MHz (used by clk_pll, DDR3 controller, DP mgmt PLL)
create_clock -name clk -period 20 -waveform {0 10} [get_ports {clk}]

// PLL-generated clocks from clk_pll (50 MHz -> 27/54 MHz).
// clk_pixel here is the BOARD PLL 27 MHz tap: on 1.0a3 it only sources
// pll_ddr3 (video runs on the DP core's own pixel clock, clk_pix below).
// PSRAM spine (A2MEGA_PSRAM_SPINE + A2MEGA_NO_DDR3, a2mega_60b_defines.v):
// the board PLLA makes 54 MHz (clk54, reference only) and the HyperRAM
// PLLA makes the core clocks from it: clk_logic 54 MHz, clk_mem 108 MHz
// and its 90-degree copy. The three are phase-related (2:1 synchronous
// memory path, no CDC), so they stay in one group. The DDR3 clocks
// (clk4x, clk1x) and the 27 MHz clk_pixel tap are gone with the DDR3.
create_clock -name clk54      -period 18.519 -waveform {0 9.259}     [get_pins {i_board_pll/PLLA_inst/CLKOUT2}]
create_clock -name clk_logic  -period 18.519 -waveform {0 9.259}     [get_pins {i_hr_pll/PLLA_inst/CLKOUT0}]
create_clock -name clk_mem    -period 9.259  -waveform {0 4.630}     [get_pins {i_hr_pll/PLLA_inst/CLKOUT1}]
create_clock -name clk_mem_90 -period 9.259  -waveform {2.315 6.944} [get_pins {i_hr_pll/PLLA_inst/CLKOUT2}]
// The read-capture input delay code is quasi-static (calibration only).
set_false_path -from [get_regs {i_hr_ctrl/dly_code*}]

// DDR3 internal clocks -- 324 MHz memory, 81 MHz app clock

// ---------------------------------------------------------------------
// DisplayPort clocks (see boards/a2mega/hdl/dp_test/a2mega_dp_test.sdc
// for the standalone bring-up variant of the same set)
// ---------------------------------------------------------------------

// 100 MHz management/AUX clock: 50 MHz osc -> gowin_mgmt_pll
// (clk100 is gone: the DisplayPort management domain runs on the 50 MHz
// oscillator clock `clk` since 2026-12-10; i_mgmt_pll is not instantiated.)

// 135 MHz TX word clock from the GTR12 quad (2.7 Gbps / 20), anchored on
// LANE2 -- the bonding master for the a2mega lane pair
create_clock -name clk_sym -period 7.407 -waveform {0 3.703} [get_pins {i_dp/i_transceiver_bank/i_dp_serdes/gtr12_quad_inst0/LANE2_PCS_TX_O_FABRIC_CLK}]

// 148.5 MHz video pixel clock: gowin_pixel_pll = 135 MHz * 11/10 (1080p)
create_clock -name clk_pix -period 6.734 -waveform {0 3.367} [get_pins {i_dp/i_pixel_pll/PLLA_inst/CLKOUT0}]

// cm_life = the GTR12 CM block's internal oscillator-derived clock.
// MEASURED on hardware 2026-08-31 (138K board, on-screen freq meter,
// diag bin b0a9c746): 60.4 MHz at power-on cooling to 60.1 MHz warm —
// a 60 MHz nominal RC-oscillator clock (210 MHz reference class, DS981
// Table 3-41: +/-5% commercial, +/-10% extended temp). The old 10 ns
// value had NO provenance ("silence TA1132") and over-constrained by
// ~66%, manufacturing a -300 ns/68-endpoint phantom family on the 138B.
// Constraint = 60 MHz * 1.10 fast-corner guard = 66 MHz -> 15.0 ns.
create_clock -name cm_life -period 15.0 [get_pins {i_dp/i_transceiver_bank/i_dp_serdes/gtr12_quad_inst0/FABRIC_CM_LIFE_CLK_O}]

// ---------------------------------------------------------------------
// Clock groups. Every cross-domain exchange goes through async FIFOs or
// 2FF synchronizers (framebuffer write clk_logic -> read clk_pix; DP
// pixel CDC clk_pix -> clk_sym; quasi-static debug/OSD CDC). Board and
// DDR3 groups are unchanged from the hardware-proven HDMI-era file.
// ---------------------------------------------------------------------

// DP domains vs everything else (and each other)
set_clock_groups -asynchronous -group [get_clocks {clk}] -group [get_clocks {clk54}] -group [get_clocks {clk_logic clk_mem clk_mem_90}] -group [get_clocks {clk_pix}] -group [get_clocks {clk_sym}] -group [get_clocks {cm_life}]
// cm_life vs the 27 MHz board tap (freq-meter diag CDC; 2FF-synced quasi-static)


// CSR replay ROM: now a sync BSRAM pROM — no multicycle needed.
// replay_idx >=16 cycles before the capture — see the dp_test_138b SDC
// for the full rationale; added to the 60K full core 08-30 when its
// tighter placement started violating the same path family)

// ---------------------------------------------------------------------
// Durability margin (timing campaign round 2, 2026-09-05). Setup
// uncertainty of 0.5 ns on the fabric clocks makes the durability bar a
// property of the build: "0 setup violations" now means every path has
// at least 0.5 ns of real margin, and the timing-driven placer optimises
// against that target (diagnostic builds with a clock tightened by 1 ns
// closed clean on the 138B, so the margin is there to be found). This is
// a STRICTER requirement, not an exception; reported slack is after the
// uncertainty. Do not remove to "fix" a violation.
// ---------------------------------------------------------------------
set_clock_uncertainty 0.5 -setup -from [get_clocks {clk}]
set_clock_uncertainty 0.5 -setup -from [get_clocks {clk_sym}]
set_clock_uncertainty 0.5 -setup -from [get_clocks {clk_pix}]
set_clock_uncertainty 0.5 -setup -from [get_clocks {clk_logic}]
set_clock_uncertainty 0.5 -setup -from [get_clocks {clk_mem}]
set_clock_uncertainty 0.5 -setup -from [get_clocks {clk_mem_90}]

// Audio output filter (hdl/support/iir_filter_gw5a.v under i_audio_out): every
// register inside IIR_filter is enabled by the filter ce (or the 48 kHz sample
// ce), and audio_out's accumulator fires that ce at most every fifth clk54
// (54 MHz / 11.19 MHz), so a tap update -- the input product, the 40-bit add,
// the tap product (MULT12X12 pieces and their adder trees) -- may take three
// cycles. Register-to-register inside the
// filter only; the inputs (cl/cr in audio_out) and the outputs stay single-cycle.
// Two things learned on the first builds (2026-11-18): a `*` in get_regs /
// get_pins did not cross a hierarchy level here (SUG940 says it can), so the
// taps' intreg one level down (iir_tap_N/intreg) get their own `*/*` patterns;
// and synthesis folds the ce-enabled `inp` register into the input multipliers'
// DSP pipeline registers (the q_* cells), so those paths launch from the DSP
// cells' DOUT pins, not from a fabric register (single-cycle the 27x36 version
// was -0.05 .. +0.02 ns; covered, a DSP -> DSP -> intreg path arrived at 26 ns
// against 57 ns).
// No bare -to pattern: it would also relax the single-cycle flt_ce -> CE paths.
set_multicycle_path 3 -setup -from [get_regs {g_audio_flt.i_audio_out/IIR_filter/*}] -to [get_regs {g_audio_flt.i_audio_out/IIR_filter/*}]
set_multicycle_path 2 -hold  -from [get_regs {g_audio_flt.i_audio_out/IIR_filter/*}] -to [get_regs {g_audio_flt.i_audio_out/IIR_filter/*}]
set_multicycle_path 3 -setup -from [get_regs {g_audio_flt.i_audio_out/IIR_filter/*}] -to [get_regs {g_audio_flt.i_audio_out/IIR_filter/*/*}]
set_multicycle_path 2 -hold  -from [get_regs {g_audio_flt.i_audio_out/IIR_filter/*}] -to [get_regs {g_audio_flt.i_audio_out/IIR_filter/*/*}]
set_multicycle_path 3 -setup -from [get_regs {g_audio_flt.i_audio_out/IIR_filter/*/*}] -to [get_regs {g_audio_flt.i_audio_out/IIR_filter/*}]
set_multicycle_path 2 -hold  -from [get_regs {g_audio_flt.i_audio_out/IIR_filter/*/*}] -to [get_regs {g_audio_flt.i_audio_out/IIR_filter/*}]
set_multicycle_path 3 -setup -from [get_regs {g_audio_flt.i_audio_out/IIR_filter/*/*}] -to [get_regs {g_audio_flt.i_audio_out/IIR_filter/*/*}]
set_multicycle_path 2 -hold  -from [get_regs {g_audio_flt.i_audio_out/IIR_filter/*/*}] -to [get_regs {g_audio_flt.i_audio_out/IIR_filter/*/*}]
set_multicycle_path 3 -setup -from [get_pins {g_audio_flt.i_audio_out/IIR_filter/*/DOUT*}] -to [get_regs {g_audio_flt.i_audio_out/IIR_filter/*}]
set_multicycle_path 2 -hold  -from [get_pins {g_audio_flt.i_audio_out/IIR_filter/*/DOUT*}] -to [get_regs {g_audio_flt.i_audio_out/IIR_filter/*}]
set_multicycle_path 3 -setup -from [get_pins {g_audio_flt.i_audio_out/IIR_filter/*/DOUT*}] -to [get_regs {g_audio_flt.i_audio_out/IIR_filter/*/*}]
set_multicycle_path 2 -hold  -from [get_pins {g_audio_flt.i_audio_out/IIR_filter/*/DOUT*}] -to [get_regs {g_audio_flt.i_audio_out/IIR_filter/*/*}]
set_multicycle_path 3 -setup -from [get_pins {g_audio_flt.i_audio_out/IIR_filter/*/*/DOUT*}] -to [get_regs {g_audio_flt.i_audio_out/IIR_filter/*}]
set_multicycle_path 2 -hold  -from [get_pins {g_audio_flt.i_audio_out/IIR_filter/*/*/DOUT*}] -to [get_regs {g_audio_flt.i_audio_out/IIR_filter/*}]
set_multicycle_path 3 -setup -from [get_pins {g_audio_flt.i_audio_out/IIR_filter/*/*/DOUT*}] -to [get_regs {g_audio_flt.i_audio_out/IIR_filter/*/*}]
set_multicycle_path 2 -hold  -from [get_pins {g_audio_flt.i_audio_out/IIR_filter/*/*/DOUT*}] -to [get_regs {g_audio_flt.i_audio_out/IIR_filter/*/*}]

// Slot configuration scan. Each card's card_enable flop loads only while
// slot_if.config_select_n is low, which needs slotmaker's slot_config = 1;
// with slot_config set, slot_if.slot is the scan counter (config_slot_sel),
// not the bus-address decode. So the bus address (and the IIgs detector's
// M2SEL qualification of it) can never reach these flops, though the
// slot_sel mux makes it look as if it could: the 60K rolls charged it at
// +0.41 reported and, before the port, at -0.41 (hdl/slots/slotmaker.sv,
// the card_enable block in each card).
set_false_path -from [get_regs {apple_bus/addr_r*}] -to [get_regs {hdd/card_enable* diskii/card_enable* uthernet2/card_enable* mockingboard/card_enable* supersprite/card_enable*}]
set_false_path -from [get_regs {apple_bus/gen_gs_detect.gs_detector_inst/gs_detected_o*}] -to [get_regs {hdd/card_enable* diskii/card_enable* uthernet2/card_enable* mockingboard/card_enable* supersprite/card_enable*}]
