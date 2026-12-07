# a2mega simulation targets (iverilog). The PSRAM pieces reuse the a2p25
# bench: harness, device models and the PLL stand-in live in
# boards/a2p25/tests; see boards/a2p25/tests/hyperram.mk for the controller
# and BIST sweeps themselves (make -C boards/a2p25/tests xccela ...).
#
#   make psram_test_top     a2mega_psram_test_top (60K SOM configuration,
#                           CK 108, PROTOCOL 2) over its console UART against
#                           the APS6408L Xccela model: must report 0x27 =
#                           0001930D and run error-free passes
#   make clean

GOWIN_SIMLIB ?= /Applications/GowinIDE.app/Contents/Resources/Gowin_EDA/IDE/simlib/gw5a/prim_sim.v
P25      = ../../a2p25
HDL      = ../../../hdl
BUILD   ?= temp
IVFLAGS  = -g2012 -Wno-timescale -Wno-implicit-dimensions
IVFILTER = 2>&1 | grep -v 'Timing checks are not supported' || true

HR_RTL  = $(HDL)/hyperram/hyperram_ctrl.sv $(HDL)/hyperram/hyperram_phy_gw5a.sv $(HDL)/hyperram/hyperram_bist.sv
# hr_clk_pll_sim.v stands in for hr_clk_pll (the PLLA model applies neither
# the static phase nor the divider alignment); the board PLLA (clk_pll, 50 ->
# 54 MHz) is the real wrapper on the Gowin primitive model.
PT_RTL  = ../hdl/psram_test/psram_test_defines_60b.v $(P25)/tests/sim_models/hr_clk_pll_sim.v \
          ../hdl/gowin/60B/gowin_pll/clk_pll.v $(P25)/hdl/psram_test/hr_uart_cmd.sv \
          ../hdl/psram_test/a2mega_psram_test_top.sv
XC_MODEL = $(P25)/tests/sim_models/aps6408l_model.sv
HARNESS  = $(P25)/tests/test_hyperram_harness.sv

$(BUILD):
	@mkdir -p $(BUILD)

$(BUILD)/psram_test_top.vvp: $(HR_RTL) $(PT_RTL) $(XC_MODEL) $(HARNESS) test_a2mega_psram_test_top.sv | $(BUILD)
	@rm -f $@
	iverilog $(IVFLAGS) -DXCCELA_DEVICE -s test_a2mega_psram_test_top -o $@ \
	  "$(GOWIN_SIMLIB)" $(HR_RTL) $(PT_RTL) $(XC_MODEL) $(HARNESS) test_a2mega_psram_test_top.sv $(IVFILTER)
	@test -f $@

psram_test_top: $(BUILD)/psram_test_top.vvp
	vvp $< | grep -v 'Timing checks'

clean:
	rm -rf $(BUILD)

.PHONY: psram_test_top clean
