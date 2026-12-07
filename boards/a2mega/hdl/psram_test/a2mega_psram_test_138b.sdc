// a2mega standalone PSRAM test — GW5AST-138B (Tang Mega 138K SOM), CK 90 MHz
// (CK 100 missed by 0.9 ns in hyperram_ctrl's clk_mem -> clk done-handshake
// cone on this die under the 0.5 ns margin, 2026-11-27; the top explains.)
create_clock -name clk50 -period 20.000 -waveform {0 10.000} [get_ports {clk50_in}]

// One PLL (hr_clk_pll_138b, PLL + PLL_INIT) straight from the oscillator:
// clk = CK/2, clk_mem = CK, clk_mem_90 = CK + 90 deg; all phase-related.
create_clock -name clk        -period 22.222 -waveform {0 11.111} [get_pins {i_pll/u_pll/PLL_inst/CLKOUT0}]
create_clock -name clk_mem    -period 11.111 -waveform {0 5.556} [get_pins {i_pll/u_pll/PLL_inst/CLKOUT1}]
create_clock -name clk_mem_90 -period 11.111 -waveform {2.778 8.333} [get_pins {i_pll/u_pll/PLL_inst/CLKOUT2}]

// Quasi-static IODELAY code (changes only during calibration / eye scan,
// followed by a settle wait before any capture is used)
set_false_path -from [get_regs {i_ctrl/dly_code*}]

set_clock_groups -asynchronous -group [get_clocks {clk50}] -group [get_clocks {clk clk_mem clk_mem_90}]

// a2mega durability margin (docs/timing_round2.md): 0.5 ns setup
// uncertainty on every fabric clock.
set_clock_uncertainty 0.5 -setup -from [get_clocks {clk}]
set_clock_uncertainty 0.5 -setup -from [get_clocks {clk_mem}]
set_clock_uncertainty 0.5 -setup -from [get_clocks {clk_mem_90}]
