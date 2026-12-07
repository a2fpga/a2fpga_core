///////////////////////////////////////////////////////////////////////////////
// a2mega_psram_test_top.sv — a2mega 1.0a5 standalone PSRAM bring-up /
// error-rate bitstream for U10: the AP Memory APS6408L-3OBMx (Xccela / OPI
// DDR PSRAM) the boards ship with, or a HyperBus S27KL0642 / IS66WVH8M8ALL
// on the same 24-ball footprint.
//
// Port of boards/a2p25/hdl/psram_test/a2p25_psram_test_top.sv (the a2p25
// HyperRAM bring-up; procedure and register map in
// boards/a2p25/docs/PSRAM_TEST.md). Same controller — hyperram_ctrl with
// PROTOCOL 2: it probes the device at boot (Xccela MRR, Global Reset + MRR,
// then HyperBus ID0) and register 0x27 reports what answered — same BIST,
// same UART console (hr_uart_cmd), same autostart. Nothing Apple-bus, DP,
// DDR3 or OSPI related runs. Differences from the a2p25 image:
//
//   - Console: the a2mega's dedicated ESP32 UART (FPGA G13 <- ESP32_TX IO43,
//     FPGA H13 -> ESP32_RX IO44, 115200 8N1). The ESP32 firmware's serial
//     forwarding mode (its default; "+++" enters the CLI, "exit" returns)
//     makes this UART the USB console, so no firmware change is needed to
//     talk to the test.
//   - Clocks, 60K SOM (GW5AT-60B): 50 MHz oscillator -> board PLLA
//     (hdl/gowin/60B/gowin_pll/clk_pll.v, 54 MHz on clkout2) -> hr_clk_pll
//     (PLLA): CK 108 MHz, logic 54 MHz. The cascade the a2p25 proved at
//     0 errors in 3.1 G words, and the rate the full core will run the
//     controller at (clk_logic = 54 MHz).
//     Clocks, 138K SOM (GW5AST-138B, `define PSRAM_TEST_138B): that die has
//     no PLLA and no integer path from 50 MHz to 108 (VCO 650-1300 MHz, PFD
//     >= 19 MHz; the full core's 54 MHz there is a fractional /12.5 and not
//     a usable PLL reference), so the test runs straight from the
//     oscillator through hr_clk_pll_138b (PLL + PLL_INIT) at CK 90 MHz /
//     logic 45 MHz. CK 100 was tried first (2026-11-27): the controller's
//     clk_mem -> clk done-handshake cone (rq_wp_m -> fstate) missed by
//     0.9 ns on this die under the 0.5 ns margin, so 90 is the rate that
//     closes durably without touching the shared controller.
//   - LEDs are active low on the a2mega (carrier D2/D3 via R31/R32, anodes
//     on +3V3): led[0] heartbeat, led[1] lit once the device is detected
//     and calibrated.
//   - a2_bus_oe (U21; on 1.0a5 through Q2, gated by BUS_PWR_ACTIVE) is held
//     high: Apple bus transceivers disabled. The GS socket enables idle high
//     on their board pull-ups.
//
// Autostart: once calibration finishes, the BIST runs continuous PRBS with
// random burst lengths and random byte masks over the whole 8 MB except the
// controller's calibration block, and the console prints a status line every
// second (S 02=STATUS 12=ERR_WORDS 13=ERR_BITS 1B=PASS_COUNT 21=CAL_INFO).
// Read 27: 0001930D = APS6408L detected (vendor 0D, density/generation 93),
// 00000C81 = HyperRAM S27KL0642, bit 17 set = nothing answered.
//
// LED (active low):
//   led[0]  ~1.5 Hz  calibrating, or running with no errors
//           ~6 Hz    errors seen (BIST STATUS bit4), calibration failed, or
//                    the boot probe got no answer
//   led[1]  on       init done, calibration ok, device identified
///////////////////////////////////////////////////////////////////////////////
`timescale 1ns / 1ps

`ifdef PT_CK_MHZ
 // rates set by the defines file (a bring-up defines variant, no longer in the tree)
`elsif PSRAM_TEST_138B
 // GW5AST-138B: PLL (not PLLA) straight from the 50 MHz oscillator.
 // VCO = 50 x 18 = 900 MHz; /20 = 45 (logic), /10 = 90 (CK), /10 + 90 deg.
 `define PT_CK_MHZ 90
 `define PT_IDIV   1
 `define PT_MDIV   18
 `define PT_OD_LOG 20
 `define PT_OD_MEM 10
 `define PT_PE_C   2
 `define PT_PE_F   4
`else
 // GW5AT-60B: 54 MHz from the board PLLA. VCO = 54 x 20 = 1080 MHz;
 // /20 = 54 (logic), /10 = 108 (CK), /10 + 90 deg (2.5 VCO cycles).
 `define PT_CK_MHZ 108
 `define PT_IDIV   1
 `define PT_MDIV   20
 `define PT_OD_LOG 20
 `define PT_OD_MEM 10
 `define PT_PE_C   2
 `define PT_PE_F   4
`endif

// Controller protocol: 0 HyperBus, 1 Xccela, 2 detect at boot. The defines
// files set 2; the shipped part is an APS6408L, so 1 is the fallback if
// detection itself is ever in question.
`ifndef PT_PROTOCOL
 `define PT_PROTOCOL 2
`endif
`ifndef PT_HS_RETIME
 `define PT_HS_RETIME 0      // hyperram_ctrl HS_RETIME (1 for CK >= 100 on the 138B)
`endif

module a2mega_psram_test_top #(
    parameter int CK_MHZ      = `PT_CK_MHZ,
    parameter int AUTOSTART   = 1,
    parameter int AUTO_LEN    = 2**21 - 16,       // words (top 16 = calibration block)
    parameter int UART_BAUD   = 115_200,
    parameter int STATUS_CLKS = CK_MHZ * 1_000_000 / 2,  // 1 s
    parameter int PROTOCOL    = `PT_PROTOCOL        // hyperram_ctrl PROTOCOL
) (
    input  logic clk50_in,          // V22, SOM oscillator

    output logic hr_ck,             // AB15  PSRAM_CK    (U10 B2)
    output logic hr_cs_n,           // AA15  PSRAM_~CS   (U10 A3)
    inout  wire  hr_rwds,           // Y16   PSRAM_RWDS  (U10 C3, DQS/DM on the APS part)
    inout  wire  [7:0] hr_dq,       // V14 V15 W15 V13 T14 AA14 U15 W14

    input  logic uart_rx,           // G13 <- ESP32_TX
    output logic uart_tx,           // H13 -> ESP32_RX
    output logic [1:0] led,         // D15 D14, active low
    output logic a2_bus_oe          // U21: hold the Apple bus transceivers off
);

    localparam int CLK_HZ = CK_MHZ * 1_000_000 / 2;
    localparam int AW     = 21;

    assign a2_bus_oe = 1'b1;

    // ------------------------------------------------------------------
    // Clocks + reset. All logic runs on the HyperRAM PLL's outputs, which
    // are mutually phase-related (clk rising edges on clk_mem rising edges,
    // clk_mem_90 = clk_mem + 90 deg).
    // ------------------------------------------------------------------
    logic clk, clk_mem, clk_mem_90, pll_lock;

`ifdef PSRAM_TEST_138B_REFCLK
    // SERDES-reference experiment (psram_test_defines_138b_refclk.v): the
    // board's 135 MHz DSC1103 LVDS oscillator is the DP quad's reference
    // (Q0 REFCLK1, balls E10/F10) and the GTR12_QUAD exports it to the fabric
    // on FABRIC_CMU_CK_REF_O (IP wrapper port dp_phy_q0_ln2_refclk_o). It
    // references the HyperRAM PLL with INTEGER dividers: 135/2 x 16 = VCO
    // 1080, /10 = CK 108, /20 = logic 54. The quad is instantiated with both
    // lanes idle (no DP link, DRP idle); its CMU is powered (FABRIC_CMU0_PD_I
    // is tied low in the emission) and only needs the fabric POR released.
    // The 50 MHz crystal clocks PLL_INIT and the frequency counters.

    // Quad power-on reset: released once, ~5 ms after fabric start (the DP
    // transceiver bank's qualified-release rule).
    logic        por_n      = 1'b0;
    logic [18:0] por_settle = 19'd0;
    always_ff @(posedge clk50_in) begin
        if (!por_n) begin
            por_settle <= por_settle + 19'd1;
            if (por_settle[18])
                por_n <= 1'b1;
        end
    end

    logic refclk135, ln2_tx_clk, ln3_tx_clk;
    logic ln2_pll_lock, ln2_ready, ln3_ready;
    dp_serdes i_serdes (
        .por_n_i                          (por_n),
        // "ln2" face (die lane 2, the DP clock master) — idle
        .dp_phy_q0_ln2_rx_pcs_clkout_o    (),
        .dp_phy_q0_ln2_rx_data_o          (),
        .dp_phy_q0_ln2_rx_fifo_rdusewd_o  (),
        .dp_phy_q0_ln2_rx_fifo_aempty_o   (),
        .dp_phy_q0_ln2_rx_fifo_empty_o    (),
        .dp_phy_q0_ln2_rx_valid_o         (),
        .dp_phy_q0_ln2_tx_pcs_clkout_o    (ln2_tx_clk),
        .dp_phy_q0_ln2_tx_fifo_wrusewd_o  (),
        .dp_phy_q0_ln2_tx_fifo_afull_o    (),
        .dp_phy_q0_ln2_tx_fifo_full_o     (),
        .dp_phy_q0_ln2_refclk_o           (refclk135),
        .dp_phy_q0_ln2_signal_detect_o    (),
        .dp_phy_q0_ln2_rx_cdr_lock_o      (),
        .dp_phy_q0_ln2_pll_lock_o         (ln2_pll_lock),
        .dp_phy_q0_ln2_ready_o            (ln2_ready),
        .dp_phy_q0_ln2_rx_clk_i           (1'b0),
        .dp_phy_q0_ln2_rx_fifo_rden_i     (1'b0),
        .dp_phy_q0_ln2_tx_clk_i           (ln2_tx_clk),
        .dp_phy_q0_ln2_tx_data_i          (80'd0),
        .dp_phy_q0_ln2_tx_fifo_wren_i     (1'b0),
        .dp_phy_q0_ln2_pma_rstn_i         (por_n),
        .dp_phy_q0_ln2_pcs_rx_rst_i       (1'b1),
        .dp_phy_q0_ln2_pcs_tx_rst_i       (~por_n),
        // "ln3" face (die lane 1) — idle
        .dp_phy_q0_ln3_rx_pcs_clkout_o    (),
        .dp_phy_q0_ln3_rx_data_o          (),
        .dp_phy_q0_ln3_rx_fifo_rdusewd_o  (),
        .dp_phy_q0_ln3_rx_fifo_aempty_o   (),
        .dp_phy_q0_ln3_rx_fifo_empty_o    (),
        .dp_phy_q0_ln3_rx_valid_o         (),
        .dp_phy_q0_ln3_tx_pcs_clkout_o    (ln3_tx_clk),
        .dp_phy_q0_ln3_tx_fifo_wrusewd_o  (),
        .dp_phy_q0_ln3_tx_fifo_afull_o    (),
        .dp_phy_q0_ln3_tx_fifo_full_o     (),
        .dp_phy_q0_ln3_refclk_o           (),
        .dp_phy_q0_ln3_signal_detect_o    (),
        .dp_phy_q0_ln3_rx_cdr_lock_o      (),
        .dp_phy_q0_ln3_pll_lock_o         (),
        .dp_phy_q0_ln3_ready_o            (ln3_ready),
        .dp_phy_q0_ln3_rx_clk_i           (1'b0),
        .dp_phy_q0_ln3_rx_fifo_rden_i     (1'b0),
        .dp_phy_q0_ln3_tx_clk_i           (ln3_tx_clk),
        .dp_phy_q0_ln3_tx_data_i          (80'd0),
        .dp_phy_q0_ln3_tx_fifo_wren_i     (1'b0),
        .dp_phy_q0_ln3_pma_rstn_i         (por_n),
        .dp_phy_q0_ln3_pcs_rx_rst_i       (1'b1),
        .dp_phy_q0_ln3_pcs_tx_rst_i       (~por_n),
        // DRP idle
        .dp_phy_drp_clk_o                 (),
        .dp_phy_drp_ready_o               (),
        .dp_phy_drp_rdvld_o               (),
        .dp_phy_drp_rddata_o              (),
        .dp_phy_drp_resp_o                (),
        .dp_phy_drp_addr_i                (24'd0),
        .dp_phy_drp_wren_i                (1'b0),
        .dp_phy_drp_wrdata_i              (32'd0),
        .dp_phy_drp_strb_i                (8'd0),
        .dp_phy_drp_rden_i                (1'b0)
    );

    hr_clk_pll_138b #(
        .IDIV        (`PT_IDIV),
        .MDIV        (`PT_MDIV),
        .ODIV_LOGIC  (`PT_OD_LOG),
        .ODIV_MEM    (`PT_OD_MEM),
        .PE90_COARSE (`PT_PE_C),
        .PE90_FINE   (`PT_PE_F),
        .FCLKIN      ("135")
    ) i_pll (
        .lock       (pll_lock),
        .clk        (clk),
        .clk_mem    (clk_mem),
        .clk_mem_90 (clk_mem_90),
        .clkin      (refclk135),
        .init_clk   (clk50_in)
    );

    // Frequency counters, 1 ms window from the 50 MHz crystal: refclk135
    // (expect 135000 = 0x20F58) and the master lane's TX word clock
    // (2.7 Gbps / 20 = 135 MHz once the QPLL is up; 0 while the PCS is held).
    logic        win_tgl = 1'b0;
    logic [15:0] win_cnt = 16'd0;
    always_ff @(posedge clk50_in) begin
        if (win_cnt == 16'd49_999) begin
            win_cnt <= 16'd0;
            win_tgl <= ~win_tgl;
        end else begin
            win_cnt <= win_cnt + 16'd1;
        end
    end
    logic [31:0] rc_cnt = 32'd0, rc_meas = 32'd0;
    logic [2:0]  rc_ws = 3'd0;
    always_ff @(posedge refclk135) begin
        rc_ws <= {rc_ws[1:0], win_tgl};
        if (rc_ws[2] != rc_ws[1]) begin
            rc_meas <= rc_cnt + 32'd1;
            rc_cnt  <= 32'd0;
        end else begin
            rc_cnt  <= rc_cnt + 32'd1;
        end
    end
    logic [31:0] sc_cnt = 32'd0, sc_meas = 32'd0;
    logic [2:0]  sc_ws = 3'd0;
    always_ff @(posedge ln2_tx_clk) begin
        sc_ws <= {sc_ws[1:0], win_tgl};
        if (sc_ws[2] != sc_ws[1]) begin
            sc_meas <= sc_cnt + 32'd1;
            sc_cnt  <= 32'd0;
        end else begin
            sc_cnt  <= sc_cnt + 32'd1;
        end
    end
`elsif PSRAM_TEST_138B_CASC
    // Cascade experiment (a bring-up defines variant, no longer in the tree): the full core's
    // 138B board PLL (clk_pll: 675 MHz VCO, FRACTIONAL /12.5 = 54 MHz on
    // clkout2) as the reference of the HyperRAM PLL. Measures whether the
    // fractional reference's wobble reaches the PSRAM capture as jitter.
    logic clk54, pll0_lock, pll1_lock;
    clk_pll i_pll0 (
        .lock     (pll0_lock),
        .clkout0  (),
        .clkout1  (),
        .clkout2  (clk54),
        .clkin    (clk50_in),
        .init_clk (clk50_in)
    );
    assign pll_lock = pll0_lock & pll1_lock;
    hr_clk_pll_138b #(
        .IDIV        (`PT_IDIV),
        .MDIV        (`PT_MDIV),
        .ODIV_LOGIC  (`PT_OD_LOG),
        .ODIV_MEM    (`PT_OD_MEM),
        .PE90_COARSE (`PT_PE_C),
        .PE90_FINE   (`PT_PE_F),
        .FCLKIN      ("54")
    ) i_pll (
        .lock       (pll1_lock),
        .clk        (clk),
        .clk_mem    (clk_mem),
        .clk_mem_90 (clk_mem_90),
        .clkin      (clk54),
        .init_clk   (clk50_in)
    );
`elsif PSRAM_TEST_138B
    hr_clk_pll_138b #(
        .IDIV        (`PT_IDIV),
        .MDIV        (`PT_MDIV),
        .ODIV_LOGIC  (`PT_OD_LOG),
        .ODIV_MEM    (`PT_OD_MEM),
        .PE90_COARSE (`PT_PE_C),
        .PE90_FINE   (`PT_PE_F),
        .FCLKIN      ("50")
    ) i_pll (
        .lock       (pll_lock),
        .clk        (clk),
        .clk_mem    (clk_mem),
        .clk_mem_90 (clk_mem_90),
        .clkin      (clk50_in),
        .init_clk   (clk50_in)
    );
`else
    // Board PLLA (the full core's clk_pll): clkout2 = 54 MHz. The cascade is
    // required: PLLA's PFD range (19-87.5 MHz) leaves no 50 MHz divider set
    // that reaches a 108 MHz multiple with an integer +90 deg sibling.
    logic clk54, pll0_lock, pll1_lock;
    clk_pll i_pll0 (
        .lock    (pll0_lock),
        .clkout0 (),
        .clkout1 (),
        .clkout2 (clk54),
        .clkin   (clk50_in)
    );
    assign pll_lock = pll0_lock & pll1_lock;
    hr_clk_pll #(
        .IDIV        (`PT_IDIV),
        .MDIV        (`PT_MDIV),
        .ODIV_LOGIC  (`PT_OD_LOG),
        .ODIV_MEM    (`PT_OD_MEM),
        .PE90_COARSE (`PT_PE_C),
        .PE90_FINE   (`PT_PE_F),
        .FCLKIN      ("54")
    ) i_pll (
        .lock       (pll1_lock),
        .clk        (clk),
        .clk_mem    (clk_mem),
        .clk_mem_90 (clk_mem_90),
        .clkin      (clk54)
    );
`endif

    logic [15:0] por_cnt = '0;
    logic        rst_n = 1'b0;
    always_ff @(posedge clk) begin
        if (!pll_lock) begin
            por_cnt <= '0;
            rst_n   <= 1'b0;
        end else if (por_cnt != 16'hFFFF) begin
            por_cnt <= por_cnt + 16'd1;
        end else begin
            rst_n <= 1'b1;
        end
    end

    // ------------------------------------------------------------------
    // Controller + BIST
    // ------------------------------------------------------------------
    logic            m_ready, m_init_done, m_req, m_we;
    logic [AW-1:0]   m_addr;
    logic [4:0]      m_len;
    logic [31:0]     m_wdata;
    logic [3:0]      m_wbe;
    logic            m_wbuf_we;
    logic [3:0]      m_wbuf_idx;
    logic [31:0]     m_wbuf_data;
    logic [3:0]      m_wbuf_be;
    logic            m_rvalid, m_done, m_rd_err, m_xfer_lat2x;
    logic [31:0]     m_rdata;
    logic            m_recal, m_cfg_cr0_write, m_dly_force;
    logic [15:0]     m_cfg_cr0, m_cr0_active;
    logic [7:0]      m_dly_force_code, m_dly_code, m_cal_tap;
    logic [31:0]     m_cal_map;
    logic            m_cal_ok;
    logic [4:0]      m_rd_arrival;
    logic [31:0]     m_stat_xfers, m_stat_lat2x, m_stat_rd_timeouts, m_stat_lat_mismatch;
    logic            m_proto_xccela, m_det_fail;
    logic [15:0]     m_dev_id;

    hyperram_ctrl #(
        .CLK_HZ      (CLK_HZ),
        .ADDR_WIDTH  (AW),
        .PROTOCOL    (PROTOCOL),
        // First detect-read capture tap. The boot probe reads the device ID
        // BEFORE calibration; with the default (tap 0) the 1.0a5 board's eye
        // scan puts that read inside the error band (taps 0-72 fail at CK 108)
        // and MR2 bits 2-3 came back flipped (9B/9F for 93) while the vendor
        // and density checks still passed (2026-11-27). Mid-range is inside
        // the clean window on this board; the calibration overrides it after.
        .DLY_DEFAULT (8'd128),
        .HS_RETIME   (`PT_HS_RETIME)
    ) i_ctrl (
        .clk              (clk),
        .clk_mem          (clk_mem),
        .clk_mem_90       (clk_mem_90),
        .clk_cap          (clk_mem),
        .rst_n            (rst_n),
        .ready            (m_ready),
        .init_done        (m_init_done),
        .req              (m_req),
        .we               (m_we),
        .addr             (m_addr),
        .len              (m_len),
        .wdata            (m_wdata),
        .wbe              (m_wbe),
        .wbuf_we          (m_wbuf_we),
        .wbuf_idx         (m_wbuf_idx),
        .wbuf_data        (m_wbuf_data),
        .wbuf_be          (m_wbuf_be),
        .rvalid           (m_rvalid),
        .rdata            (m_rdata),
        .done             (m_done),
        .rd_err           (m_rd_err),
        .xfer_lat2x       (m_xfer_lat2x),
        .recal            (m_recal),
        .cfg_cr0          (m_cfg_cr0),
        .cfg_cr0_write    (m_cfg_cr0_write),
        .cr0_active       (m_cr0_active),
        .dly_force        (m_dly_force),
        .dly_force_code   (m_dly_force_code),
        .dly_code         (m_dly_code),
        .cal_tap          (m_cal_tap),
        .cal_map          (m_cal_map),
        .cal_ok           (m_cal_ok),
        .rd_arrival       (m_rd_arrival),
        .stat_xfers       (m_stat_xfers),
        .stat_lat2x       (m_stat_lat2x),
        .stat_rd_timeouts (m_stat_rd_timeouts),
        .stat_lat_mismatch(m_stat_lat_mismatch),
        .proto_xccela     (m_proto_xccela),
        .dev_id           (m_dev_id),
        .det_fail         (m_det_fail),
        .hr_ck            (hr_ck),
        .hr_cs_n          (hr_cs_n),
        .hr_rwds          (hr_rwds),
        .hr_dq            (hr_dq)
    );

    logic [7:0]  reg_addr, c_addr, a_addr;
    logic [31:0] reg_wdata, c_wdata, a_wdata, reg_rdata, bist_rdata;
    logic        reg_we, c_we, a_we;
    logic        auto_active;
    // Top-level debug registers (0x28-0x2A, SERDES-reference build only)
    // overlay the BIST's unused addresses; one-clock read latency like the BIST.
    logic        dbg_hit;
    logic [31:0] dbg_rdata;
    assign reg_rdata = dbg_hit ? dbg_rdata : bist_rdata;

    assign reg_addr  = auto_active ? a_addr  : c_addr;
    assign reg_wdata = auto_active ? a_wdata : c_wdata;
    assign reg_we    = auto_active ? a_we    : c_we;

    hyperram_bist #(.ADDR_WIDTH(AW)) i_bist (
        .clk                 (clk),
        .rst_n               (rst_n),
        .reg_addr            (reg_addr),
        .reg_wdata           (reg_wdata),
        .reg_we              (reg_we),
        .reg_rdata           (bist_rdata),
        .active              (),
        // no other client in this bitstream
        .u_ready             (),
        .u_req               (1'b0),
        .u_we                (1'b0),
        .u_addr              ('0),
        .u_len               (5'd0),
        .u_wdata             (32'd0),
        .u_wbe               (4'd0),
        .u_wbuf_we           (1'b0),
        .u_wbuf_idx          (4'd0),
        .u_wbuf_data         (32'd0),
        .u_wbuf_be           (4'd0),
        .u_rvalid            (),
        .u_rdata             (),
        .u_done              (),
        .u_rd_err            (),
        .m_ready             (m_ready),
        .m_init_done         (m_init_done),
        .m_req               (m_req),
        .m_we                (m_we),
        .m_addr              (m_addr),
        .m_len               (m_len),
        .m_wdata             (m_wdata),
        .m_wbe               (m_wbe),
        .m_wbuf_we           (m_wbuf_we),
        .m_wbuf_idx          (m_wbuf_idx),
        .m_wbuf_data         (m_wbuf_data),
        .m_wbuf_be           (m_wbuf_be),
        .m_rvalid            (m_rvalid),
        .m_rdata             (m_rdata),
        .m_done              (m_done),
        .m_rd_err            (m_rd_err),
        .m_xfer_lat2x        (m_xfer_lat2x),
        .m_recal             (m_recal),
        .m_cfg_cr0           (m_cfg_cr0),
        .m_cfg_cr0_write     (m_cfg_cr0_write),
        .m_dly_force         (m_dly_force),
        .m_dly_force_code    (m_dly_force_code),
        .m_cr0_active        (m_cr0_active),
        .m_dly_code          (m_dly_code),
        .m_cal_tap           (m_cal_tap),
        .m_cal_map           (m_cal_map),
        .m_cal_ok            (m_cal_ok),
        .m_rd_arrival        (m_rd_arrival),
        .m_stat_xfers        (m_stat_xfers),
        .m_stat_lat2x        (m_stat_lat2x),
        .m_stat_rd_timeouts  (m_stat_rd_timeouts),
        .m_stat_lat_mismatch (m_stat_lat_mismatch),
        .m_proto_xccela      (m_proto_xccela),
        .m_dev_id            (m_dev_id),
        .m_det_fail          (m_det_fail)
    );

    // ------------------------------------------------------------------
    // Autostart: continuous PRBS / random length / random mask over
    // [0, 2M - 16) (the top 16 words are the calibration block)
    // ------------------------------------------------------------------
    localparam logic [31:0] AUTO_MODE = 32'h0000_00E1;   // PRBS, RUN=2 continuous, rand len + rand mask
    logic [2:0] auto_step = 3'd0;
    always_ff @(posedge clk) begin
        a_we <= 1'b0;
        if (!rst_n) begin
            auto_step   <= 3'd0;
            auto_active <= (AUTOSTART != 0);
        end else if (auto_active && m_init_done) begin
            auto_step <= auto_step + 3'd1;
            a_we      <= 1'b1;
            case (auto_step)
                3'd0: begin a_addr <= 8'h03; a_wdata <= AUTO_MODE; end
                3'd1: begin a_addr <= 8'h04; a_wdata <= 32'd0; end
                3'd2: begin a_addr <= 8'h05; a_wdata <= 32'(AUTO_LEN); end
                3'd3: begin a_addr <= 8'h07; a_wdata <= 32'h1234_5678; end
                3'd4: begin a_addr <= 8'h01; a_wdata <= 32'h0000_0005; end  // CLEAR + START
                default: begin a_we <= 1'b0; auto_active <= 1'b0; end
            endcase
        end
    end

    // ------------------------------------------------------------------
    // UART console
    // ------------------------------------------------------------------
    hr_uart_cmd #(
        .CLK_HZ (CLK_HZ),
        .BAUD   (UART_BAUD),
        .CK_MHZ (CK_MHZ),
        .STATUS_CLKS (STATUS_CLKS)
    ) i_cmd (
        .clk       (clk),
        .rst_n     (rst_n),
        .uart_rx   (uart_rx),
        .uart_tx   (uart_tx),
        .reg_addr  (c_addr),
        .reg_wdata (c_wdata),
        .reg_we    (c_we),
        .reg_rdata (reg_rdata),
        .cmd_seen  ()
    );

    // ------------------------------------------------------------------
    // LEDs (active low)
    // ------------------------------------------------------------------
    localparam int HB_SLOW = CLK_HZ / 3;     // toggle period -> 1.5 Hz
    localparam int HB_FAST = CLK_HZ / 12;    // -> 6 Hz
    logic [31:0] hb = '0;
    logic        hb_q = 1'b0;
    logic        errs_seen = 1'b0;
    wire         alarm = errs_seen || (m_init_done && (!m_cal_ok || m_det_fail));
    always_ff @(posedge clk) begin
        if (hb >= 32'(alarm ? HB_FAST : HB_SLOW) - 1) begin
            hb   <= '0;
            hb_q <= ~hb_q;
        end else begin
            hb <= hb + 32'd1;
        end
    end
    assign led[0] = ~hb_q;
    assign led[1] = ~(m_init_done && m_cal_ok && !m_det_fail);

    // Error flag for the LED: BIST STATUS bit4 (errors seen), captured
    // whenever STATUS is read — the console's periodic status line reads it
    // every second. reg_rdata is valid one clock after reg_addr.
    logic [7:0] addr_d;
    always_ff @(posedge clk) begin
        addr_d <= reg_addr;
        if (!rst_n)
            errs_seen <= 1'b0;
        else if (addr_d == 8'h02 && reg_addr == 8'h02)
            errs_seen <= reg_rdata[4];
    end

`ifdef PSRAM_TEST_138B_REFCLK
    // 0x28 refclk135 counts per ms, 0x29 lane-2 TX word clock counts per ms,
    // 0x2A {por_n[4], pll_lock[3], ln2_pll_lock[2], ln2_ready[1], ln3_ready[0]}
    assign dbg_hit   = (addr_d == 8'h28) || (addr_d == 8'h29) || (addr_d == 8'h2A);
    assign dbg_rdata = (addr_d == 8'h28) ? rc_meas :
                       (addr_d == 8'h29) ? sc_meas :
                                           {27'd0, por_n, pll_lock, ln2_pll_lock, ln2_ready, ln3_ready};
`else
    assign dbg_hit   = 1'b0;
    assign dbg_rdata = 32'd0;
`endif

endmodule
