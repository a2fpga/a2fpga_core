// framebuffer_1080p: a write-side format change (Apple 560x192 <-> SHR 640x200)
// in the middle of an output frame must not change the scan-out geometry of
// that frame, and must not show lines of the previous format afterwards.
//
// Real RTL: framebuffer_1080p (a2p25 parameters), hyperram_ports_if. Behavioural:
// the HyperRAM controller's user side (hr_ctrl_model), the pixel writer and the
// 1080p raster.
//
// Three phases of write frames, PH frames each:
//   A  SHR "picture": every pixel magenta
//   B  Apple frames, every pixel blue  (192 x 280 words: the last 32 SHR lines
//      of the picture stay in the buffer)
//   C  SHR frames, every pixel green
// The border is red. From the start of phase C no magenta pixel may reach the
// display: the old read side switched pitch, width and height mid-frame and
// showed the stale picture tail (Total Replay SHR slideshow, 2026-12-23).
// Each output frame is also checked for one geometry: its first and last active
// rows must have the same left edge.
`timescale 1ns / 1ps

module tb_mode_switch;
    localparam NP = 7;
    localparam LINE_CLKS = 3429;    // 63.5 us at 54 MHz
    localparam PH = 4;

    logic clk = 1'b0;
    always #9.259 clk = ~clk;
    logic clk_pixel = 1'b0;
    always #3.367 clk_pixel = ~clk_pixel;      // 148.5 MHz
    logic rst_n = 1'b0;

    mem_port_if #(.PORT_ADDR_WIDTH(21), .DATA_WIDTH(32), .DQM_WIDTH(4), .PORT_OUTPUT_WIDTH(32))
        ports [0:NP-1] ();

    wire        hr_ready, hr_init_done, hr_req, hr_we, hr_rvalid, hr_done, hr_wbuf_we;
    wire [20:0] hr_addr;
    wire [4:0]  hr_len;
    wire [31:0] hr_wdata, hr_wbuf_data, hr_rdata;
    wire [3:0]  hr_wbe, hr_wbuf_idx, hr_wbuf_be;
    wire [95:0] fb_wide_hi;

    hr_ctrl_model #(.STRETCH_PCT(0)) u_hr (
        .clk (clk), .rst_n (rst_n),
        .ready (hr_ready), .init_done (hr_init_done),
        .req (hr_req), .we (hr_we), .addr (hr_addr), .len (hr_len),
        .wdata (hr_wdata), .wbe (hr_wbe),
        .wbuf_we (hr_wbuf_we), .wbuf_idx (hr_wbuf_idx), .wbuf_data (hr_wbuf_data), .wbuf_be (hr_wbuf_be),
        .rvalid (hr_rvalid), .rdata (hr_rdata), .done (hr_done)
    );

    hyperram_ports_if #(
        .NUM_PORTS        (NP),
        .PORT_BASE_ADDR   ({21'h080000, 21'd0, 21'd0, 21'h080000, 21'h050000, 21'h050000, 21'h080000}),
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
        .dbg_req_pending (), .dbg_state ()
    );

    for (genvar gi = 0; gi < NP; gi++) begin : g_idle
        if (gi != 4 && gi != 5) begin : g
            assign ports[gi].rd = 1'b0; assign ports[gi].wr = 1'b0; assign ports[gi].burst = 1'b0;
            assign ports[gi].addr = 21'd0; assign ports[gi].data = 32'd0; assign ports[gi].byte_en = 4'hF;
        end
    end

    // ---------------------------------------------------------------- writer
    localparam [17:0] C_PIC = 18'h3F03F, C_APPLE = 18'h0003F, C_SHR2 = 18'h00FC0, C_BORDER = 18'h3F000;
    logic        fb_we = 1'b0, fb_vsync = 1'b0;
    logic [17:0] fb_data = 18'd0;
    logic [10:0] fb_width = 11'd640;
    logic [9:0]  fb_height = 10'd200;
    int          phase = 0;            // 0 = A, 1 = B, 2 = C
    int          wframe = 0;
    int          START_SL = 100;       // first write frame starts this many Apple lines in

    task automatic write_frame(input int w, input int h, input [17:0] c);
        // frame start, then h lines of w pixels, one pixel every 4 clk
        @(posedge clk); fb_vsync <= 1'b1;
        @(posedge clk); fb_vsync <= 1'b0;
        repeat (LINE_CLKS * 20) @(posedge clk);            // top blanking
        for (int y = 0; y < h; y++) begin
            for (int x = 0; x < w; x++) begin
                fb_data <= c; fb_we <= 1'b1;
                @(posedge clk); fb_we <= 1'b0;
                repeat (3) @(posedge clk);
            end
            repeat (LINE_CLKS - 4 * w) @(posedge clk);
        end
        repeat (LINE_CLKS * (262 - 20 - h) - 2) @(posedge clk);
    endtask

    // ---------------------------------------------------------------- raster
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
    framebuffer_1080p #(.COLOR_BITS(18), .FB_READ_BURST_WORDS(8), .LINE_BANKS(4), .TEST_PATTERN(0)) u_fb (
        .clk (clk), .clk_pixel (clk_pixel), .rst_n (rst_n),
        .fb_vsync (fb_vsync), .fb_we (fb_we), .fb_data (fb_data),
        .fb_width (fb_width), .fb_height (fb_height),
        .fb_write_port (ports[4]), .fb_read_port (ports[5]),
        .fb_wr_wide_data_hi_o (fb_wide_hi),
        .hdmi_cx (cx), .hdmi_cy (cy),
        .r_o (r_o), .g_o (g_o), .b_o (b_o),
        .border_color (C_BORDER), .v_scale_o (), .v_border_o (), .sleep_i (1'b0),
        .dbg_fifo_level_o (), .dbg_fifo_highwater_o (), .dbg_fifo_overflow_o (),
        .dbg_fetch_start_o (), .dbg_fetch_done_o (), .dbg_read_blocked_o (),
        .dbg_yield_busy_o (), .dbg_late_line_o (), .dbg_flags_o (),
        .dbg_line_not_ready_o (), .dbg_line_lag_max_o (),
        .dbg_ready_phase_err_o (), .fetch_active_o (),
        .dbg_vsync_raw_o (), .dbg_frame_start_accept_o (), .dbg_frame_start_reject_o (),
        .dbg_fifo_pop_o (), .dbg_fifo_push_o (), .dbg_rd_fifo_max_o (), .dbg_rd_fifo_drop_o (),
        .dbg_line_not_ready_total_o (), .dbg_beat_extra_o (), .dbg_beat_timeout_o ()
    );

    // --------------------------------------------------------------- checker
    // colour classes of a displayed pixel
    function automatic int cls(input [7:0] r, input [7:0] g, input [7:0] b);
        if (r > 8'h80 && b > 8'h80 && g < 8'h40) return 0;      // picture
        if (r < 8'h40 && g < 8'h40 && b > 8'h80) return 1;      // apple
        if (r < 8'h40 && g > 8'h80 && b < 8'h40) return 2;      // shr2
        if (r > 8'h80 && g < 8'h40 && b < 8'h40) return 3;      // border
        return 4;
    endfunction

    int n [0:4];
    int rframe = 0, errors = 0, pic_after_c = 0, mixed_frames = 0, blank_frames = 0;
    int first_row = -1, first_left = -1, last_left = -1, row_left;
    int c_started = 0, c_start_cy = -1;
    logic [10:0] cy_q = 11'd0;
    always @(posedge clk_pixel) begin
        cy_q <= cy;
        if (cx < 12'd1920 && cy < 11'd1080) begin
            automatic int k = cls(r_o, g_o, b_o);
            n[k]++;
            if (k == 0 && c_started) pic_after_c++;
            if (k != 3 && row_left < 0) row_left = cx;
        end
        if (cx == 12'd1920 && cy < 11'd1080) begin
            if (row_left >= 0) begin
                if (first_left < 0) first_left = row_left;
                last_left = row_left;
            end
            row_left = -1;
        end
        if (cx == 12'd0 && cy == 11'd0 && cy_q != 11'd0) begin
            if (rframe > 2) begin
                automatic bit mixed = (first_left >= 0) && (first_left != last_left);
                if (mixed) mixed_frames++;
                if (n[0] + n[1] + n[2] + n[4] == 0) blank_frames++;
                $display("out frame %0d  ph %0d  picture %0d apple %0d shr2 %0d border %0d other %0d  left %0d/%0d%s",
                         rframe, phase, n[0], n[1], n[2], n[3], n[4], first_left, last_left,
                         mixed ? "  <-- two geometries" : "");
            end
            for (int i = 0; i < 5; i++) n[i] = 0;
            first_left = -1; last_left = -1;
            rframe++;
        end
    end

    initial begin
        void'($value$plusargs("START_SL=%d", START_SL));
        for (int i = 0; i < 5; i++) n[i] = 0;
        row_left = -1;
        repeat (20) @(posedge clk);
        rst_n = 1'b1;
        wait (hr_init_done);
        repeat (LINE_CLKS * START_SL) @(posedge clk);
        phase = 0; fb_width = 11'd640; fb_height = 10'd200;
        for (int f = 0; f < PH; f++) write_frame(640, 200, C_PIC);
        phase = 1; fb_width = 11'd560; fb_height = 10'd192;
        $display("-- Apple frames from raster line %0d", cy);
        for (int f = 0; f < PH; f++) write_frame(560, 192, C_APPLE);
        phase = 2; fb_width = 11'd640; fb_height = 10'd200;
        c_started = 1; c_start_cy = cy;
        $display("-- SHR frames from raster line %0d", cy);
        for (int f = 0; f < PH; f++) write_frame(640, 200, C_SHR2);
        repeat (LINE_CLKS * 40) @(posedge clk);
        // the settled picture: 1920 x 1000 green
        $display("picture pixels shown after the second SHR switch: %0d", pic_after_c);
        $display("output frames with two geometries: %0d   border-only frames: %0d", mixed_frames, blank_frames);
        if (pic_after_c != 0 || mixed_frames != 0) begin
            $display("FAIL"); $fatal(1);
        end
        $display("PASS");
        $finish;
    end
endmodule
