// Bench for the a2mega 138K "8-line-stale band" glitch (2026-12-12).
//
// Real RTL: a2mega apple_memory, vgc_gen, framebuffer_writer (GAP 2),
// framebuffer_1080p (LINE_BANKS 8, 8-word read bursts), hyperram_ports with
// the a2mega PSRAM-spine port map. Behavioural: the HyperRAM controller's user
// side (hr_ctrl_model, transaction lengths from hyperram_ctrl's header), the
// Apple bus (one write per bus cycle at most), Apple line timing and the
// 1080p raster.
//
// Every SHR line L holds the byte {L[3:0], L[3:0]} in 320 mode with a palette
// whose colour k has red = k, so the red nibble on the display names the
// source line (mod 16) that a display row is showing. A row showing the line
// that was in its line-buffer bank before (L - 8) reads (L + 8) mod 16.
//
// Phases, each PH_FRAMES display frames, picture content never changes:
//   0  no CPU writes
//   1  CPU rewrites the screen (same values) every WR_SLOW clk cycles
//   2  CPU rewrites the screen every WR_FAST clk cycles (posted back to back)
//   3  no CPU writes
`timescale 1ns / 1ps

module tb_fb_starve;
    localparam NP = 7;
    localparam [20:0] FB_WORD_BASE      = 21'h000000;
    localparam [20:0] SHADOW_WORD_BASE  = 21'h050000;
    localparam [20:0] ENSONIQ_WORD_BASE = 21'h080000;

    localparam LINE_CLKS = 3429;    // 63.5 us at 54 MHz
    localparam PH_FRAMES = 3;

    int WR_SLOW = 189;              // 3.5 us per write: a 2.8 MHz block move
    int WR_FAST = 53;               // one write per 1.02 MHz bus cycle
    int STRETCH = 5;                // % of transactions with a refresh stretch (unused: model param)
    initial begin
        void'($value$plusargs("WR_SLOW=%d", WR_SLOW));
        void'($value$plusargs("WR_FAST=%d", WR_FAST));
    end

    logic clk = 1'b0;
    always #9.259 clk = ~clk;
    logic clk_pixel = 1'b0;
    always #3.367 clk_pixel = ~clk_pixel;      // 148.5 MHz
    logic rst_n = 1'b0;

    // ------------------------------------------------------------------ bus
    a2bus_if a2bus ();
    a2mem_if a2mem ();
    logic [15:0] bus_addr = 16'h0;
    logic [7:0]  bus_data = 8'h0;
    logic        bus_rw_n = 1'b1, bus_strobe = 1'b0;
    assign a2bus.clk_logic      = clk;
    assign a2bus.system_reset_n = rst_n;
    assign a2bus.device_reset_n = rst_n;
    assign a2bus.addr           = bus_addr;
    assign a2bus.data           = bus_data;
    assign a2bus.rw_n           = bus_rw_n;
    assign a2bus.m2sel_n        = 1'b0;
    assign a2bus.m2b0           = 1'b1;        // every write here is bank E1
    assign a2bus.data_in_strobe = bus_strobe;
    assign a2bus.phi1_posedge   = 1'b0;
    assign a2bus.sw_gs          = 1'b1;

    video_control_if vctl ();
    assign vctl.enable = 1'b0;
    assign vctl.TEXT_MODE = 1'b0; assign vctl.MIXED_MODE = 1'b0; assign vctl.PAGE2 = 1'b0;
    assign vctl.HIRES_MODE = 1'b0; assign vctl.AN3 = 1'b1; assign vctl.STORE80 = 1'b0;
    assign vctl.COL80 = 1'b0; assign vctl.ALTCHAR = 1'b0; assign vctl.TEXT_COLOR = 4'd15;
    assign vctl.BACKGROUND_COLOR = 4'd0; assign vctl.BORDER_COLOR = 4'd0;
    assign vctl.MONOCHROME_MODE = 1'b0; assign vctl.MONOCHROME_DHIRES_MODE = 1'b0;
    assign vctl.SHRG_MODE = 1'b0;

    // --------------------------------------------------------------- memory
    mem_port_if #(.PORT_ADDR_WIDTH(21), .DATA_WIDTH(32), .DQM_WIDTH(4), .PORT_OUTPUT_WIDTH(32))
        ports [0:NP-1] ();

    wire        hr_ready, hr_init_done, hr_req, hr_we, hr_rvalid, hr_done, hr_wbuf_we;
    wire [20:0] hr_addr;
    wire [4:0]  hr_len;
    wire [31:0] hr_wdata, hr_wbuf_data, hr_rdata;
    wire [3:0]  hr_wbe, hr_wbuf_idx, hr_wbuf_be;
    wire [NP-1:0] hr_pending;
    wire [3:0]  hr_state;
    wire [95:0] fb_wide_hi;

    hr_ctrl_model #(.STRETCH_PCT(`STRETCH_PCT)) u_hr (
        .clk (clk), .rst_n (rst_n),
        .ready (hr_ready), .init_done (hr_init_done),
        .req (hr_req), .we (hr_we), .addr (hr_addr), .len (hr_len),
        .wdata (hr_wdata), .wbe (hr_wbe),
        .wbuf_we (hr_wbuf_we), .wbuf_idx (hr_wbuf_idx), .wbuf_data (hr_wbuf_data), .wbuf_be (hr_wbuf_be),
        .rvalid (hr_rvalid), .rdata (hr_rdata), .done (hr_done)
    );

    // a2mega PSRAM-spine map: DOC 0, shadow read 1, shadow write 2, GLU 3,
    // FB write 4 (wide), FB read 5 (8-word bursts), debug 6
    hyperram_ports_if #(
        .NUM_PORTS        (NP),
        .PORT_BASE_ADDR   ({21'd0, FB_WORD_BASE, FB_WORD_BASE, ENSONIQ_WORD_BASE,
                            SHADOW_WORD_BASE, SHADOW_WORD_BASE, ENSONIQ_WORD_BASE}),
        .PORT_BURST_WORDS ({5'd4, 5'd8, 5'd4, 5'd4, 5'd4, 5'd4, 5'd4}),
        .WIDE_WR_PORT     (4)
    ) u_ports (
        .clk (clk), .rst_n (rst_n),
        .ports (ports),
        .wide_wr_data_hi (fb_wide_hi),
        .hr_ready (hr_ready), .hr_init_done (hr_init_done),
        .hr_req (hr_req), .hr_we (hr_we), .hr_addr (hr_addr), .hr_len (hr_len),
        .hr_wdata (hr_wdata), .hr_wbe (hr_wbe),
        .hr_wbuf_we (hr_wbuf_we), .hr_wbuf_idx (hr_wbuf_idx), .hr_wbuf_data (hr_wbuf_data), .hr_wbuf_be (hr_wbuf_be),
        .hr_rvalid (hr_rvalid), .hr_rdata (hr_rdata), .hr_done (hr_done),
        .dbg_req_pending (hr_pending), .dbg_state (hr_state)
    );

    // idle ports: DOC (the overlay showed no DOC requests), GLU, debug
    for (genvar gi = 0; gi < NP; gi++) begin : g_idle
        if (gi == 0 || gi == 3 || gi == 6) begin : g
            assign ports[gi].rd = 1'b0; assign ports[gi].wr = 1'b0; assign ports[gi].burst = 1'b0;
            assign ports[gi].addr = 21'd0; assign ports[gi].data = 32'd0; assign ports[gi].byte_en = 4'hF;
        end
    end

    wire [12:0] vgc_addr;
    wire        vgc_rd, vgc_ready, vgc_active;
    wire [31:0] vgc_data;
    wire [7:0]  shadow_drop;

    apple_memory #(.VGC_MEMORY(1), .SHADOW_WR_COALESCE(`COALESCE)) u_mem (
        .a2bus_if (a2bus), .a2mem_if (a2mem),
        .main_mem_if (ports[2]), .video_mem_if (ports[1]),
        .video_reset_n_i (rst_n),
        .video_address_i (16'd0), .video_bank_i (1'b0), .video_rd_i (1'b0),
        .video_data_o (), .video_ready_o (),
        .vgc_active_i (vgc_active),
        .vgc_address_i (vgc_addr), .vgc_rd_i (vgc_rd), .vgc_data_o (vgc_data), .vgc_ready_o (vgc_ready),
        .dbg_shadow_drop_o (shadow_drop), .dbg_rd_state_o (),
        .slotcap_clr_i (1'b0), .raw_at_data_i (2'b00),
        .dbg_wr_sel_cnt_o (), .dbg_wr_e1_cnt_o (), .dbg_wr_push_cnt_o (),
        .dbg_wr_noe1_hi_cnt_o (), .dbg_text_ss_o ()
    );

    // ---------------------------------------------------------- Apple timing
    integer     line_clk = 0;
    logic [8:0] scanline = 9'd250;
    logic       hsync = 1'b0, vsync = 1'b0;
    always @(posedge clk) begin
        hsync <= 1'b0;
        vsync <= 1'b0;
        if (line_clk == LINE_CLKS - 1) begin
            line_clk <= 0;
            hsync    <= 1'b1;
            if (scanline == 9'd261) begin scanline <= 9'd0; vsync <= 1'b1; end
            else scanline <= scanline + 9'd1;
        end else
            line_clk <= line_clk + 1;
    end

    pixel_stream_if vgc_ps ();
    wire [7:0] vgc_missed, vgc_starved;
    vgc_gen u_vgc (
        .clk_i (clk), .reset_n_i (rst_n),
        .a2mem_if (a2mem), .video_control_if (vctl),
        .pixel_stream (vgc_ps),
        .vgc_active_o (vgc_active), .vgc_address_o (vgc_addr), .vgc_rd_o (vgc_rd),
        .vgc_data_i (vgc_data), .vgc_ready_i (vgc_ready),
        .dbg_missed_hsync_o (vgc_missed), .dbg_starved_o (vgc_starved)
    );

    wire        fb_we, fb_vsync;
    wire [17:0] fb_data;
    framebuffer_writer #(.GAP_CYCLES(2)) u_wr (
        .clk_i (clk), .reset_n_i (rst_n),
        .pixel_stream (vgc_ps),
        .scanline_i (scanline), .hsync_i (hsync), .vsync_i (vsync),
        .fb_we_o (fb_we), .fb_data_o (fb_data), .fb_vsync_o (fb_vsync),
        .apple_r_o (), .apple_g_o (), .apple_b_o (), .apple_active_o (),
        .ssp_r_i (8'd0), .ssp_g_i (8'd0), .ssp_b_i (8'd0), .ssp_active_i (1'b0)
    );

    // ------------------------------------------------------------- raster
    logic [11:0] cx = 12'd0;
    logic [10:0] cy = 11'd0;
    always @(posedge clk_pixel) begin
        if (cx == 12'd2199) begin
            cx <= 12'd0;
            cy <= (cy == 11'd1124) ? 11'd0 : cy + 11'd1;
        end else
            cx <= cx + 12'd1;
    end

    wire [7:0] r_o, g_o, b_o;
    wire [7:0] d_ovf, d_notready, d_lag, d_flags, d_hw, d_blocked, d_yield, d_late, d_total;
    framebuffer_1080p #(.COLOR_BITS(18), .FB_READ_BURST_WORDS(8), .TEST_PATTERN(0)) u_fb (
        .clk (clk), .clk_pixel (clk_pixel), .rst_n (rst_n),
        .fb_vsync (fb_vsync), .fb_we (fb_we), .fb_data (fb_data),
        .fb_width (11'd640), .fb_height (10'd200),
        .fb_write_port (ports[4]), .fb_read_port (ports[5]),
        .fb_wr_wide_data_hi_o (fb_wide_hi),
        .hdmi_cx (cx), .hdmi_cy (cy),
        .r_o (r_o), .g_o (g_o), .b_o (b_o),
        .border_color (18'd0), .v_scale_o (), .v_border_o (), .sleep_i (1'b0),
        .dbg_fifo_level_o (), .dbg_fifo_highwater_o (d_hw), .dbg_fifo_overflow_o (d_ovf),
        .dbg_fetch_start_o (), .dbg_fetch_done_o (), .dbg_read_blocked_o (d_blocked),
        .dbg_yield_busy_o (d_yield), .dbg_late_line_o (d_late), .dbg_flags_o (d_flags),
        .dbg_line_not_ready_o (d_notready), .dbg_line_lag_max_o (d_lag),
        .dbg_ready_phase_err_o (), .fetch_active_o (),
        .dbg_vsync_raw_o (), .dbg_frame_start_accept_o (), .dbg_frame_start_reject_o (),
        .dbg_fifo_pop_o (), .dbg_fifo_push_o (), .dbg_rd_fifo_max_o (), .dbg_rd_fifo_drop_o (),
        .dbg_line_not_ready_total_o (d_total), .dbg_beat_extra_o (), .dbg_beat_timeout_o ()
    );

    // --------------------------------------------------------- bus driver
    task automatic bus_write(input [15:0] a, input [7:0] d, input int period);
        // one write per `period` clk cycles; strobe for one cycle
        @(posedge clk);
        bus_addr <= a; bus_data <= d; bus_rw_n <= 1'b0;
        repeat (period - 2) @(posedge clk);
        bus_strobe <= 1'b1;
        @(posedge clk);
        bus_strobe <= 1'b0; bus_rw_n <= 1'b1;
    endtask

    function automatic [7:0] pix_byte(input int off);   // off = byte offset in $2000..$9CFF
        int l = off / 160 + pic_shift;
        return {l[3:0], l[3:0]};
    endfunction

    int pic_shift = 0;      // picture = line id + pic_shift
    longint mem_txn = 0;    // shadow-write memory transactions
    always @(posedge clk) if (ports[2].wr && ports[2].available) mem_txn++;
    int phase = -1;
    int wr_period = 0;
    longint writes_done = 0;
    initial begin : writer
        int off;
        wait (phase >= 0);
        off = 0;
        forever begin
            if (wr_period == 0) @(posedge clk);
            else begin
                bus_write(16'h2000 + 16'(off), pix_byte(off), wr_period);
                writes_done++;
                off = (off == 31999) ? 0 : off + 1;
            end
        end
    end

    // ------------------------------------------------------ display check
    // Sample each display row (5 raster lines) at 9 columns. Latency of the
    // output pipeline is a few pixels; the line content is constant in x.
    longint row_samples [5], row_wrong [5], row_stale8 [5];
    int     rows_bad [5];
    int     cur_row_bad;
    bit     dump_rows = 0;
    initial void'($value$plusargs("DUMP=%d", dump_rows));
    string  rowmap;
    always @(posedge clk_pixel) begin
        if (phase >= 0 && cy >= 11'd40 && cy < 11'd1040) begin
            automatic int row = (int'(cy) - 40) / 5;
            automatic int sub = (int'(cy) - 40) % 5;
            if (cx == 12'd0 && sub == 0) begin cur_row_bad = 0; end
            if (cx >= 12'd120 && cx <= 12'd1800 && ((int'(cx) - 120) % 210) == 0) begin
                row_samples[phase]++;
                if (r_o[7:4] != 4'(row + pic_shift)) begin
                    row_wrong[phase]++;
                    cur_row_bad = 1;
                    if (r_o[7:4] == 4'(row + pic_shift + 8)) row_stale8[phase]++;
                    if (dump_rows)
                        $display("  ph%0d row %0d sub %0d cx %0d shows %0d (line%%16), expected %0d",
                                 phase, row, sub, cx, r_o[7:4], row % 16);
                end
            end
            if (cx == 12'd1900 && sub == 4 && cur_row_bad) rows_bad[phase]++;
        end
    end

    // per-frame maxima of the framebuffer's own counters, per phase
    int max_ovf [5], max_notready [5], max_lag [5], max_hw [5], max_vstarve [5], max_sdrop [5];
    always @(posedge clk) if (phase >= 0) begin
        if (int'(d_ovf)      > max_ovf[phase])      max_ovf[phase]      = int'(d_ovf);
        if (int'(d_notready) > max_notready[phase]) max_notready[phase] = int'(d_notready);
        if (int'(d_lag)      > max_lag[phase])      max_lag[phase]      = int'(d_lag);
        if (int'(d_hw)       > max_hw[phase])       max_hw[phase]       = int'(d_hw);
        if (int'(vgc_starved) > max_vstarve[phase]) max_vstarve[phase]  = int'(vgc_starved);
        if (int'(shadow_drop) > max_sdrop[phase])   max_sdrop[phase]    = int'(shadow_drop);
    end

    // memory-spine occupancy: clk cycles the arbiter is not idle, per port
    longint busy_cyc [5], tot_cyc [5];
    always @(posedge clk) if (phase >= 0) begin
        tot_cyc[phase]++;
        if (hr_state != 4'd0) busy_cyc[phase]++;
    end

    task automatic wait_display_frames(input int n);
        repeat (n) begin
            @(posedge clk_pixel iff (cy == 11'd1100 && cx == 12'd0));
        end
    endtask

    initial begin
        string names [5] = '{"idle", "slow writes", "fast writes", "idle again", "new picture"};
        longint w0, t0;
        repeat (20) @(posedge clk);
        rst_n = 1'b1;
        repeat (400) @(posedge clk);
        // SHR on, linear: $C029 = $C1
        bus_write(16'hC029, 8'hC1, 54);
        // SCBs: 320 mode, palette 0
        for (int i = 0; i < 200; i++) bus_write(16'h9D00 + 16'(i), 8'h00, 54);
        // palette 0: colour k = $0k00 (red = k)
        for (int k = 0; k < 16; k++) begin
            bus_write(16'h9E00 + 16'(2*k),     8'h00, 54);
            bus_write(16'h9E00 + 16'(2*k + 1), 8'(k), 54);
        end
        // picture
        for (int off = 0; off < 32000; off++) bus_write(16'h2000 + 16'(off), pix_byte(off), 54);
        $display("[%0t] screen loaded, shadow drops %0d", $time, shadow_drop);
        // let the framebuffer take two full frames
        wait_display_frames(4);

        for (int p = 0; p < 4; p++) begin
            wr_period = (p == 1) ? WR_SLOW : (p == 2) ? WR_FAST : 0;
            // let a change of load settle for one frame before counting
            phase = -2; if (p == 0) phase = -1;
            wait_display_frames(1);
            phase = p;
            wait_display_frames(PH_FRAMES);
        end
        // a different picture written at the fast rate, then checked at rest:
        // every byte must have arrived (merged or not)
        phase = -2; pic_shift = 5; wr_period = WR_FAST; w0 = writes_done; t0 = mem_txn;
        wait (writes_done - w0 >= 64100);
        $display("new picture: %0d bus writes -> %0d memory transactions", writes_done - w0, mem_txn - t0);
        wr_period = 0;
        wait_display_frames(3);
        phase = 4;
        wait_display_frames(PH_FRAMES);
        phase = -2;
        $display("");
        $display("phase         wr/s   spine%%  rows_bad/%0d  samples_wrong  of_which_L-8  fb_wr_ovf  not_ready  lag  wfifo_hw  vgc_starved  shadow_drop",
                 PH_FRAMES * 200);
        for (int p = 0; p < 5; p++) begin
            automatic int per = (p == 1) ? WR_SLOW : (p == 2) ? WR_FAST : 0;
            $display("%-12s %7d  %5.1f   %8d      %8d      %8d      %4d      %4d    %3d    %4d      %4d       %4d",
                     names[p], per ? 54000000 / per : 0,
                     100.0 * real'(busy_cyc[p]) / real'(tot_cyc[p]),
                     rows_bad[p], row_wrong[p], row_stale8[p],
                     max_ovf[p], max_notready[p], max_lag[p], max_hw[p], max_vstarve[p], max_sdrop[p]);
        end
        $display("writes issued in total: %0d", writes_done);
        $finish;
    end

    initial begin
        #2000000000;   // 2 s guard
        $display("TIMEOUT");
        $finish;
    end
endmodule
