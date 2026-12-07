// a2mega standalone PSRAM test — GW5AT-60B (Tang Mega 60K SOM), CK 108 MHz
create_clock -name clk50 -period 20.000 -waveform {0 10.000} [get_ports {clk50_in}]

// One PLLA: clk = CK/2, clk_mem = CK, clk_mem_90 = CK + 90 deg. All three are
// phase-related (rising edges of clk and clk_mem coincide) — NOT async.
create_clock -name clk        -period 18.519 -waveform {0 9.259} [get_pins {i_pll/PLLA_inst/CLKOUT0}]
create_clock -name clk_mem    -period 9.259 -waveform {0 4.630} [get_pins {i_pll/PLLA_inst/CLKOUT1}]
create_clock -name clk_mem_90 -period 9.259 -waveform {2.315 6.944} [get_pins {i_pll/PLLA_inst/CLKOUT2}]

// Quasi-static IODELAY code (changes only during calibration / eye scan,
// followed by a settle wait before any capture is used)
set_false_path -from [get_regs {i_ctrl/dly_code*}]

// 54 MHz board-PLLA output feeding the PSRAM PLL (no fabric logic on it)
create_clock -name clk54 -period 18.519 -waveform {0 9.259} [get_pins {i_pll0/PLLA_inst/CLKOUT2}]

set_clock_groups -asynchronous -group [get_clocks {clk50}] -group [get_clocks {clk54}] -group [get_clocks {clk clk_mem clk_mem_90}]

// a2mega durability margin (docs/timing_round2.md): 0.5 ns setup
// uncertainty on every fabric clock, so "0 violations" means >= 0.5 ns of
// real margin on every path. Reported slack is after the uncertainty.
set_clock_uncertainty 0.5 -setup -from [get_clocks {clk}]
set_clock_uncertainty 0.5 -setup -from [get_clocks {clk_mem}]
set_clock_uncertainty 0.5 -setup -from [get_clocks {clk_mem_90}]
