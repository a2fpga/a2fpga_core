//
// The ESP32's menu/console text through the Apple II text renderer by the
// video-bank mechanism (a2mega PSRAM-spine cores): video bank 1 is the OSD
// text page RAM (XFER SPACE 1, written by the ESP32 in Apple II text page 1
// layout), answered by osd_text_bank_mux; bank 0 is the shadow memory.
//
// Real RTL: osd_text_bank_mux, apple_memory
// (a2mega), hyperram_ports_if / hyperram_ports with the a2mega 7-port map,
// ddr3_debug_reader on port 6 as in top.sv, and apple_video_gen with a
// video_control_if carrying the connector's registers. Around them: the
// connector's text RAM (its inline 2048 x 8 array, same code), an Apple II
// bus driver, the ESP32's XFER writes at link rate as fpga_screen.c issues
// them (whole page, row runs with the aux bytes between), framebuffer /
// DOC load on the other ports, the scan timing of scan_timer +
// framebuffer_writer, and hr_ctrl_model as the memory.
//
// Cases:
//   1  the Apple writes its text screen (bank 0, through the shadow)
//   2  the ESP32 writes a whole 2 KB page at link rate
//   3  takeover off: the renderer fetches bank 0 and shows the Apple's text
//      in the Apple's colours
//   4  takeover on: bank 1 from the RAM, the ESP32's text in the forced
//      colours, and NO shadow read issued for the whole frame
//   5  other forced colours
//   6  80 columns: the ESP32 writes the aux half, COL80 forced
//   7  single characters and partial rows, shown on the next frame
//   8  SHR on: bank 1 still served from the RAM; bank 0 back to dummies
//   9  slot write storm at 1 MHz while the ESP32 repaints the whole page
//      back to back: shadow FIFO,
//      drops, and the memory never sees an OSD access
//  10  debug reads on port 6 while the menu is up
// Every case ends with a compare of the Apple's shadow against a software
// model; nothing may ever be written in the bank-1 half of the shadow.
//
// Run: boards/a2mega/hdl/esp32/sim/run_osd_text_bank_sim.sh
//
`timescale 1ns / 1ps

module tb_osd_text_bank;
    localparam NP = 7;
    localparam [20:0] FB_WORD_BASE      = 21'h000000;
    localparam [20:0] SHADOW_WORD_BASE  = 21'h050000;
    localparam [20:0] ENSONIQ_WORD_BASE = 21'h080000;
    localparam [20:0] UNIFIED_BASE      = SHADOW_WORD_BASE + 21'h010000;

    localparam LINE_CLKS = 3432;    // 63.5 us at 54 MHz
    localparam BUS_CLKS  = 54;      // 1 MHz bus cycle
    localparam ESP_CLKS  = 14;      // one byte per SCLK at 4 MHz (13.5 clk)

    logic clk = 1'b0;
    always #9.259 clk = ~clk;
    logic rst_n = 1'b0;
    logic sys_rst_n = 1'b0;

    integer errors = 0, checks = 0;
    task automatic fail(input string msg);
        errors = errors + 1;
        if (errors <= 30) $display("[%0t] ERROR %s", $time, msg);
    endtask
    task automatic check(input bit ok, input string msg);
        checks = checks + 1;
        if (!ok) fail(msg);
    endtask

    // ---------------------------------------------------------------------
    // Apple II bus
    // ---------------------------------------------------------------------
    a2bus_if a2bus ();
    a2mem_if a2mem ();
    logic [15:0] bus_addr = 16'h0;
    logic [7:0]  bus_data = 8'h0;
    logic        bus_rw_n = 1'b1, bus_m2b0 = 1'b0, bus_strobe = 1'b0;
    assign a2bus.clk_logic      = clk;
    assign a2bus.system_reset_n = sys_rst_n;
    assign a2bus.device_reset_n = rst_n;
    assign a2bus.addr           = bus_addr;
    assign a2bus.data           = bus_data;
    assign a2bus.rw_n           = bus_rw_n;
    assign a2bus.m2sel_n        = 1'b0;
    assign a2bus.m2b0           = bus_m2b0;
    assign a2bus.data_in_strobe = bus_strobe;
    assign a2bus.phi1_posedge   = 1'b0;
    assign a2bus.sw_gs          = 1'b1;

    // ---------------------------------------------------------------------
    // Video control: esp32_ospi_connector regs 0x10-0x15 (reset values:
    // TEXT | AN3, colours 15 / 2 / 2, flags 0)
    // ---------------------------------------------------------------------
    video_control_if vctl ();
    logic       osd_en = 1'b0, osd_col80 = 1'b0;
    logic [3:0] osd_fg = 4'd15, osd_bg = 4'd2;
    assign vctl.enable                 = osd_en;
    assign vctl.TEXT_MODE              = 1'b1;
    assign vctl.MIXED_MODE             = 1'b0;
    assign vctl.PAGE2                  = 1'b0;
    assign vctl.HIRES_MODE             = 1'b0;
    assign vctl.AN3                    = 1'b1;
    assign vctl.STORE80                = 1'b0;
    assign vctl.COL80                  = osd_col80;
    assign vctl.ALTCHAR                = 1'b0;
    assign vctl.TEXT_COLOR             = osd_fg;
    assign vctl.BACKGROUND_COLOR       = osd_bg;
    assign vctl.BORDER_COLOR           = 4'd2;
    assign vctl.MONOCHROME_MODE        = 1'b0;
    assign vctl.MONOCHROME_DHIRES_MODE = 1'b0;
    assign vctl.SHRG_MODE              = 1'b0;

    // ---------------------------------------------------------------------
    // Memory spine: a2mega port map (top.sv HR_PORT_BASES_7)
    // ---------------------------------------------------------------------
    mem_port_if #(.PORT_ADDR_WIDTH(21), .DATA_WIDTH(32), .DQM_WIDTH(4), .PORT_OUTPUT_WIDTH(32))
        ports [0:NP-1] ();

    wire        hr_ready, hr_init_done, hr_req, hr_we, hr_rvalid, hr_done, hr_wbuf_we;
    wire [20:0] hr_addr;
    wire [4:0]  hr_len;
    wire [31:0] hr_wdata, hr_wbuf_data, hr_rdata;
    wire [3:0]  hr_wbe, hr_wbuf_idx, hr_wbuf_be;
    wire [NP-1:0] hr_pending;

    hr_ctrl_model u_hr (
        .clk (clk), .rst_n (rst_n),
        .ready (hr_ready), .init_done (hr_init_done),
        .req (hr_req), .we (hr_we), .addr (hr_addr), .len (hr_len),
        .wdata (hr_wdata), .wbe (hr_wbe),
        .wbuf_we (hr_wbuf_we), .wbuf_idx (hr_wbuf_idx), .wbuf_data (hr_wbuf_data), .wbuf_be (hr_wbuf_be),
        .rvalid (hr_rvalid), .rdata (hr_rdata), .done (hr_done)
    );

    hyperram_ports_if #(
        .NUM_PORTS        (NP),
        .PORT_BASE_ADDR   ({21'd0, FB_WORD_BASE, FB_WORD_BASE, ENSONIQ_WORD_BASE,
                            SHADOW_WORD_BASE, SHADOW_WORD_BASE, ENSONIQ_WORD_BASE}),
        .PORT_BURST_WORDS ({5'd4, 5'd8, 5'd4, 5'd4, 5'd4, 5'd4, 5'd4}),
        .WIDE_WR_PORT     (4)
    ) u_ports (
        .clk (clk), .rst_n (rst_n),
        .ports (ports),
        .wide_wr_data_hi (96'h33333333_22222222_11111111),
        .hr_ready (hr_ready), .hr_init_done (hr_init_done),
        .hr_req (hr_req), .hr_we (hr_we), .hr_addr (hr_addr), .hr_len (hr_len),
        .hr_wdata (hr_wdata), .hr_wbe (hr_wbe),
        .hr_wbuf_we (hr_wbuf_we), .hr_wbuf_idx (hr_wbuf_idx), .hr_wbuf_data (hr_wbuf_data), .hr_wbuf_be (hr_wbuf_be),
        .hr_rvalid (hr_rvalid), .hr_rdata (hr_rdata), .hr_done (hr_done),
        .dbg_req_pending (hr_pending), .dbg_state ()
    );

    // ---------------------------------------------------------------------
    // Renderer -> osd_text_bank_mux -> apple_memory / OSD text RAM
    // ---------------------------------------------------------------------
    wire [15:0] vaddr;
    wire        vbank, vrd, vready, m_rd, m_ready;
    wire [31:0] vdata, m_data;
    wire [7:0]  shadow_drop;
    wire [10:0] osd_ra;
    wire [7:0]  osd_rq;

    apple_memory #(.VGC_MEMORY(1)) u_mem (
        .a2bus_if (a2bus), .a2mem_if (a2mem),
        .main_mem_if (ports[2]), .video_mem_if (ports[1]),
        .video_reset_n_i (sys_rst_n),
        .video_address_i (vaddr), .video_bank_i (1'b0), .video_rd_i (m_rd),
        .video_data_o (m_data), .video_ready_o (m_ready),
        .vgc_active_i (a2mem.SHRG_MODE),          // as vgc_gen drives it
        .vgc_address_i (13'd0), .vgc_rd_i (1'b0), .vgc_data_o (), .vgc_ready_o (),
        .dbg_shadow_drop_o (shadow_drop), .dbg_rd_state_o ()
    );

    osd_text_bank_mux u_mux (
        .clk (clk), .rst_n (rst_n),
        .gen_addr_i (vaddr), .gen_bank_i (vbank), .gen_rd_i (vrd),
        .gen_data_o (vdata), .gen_ready_o (vready),
        .mem_rd_o (m_rd), .mem_data_i (m_data), .mem_ready_i (m_ready),
        .vram_addr_o (osd_ra), .vram_data_i (osd_rq)
    );

    // esp32_ospi_connector's SPACE 1 RAM (port A: XFER writes; port B:
    // registered read, clocked by clk_logic on the video-bank cores)
    logic        osd_we = 1'b0;
    logic [10:0] osd_wa = 11'd0;
    logic [7:0]  osd_wd = 8'd0;
    reg   [7:0]  osd_vram [0:2047];
    reg   [7:0]  osd_q;
    assign osd_rq = osd_q;
    always @(posedge clk) begin
        if (osd_we) osd_vram[osd_wa] <= osd_wd;
        osd_q <= osd_vram[osd_ra];
    end

    pixel_stream_if ps ();
    apple_video_gen #(.VRAM_READ_LATENCY(20), .PIXEL_START_TICK(10)) u_gen (
        .clk_i (clk), .reset_n_i (sys_rst_n),
        .a2mem_if (a2mem), .video_control_if (vctl), .sw_gs_i (1'b1),
        .pixel_stream (ps),
        .video_address_o (vaddr), .video_bank_o (vbank), .video_rd_o (vrd),
        .video_data_i (vdata), .video_ready_i (vready)
    );

    // Scan timing: hsync every line, vsync with the hsync of line 0, a pixel
    // tick every 4 clk restarted at hsync (framebuffer_writer GAP_CYCLES 4)
    integer     line_clk = 0;
    logic [8:0] scanline = 9'd250;
    logic [1:0] gap = 2'd0;
    logic       hsync = 1'b0, vsync = 1'b0;
    always @(posedge clk) begin
        hsync <= 1'b0;
        vsync <= 1'b0;
        gap   <= hsync ? 2'd0 : gap + 2'd1;
        if (line_clk == LINE_CLKS - 1) begin
            line_clk <= 0;
            hsync    <= 1'b1;
            if (scanline == 9'd261) begin scanline <= 9'd0; vsync <= 1'b1; end
            else scanline <= scanline + 9'd1;
        end else
            line_clk <= line_clk + 1;
    end
    assign ps.pixel_clk_en = (gap == 2'd0);
    assign ps.hsync        = hsync;
    assign ps.vsync        = vsync;
    assign ps.scanline     = scanline;

    // ---------------------------------------------------------------------
    // Port 6: the debug reader, as in top.sv
    // ---------------------------------------------------------------------
    logic [20:0] dbg_addr = 21'd0;
    logic        dbg_go = 1'b0;
    wire         dbg_busy, dbg_rd;
    wire  [31:0] dbg_data;
    wire  [20:0] dbg_port_addr;
    ddr3_debug_reader u_dbg (
        .clk (clk), .rst_n (rst_n),
        .mem_rd_o (dbg_rd), .mem_addr_o (dbg_port_addr),
        .mem_available_i (ports[6].available), .mem_ready_i (ports[6].ready), .mem_q_i (ports[6].q),
        .addr_i (dbg_addr), .req_i (dbg_go), .busy_o (dbg_busy), .data_o (dbg_data)
    );
    assign ports[6].rd = dbg_rd;  assign ports[6].wr = 1'b0;   assign ports[6].burst = 1'b0;
    assign ports[6].addr = dbg_port_addr; assign ports[6].data = 32'd0; assign ports[6].byte_en = 4'hF;

    // ---------------------------------------------------------------------
    // Load on the other ports: DOC reads [0], FB wide writes [4], FB line
    // fetches [5] (40 bursts of 8 per line). GLU [3] idle.
    // ---------------------------------------------------------------------
    logic        load_on = 1'b0;
    logic        doc_rd = 1'b0, fbw_wr = 1'b0, fbr_rd = 1'b0;
    logic [20:0] doc_addr = 21'd0, fbw_addr = 21'd0, fbr_addr = 21'h010000;
    integer      doc_t = 0, fbw_t = 0, fbw_owed = 0, fbr_left = 0;

    assign ports[0].rd = doc_rd;  assign ports[0].wr = 1'b0;   assign ports[0].burst = 1'b1;
    assign ports[0].addr = doc_addr; assign ports[0].data = 32'd0; assign ports[0].byte_en = 4'hF;
    assign ports[3].rd = 1'b0;    assign ports[3].wr = 1'b0;   assign ports[3].burst = 1'b0;
    assign ports[3].addr = 21'd0; assign ports[3].data = 32'd0; assign ports[3].byte_en = 4'hF;
    assign ports[4].rd = 1'b0;    assign ports[4].wr = fbw_wr; assign ports[4].burst = 1'b0;
    assign ports[4].addr = fbw_addr; assign ports[4].data = 32'h00000000; assign ports[4].byte_en = 4'hF;
    assign ports[5].rd = fbr_rd;  assign ports[5].wr = 1'b0;   assign ports[5].burst = 1'b1;
    assign ports[5].addr = fbr_addr; assign ports[5].data = 32'd0; assign ports[5].byte_en = 4'hF;

    always @(posedge clk) begin
        doc_rd <= 1'b0;
        fbw_wr <= 1'b0;
        fbr_rd <= 1'b0;
        if (load_on) begin
            doc_t <= (doc_t == 770) ? 0 : doc_t + 1;
            if (doc_t == 0 && ports[0].available) begin
                doc_rd   <= 1'b1;
                doc_addr <= doc_addr + 21'd4;
            end
            fbw_t <= (fbw_t == 127) ? 0 : fbw_t + 1;
            if (fbw_wr) fbw_addr <= (fbw_addr + 21'd4) & 21'h00FFFF;
            if (fbw_owed > 0 && ports[4].available && !fbw_wr) begin
                fbw_wr   <= 1'b1;
                fbw_owed <= fbw_owed - 1 + ((fbw_t == 0) ? 1 : 0);
            end else if (fbw_t == 0)
                fbw_owed <= fbw_owed + 1;
            if (fbr_rd) fbr_addr <= 21'h010000 + ((fbr_addr + 21'd8) & 21'h00FFFF);
            if (hsync)
                fbr_left <= 40;
            else if (fbr_left > 0 && ports[5].available && !fbr_rd) begin
                fbr_rd   <= 1'b1;
                fbr_left <= fbr_left - 1;
            end
        end
    end

    // ---------------------------------------------------------------------
    // Software models
    // ---------------------------------------------------------------------
    // The Apple's shadow as apple_memory lays it out, per byte
    bit [31:0] a2_exp  [0:(1<<21)-1];
    bit [3:0]  a2_mask [0:(1<<21)-1];
    // The screen as the firmware means it: main and aux character of cell
    // y*40+x, and the page as the firmware mirrors it (fpga_screen.c
    // s_page): Apple layout, byte {A[9:0], aux}
    bit [7:0]  page [0:959];
    bit [7:0]  apage [0:959];
    bit [7:0]  img [0:2047];
    bit [7:0]  rom  [0:4095];
    initial $readmemh("video.hex", rom);

    function automatic [15:0] row_addr(input int row);
        row_addr = 16'h0400 + 16'((row & 7) * 128) + 16'((row >> 3) * 40);
    endfunction

    // The renderer word at Apple address pair (row, col even)
    function automatic [31:0] page_word(input int row, input int col);
        int i = row * 40 + col;
        page_word = {apage[i + 1], page[i + 1], apage[i], page[i]};
    endfunction

    task automatic a2_model(input [15:0] a, input [7:0] d, input bit e1);
        logic [20:0] w;
        logic [13:0] off;
        int lane;
        if (a >= 16'h0400 && a < 16'h0C00) begin
            w    = SHADOW_WORD_BASE + 21'(a[15:1]);
            lane = int'({a[0], e1});
        end else begin
            off  = 14'(a - 16'h2000);
            w    = UNIFIED_BASE + {7'b0, off[13:2], e1 ? 2'd2 : 2'd0};
            lane = int'(off[1:0]);
        end
        a2_exp[w][lane*8 +: 8] = d;
        a2_mask[w][lane]       = 1'b1;
    endtask

    function automatic [7:0] no_flash(input [7:0] c);
        no_flash = (c[7:6] == 2'b01) ? {1'b1, c[6:0]} : c;
    endfunction

    // Shadow: every byte the Apple wrote, nothing ever written in bank 1
    task automatic check_mem(input string what);
        int bad_a2 = 0, bad_b1 = 0;
        for (int w = int'(SHADOW_WORD_BASE); w < int'(UNIFIED_BASE) + 21'h4000; w++)
            for (int l = 0; l < 4; l++)
                if (a2_mask[w][l] && u_hr.mem[w][l*8 +: 8] !== a2_exp[w][l*8 +: 8]) begin
                    bad_a2++;
                    if (bad_a2 <= 3)
                        $display("  a2 word %05x lane %0d: mem %02x want %02x", w, l,
                                 u_hr.mem[w][l*8 +: 8], a2_exp[w][l*8 +: 8]);
                end
        for (int w = int'(SHADOW_WORD_BASE) + 'h8000; w < int'(UNIFIED_BASE); w++)
            if (u_hr.written[w]) bad_b1++;
        check(bad_a2 == 0, $sformatf("%s: %0d Apple shadow bytes wrong", what, bad_a2));
        check(bad_b1 == 0, $sformatf("%s: %0d shadow words written in bank 1", what, bad_b1));
        check(shadow_drop == 8'd0, $sformatf("%s: shadow FIFO drops = %0d", what, shadow_drop));
    endtask

    // The text RAM against the firmware's mirror, every byte
    task automatic check_vram(input string what);
        int bad = 0;
        for (int i = 0; i < 2048; i++)
            if (osd_vram[i] !== img[i]) begin
                bad++;
                if (bad <= 3) $display("  vram %03x: %02x want %02x", i, osd_vram[i], img[i]);
            end
        check(bad == 0, $sformatf("%s: %0d text RAM bytes wrong", what, bad));
    endtask

    // ---------------------------------------------------------------------
    // Arbiter monitor
    // ---------------------------------------------------------------------
    integer n_a2_wr = 0, n_dbg_rd = 0, n_vid_rd = 0, n_p6_wr = 0;
    integer fire_t [0:NP-1][0:3];
    integer fire_wp [0:NP-1], fire_rp [0:NP-1];
    integer wait_max [0:NP-1];
    integer fifo_max = 0, cyc = 0;
    initial for (int p = 0; p < NP; p++) begin fire_wp[p] = 0; fire_rp[p] = 0; wait_max[p] = 0; end

    task automatic stats_clear();
        fifo_max = 0;
        for (int p = 0; p < NP; p++) wait_max[p] = 0;
    endtask

    always @(posedge clk) begin
        cyc <= cyc + 1;
        if (int'(u_mem.sw_count_w) > fifo_max) fifo_max = int'(u_mem.sw_count_w);
        for (int p = 0; p < NP; p++)
            if (u_ports.u_core.fire[p]) begin
                fire_t[p][fire_wp[p] & 3] = cyc;
                fire_wp[p] = fire_wp[p] + 1;
            end
        if (hr_req) begin
            automatic int p = int'(u_ports.u_core.active);
            automatic int w = cyc - fire_t[p][fire_rp[p] & 3];
            fire_rp[p] = fire_rp[p] + 1;
            if (w > wait_max[p]) wait_max[p] = w;
            if (p == 6) begin if (hr_we) n_p6_wr = n_p6_wr + 1; else n_dbg_rd = n_dbg_rd + 1; end
            if (p == 2) n_a2_wr = n_a2_wr + 1;
            if (p == 1) n_vid_rd = n_vid_rd + 1;
        end
    end

    // ---------------------------------------------------------------------
    // Renderer monitors: fetched words and pixels
    // ---------------------------------------------------------------------
    // chk: 0 = none, 1 = bank 0 (the Apple's text), 2 = bank 1 (the page),
    //      3 = completion only (SHR dummies)
    integer chk = 0;
    integer n_fetch = 0, n_fetch_b0 = 0, n_fetch_b1 = 0, n_lines = 0, n_px_bad = 0, n_word_bad = 0;
    integer lat_max_b1 = 0, lat_t = 0;
    logic [15:0] f_addr;
    logic        f_bank, f_open = 1'b0;
    integer      f_idx = 0, f_cur = 0;

    // 21 fetches per line: the 20 pairs and one past the end of the row
    always @(posedge clk) begin
        if (hsync) f_idx <= 0;
        if (vrd) begin
            if (f_open) fail("renderer issued a fetch before the previous one completed");
            f_addr <= vaddr; f_bank <= vbank; f_open <= 1'b1;
            f_cur  <= hsync ? 0 : f_idx;
            f_idx  <= hsync ? 1 : f_idx + 1;
            lat_t  <= cyc;
        end
        if (vready) begin
            automatic int row = int'(scanline) >> 3;
            automatic int col = 2 * f_cur;
            f_open  <= 1'b0;
            n_fetch <= n_fetch + 1;
            if (f_bank) begin
                n_fetch_b1 <= n_fetch_b1 + 1;
                if (cyc - lat_t > lat_max_b1) lat_max_b1 <= cyc - lat_t;
            end else n_fetch_b0 <= n_fetch_b0 + 1;
            if ((chk == 1 || chk == 2) && f_cur < 20) begin
                if (f_bank != (chk == 2))
                    fail($sformatf("fetch %04x carries bank %0d", f_addr, f_bank));
                else if (f_addr != row_addr(row) + 16'(col))
                    fail($sformatf("line %0d fetch %0d: address %04x", scanline, f_cur, f_addr));
                else if (chk == 2) begin
                    if (vdata !== page_word(row, col)) begin
                        n_word_bad <= n_word_bad + 1;
                        if (n_word_bad < 3)
                            $display("  bank-1 fetch %04x: %08x want %08x", f_addr, vdata, page_word(row, col));
                    end
                end else begin
                    automatic logic [20:0] w = SHADOW_WORD_BASE + 21'(f_addr[15:1]);
                    if (vdata[7:0] !== a2_exp[w][7:0] || vdata[23:16] !== a2_exp[w][23:16]) begin
                        n_word_bad <= n_word_bad + 1;
                        if (n_word_bad < 3)
                            $display("  bank-0 fetch %04x: %08x want %08x", f_addr, vdata, a2_exp[w]);
                    end
                end
            end
        end
    end

    // Pixels: each must be exactly the foreground or background colour of
    // the mode (GS palette, sw_gs = 1); 560 per line
    localparam logic [11:0] GS_PAL [0:15] = '{
        12'h000, 12'hd03, 12'h009, 12'hd2d, 12'h072, 12'h555, 12'h22f, 12'h6af,
        12'h850, 12'hf60, 12'haaa, 12'hf98, 12'h1d0, 12'hff0, 12'h4f9, 12'hfff };
    logic [23:0] px [0:559];
    integer      npx = 0;
    logic [8:0]  px_line = 9'd0;
    logic        tick_d = 1'b0;
    logic [3:0]  exp_fg, exp_bg;
    logic        exp_80;

    function automatic [23:0] rgb_of(input [3:0] c);
        rgb_of = {GS_PAL[c][11:8], 4'h0, GS_PAL[c][7:4], 4'h0, GS_PAL[c][3:0], 4'h0};
    endfunction
    function automatic bit glyph_px(input [7:0] c, input int line, input int sub);
        logic [7:0] g = ~rom[{1'b0, c[7], c[6] & c[7], c[5:0], 3'(line)}];
        glyph_px = g[sub];
    endfunction

    task automatic check_line(input int y);
        int bad = 0;
        for (int x = 0; x < 560; x++) begin
            automatic int row = y >> 3;
            automatic logic [7:0] c;
            automatic int sub;
            if (exp_80) begin                               // 80 columns, 7 px each
                automatic int sc = x / 7;                   // screen column 0..79
                automatic int i = row * 40 + (sc >> 1);
                c   = sc[0] ? page[i] : apage[i];           // aux first
                sub = x % 7;
            end else begin
                automatic int col = x / 14;
                automatic logic [15:0] a = row_addr(row) + 16'(col);
                c   = (chk == 2) ? page[row * 40 + col]
                                 : a2_exp[SHADOW_WORD_BASE + 21'(a[15:1])][{a[0], 4'b0000} +: 8];
                sub = (x % 14) >> 1;
            end
            if (px[x] !== rgb_of(glyph_px(c, y & 7, sub) ? exp_fg : exp_bg)) bad++;
        end
        n_lines  = n_lines + 1;
        n_px_bad = n_px_bad + bad;
        if (bad != 0 && n_px_bad == bad)
            $display("  first bad pixel line: %0d (%0d pixels)", y, bad);
    endtask

    always @(posedge clk) begin
        tick_d <= ps.pixel_clk_en;
        if (hsync) begin
            if ((chk == 1 || chk == 2) && px_line < 9'd192) begin
                if (npx != 560) fail($sformatf("line %0d: %0d active pixels", px_line, npx));
                else check_line(int'(px_line));
            end
            npx     <= 0;
            px_line <= scanline;
        end else if (tick_d && ps.active) begin
            if (npx < 560) px[npx] = {ps.r, ps.g, ps.b};
            npx <= npx + 1;
        end
    end

    // ---------------------------------------------------------------------
    // Stimulus
    // ---------------------------------------------------------------------
    task automatic bus_write(input [15:0] a, input [7:0] d, input bit e1, input int period);
        bus_addr <= a; bus_data <= d; bus_rw_n <= 1'b0; bus_m2b0 <= e1;
        repeat (period / 2) @(posedge clk);
        bus_strobe <= 1'b1;
        @(posedge clk);
        bus_strobe <= 1'b0;
        a2_model(a, d, e1);
        repeat (period - period / 2 - 1) @(posedge clk);
        bus_rw_n <= 1'b1;
    endtask

    task automatic newvideo(input [7:0] d);
        bus_addr <= 16'hC029; bus_data <= d; bus_rw_n <= 1'b0; bus_m2b0 <= 1'b0;
        repeat (BUS_CLKS / 2) @(posedge clk);
        bus_strobe <= 1'b1;
        @(posedge clk);
        bus_strobe <= 1'b0;
        repeat (BUS_CLKS / 2) @(posedge clk);
        bus_rw_n <= 1'b1;
    endtask

    // One XFER write into SPACE 1 from the mirror, one byte per SCLK
    task automatic esp_xfer(input int addr, input int len);
        for (int k = 0; k < len; k++) begin
            repeat (ESP_CLKS - 1) @(posedge clk);
            osd_wa <= 11'(addr + k); osd_wd <= img[addr + k]; osd_we <= 1'b1;
            @(posedge clk);
            osd_we <= 1'b0;
        end
        repeat (2) @(posedge clk);
    endtask

    function automatic int page_addr(input int i);       // main byte of cell i
        page_addr = 2 * int'(row_addr(i / 40) - 16'h0400 + 16'(i % 40));
    endfunction

    // A run of n cells in one row, as fpga_screen.c flush_line sends it
    // (main, aux, ..., main) — or with the last aux byte too (aux = 1)
    task automatic esp_cells(input int i, input int n, input bit aux = 1'b0);
        for (int k = 0; k < n; k++) begin
            img[page_addr(i + k)]     = page[i + k];
            img[page_addr(i + k) + 1] = apage[i + k];
        end
        esp_xfer(page_addr(i), 2 * n - (aux ? 0 : 1));
    endtask

    // The whole page (clear / scroll repaint)
    task automatic esp_page();
        for (int i = 0; i < 960; i++) begin
            img[page_addr(i)]     = page[i];
            img[page_addr(i) + 1] = apage[i];
        end
        esp_xfer(0, 2048);
    endtask

    // xorshift32: $urandom(seed) reseeds on every call (the argument is an
    // input), which returned the same value each time and made every
    // "random" page one repeated character
    logic [31:0] seed = 32'd20261130;
    function automatic [31:0] rnd();
        seed = seed ^ (seed << 13);
        seed = seed ^ (seed >> 17);
        seed = seed ^ (seed << 5);
        return seed;
    endfunction
    task automatic page_random();
        for (int i = 0; i < 960; i++) page[i] = no_flash(8'(rnd()));
    endtask

    task automatic wait_shadow_idle();
        int guard = 0;
        while ((!u_mem.sw_empty_w || hr_pending[2]) && guard < 100_000) begin @(posedge clk); guard++; end
        repeat (40) @(posedge clk);
    endtask

    // One whole frame with the renderer checks; fg/bg/80 are the expected mode
    task automatic frame_check(input int mode, input [3:0] fg, input [3:0] bg, input bit c80, input string what);
        int f0, r0;
        @(posedge clk); while (!vsync) @(posedge clk);      // mode registers latch
        @(posedge clk); while (!vsync) @(posedge clk);
        n_word_bad = 0; n_px_bad = 0; n_lines = 0;
        exp_fg = fg; exp_bg = bg; exp_80 = c80;
        f0 = n_fetch; r0 = n_vid_rd;
        chk = mode;
        @(posedge clk); while (!vsync) @(posedge clk);
        @(posedge clk);
        chk = 0;
        check(n_fetch - f0 == 192 * 21, $sformatf("%s: %0d fetches in the frame (want 4032)", what, n_fetch - f0));
        if (mode == 2 || mode == 3)
            check(n_vid_rd == r0, $sformatf("%s: %0d shadow reads issued (want 0)", what, n_vid_rd - r0));
        else
            check(n_vid_rd - r0 == 192 * 21, $sformatf("%s: %0d shadow reads (want 4032)", what, n_vid_rd - r0));
        if (mode != 3) begin
            check(n_word_bad == 0, $sformatf("%s: %0d fetched words wrong", what, n_word_bad));
            check(n_lines == 192, $sformatf("%s: %0d lines compared", what, n_lines));
            check(n_px_bad == 0, $sformatf("%s: %0d pixels wrong in %0d lines", what, n_px_bad, n_lines));
        end
        $display("  %-38s fetches %0d, shadow reads %0d, lines %0d, bad words %0d, bad pixels %0d",
                 what, n_fetch - f0, n_vid_rd - r0, n_lines, n_word_bad, n_px_bad);
    endtask

    task automatic storm(input int n, input int period);
        for (int i = 0; i < n; i++) begin
            automatic int sel = rnd() % 4;
            automatic logic [15:0] a = (sel < 2) ? 16'h0400 + 16'(rnd() % 2048)
                                                 : 16'h2000 + 16'(rnd() % 16384);
            bus_write(a, no_flash(8'(rnd())), sel[0], period);
        end
    endtask

    // The ESP32 repainting the whole page back to back while esp_bg is set
    // (a separate process rather than fork/join: Verilator 5.034's timing
    // scheduler asserted, m_join, on the forked version of case 9)
    logic   esp_bg = 1'b0, esp_bg_busy = 1'b0;
    integer esp_bg_pages = 0;
    initial forever begin
        @(posedge clk);
        if (esp_bg) begin
            esp_bg_busy = 1'b1;
            page_random();
            esp_page();
            esp_bg_pages = esp_bg_pages + 1;
            esp_bg_busy = 1'b0;
        end
    end

    integer t0, n0, fifo_ctl, rd0;
    initial begin
        for (int i = 0; i < 960; i++) begin page[i] = 8'hA0; apage[i] = 8'hA0; end
        for (int i = 0; i < 2048; i++) begin img[i] = 8'hA0; osd_vram[i] = 8'h00; end
        repeat (10) @(posedge clk);
        rst_n = 1'b1; sys_rst_n = 1'b1;
        wait (hr_init_done);
        repeat (20) @(posedge clk);

        // ---- 1
        $display("case 1: Apple text screen (bank 0)");
        for (int a = 16'h0400; a < 16'h0800; a++)
            bus_write(16'(a), no_flash(8'(a * 7 + 3)), 1'b0, BUS_CLKS);
        wait_shadow_idle();
        check_mem("case 1");

        // ---- 2
        $display("case 2: whole 2 KB page at link rate");
        page_random();
        t0 = cyc;
        esp_page();
        $display("  page in the text RAM %0d clk after the XFER started", cyc - t0);
        check_vram("case 2");

        // ---- 3 / 4 / 5
        $display("case 3: takeover off");
        frame_check(1, 4'd15, 4'd0, 1'b0, "bank 0, Apple text, Apple colours");
        $display("case 4: takeover on");
        osd_en = 1'b1;
        frame_check(2, 4'd15, 4'd2, 1'b0, "bank 1, ESP32 text, 15 on 2");
        $display("case 5: other forced colours");
        osd_fg = 4'd13; osd_bg = 4'd0;
        frame_check(2, 4'd13, 4'd0, 1'b0, "bank 1, 13 on 0");
        osd_fg = 4'd15; osd_bg = 4'd2;

        // ---- 6
        $display("case 6: 80 columns");
        for (int i = 0; i < 960; i++) apage[i] = no_flash(8'(rnd()));
        for (int r = 0; r < 24; r++) esp_cells(r * 40, 40, 1'b1);    // row runs, aux included
        check_vram("case 6");
        osd_col80 = 1'b1;
        frame_check(2, 4'd15, 4'd2, 1'b1, "bank 1, 80 columns");
        osd_col80 = 1'b0;
        frame_check(2, 4'd15, 4'd2, 1'b0, "bank 1, back to 40 columns");

        // ---- 7
        $display("case 7: single characters and partial rows");
        for (int k = 0; k < 40; k++) begin
            automatic int i = rnd() % 960;
            page[i] = no_flash(8'(rnd()));
            esp_cells(i, 1);
        end
        for (int k = 0; k < 6; k++) begin
            automatic int r = rnd() % 24, c = rnd() % 30, n = 1 + rnd() % 10;
            for (int i = 0; i < n; i++) page[r * 40 + c + i] = no_flash(8'(rnd()));
            esp_cells(r * 40 + c, n);
        end
        check_vram("case 7");
        frame_check(2, 4'd15, 4'd2, 1'b0, "bank 1 after small writes");

        // ---- 8
        $display("case 8: SHR on");
        newvideo(8'h80);
        check(a2mem.SHRG_MODE == 1'b1, "SHRG did not set");
        frame_check(2, 4'd15, 4'd2, 1'b0, "bank 1 over an SHR screen");
        osd_en = 1'b0;
        frame_check(3, 4'd15, 4'd0, 1'b0, "bank 0 during SHR (dummies)");
        newvideo(8'h00);
        frame_check(1, 4'd15, 4'd0, 1'b0, "bank 0, Apple text again");
        osd_en = 1'b1;

        // ---- 9
        $display("case 9: slot write storm at 1 MHz, ESP32 repainting, menu up");
        load_on = 1'b1;
        repeat (4 * LINE_CLKS) @(posedge clk);
        stats_clear();
        storm(30000, BUS_CLKS);
        wait_shadow_idle();
        fifo_ctl = fifo_max;
        $display("  %-38s FIFO max %0d/16, drops %0d, shadow write wait max %0d clk",
                 "storm, ESP32 idle", fifo_max, shadow_drop, wait_max[2]);
        check_mem("case 9 control");
        stats_clear();
        n0 = n_p6_wr; rd0 = n_vid_rd;
        esp_bg = 1'b1;                      // background repaints (process below)
        storm(30000, BUS_CLKS);
        esp_bg = 1'b0;
        wait (!esp_bg_busy);
        $display("  ESP32 repainted the page %0d times during the storm", esp_bg_pages);
        check(esp_bg_pages >= 40, "too few repaints overlapped the storm");
        wait_shadow_idle();
        $display("  %-38s FIFO max %0d/16, drops %0d, shadow write wait max %0d clk",
                 "storm + page repaints", fifo_max, shadow_drop, wait_max[2]);
        check(n_p6_wr == n0, "a write was issued on port 6");
        check(n_vid_rd == rd0, $sformatf("%0d shadow reads while the menu was up", n_vid_rd - rd0));
        check(fifo_max <= fifo_ctl + 1, $sformatf("FIFO level %0d with the ESP32 writing against %0d without", fifo_max, fifo_ctl));
        check_mem("case 9");
        check_vram("case 9");
        frame_check(2, 4'd15, 4'd2, 1'b0, "bank 1 after the storm");

        // ---- 10
        $display("case 10: debug reads while the menu is up");
        for (int k = 0; k < 100; k++) begin
            automatic logic [20:0] a = (k[0]) ? SHADOW_WORD_BASE + 21'h200 + 21'(rnd() % 512)
                                              : UNIFIED_BASE + 21'(rnd() % 4096);
            automatic int guard = 0;
            dbg_addr <= a; dbg_go <= 1'b1;
            @(posedge clk);
            dbg_go <= 1'b0;
            @(posedge clk);
            while (dbg_busy && guard < 100_000) begin @(posedge clk); guard++; end
            check(!dbg_busy, "debug read never completed");
            check(dbg_data === u_hr.mem[a], $sformatf("debug read %05x: %08x want %08x", a, dbg_data, u_hr.mem[a]));
            repeat (20 + rnd() % 60) @(posedge clk);
        end
        check(n_dbg_rd == 100, $sformatf("%0d debug reads reached the memory (want 100)", n_dbg_rd));
        load_on = 1'b0;
        frame_check(2, 4'd15, 4'd2, 1'b0, "bank 1 at the end");
        check_mem("case 10");

        $display("totals: slot writes %0d, shadow reads %0d, renderer fetches %0d (bank 0 %0d, bank 1 %0d), bank-1 fetch latency max %0d clk",
                 n_a2_wr, n_vid_rd, n_fetch, n_fetch_b0, n_fetch_b1, lat_max_b1);
        if (errors == 0) $display("OSD_TEXT_BANK PASS (%0d checks)", checks);
        else             $display("OSD_TEXT_BANK FAIL (%0d errors in %0d checks)", errors, checks);
        $finish;
    end

    initial begin
        #20_000_000_000;
        $display("OSD_TEXT_BANK FAIL (timeout)");
        $finish;
    end
endmodule
