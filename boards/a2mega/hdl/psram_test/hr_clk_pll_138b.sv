// hr_clk_pll_138b — HyperRAM / PSRAM clock set for the a2mega psram_test
// bitstream on the Tang Mega 138K SOM (GW5AST-138B): clk (logic), clk_mem
// (CK rate, 2 x clk) and clk_mem_90 (clk_mem + 90 deg) from one PLL, so all
// three are phase-related (hyperram_ctrl needs aligned 2:1 rising edges and
// a +90 deg CK clock).
//
// Same ports and parameters as boards/a2p25/hdl/psram_test/hr_clk_pll.v
// (the PLLA version used on the GW5A-25 and the GW5AT-60B) plus init_clk.
// The GW5AST die has no PLLA (PnR RP0008, docs/tang_mega_138k_analysis.md);
// its PLL needs the PLL_INIT companion for ICPSEL / LPFRES calibration, the
// same arrangement as hdl/clocks_138b.sv and hdl/accel_only/gowin_acc_pll.sv.
// init_clk must be a free-running clock (the 50 MHz oscillator).
//
// Phase: PE_COARSE counts VCO cycles, PE_FINE eighths of a VCO cycle. For
// ODIV_MEM = N, 90 deg = N/4 VCO cycles -> COARSE = N/4, FINE = 2*(N%4).
// Envelope (PA2078, GW5AST): PFD = FCLKIN/IDIV in 19..81.25 MHz, VCO in
// 650..1300 MHz. From the 50 MHz oscillator:
//   CK  90: VCO  900 (1/18), ODIV 20/10, PE 2/4   (the psram_test default)
//   CK 100: VCO 1000 (1/20), ODIV 20/10, PE 2/4   (misses timing in the
//           controller's clk_mem -> clk cone on this die, see the top)
// 108 MHz is not reachable from 50 MHz with integer dividers on this die
// (1080 needs x21.6), and the full core's 54 MHz is a fractional /12.5 whose
// 12/13 alternation makes it unusable as a PLL reference.
module hr_clk_pll_138b #(
    parameter IDIV        = 1,
    parameter MDIV        = 20,      // VCO = FCLKIN / IDIV * MDIV
    parameter ODIV_LOGIC  = 20,      // CLKOUT0: clk (user/arbiter)
    parameter ODIV_MEM    = 10,      // CLKOUT1: clk_mem (CK rate)
    parameter PE90_COARSE = 2,       // CLKOUT2 phase = clk_mem + 90 deg
    parameter PE90_FINE   = 4,
    parameter FCLKIN      = "50",
    parameter INIT_CLK_PERIOD = 20   // ns, init_clk (50 MHz)
) (
    output lock,
    output clk,
    output clk_mem,
    output clk_mem_90,
    input  clkin,
    input  init_clk
);
    wire [5:0] icpsel;
    wire [2:0] lpfres;
    wire       pll_lock;
    wire       pll_rst;

    hr_clk_pll_138b_mod #(
        .IDIV        (IDIV),
        .MDIV        (MDIV),
        .ODIV_LOGIC  (ODIV_LOGIC),
        .ODIV_MEM    (ODIV_MEM),
        .PE90_COARSE (PE90_COARSE),
        .PE90_FINE   (PE90_FINE),
        .FCLKIN      (FCLKIN)
    ) u_pll (
        .lock    (pll_lock),
        .clkout0 (clk),
        .clkout1 (clk_mem),
        .clkout2 (clk_mem_90),
        .clkin   (clkin),
        .reset   (pll_rst),
        .icpsel  (icpsel),
        .lpfres  (lpfres),
        .lpfcap  (2'b00)
    );

    PLL_INIT u_pll_init (
        .CLKIN   (init_clk),
        .I_RST   (1'b0),
        .O_RST   (pll_rst),
        .PLLLOCK (pll_lock),
        .O_LOCK  (lock),
        .ICPSEL  (icpsel),
        .LPFRES  (lpfres)
    );
    defparam u_pll_init.CLK_PERIOD = INIT_CLK_PERIOD;
    defparam u_pll_init.MULTI_FAC  = MDIV;

endmodule


// The PLL primitive itself, in the shape the IDE emits (clk_pll_MOD in
// hdl/gowin/138B/gowin_pll/clk_pll_mod.v) with the dividers and the CLKOUT2
// phase as parameters.
module hr_clk_pll_138b_mod #(
    parameter IDIV        = 1,
    parameter MDIV        = 20,
    parameter ODIV_LOGIC  = 20,
    parameter ODIV_MEM    = 10,
    parameter PE90_COARSE = 2,
    parameter PE90_FINE   = 4,
    parameter FCLKIN      = "50"
) (
    output       lock,
    output       clkout0,
    output       clkout1,
    output       clkout2,
    input        clkin,
    input        reset,
    input  [5:0] icpsel,
    input  [2:0] lpfres,
    input  [1:0] lpfcap
);
    wire clkout3, clkout4, clkout5, clkout6, clkfbout;
    wire gw_vcc = 1'b1;
    wire gw_gnd = 1'b0;

    PLL PLL_inst (
        .LOCK(lock),
        .CLKOUT0(clkout0),
        .CLKOUT1(clkout1),
        .CLKOUT2(clkout2),
        .CLKOUT3(clkout3),
        .CLKOUT4(clkout4),
        .CLKOUT5(clkout5),
        .CLKOUT6(clkout6),
        .CLKFBOUT(clkfbout),
        .CLKIN(clkin),
        .CLKFB(gw_gnd),
        .RESET(reset),
        .PLLPWD(gw_gnd),
        .RESET_I(gw_gnd),
        .RESET_O(gw_gnd),
        .FBDSEL({gw_gnd,gw_gnd,gw_gnd,gw_gnd,gw_gnd,gw_gnd}),
        .IDSEL({gw_gnd,gw_gnd,gw_gnd,gw_gnd,gw_gnd,gw_gnd}),
        .MDSEL({gw_gnd,gw_gnd,gw_gnd,gw_gnd,gw_gnd,gw_gnd,gw_gnd}),
        .MDSEL_FRAC({gw_gnd,gw_gnd,gw_gnd}),
        .ODSEL0({gw_gnd,gw_gnd,gw_gnd,gw_gnd,gw_gnd,gw_gnd,gw_gnd}),
        .ODSEL0_FRAC({gw_gnd,gw_gnd,gw_gnd}),
        .ODSEL1({gw_gnd,gw_gnd,gw_gnd,gw_gnd,gw_gnd,gw_gnd,gw_gnd}),
        .ODSEL2({gw_gnd,gw_gnd,gw_gnd,gw_gnd,gw_gnd,gw_gnd,gw_gnd}),
        .ODSEL3({gw_gnd,gw_gnd,gw_gnd,gw_gnd,gw_gnd,gw_gnd,gw_gnd}),
        .ODSEL4({gw_gnd,gw_gnd,gw_gnd,gw_gnd,gw_gnd,gw_gnd,gw_gnd}),
        .ODSEL5({gw_gnd,gw_gnd,gw_gnd,gw_gnd,gw_gnd,gw_gnd,gw_gnd}),
        .ODSEL6({gw_gnd,gw_gnd,gw_gnd,gw_gnd,gw_gnd,gw_gnd,gw_gnd}),
        .DT0({gw_gnd,gw_gnd,gw_gnd,gw_gnd}),
        .DT1({gw_gnd,gw_gnd,gw_gnd,gw_gnd}),
        .DT2({gw_gnd,gw_gnd,gw_gnd,gw_gnd}),
        .DT3({gw_gnd,gw_gnd,gw_gnd,gw_gnd}),
        .ICPSEL(icpsel),
        .LPFRES(lpfres),
        .LPFCAP(lpfcap),
        .PSSEL({gw_gnd,gw_gnd,gw_gnd}),
        .PSDIR(gw_gnd),
        .PSPULSE(gw_gnd),
        .ENCLK0(gw_vcc),
        .ENCLK1(gw_vcc),
        .ENCLK2(gw_vcc),
        .ENCLK3(gw_vcc),
        .ENCLK4(gw_vcc),
        .ENCLK5(gw_vcc),
        .ENCLK6(gw_vcc),
        .SSCPOL(gw_gnd),
        .SSCON(gw_gnd),
        .SSCMDSEL({gw_gnd,gw_gnd,gw_gnd,gw_gnd,gw_gnd,gw_gnd,gw_gnd}),
        .SSCMDSEL_FRAC({gw_gnd,gw_gnd,gw_gnd})
    );

    defparam PLL_inst.FCLKIN = FCLKIN;
    defparam PLL_inst.IDIV_SEL = IDIV;
    defparam PLL_inst.FBDIV_SEL = 1;
    defparam PLL_inst.ODIV0_SEL = ODIV_LOGIC;
    defparam PLL_inst.ODIV1_SEL = ODIV_MEM;
    defparam PLL_inst.ODIV2_SEL = ODIV_MEM;
    defparam PLL_inst.ODIV3_SEL = 8;
    defparam PLL_inst.ODIV4_SEL = 8;
    defparam PLL_inst.ODIV5_SEL = 8;
    defparam PLL_inst.ODIV6_SEL = 8;
    defparam PLL_inst.MDIV_SEL = MDIV;
    defparam PLL_inst.MDIV_FRAC_SEL = 0;
    defparam PLL_inst.ODIV0_FRAC_SEL = 0;
    defparam PLL_inst.CLKOUT0_EN = "TRUE";
    defparam PLL_inst.CLKOUT1_EN = "TRUE";
    defparam PLL_inst.CLKOUT2_EN = "TRUE";
    defparam PLL_inst.CLKOUT3_EN = "FALSE";
    defparam PLL_inst.CLKOUT4_EN = "FALSE";
    defparam PLL_inst.CLKOUT5_EN = "FALSE";
    defparam PLL_inst.CLKOUT6_EN = "FALSE";
    defparam PLL_inst.CLKFB_SEL = "INTERNAL";
    defparam PLL_inst.CLKOUT0_DT_DIR = 1'b1;
    defparam PLL_inst.CLKOUT1_DT_DIR = 1'b1;
    defparam PLL_inst.CLKOUT2_DT_DIR = 1'b1;
    defparam PLL_inst.CLKOUT3_DT_DIR = 1'b1;
    defparam PLL_inst.CLKOUT0_DT_STEP = 0;
    defparam PLL_inst.CLKOUT1_DT_STEP = 0;
    defparam PLL_inst.CLKOUT2_DT_STEP = 0;
    defparam PLL_inst.CLKOUT3_DT_STEP = 0;
    defparam PLL_inst.CLK0_IN_SEL = 1'b0;
    defparam PLL_inst.CLK0_OUT_SEL = 1'b0;
    defparam PLL_inst.CLK1_IN_SEL = 1'b0;
    defparam PLL_inst.CLK1_OUT_SEL = 1'b0;
    defparam PLL_inst.CLK2_IN_SEL = 1'b0;
    defparam PLL_inst.CLK2_OUT_SEL = 1'b0;
    defparam PLL_inst.CLK3_IN_SEL = 1'b0;
    defparam PLL_inst.CLK3_OUT_SEL = 1'b0;
    defparam PLL_inst.CLK4_IN_SEL = 2'b00;
    defparam PLL_inst.CLK4_OUT_SEL = 1'b0;
    defparam PLL_inst.CLK5_IN_SEL = 1'b0;
    defparam PLL_inst.CLK5_OUT_SEL = 1'b0;
    defparam PLL_inst.CLK6_IN_SEL = 1'b0;
    defparam PLL_inst.CLK6_OUT_SEL = 1'b0;
    defparam PLL_inst.DYN_DPA_EN = "FALSE";
    defparam PLL_inst.CLKOUT0_PE_COARSE = 0;
    defparam PLL_inst.CLKOUT0_PE_FINE = 0;
    defparam PLL_inst.CLKOUT1_PE_COARSE = 0;
    defparam PLL_inst.CLKOUT1_PE_FINE = 0;
    defparam PLL_inst.CLKOUT2_PE_COARSE = PE90_COARSE;
    defparam PLL_inst.CLKOUT2_PE_FINE = PE90_FINE;
    defparam PLL_inst.CLKOUT3_PE_COARSE = 0;
    defparam PLL_inst.CLKOUT3_PE_FINE = 0;
    defparam PLL_inst.CLKOUT4_PE_COARSE = 0;
    defparam PLL_inst.CLKOUT4_PE_FINE = 0;
    defparam PLL_inst.CLKOUT5_PE_COARSE = 0;
    defparam PLL_inst.CLKOUT5_PE_FINE = 0;
    defparam PLL_inst.CLKOUT6_PE_COARSE = 0;
    defparam PLL_inst.CLKOUT6_PE_FINE = 0;
    defparam PLL_inst.DYN_PE0_SEL = "FALSE";
    defparam PLL_inst.DYN_PE1_SEL = "FALSE";
    defparam PLL_inst.DYN_PE2_SEL = "FALSE";
    defparam PLL_inst.DYN_PE3_SEL = "FALSE";
    defparam PLL_inst.DYN_PE4_SEL = "FALSE";
    defparam PLL_inst.DYN_PE5_SEL = "FALSE";
    defparam PLL_inst.DYN_PE6_SEL = "FALSE";
    defparam PLL_inst.DE0_EN = "FALSE";
    defparam PLL_inst.DE1_EN = "FALSE";
    defparam PLL_inst.DE2_EN = "FALSE";
    defparam PLL_inst.DE3_EN = "FALSE";
    defparam PLL_inst.DE4_EN = "FALSE";
    defparam PLL_inst.DE5_EN = "FALSE";
    defparam PLL_inst.DE6_EN = "FALSE";
    defparam PLL_inst.RESET_I_EN = "FALSE";
    defparam PLL_inst.RESET_O_EN = "FALSE";
    defparam PLL_inst.ICP_SEL = 6'bXXXXXX;
    defparam PLL_inst.LPF_RES = 3'bXXX;
    defparam PLL_inst.LPF_CAP = 2'b00;
    defparam PLL_inst.SSC_EN = "FALSE";
    defparam PLL_inst.DYN_IDIV_SEL = "FALSE";
    defparam PLL_inst.DYN_FBDIV_SEL = "FALSE";
    defparam PLL_inst.DYN_MDIV_SEL = "FALSE";
    defparam PLL_inst.DYN_ODIV0_SEL = "FALSE";
    defparam PLL_inst.DYN_ODIV1_SEL = "FALSE";
    defparam PLL_inst.DYN_ODIV2_SEL = "FALSE";
    defparam PLL_inst.DYN_ODIV3_SEL = "FALSE";
    defparam PLL_inst.DYN_ODIV4_SEL = "FALSE";
    defparam PLL_inst.DYN_ODIV5_SEL = "FALSE";
    defparam PLL_inst.DYN_ODIV6_SEL = "FALSE";
    defparam PLL_inst.DYN_DT0_SEL = "FALSE";
    defparam PLL_inst.DYN_DT1_SEL = "FALSE";
    defparam PLL_inst.DYN_DT2_SEL = "FALSE";
    defparam PLL_inst.DYN_DT3_SEL = "FALSE";
    defparam PLL_inst.DYN_ICP_SEL = "TRUE";
    defparam PLL_inst.DYN_LPF_SEL = "TRUE";

endmodule
