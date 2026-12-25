// A2MEGA - Apple II Bus Interface
//
// (c) 2023,2024 Ed Anuff <ed@a2fpga.com> 
//
// Permission to use, copy, modify, and/or distribute this software for any
// purpose with or without fee is hereby granted, provided that the above
// copyright notice and this permission notice appear in all copies.
//
// THE SOFTWARE IS PROVIDED "AS IS" AND THE AUTHOR DISCLAIMS ALL WARRANTIES
// WITH REGARD TO THIS SOFTWARE INCLUDING ALL IMPLIED WARRANTIES OF
// MERCHANTABILITY AND FITNESS. IN NO EVENT SHALL THE AUTHOR BE LIABLE FOR
// ANY SPECIAL, DIRECT, INDIRECT, OR CONSEQUENTIAL DAMAGES OR ANY DAMAGES
// WHATSOEVER RESULTING FROM LOSS OF USE, DATA OR PROFITS, WHETHER IN AN
// ACTION OF CONTRACT, NEGLIGENCE OR OTHER TORTIOUS ACTION, ARISING OUT OF
// OR IN CONNECTION WITH THE USE OR PERFORMANCE OF THIS SOFTWARE.
//
// Description:
//
// Interface with the Apple II Bus and sample the address and data lines
// at specific timings per the Apple II bus timing diagram in
// The Apple II Circuit Description.
// Hold the address, data, and control lines until the next sample.
// Provide control strobes that indicate when these values have been
// sampled.
//

module apple_bus #(
    parameter int GS = 0,
    parameter bit GS_AUTODETECT = 1,
    parameter int CLOCK_SPEED_HZ = 54_000_000,                      // 18.52 ns
    parameter int APPLE_HZ = 14_318_181,
    parameter bit ENABLE_DENOISE = 0,
    parameter bit ENABLE_CLOCK_SYNC = 0,
    parameter int PHASE_OFFSET_Q8 = 0,
    parameter int CYCLE_COUNT = CLOCK_SPEED_HZ * 14 / APPLE_HZ,     // 52
    parameter int APPLE_14M_CYCLE_COUNT = CLOCK_SPEED_HZ / APPLE_HZ, // 3
    parameter int PHASE_COUNT = CYCLE_COUNT / 2,                    // 26
    parameter int M2B0_COUNT = 19,
    // M2B0 (IIgs bank-1 qualifier, a ~140 ns pulse) sampling:
    //   0 = at phi1 & Q3 falling edge (a2mega 1.0a3 level shifters)
    //   1 = 2FF-synchronised, latched M2B0_COUNT logic clocks into phi1
    //       (a2p25 carrier: ALVC164245 + LSF0108; rev-0 value 12, SHR-proven)
    parameter bit M2B0_PHASE_SAMPLE = 0,
    parameter int ADDR_COUNT = 18,                                  // 333ns from Phi1 rising edge
    parameter int DATA_COUNT = 15                                   // 419ns from Phi0 rising edge
) (
    input clk_logic_i,
    input clk_pixel_i,
    input system_reset_n_i,
    input device_reset_n_i,
    input a2_phi1_i,
    input a2_q3_i,
    input a2_7M_i,

    input sw_gs_i,
    // {0, sw_gs (effective), iie_detected, gs_autodetect, gs_event_cnt[3:0]} — debug
    output [7:0] gs_status_o,
    output sync_lock_o,             // clock-sync DPLL lock (0 unless ENABLE_CLOCK_SYNC)

    a2bus_if.master a2bus_if,

    input [15:0] a2_a_i,
    input [7:0] a2_d_i,
    input a2_rw_n_i,

    input  a2_inh_n,
    input  a2_rdy_n,
    input  a2_dma_n,
    input  a2_nmi_n,
    input  a2_reset_n,
    input  a2_mb20,
    input  a2_sync_n,
    input  a2_m2sel_n,
    output  a2_res_out_n,
    output  a2_int_out_n,
    input  a2_int_in_n,
    output  a2_dma_out_n,
    input  a2_dma_in_n,

    input irq_n_i,

    // Hold the Apple II in RESET. FPGA_RES_OUT goes through an inverting
    // open-drain gate (74LVC2G06) to the bus RESET line, so driving 1 here
    // pulls the Apple II RESET low; 0 releases it.
    input reset_hold_i,

    output sleep_o,

    // Slot-capture instrumentation (2026-11-29, the GS/OS desktop dashes:
    // posted-write cycles the slot capture misses). Sticky counters of write
    // cycles in $2000-$9FFF as this module samples them, cleared by
    // slotcap_clr_i (OSPI window 58, bit 7). apple_memory counts the cycles
    // that pass M2SEL and E1; these are the ones that do NOT pass M2SEL:
    //   nosel: /M2SEL read HIGH at the address sample (ADDR_COUNT) - the
    //          cycle is dropped as "not ours" before apple_memory sees it
    //   late:  of those, /M2SEL read LOW at the data sample (DATA_COUNT) -
    //          M2SEL arrived after the address sample (a late-M2SEL loss)
    // raw_at_data_o = {/M2SEL, M2B0} re-sampled at DATA_COUNT, valid in the
    // clock data_in_strobe is high, so apple_memory can record them beside
    // the values it decodes from.
    input         slotcap_clr_i,
    // M2B0 sample point, runtime (window 60, power-up 0 = exactly the parameter path):
    //   m2b0_mode_i = 0: as the M2B0_PHASE_SAMPLE parameter says (a2mega: the raw pin at the Q3 fall in PH1)
    //   m2b0_mode_i = 1: the 2FF-synchronised pin latched when phase_cycles_r == m2b0_count_i in PH1
    //                    (the synchroniser's two clocks: a count N reads the pin as it was ~(N-2) clocks
    //                    after the PH1 rise the phase counter started on)
    input         m2b0_mode_i,
    input  [5:0]  m2b0_count_i,
    output [15:0] cycle_stamp_o,       // free-running count of PH1 rises (the fault records' time stamp)
    output [23:0] dbg_wr_nosel_cnt_o,
    output [23:0] dbg_wr_late_cnt_o,
    // nosel cycles with M2B0 = 1 at the Q3 sample: a bank-01 write the FPI did not tag
    // (or whose /M2SEL the card never saw) - the class the dirty launcher transition's
    // last NOSEL record fell in (2026-11-29 evening)
    output [23:0] dbg_wr_nosel_b1_cnt_o,
    // the FIRST nosel cycle with M2B0 = 1 after a clear: its record {valid, m2b0_r, /M2SEL@data,
    // M2B0@data, 4'b0, data, addr} (a count only otherwise: M2B0 is a Mega-II-cycle pulse, so the
    // class is not selective for bank-01 writes)
    // RW_LATE: in-range cycles with /M2SEL low at the address sample where R/W read HIGH there (latched as a
    // read: in no counter) and LOW at the data sample; ADDR_MOVED: qualified writes whose address pins at the
    // data sample differ from the latched address
    output [23:0]  dbg_rw_late_cnt_o,
    output [23:0]  dbg_addr_moved_cnt_o,
    // every slot cycle as this module sampled it, one clk after DATA_COUNT (slot_capture_check scores
    // the socket's writes against it): the latched address and R/W, /M2SEL at the address sample and at
    // the data sample, M2B0 at its latch and at the data sample, the data pins at the data sample
    output         cyc_evt_o,
    output [15:0]  cyc_addr_o,
    output         cyc_wr_o,
    output         cyc_m2sel_n_a_o,
    output         cyc_m2sel_n_d_o,
    output         cyc_m2b0_q_o,
    output         cyc_m2b0_d_o,
    output [7:0]   cyc_data_o,
    output [1:0]  dbg_raw_at_data_o

);

    assign a2_dma_out_n = a2_dma_in_n;
    assign a2_int_out_n = a2_int_in_n;
    assign a2_res_out_n = reset_hold_i;
    
    assign a2bus_if.clk_logic = clk_logic_i;
    assign a2bus_if.clk_pixel = clk_pixel_i;
    assign a2bus_if.system_reset_n = system_reset_n_i;
    assign a2bus_if.device_reset_n = device_reset_n_i;

    a2bus_timing #(
        .CLOCK_SPEED_HZ(CLOCK_SPEED_HZ),
        .ENABLE_DENOISE(ENABLE_DENOISE),
        .ENABLE_CLOCK_SYNC(ENABLE_CLOCK_SYNC),
        .PHASE_OFFSET_Q8(PHASE_OFFSET_Q8)
    ) a2bus_timing_inst(
        .clk_logic_i(clk_logic_i),
        .a2_phi1_i(a2_phi1_i),
        .a2_q3_i(a2_q3_i),
        .a2_7M_i(a2_7M_i),

        .phi0_o(a2bus_if.phi0),
        .phi0_posedge_o(a2bus_if.phi0_posedge),
        .phi0_negedge_o(a2bus_if.phi0_negedge),
        
        .phi1_o(a2bus_if.phi1),
        .phi1_posedge_o(a2bus_if.phi1_posedge),
        .phi1_negedge_o(a2bus_if.phi1_negedge),
        
        .q3_o(a2bus_if.clk_q3),
        .q3_posedge_o(a2bus_if.clk_q3_posedge),
        .q3_negedge_o(a2bus_if.clk_q3_negedge),
        
        .clk_7M_o(a2bus_if.clk_7M),
        .clk_7M_posedge_o(a2bus_if.clk_7M_posedge),
        .clk_7M_negedge_o(a2bus_if.clk_7M_negedge),
        
        .clk_14M_posedge_o(a2bus_if.clk_14M_posedge),
        .clk_2M_o(),
        .clk_2M_posedge_o(),
        .clk_2M_negedge_o(),
        .extended_cycle_o(),
        .sync_lock_o(sync_lock_o)
    );

    // data and address latches on input
    reg [15:0] addr_r;
    reg [7:0] data_r;
    reg rw_n_r;
    reg m2sel_n_r;

    assign a2bus_if.addr = addr_r;
    assign a2bus_if.data = data_r;
    assign a2bus_if.rw_n = rw_n_r;

    // GS mode: forced by parameter/switch, or auto-detected from the IIgs
    // firmware's reset-time TSB $C029 R-M-W signature (see gs_detector).
    // The detector watches the raw latched bus lines because m2sel_n
    // qualification is only meaningful once GS mode is known.
    // Reset by device_reset_n only (sticky across Apple /RES): the host
    // cannot change while powered, and clearing it on /RES flipped the
    // text palette to the 8-bit row until the ROM touched $C029 again.
    wire gs_autodetect_w;
    wire iie_detected_w, gs_event_w;

    generate
        if (GS_AUTODETECT) begin : gen_gs_detect
            gs_detector gs_detector_inst (
                .clk_i(clk_logic_i),
                .reset_n_i(device_reset_n_i),
                // Unconditional sampling — a TransWarp GS emits its
                // detectable $C036 pairs while /RES is still asserted.
                .phi1_posedge_i(a2bus_if.phi1_posedge),
                .addr_i(addr_r),
                .rw_n_i(rw_n_r),
                .data_i(data_r),
                .gs_detected_o(gs_autodetect_w),
                .iie_detected_o(iie_detected_w),
                .gs_event_o(gs_event_w)
            );
        end else begin : gen_no_gs_detect
            assign gs_autodetect_w = 1'b0;
            assign iie_detected_w = 1'b0;
            assign gs_event_w = 1'b0;
        end
    endgenerate
    reg [3:0] gs_event_cnt_r = 4'd0;
    always @(posedge clk_logic_i) if (gs_event_w) gs_event_cnt_r <= gs_event_cnt_r + 4'd1;

    wire a2_gs = GS | sw_gs_i | gs_autodetect_w;
    assign a2bus_if.sw_gs = a2_gs;
    assign gs_status_o = {1'b0, a2_gs, iie_detected_w, gs_autodetect_w, gs_event_cnt_r};
    // NOTE: no /RES masking here — accelerator cards (TransWarp GS) do
    // legitimate DMA work, including their splash and the $C036 pairs the
    // auto-detector needs, while /RES is still asserted. Pre-detection
    // junk is wiped when detection latches (see apple_memory*).
    assign a2bus_if.m2sel_n = a2_gs ? m2sel_n_r : 1'b0;

    reg m2b0_r;
    reg [5:0] phase_cycles_r = 0;
    reg m2b0_latch_r = 1'b0;           // the clk m2b0_r was latched in (a row of the raw-pin timeline)
    wire a2_m2b0_w;                    // the 2FF-synchronised pin
    cdc_2ff cdc_2ff_m2b0 (.clk(a2bus_if.clk_logic), .i(a2_gs ? a2_mb20 : 1'b0), .o(a2_m2b0_w));
    wire m2b0_count_hit_w = a2bus_if.phi1 && (phase_cycles_r == (m2b0_mode_i ? m2b0_count_i : 6'(M2B0_COUNT)));
    generate if (M2B0_PHASE_SAMPLE) begin : g_m2b0_phase
        always @(posedge a2bus_if.clk_logic) begin
            m2b0_latch_r <= m2b0_count_hit_w;
            if (m2b0_count_hit_w) m2b0_r <= a2_m2b0_w;
        end
    end else begin : g_m2b0_q3
        always @(posedge a2bus_if.clk_logic) begin
            if (m2b0_mode_i) begin
                m2b0_latch_r <= m2b0_count_hit_w;
                if (m2b0_count_hit_w) m2b0_r <= a2_m2b0_w;
            end else begin
                m2b0_latch_r <= a2bus_if.phi1 && a2bus_if.clk_q3_negedge;
                if (a2bus_if.phi1 && a2bus_if.clk_q3_negedge) m2b0_r <= a2_gs ? a2_mb20 : 1'b0;
            end
        end
    end endgenerate
    assign a2bus_if.m2b0 = m2b0_r; 

    assign a2bus_if.control_inh_n = a2_inh_n;
    assign a2bus_if.control_irq_n = 1'b1;
    assign a2bus_if.control_rdy_n = a2_rdy_n;
    assign a2bus_if.control_dma_n = a2_dma_n;
    assign a2bus_if.control_nmi_n = a2_nmi_n;
    assign a2bus_if.control_reset_n = a2_reset_n;

    assign sleep_o = phase_cycles_r == 6'b111111;

    always @(posedge a2bus_if.clk_logic) begin

        // capture phase transtitions and count cycles
        if (a2bus_if.phi1_posedge || a2bus_if.phi1_negedge) begin
            phase_cycles_r <= 6'b0;
        end else if (phase_cycles_r != 6'b111111) begin
            phase_cycles_r <= phase_cycles_r + 1'b1;
        end

    end

    // tuned bus timings

    // Per Gaylor timing diagrams, sample address from bus at 350ns from Phi1 rising edge
    wire a2_addr_in_start_w = a2bus_if.phi1 && (phase_cycles_r == ADDR_COUNT);

    always @(posedge a2bus_if.clk_logic) begin

        if (a2_addr_in_start_w) begin
            addr_r <= a2_a_i;
            rw_n_r <= a2_rw_n_i;
            m2sel_n_r <= a2_m2sel_n;
        end

    end

    // Per Gaylor timing diagrams, sample data from bus at 419ns from Phi0 rising edge
    // /CAS goes high
    // tuned to 300ns from Phi0 rising edge (15 cycles)
    wire a2_data_in_valid_w = a2bus_if.phi0 && (phase_cycles_r == DATA_COUNT);
    //wire a2_data_in_start_w = a2_data_in_valid_w && !rw_n_r;
    reg data_in_strobe_r;

    always @(posedge a2bus_if.clk_logic) begin
        data_in_strobe_r <= 1'b0;
        if (a2_data_in_valid_w) begin
            data_r <= a2_d_i;
            //data_in_strobe_r <= 1'b1;
            data_in_strobe_r <= !a2bus_if.m2sel_n;
        end

    end

    assign a2bus_if.data_in_strobe = data_in_strobe_r;

    // ---- slot-capture instrumentation (see the port comment)
    reg [1:0]  raw_at_data_r = 2'b00;          // {/M2SEL, M2B0} at DATA_COUNT
    reg [23:0] wr_nosel_cnt_r = 24'd0, wr_late_cnt_r = 24'd0, wr_nosel_b1_cnt_r = 24'd0;
    wire wr_2000_9fff_w = !rw_n_r && (addr_r[15:13] inside {3'b001, 3'b010, 3'b011, 3'b100});
    always @(posedge a2bus_if.clk_logic) begin
        if (a2_data_in_valid_w)
            raw_at_data_r <= {a2_m2sel_n, a2_mb20};
    end
    always @(posedge a2bus_if.clk_logic or negedge device_reset_n_i) begin
        if (!device_reset_n_i) begin
            wr_nosel_cnt_r  <= 24'd0;
            wr_late_cnt_r   <= 24'd0;
            wr_nosel_b1_cnt_r <= 24'd0;
        end else if (slotcap_clr_i) begin
            wr_nosel_cnt_r  <= 24'd0;
            wr_late_cnt_r   <= 24'd0;
            wr_nosel_b1_cnt_r <= 24'd0;
        end else if (a2_data_in_valid_w && a2_gs && wr_2000_9fff_w && m2sel_n_r) begin
            wr_nosel_cnt_r <= wr_nosel_cnt_r + 24'd1;
            if (!a2_m2sel_n) wr_late_cnt_r <= wr_late_cnt_r + 24'd1;
            if (m2b0_r) wr_nosel_b1_cnt_r <= wr_nosel_b1_cnt_r + 24'd1;
        end
    end
    // ---- RW_LATE, ADDR_MOVED, the slot-cycle stamp
    reg [15:0]  cycle_stamp_r = 16'd0;
    always @(posedge a2bus_if.clk_logic) if (a2bus_if.phi1_posedge) cycle_stamp_r <= cycle_stamp_r + 16'd1;
    assign cycle_stamp_o = cycle_stamp_r;
    reg [23:0]  rw_late_cnt_r = 24'd0, addr_moved_cnt_r = 24'd0;
    wire in_range_w = (addr_r[15:10] inside {6'b000001, 6'b000010}) || (addr_r[15:13] inside {3'b001, 3'b010, 3'b011, 3'b100});
    always @(posedge a2bus_if.clk_logic or negedge device_reset_n_i) begin
        if (!device_reset_n_i) begin
            rw_late_cnt_r <= 24'd0; addr_moved_cnt_r <= 24'd0;
        end else if (slotcap_clr_i) begin
            rw_late_cnt_r <= 24'd0; addr_moved_cnt_r <= 24'd0;
        end else if (a2_data_in_valid_w && a2_gs && in_range_w && !m2sel_n_r) begin
            if (rw_n_r && !a2_rw_n_i)         rw_late_cnt_r    <= rw_late_cnt_r + 24'd1;
            if (!rw_n_r && (a2_a_i != addr_r)) addr_moved_cnt_r <= addr_moved_cnt_r + 24'd1;
        end
    end
    assign dbg_rw_late_cnt_o = rw_late_cnt_r;
    assign dbg_addr_moved_cnt_o = addr_moved_cnt_r;

    // ---- the slot cycle as sampled (see the port comment)
    reg        cyc_evt_r = 1'b0, cyc_wr_r = 1'b0, cyc_m2sel_n_a_r = 1'b1, cyc_m2sel_n_d_r = 1'b1, cyc_m2b0_q_r = 1'b0, cyc_m2b0_d_r = 1'b0;
    reg [15:0] cyc_addr_r = 16'h0;
    reg [7:0]  cyc_data_r = 8'h0;
    always @(posedge a2bus_if.clk_logic) begin
        cyc_evt_r <= a2_data_in_valid_w && a2_gs;
        if (a2_data_in_valid_w) begin
            cyc_addr_r <= addr_r; cyc_wr_r <= !rw_n_r; cyc_m2sel_n_a_r <= m2sel_n_r; cyc_m2sel_n_d_r <= a2_m2sel_n;
            cyc_m2b0_q_r <= m2b0_r; cyc_m2b0_d_r <= a2_mb20; cyc_data_r <= a2_d_i;
        end
    end
    assign cyc_evt_o = cyc_evt_r; assign cyc_addr_o = cyc_addr_r; assign cyc_wr_o = cyc_wr_r;
    assign cyc_m2sel_n_a_o = cyc_m2sel_n_a_r; assign cyc_m2sel_n_d_o = cyc_m2sel_n_d_r;
    assign cyc_m2b0_q_o = cyc_m2b0_q_r; assign cyc_m2b0_d_o = cyc_m2b0_d_r; assign cyc_data_o = cyc_data_r;

    assign dbg_wr_nosel_cnt_o  = wr_nosel_cnt_r;
    assign dbg_wr_late_cnt_o   = wr_late_cnt_r;
    assign dbg_wr_nosel_b1_cnt_o = wr_nosel_b1_cnt_r;
    assign dbg_raw_at_data_o   = raw_at_data_r;

    reg [6:0] cycle_timer_r = 0;
    reg extended_cycle_r = 0;
    assign a2bus_if.extended_cycle = extended_cycle_r;
    always @(posedge a2bus_if.clk_logic) begin
        extended_cycle_r <= 0;
        cycle_timer_r <= cycle_timer_r + 1'b1;
        // capture cycle transitions and count cycles
        if (a2bus_if.phi1_posedge) begin
            cycle_timer_r <= 7'b0;
            // check if last cycle was extended duration
            if (cycle_timer_r >= (CYCLE_COUNT + APPLE_14M_CYCLE_COUNT)) begin
                extended_cycle_r <= 1'b1;
            end
        end

    end

endmodule
