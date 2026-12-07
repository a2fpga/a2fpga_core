// tb_slotcap.sv - the a2mega slot capture (apple_bus + apple_memory) against synthetic
// IIgs slot cycles whose /M2SEL and M2B0 windows are placed freely in the cycle, to see
// what the window-58 counters and the raw-pin timelines say for each placement.
// 2026-11-29: the GS/OS desktop dashes are posted bank-01 writes the card's shadow lacks
// while the motherboard's E1 has them; the first dirty launcher transition's last NOSEL
// record was a bank-01 write with /M2SEL high at both samples.
//
// Timing model (54 MHz clk_logic, PHI0 ~1.023 MHz): PHI1 high 489 ns then PHI0 high 489 ns
// (a2bus_timing derives PHI0 = ~PHI1); 7M square; Q3 a 2 MHz square with its first fall
// ~280 ns into PHI1 (where apple_bus samples M2B0). ADDR_COUNT 18 clks = 333 ns into PHI1,
// DATA_COUNT 15 clks = 278 ns into PHI0 (sampled on the clk_logic edge after the
// synchroniser's two-clk delay). Address/RW/data are driven as a IIgs slot cycle would.
`timescale 1ns/1ps
module tb_slotcap;
    localparam real T_CLK = 18.5185;      // 54 MHz
    localparam real T_PHASE = 489.0;      // PHI1 high, then PHI0 high
    logic clk = 0;  always #(T_CLK/2) clk = ~clk;
    logic phi1 = 0, q3 = 0, m7 = 0;
    logic rst_n = 0;
    logic [15:0] a_bus = 16'h0000;  logic [7:0] d_bus = 8'h00;  logic rw_n = 1'b1;
    logic m2sel_n = 1'b1, m2b0 = 1'b0;

    a2bus_if a2bus_if();
    a2mem_if a2mem_if();
    mem_port_if #(.PORT_ADDR_WIDTH(21), .DATA_WIDTH(32), .DQM_WIDTH(4), .PORT_OUTPUT_WIDTH(32)) main_if();
    mem_port_if #(.PORT_ADDR_WIDTH(21), .DATA_WIDTH(32), .DQM_WIDTH(4), .PORT_OUTPUT_WIDTH(32)) video_if();
    assign main_if.available = 1'b1;  assign main_if.ready = 1'b0;  assign main_if.q = '0;
    assign video_if.available = 1'b1; assign video_if.ready = 1'b0; assign video_if.q = '0;

    logic slotcap_clr = 1'b0;

    logic rec_ns = 1'b0;   // records take NOT_SEEN only
    wire [23:0] nosel_cnt, late_cnt, nosel_b1_cnt, sel_cnt, e1_cnt, push_cnt, noe1_hi_cnt;
    logic m2b0_mode = 1'b0; logic [5:0] m2b0_count = 6'd0;   // window 60
    wire [15:0] stamp;
    wire [23:0] rw_late_cnt, addr_moved_cnt;
    // the check: its socket side is driven by the bench (clk_gs 105 MHz)
    logic clk_gs = 0; always #(4.76) clk_gs = ~clk_gs;
    logic sw_evt = 0, sw_pw = 0; logic [23:0] sw_addr = '0; logic [7:0] sw_data = '0; logic [2:0] sw_prev = 3'b110; wire [63:0] chk_ok_prev;
    wire cyc_evt, cyc_wr, cyc_m2sel_n_a, cyc_m2sel_n_d, cyc_m2b0_q, cyc_m2b0_d; wire [15:0] cyc_addr; wire [7:0] cyc_data;
    wire [23:0] chk_ok, chk_m2sel_missed, chk_m2sel_late, chk_m2b0_wrong, chk_data_wrong, chk_not_seen, chk_echo;
    wire [127:0] chk_fault_rec; wire [3:0] chk_fault_n; wire [15:0] chk_first_ok; wire [3:0] chk_level; wire chk_trig;
    wire [1:0] raw_at_data;
    wire [7:0] text_ss, drop_cnt, rd_state;

    apple_bus #(.GS(1), .GS_AUTODETECT(0), .CLOCK_SPEED_HZ(54_000_000)) u_bus (
        .clk_logic_i(clk), .clk_pixel_i(clk), .system_reset_n_i(rst_n), .device_reset_n_i(rst_n),
        .a2_phi1_i(phi1), .a2_q3_i(q3), .a2_7M_i(m7), .sw_gs_i(1'b1), .gs_status_o(),
        .a2bus_if(a2bus_if), .a2_a_i(a_bus), .a2_d_i(d_bus), .a2_rw_n_i(rw_n),
        .a2_inh_n(1'b1), .a2_rdy_n(1'b1), .a2_dma_n(1'b1), .a2_nmi_n(1'b1), .a2_reset_n(1'b1),
        .a2_mb20(m2b0), .a2_sync_n(1'b1), .a2_m2sel_n(m2sel_n), .a2_res_out_n(), .a2_int_out_n(),
        .a2_int_in_n(1'b1), .a2_dma_out_n(), .a2_dma_in_n(1'b1), .irq_n_i(1'b1), .reset_hold_i(1'b0), .sleep_o(),
        .slotcap_clr_i(slotcap_clr), .m2b0_mode_i(m2b0_mode), .m2b0_count_i(m2b0_count), .cycle_stamp_o(stamp),
        .dbg_wr_nosel_cnt_o(nosel_cnt), .dbg_wr_late_cnt_o(late_cnt),
        .dbg_wr_nosel_b1_cnt_o(nosel_b1_cnt),
        .dbg_rw_late_cnt_o(rw_late_cnt), .dbg_addr_moved_cnt_o(addr_moved_cnt),
        .cyc_evt_o(cyc_evt), .cyc_addr_o(cyc_addr), .cyc_wr_o(cyc_wr), .cyc_m2sel_n_a_o(cyc_m2sel_n_a), .cyc_m2sel_n_d_o(cyc_m2sel_n_d),
        .cyc_m2b0_q_o(cyc_m2b0_q), .cyc_m2b0_d_o(cyc_m2b0_d), .cyc_data_o(cyc_data),
        .dbg_raw_at_data_o(raw_at_data));

    apple_memory #(.VGC_MEMORY(1)) u_mem (
        .a2bus_if(a2bus_if), .a2mem_if(a2mem_if), .main_mem_if(main_if), .video_mem_if(video_if),
        .video_reset_n_i(rst_n),
        .video_address_i(16'h0), .video_bank_i(1'b0), .video_rd_i(1'b0), .video_data_o(), .video_ready_o(),
        .vgc_active_i(1'b0), .vgc_address_i(13'h0), .vgc_rd_i(1'b0), .vgc_data_o(), .vgc_ready_o(),
        .dbg_shadow_drop_o(drop_cnt), .dbg_rd_state_o(rd_state),
        .slotcap_clr_i(slotcap_clr), .raw_at_data_i(raw_at_data), .dbg_wr_sel_cnt_o(sel_cnt),
        .dbg_wr_e1_cnt_o(e1_cnt), .dbg_wr_push_cnt_o(push_cnt), .dbg_wr_noe1_hi_cnt_o(noe1_hi_cnt),
        .dbg_text_ss_o(text_ss));

    slot_capture_check #(.TIMEOUT_CLKS(432)) u_chk (
        .clk_gs(clk_gs), .rst_gs_n(rst_n), .sock_wr_evt_i(sw_evt), .sock_wr_pw_i(sw_pw), .sock_wr_addr_i(sw_addr), .sock_wr_data_i(sw_data), .sock_wr_prev_i(sw_prev),
        .clk(clk), .rst_n(rst_n), .clr_i(slotcap_clr), .rec_all_i(1'b0), .rec_ns_i(rec_ns),
        .cyc_evt_i(cyc_evt), .cyc_addr_i(cyc_addr), .cyc_wr_i(cyc_wr), .cyc_m2sel_n_a_i(cyc_m2sel_n_a), .cyc_m2sel_n_d_i(cyc_m2sel_n_d),
        .cyc_m2b0_q_i(cyc_m2b0_q), .cyc_m2b0_d_i(cyc_m2b0_d), .cyc_data_i(cyc_data), .stamp_i(stamp),
        .ok_cnt_o(chk_ok), .m2sel_missed_cnt_o(chk_m2sel_missed), .m2sel_early_cnt_o(chk_m2sel_late), .m2b0_wrong_cnt_o(chk_m2b0_wrong),
        .data_wrong_cnt_o(chk_data_wrong), .not_seen_cnt_o(chk_not_seen), .echo_cnt_o(chk_echo),
        .fault_rec_o(chk_fault_rec), .fault_n_o(chk_fault_n), .first_ok_stamp_o(chk_first_ok), .ok_prev_o(chk_ok_prev),
        .tl_trig_o(chk_trig), .fifo_level_o(chk_level));

    // ---- free-running slot clocks: PHI1/PHI0, 7M, Q3 (its first fall at Q3_FALL ns into PHI1)
    localparam real Q3_FALL = 280.0;
    real t_phi1_rise = 0.0;
    initial begin
        forever begin
            phi1 = 1; t_phi1_rise = $realtime; #(T_PHASE); phi1 = 0; #(T_PHASE);
        end
    end
    initial forever #(T_PHASE/7.0) m7 = ~m7;
    initial begin   // Q3: high for 210 ns, low for 280 ns (2 MHz), phased so a fall lands at Q3_FALL in PHI1
        #(Q3_FALL - 210.0);
        forever begin q3 = 1; #(210.0); q3 = 0; #(279.0); end
    end

    // ---- one slot write cycle: windows in ns from the PHI1 rise (negative = none)
    //      sel_a/sel_b: /M2SEL low from sel_a to sel_b; b0_a/b0_b: M2B0 high from b0_a to b0_b.
    //      Three free-running drivers pick the command up at the next PHI1 rise (a fork with
    //      real delays inside a task crashed the simulator build, so none is used).
    int errors = 0;
    logic [15:0] c_addr = 16'h0; logic [7:0] c_data = 8'h0; logic c_go = 1'b0;
    logic c_rw_late = 1'b0, c_data_late = 1'b0, c_addr_move = 1'b0, c_b0_shape = 1'b0;
    real c_sel_a = -1.0, c_sel_b = -1.0, c_b0_a = -1.0, c_b0_b = -1.0;
    initial forever begin
        @(posedge phi1);
        if (c_go) begin
            #(60.0); a_bus = c_addr; rw_n = c_rw_late ? 1'b1 : 1'b0;
            if (c_rw_late) begin #(400.0); rw_n = 1'b0; #(T_PHASE - 460.0 + 30.0); end else #(T_PHASE - 60.0 + 30.0);
            if (c_addr_move) a_bus = c_addr + 16'd1;
            if (c_data_late) begin d_bus = 8'h00; #(420.0); d_bus = c_data; end else d_bus = c_data;
        end
    end
    initial forever begin
        @(posedge phi1);
        if (c_go && c_sel_a >= 0.0) begin #(c_sel_a); m2sel_n = 1'b0; #(c_sel_b - c_sel_a); m2sel_n = 1'b1; end
    end
    initial forever begin
        @(posedge phi1);
        if (c_go && c_b0_a >= 0.0) begin
            #(c_b0_a); m2b0 = 1'b1;
            if (c_b0_shape) begin #(20.0); m2b0 = 1'b0; #(c_b0_b - c_b0_a - 40.0); m2b0 = 1'b1; #(20.0); m2b0 = 1'b0; end
            else begin #(c_b0_b - c_b0_a); m2b0 = 1'b0; end
        end
    end
    task automatic slot_write(input [15:0] addr, input [7:0] data, input real sel_a, input real sel_b, input real b0_a, input real b0_b);
        c_addr = addr; c_data = data; c_sel_a = sel_a; c_sel_b = sel_b; c_b0_a = b0_a; c_b0_b = b0_b; c_go = 1'b1;
        @(posedge phi1); #5; c_go = 1'b0;           // the drivers have the command
        @(posedge phi1); #1;                       // the cycle is over: idle the bus
        a_bus = 16'h0000; d_bus = 8'h00; rw_n = 1'b1; m2sel_n = 1'b1; m2b0 = 1'b0;
        repeat (40) @(posedge clk);                 // let the FIFO drain and the counters settle
    endtask
    task automatic post(input [23:0] addr, input [7:0] data, input bit pw);   // a socket write issued (clk_gs)
        @(posedge clk_gs); sw_addr = addr; sw_data = data; sw_pw = pw; sw_evt = 1'b1; @(posedge clk_gs); sw_evt = 1'b0;
    endtask
    // the same cycle with the socket event only after the slot's data sample (the PHI2-fall timing the
    // instrument had until 2026-12-04): the event arrives behind its own cycle
    task automatic slot_write_late_post(input [15:0] addr, input [7:0] data);
        c_addr = addr; c_data = data; c_sel_a = 40.0; c_sel_b = 2.0*T_PHASE - 20.0; c_b0_a = Q3_FALL - 70.0; c_b0_b = Q3_FALL + 70.0; c_go = 1'b1;
        @(posedge phi1); #5; c_go = 1'b0;
        #(2.0*T_PHASE - 60.0); post({8'h01, addr}, data, 1);    // ~110 ns after the data sample, before the cycle ends
        @(posedge phi1); #1;
        a_bus = 16'h0000; d_bus = 8'h00; rw_n = 1'b1; m2sel_n = 1'b1; m2b0 = 1'b0;
        repeat (40) @(posedge clk);
    endtask
    task automatic settle_timeout();   // longer than TIMEOUT_CLKS of clk_logic
        repeat (520) @(posedge clk);
    endtask
    task automatic idle_cycles(input int n);
        repeat (n) begin @(posedge phi1); end
    endtask
    task automatic clear();
        @(posedge clk); slotcap_clr = 1'b1; @(posedge clk); slotcap_clr = 1'b0; repeat (4) @(posedge clk);
    endtask
    task automatic expect_u(input string what, input int got, input int want);
        if (got !== want) begin errors++; $display("ERROR %s = %0d, want %0d", what, got, want); end
    endtask

    initial begin
        #(200); rst_n = 1'b1;
        idle_cycles(4);
        // the soft switches apple_memory decodes E1 from: none set -> E1 = M2B0 only
        $display("---- T1 captured posted bank-01 write: /M2SEL low whole cycle, M2B0 140 ns around the Q3 fall");
        clear();
        slot_write(16'h7800, 8'hDD, 40.0, 2.0*T_PHASE - 20.0, Q3_FALL - 70.0, Q3_FALL + 70.0);
        expect_u("T1 SEL", sel_cnt, 1); expect_u("T1 E1", e1_cnt, 1); expect_u("T1 PUSH", push_cnt, 1);
        expect_u("T1 NOSEL", nosel_cnt, 0); expect_u("T1 LATE", late_cnt, 0); expect_u("T1 NOSEL_B1", nosel_b1_cnt, 0);
        expect_u("T1 NOE1_HI", noe1_hi_cnt, 0);
        $display("---- T2 /M2SEL asserted late and short: after the address sample (~400 ns raw: ADDR_COUNT 18 clks + the 2-clk synchroniser), gone before DATA_COUNT");
        clear();
        slot_write(16'h7801, 8'hDD, 440.0, T_PHASE + 150.0, Q3_FALL - 70.0, Q3_FALL + 70.0);
        expect_u("T2 SEL", sel_cnt, 0); expect_u("T2 NOSEL", nosel_cnt, 1); expect_u("T2 LATE", late_cnt, 0);
        expect_u("T2 NOSEL_B1", nosel_b1_cnt, 1);
        $display("---- T3 /M2SEL asserted late and held to DATA_COUNT: NOSEL + LATE");
        clear();
        slot_write(16'h7802, 8'hDD, 440.0, 2.0*T_PHASE - 20.0, Q3_FALL - 70.0, Q3_FALL + 70.0);
        expect_u("T3 NOSEL", nosel_cnt, 1); expect_u("T3 LATE", late_cnt, 1); expect_u("T3 NOSEL_B1", nosel_b1_cnt, 1);
        expect_u("T3 SEL", sel_cnt, 0);
        $display("---- T4 /M2SEL early and short: before ADDR_COUNT only");
        clear();
        slot_write(16'h7803, 8'hDD, 20.0, 250.0, Q3_FALL - 70.0, Q3_FALL + 70.0);
        expect_u("T4 NOSEL", nosel_cnt, 1); expect_u("T4 LATE", late_cnt, 0); expect_u("T4 NOSEL_B1", nosel_b1_cnt, 1); expect_u("T4 SEL", sel_cnt, 0);
        $display("---- T5 M2B0 pulse missed (140 ns pulse well after the Q3 fall), /M2SEL fine: SEL but not E1");
        clear();
        slot_write(16'h7804, 8'hDD, 40.0, 2.0*T_PHASE - 20.0, Q3_FALL + 150.0, Q3_FALL + 290.0);
        expect_u("T5 SEL", sel_cnt, 1); expect_u("T5 E1", e1_cnt, 0); expect_u("T5 PUSH", push_cnt, 0);
        expect_u("T5 NOE1_HI", noe1_hi_cnt, 1);
        $display("---- T6 the fix's case (T31): /M2SEL low only between the two samples (440 ns PHI1 .. 200 ns PHI0)");
        clear();
        slot_write(16'h7805, 8'hDD, 440.0, T_PHASE + 200.0, Q3_FALL - 70.0, Q3_FALL + 70.0);
        $display("  T6 with the two-point sample: SEL %0d NOSEL %0d LATE %0d NOSEL_B1 %0d (a sticky-OR /M2SEL would make this SEL 1 / E1 1)",
                 sel_cnt, nosel_cnt, late_cnt, nosel_b1_cnt);
`ifdef M2SEL_STICKY
        expect_u("T6 SEL (sticky)", sel_cnt, 1); expect_u("T6 E1 (sticky)", e1_cnt, 1);
`else
        expect_u("T6 NOSEL (two-point)", nosel_cnt, 1); expect_u("T6 NOSEL_B1 (two-point)", nosel_b1_cnt, 1);
`endif
        $display("---- T7 bank-00 unshadowed write seen with /M2SEL high and no M2B0: NOSEL but not NOSEL_B1, no record");
        clear();
        slot_write(16'h6000, 8'h11, -1.0, -1.0, -1.0, -1.0);
        expect_u("T7 NOSEL", nosel_cnt, 1); expect_u("T7 NOSEL_B1", nosel_b1_cnt, 0);
        $display("---- T8 scoreboard: a posted bank-01 write, every sample right: SEEN_OK");
        clear();
        post(24'h017800, 8'hDD, 1);
        slot_write(16'h7800, 8'hDD, 40.0, 2.0*T_PHASE - 20.0, Q3_FALL - 70.0, Q3_FALL + 70.0);
        expect_u("T8 OK", chk_ok, 1); expect_u("T8 faults", chk_fault_n, 0); expect_u("T8 level", chk_level, 0);
        if (chk_first_ok == 16'hFFFF) begin errors++; $display("ERROR T8 first-ok stamp not set"); end
        expect_u("T8 OK by predecessor posted", chk_ok_prev[63:48], 1);
        $display("---- T9 (T31) R/W falling after the address sample: the slot shows a READ at that address: NOT_SEEN by timeout, RW_LATE counts it");
        clear();
        post(24'h017801, 8'hDD, 1);
        c_rw_late = 1'b1;
        slot_write(16'h7801, 8'hDD, 40.0, 2.0*T_PHASE - 20.0, Q3_FALL - 70.0, Q3_FALL + 70.0);
        c_rw_late = 1'b0;
        settle_timeout();
        expect_u("T9 RW_LATE", rw_late_cnt, 1); expect_u("T9 NOT_SEEN", chk_not_seen, 1); expect_u("T9 OK", chk_ok, 0);
        expect_u("T9 rec0 addr", chk_fault_rec[15:0], 16'h7801); expect_u("T9 rec0 class", chk_fault_rec[30:28], 4); expect_u("T9 records", chk_fault_n, 1);
        // the bus cycle the record shows in the write's place: the read at 7801, selected, M2B0 high at the latch
        expect_u("T9 rec0 bus valid", chk_fault_rec[56], 1); expect_u("T9 rec0 bus write", chk_fault_rec[57], 0);
        expect_u("T9 rec0 bus addr", chk_fault_rec[47:32], 16'h7801); expect_u("T9 rec0 bus m2sel_n@addr", chk_fault_rec[63], 0);
        expect_u("T9 rec0 bus m2b0@latch", chk_fault_rec[61], 1); expect_u("T9 rec0 posted", chk_fault_rec[59], 1);
        $display("---- T10 stale data at the data sample (00 instead of DD): DATA_WRONG with the sampled byte in the record");
        clear();
        post(24'h017802, 8'hDD, 1);
        c_data_late = 1'b1;
        slot_write(16'h7802, 8'hDD, 40.0, 2.0*T_PHASE - 20.0, Q3_FALL - 70.0, Q3_FALL + 70.0);
        c_data_late = 1'b0;
        expect_u("T10 DATA_WRONG", chk_data_wrong, 1); expect_u("T10 rec0 class", chk_fault_rec[30:28], 3); expect_u("T10 rec0 sampled data", chk_fault_rec[55:48], 8'h00);
        expect_u("T10 rec0 posted data", chk_fault_rec[23:16], 8'hDD);
        $display("---- T11 /M2SEL only between the samples, then the selected cycle: M2SEL_EARLY, the entry kept, then SEEN_OK");
        clear();
        post(24'h017803, 8'hDD, 1);
        slot_write(16'h7803, 8'hDD, 440.0, T_PHASE + 200.0, Q3_FALL - 70.0, Q3_FALL + 70.0);
        expect_u("T11 M2SEL_EARLY", chk_m2sel_late, 1); expect_u("T11 M2SEL_MISSED", chk_m2sel_missed, 0); expect_u("T11 records", chk_fault_n, 0);
        expect_u("T11 level", chk_level, 1);
        slot_write(16'h7803, 8'hDD, 40.0, 2.0*T_PHASE - 20.0, Q3_FALL - 70.0, Q3_FALL + 70.0);
        expect_u("T11 OK", chk_ok, 1); expect_u("T11 M2SEL_MISSED after", chk_m2sel_missed, 0); expect_u("T11 level after", chk_level, 0);
        $display("---- T12 /M2SEL late and held to the data sample, never a selected cycle: M2SEL_EARLY, then M2SEL_MISSED by timeout with the sighting as the record's bus cycle");
        clear();
        post(24'h017804, 8'hDD, 1);
        slot_write(16'h7804, 8'hDD, 440.0, 2.0*T_PHASE - 20.0, Q3_FALL - 70.0, Q3_FALL + 70.0);
        expect_u("T12 M2SEL_EARLY", chk_m2sel_late, 1); expect_u("T12 M2SEL_MISSED before", chk_m2sel_missed, 0);
        settle_timeout();
        expect_u("T12 M2SEL_MISSED", chk_m2sel_missed, 1); expect_u("T12 NOT_SEEN", chk_not_seen, 0); expect_u("T12 records", chk_fault_n, 1);
        expect_u("T12 rec0 class", chk_fault_rec[30:28], 1); expect_u("T12 rec0 addr", chk_fault_rec[15:0], 16'h7804);
        expect_u("T12 rec0 bus valid", chk_fault_rec[56], 1); expect_u("T12 rec0 bus write", chk_fault_rec[57], 1);
        expect_u("T12 rec0 bus addr", chk_fault_rec[47:32], 16'h7804);
        expect_u("T12 rec0 bus m2sel_n@addr", chk_fault_rec[63], 1); expect_u("T12 rec0 bus m2sel_n@data", chk_fault_rec[62], 0);
        $display("---- T13 a lost write (never on the slot) followed by the next write's cycle: NOT_SEEN by the next, then SEEN_OK");
        clear();
        post(24'h017805, 8'hDD, 1);
        post(24'h017806, 8'hDD, 1);
        slot_write(16'h7806, 8'hDD, 40.0, 2.0*T_PHASE - 20.0, Q3_FALL - 70.0, Q3_FALL + 70.0);
        expect_u("T13 NOT_SEEN", chk_not_seen, 1); expect_u("T13 OK", chk_ok, 1); expect_u("T13 rec0 addr", chk_fault_rec[15:0], 16'h7805);
        expect_u("T13 rec0 class", chk_fault_rec[30:28], 4); expect_u("T13 level", chk_level, 0);
        $display("---- T14 a direct E1 write and a posted bank-00 (E0) write, both right; then an idle echo of the last address without /M2SEL: ECHO, nothing else");
        clear();
        post(24'hE17807, 8'h11, 0);
        slot_write(16'h7807, 8'h11, 40.0, 2.0*T_PHASE - 20.0, Q3_FALL - 70.0, Q3_FALL + 70.0);
        post(24'h002800, 8'h22, 1);
        slot_write(16'h2800, 8'h22, 40.0, 2.0*T_PHASE - 20.0, -1.0, -1.0);
        slot_write(16'h2800, 8'h22, -1.0, -1.0, -1.0, -1.0);
        expect_u("T14 OK", chk_ok, 2); expect_u("T14 ECHO", chk_echo, 1); expect_u("T14 faults", chk_fault_n, 0); expect_u("T14 NOT_SEEN", chk_not_seen, 0);
        $display("---- T15 address pins moved by the data sample: ADDR_MOVED (the write itself is scored by the latched address)");
        clear();
        post(24'h017808, 8'hDD, 1);
        c_addr_move = 1'b1;
        slot_write(16'h7808, 8'hDD, 40.0, 2.0*T_PHASE - 20.0, Q3_FALL - 70.0, Q3_FALL + 70.0);
        c_addr_move = 1'b0;
        expect_u("T15 ADDR_MOVED", addr_moved_cnt, 1); expect_u("T15 OK", chk_ok, 1);
        $display("---- T16 M2B0 pulse outside the Q3-fall sample on a posted bank-01 $6000-$9FFF write: M2B0_WRONG (apple_memory drops the byte: NOE1_HI)");
        clear();
        post(24'h017809, 8'hDD, 1);
        slot_write(16'h7809, 8'hDD, 40.0, 2.0*T_PHASE - 20.0, Q3_FALL + 150.0, Q3_FALL + 290.0);
        expect_u("T16 M2B0_WRONG", chk_m2b0_wrong, 1); expect_u("T16 rec0 class", chk_fault_rec[30:28], 2); expect_u("T16 rec0 e1", chk_fault_rec[27], 1);
        expect_u("T16 rec0 samples m2b0@latch", chk_fault_rec[61], 0); expect_u("T16 rec0 prev", chk_fault_rec[26:24], 3'b110);
        expect_u("T16 NOE1_HI", noe1_hi_cnt, 1); expect_u("T16 PUSH", push_cnt, 0);
        m2b0_mode = 1'b1;
        $display("---- T17 count mode, sample BEFORE the pulse (count 6 ~ 110 ns): a true 1 reads 0 -> M2B0_WRONG");
        m2b0_count = 6'd6; clear();
        post(24'h01780A, 8'hDD, 1);
        slot_write(16'h780A, 8'hDD, 40.0, 2.0*T_PHASE - 20.0, 210.0, 350.0);
        expect_u("T17 M2B0_WRONG", chk_m2b0_wrong, 1); expect_u("T17 E1", e1_cnt, 0);
        $display("---- T18 count mode, sample in the CENTRE (count 15 ~ 280 ns): a true 1 reads 1, a true 0 reads 0");
        m2b0_count = 6'd15; clear();
        post(24'h01780B, 8'hDD, 1);
        slot_write(16'h780B, 8'hDD, 40.0, 2.0*T_PHASE - 20.0, 210.0, 350.0);
        c_b0_shape = 1'b1;
        post(24'h00280B, 8'h22, 1);
        slot_write(16'h280B, 8'h22, 40.0, 2.0*T_PHASE - 20.0, 210.0, 350.0);
        c_b0_shape = 1'b0;
        expect_u("T18 OK", chk_ok, 2); expect_u("T18 M2B0_WRONG", chk_m2b0_wrong, 0);
        $display("---- T19 count mode, sample on the LEADING ridge (count 12 ~ 220 ns): a true 0 may read 1 -> M2B0_WRONG");
        m2b0_count = 6'd12; clear();
        c_b0_shape = 1'b1;
        post(24'h00280C, 8'h22, 1);
        slot_write(16'h280C, 8'h22, 40.0, 2.0*T_PHASE - 20.0, 210.0, 350.0);
        c_b0_shape = 1'b0;
        $display("  T19 M2B0_WRONG %0d OK %0d (ridge 20 ns wide: a sample of 18.5 ns may miss it - reported, not asserted)", chk_m2b0_wrong, chk_ok);
        $display("---- T20 count mode, sample AFTER the pulse (count 24 ~ 445 ns): a true 1 reads 0 -> M2B0_WRONG, the latch marker after the pulse");
        m2b0_count = 6'd24; clear();
        post(24'h01780D, 8'hDD, 1);
        slot_write(16'h780D, 8'hDD, 40.0, 2.0*T_PHASE - 20.0, 210.0, 350.0);
        expect_u("T20 M2B0_WRONG", chk_m2b0_wrong, 1);
        $display("---- T21 back to the Q3-edge sample (window 60 = 0): the T8 case again");
        m2b0_mode = 1'b0; m2b0_count = 6'd0; clear();
        post(24'h01780E, 8'hDD, 1);
        slot_write(16'h780E, 8'hDD, 40.0, 2.0*T_PHASE - 20.0, Q3_FALL - 70.0, Q3_FALL + 70.0);
        expect_u("T21 OK", chk_ok, 1); expect_u("T21 E1", e1_cnt, 1); expect_u("T21 OK by predecessor posted", chk_ok_prev[63:48], 1);
        $display("---- T22 the socket event queued AFTER its own cycle (PHI2-fall timing): the slot saw the write, the scoreboard cannot pair it");
        clear();
        slot_write_late_post(16'h780F, 8'hDD);
        expect_u("T22 E1", e1_cnt, 1); expect_u("T22 OK before timeout", chk_ok, 0); expect_u("T22 level", chk_level, 1);
        settle_timeout();
        expect_u("T22 NOT_SEEN", chk_not_seen, 1); expect_u("T22 OK", chk_ok, 0);
        // ---- T23: records take NOT_SEEN / M2SEL_MISSED only (window 60 bit 5), both carrying the bus cycle in the write's place
        $display("---- T23 records take NOT_SEEN / MISSED only: the late R/W's read is record 0 (NOT_SEEN), the unselected sighting record 1 (MISSED)");
        clear(); rec_ns = 1'b1;
        post(24'h017A02, 8'h22, 1);
        c_rw_late = 1'b1;
        slot_write(16'h7A02, 8'h5A, 40.0, 2.0*T_PHASE - 20.0, Q3_FALL - 70.0, Q3_FALL + 70.0);   // a READ at the address
        c_rw_late = 1'b0;
        settle_timeout();
        expect_u("T23 NOT_SEEN", chk_not_seen, 1); expect_u("T23 records", chk_fault_n, 1);
        expect_u("T23 rec0 class", chk_fault_rec[30:28], 4); expect_u("T23 rec0 addr", chk_fault_rec[15:0], 16'h7A02);
        expect_u("T23 rec0 bus valid", chk_fault_rec[56], 1); expect_u("T23 rec0 bus write", chk_fault_rec[57], 0);
        expect_u("T23 rec0 bus addr", chk_fault_rec[47:32], 16'h7A02); expect_u("T23 rec0 bus data", chk_fault_rec[55:48], 8'h5A);
        post(24'h017A00, 8'h11, 1);
        slot_write(16'h7A00, 8'h11, -1.0, -1.0, Q3_FALL - 70.0, Q3_FALL + 70.0);   // /M2SEL never low
        expect_u("T23 M2SEL_EARLY", chk_m2sel_late, 1); expect_u("T23 records after the sighting", chk_fault_n, 1);
        settle_timeout();
        expect_u("T23 M2SEL_MISSED", chk_m2sel_missed, 1); expect_u("T23 records after the miss", chk_fault_n, 2);
        expect_u("T23 rec1 class", chk_fault_rec[94:92], 1); expect_u("T23 rec1 addr", chk_fault_rec[79:64], 16'h7A00);
        expect_u("T23 rec1 bus write", chk_fault_rec[121], 1); expect_u("T23 rec1 bus addr", chk_fault_rec[111:96], 16'h7A00);
        rec_ns = 1'b0;
        if (errors == 0) $display("PASS"); else $display("FAIL: %0d errors", errors);
        $finish;
    end
endmodule
