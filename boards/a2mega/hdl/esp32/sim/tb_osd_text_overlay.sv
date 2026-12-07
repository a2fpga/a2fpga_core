//
// osd_text_overlay (DDR3 a2mega cores, a2p25) reading the OSD text page in
// Apple II text page 1 layout: byte {A[9:0], aux} for Apple address
// $0400 + A, main byte even. The page is filled with random screen codes and
// the aux bytes (and the screen holes) with other random bytes the overlay
// must never show; one frame is rendered at the legacy 480p geometry
// (H_REP = V_REP = 2) and the 560 x 384 text window must match the expected
// glyphs exactly at one offset of the raster (the module's pipeline delay).
//
// Run: boards/a2mega/hdl/esp32/sim/run_osd_text_bank_sim.sh overlay
//
`timescale 1ns / 1ps

module tb_osd_text_overlay;
    localparam W = 800, H = 525;                 // raster
    localparam XO = 80, YO = 48;                 // X_OFFSET / Y_OFFSET

    logic clk = 1'b0;
    always #18.5 clk = ~clk;
    logic rst_n = 1'b0;

    logic [11:0] sx = 12'd0;
    logic [10:0] sy = 11'd0;
    wire  [10:0] ra;
    reg   [7:0]  rq;
    wire  [7:0]  r, g, b;

    reg   [7:0]  vram [0:2047];
    always @(posedge clk) rq <= vram[ra];        // the connector's port B

    osd_text_overlay #(.X_OFFSET(XO), .Y_OFFSET(YO), .H_REP(2), .V_REP(2)) dut (
        .clk_i (clk), .reset_n (rst_n), .enable_i (1'b1),
        .screen_x_i (sx), .screen_y_i (sy),
        .vram_addr_o (ra), .vram_data_i (rq),
        .r_i (8'h12), .g_i (8'h34), .b_i (8'h56),
        .r_o (r), .g_o (g), .b_o (b)
    );

    always @(posedge clk) begin
        if (sx == W - 1) begin
            sx <= 12'd0;
            sy <= (sy == H - 1) ? 11'd0 : sy + 11'd1;
        end else
            sx <= sx + 12'd1;
    end

    // VRAM_PIPE equivalence at the Apple-scale cell width (H_REP = 6): a
    // piped and an unpiped overlay on their own wide raster, same page, must
    // drive the same pixel on every cycle.
    localparam W2 = 2000, H2 = 450;
    logic [11:0] sx2 = 12'd0;
    logic [10:0] sy2 = 11'd0;
    always @(posedge clk) begin
        if (sx2 == W2 - 1) begin
            sx2 <= 12'd0;
            sy2 <= (sy2 == H2 - 1) ? 11'd0 : sy2 + 11'd1;
        end else
            sx2 <= sx2 + 12'd1;
    end
    wire [10:0] ra_d, ra_p;
    reg  [7:0]  rq_d, rq_p;
    wire [7:0]  r_d, g_d, b_d, r_p, g_p, b_p;
    // the piped instance reads through the connector's OSD_RD_PIPE = 1 port:
    // address register, RAM read, output register
    reg  [10:0] ra_p_q;
    reg  [7:0]  rq_p_raw;
    always @(posedge clk) begin
        rq_d <= vram[ra_d];
        ra_p_q <= ra_p; rq_p_raw <= vram[ra_p_q]; rq_p <= rq_p_raw;
    end
    osd_text_overlay #(.X_OFFSET(120), .Y_OFFSET(YO), .H_REP(6), .V_REP(2), .VRAM_PIPE(0)) dut_direct (
        .clk_i (clk), .reset_n (rst_n), .enable_i (1'b1),
        .screen_x_i (sx2), .screen_y_i (sy2),
        .vram_addr_o (ra_d), .vram_data_i (rq_d),
        .r_i (8'h12), .g_i (8'h34), .b_i (8'h56),
        .r_o (r_d), .g_o (g_d), .b_o (b_d)
    );
    osd_text_overlay #(.X_OFFSET(120), .Y_OFFSET(YO), .H_REP(6), .V_REP(2), .VRAM_PIPE(1), .VRAM_LATENCY(3)) dut_piped (
        .clk_i (clk), .reset_n (rst_n), .enable_i (1'b1),
        .screen_x_i (sx2), .screen_y_i (sy2),
        .vram_addr_o (ra_p), .vram_data_i (rq_p),
        .r_i (8'h12), .g_i (8'h34), .b_i (8'h56),
        .r_o (r_p), .g_o (g_p), .b_o (b_p)
    );
    integer pipe_cycles = 0, pipe_white = 0, pipe_diff = 0;
    always @(posedge clk) if (rst_n) begin
        pipe_cycles <= pipe_cycles + 1;
        if (r_d == 8'hFF) pipe_white <= pipe_white + 1;
        if ({r_d, g_d, b_d} !== {r_p, g_p, b_p}) pipe_diff <= pipe_diff + 1;
    end

    bit [7:0] page [0:959];
    bit [7:0] rom  [0:4095];
    initial $readmemh("video.hex", rom);

    function automatic bit glyph_px(input [7:0] c, input int line, input int sub);
        logic [7:0] gl = ~rom[{1'b0, c[7], c[6] & c[7], c[5:0], 3'(line)}];
        glyph_px = gl[sub];
    endfunction

    // captured frame: 1 = white, 0 = black, anything else is an error
    bit     img [0:H-1][0:W-1];
    integer other = 0;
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
    integer errors = 0;

    initial begin
        for (int i = 0; i < 2048; i++) vram[i] = 8'(rnd());          // aux + holes: garbage
        for (int i = 0; i < 960; i++) begin
            automatic int y = i / 40, x = i % 40;
            automatic int a = (y & 7) * 128 + (y >> 3) * 40 + x;
            automatic logic [7:0] c = 8'(rnd());
            if (c[7:6] == 2'b01) c[7] = 1'b1;                               // no flashing codes
            page[i] = c;
            vram[2 * a] = c;
        end
        repeat (5) @(posedge clk);
        rst_n = 1'b1;
        // two frames: the trackers lock on the first
        repeat (2 * W * H) @(posedge clk);
        for (int f = 0; f < W * H; f++) begin
            @(posedge clk);
            // r_o at this edge belongs to the raster position of some cycles
            // earlier; store it at the current position, the search below
            // finds the delay
            if (r == 8'hFF && g == 8'hFF && b == 8'hFF)      img[sy][sx] = 1'b1;
            else if (r == 8'h00 && g == 8'h00 && b == 8'h00) img[sy][sx] = 1'b0;
            else if (sy >= YO && sy < YO + 384 && sx >= XO + 8 && sx < XO + 560)
                other++;
        end
        begin
            automatic int best = -1, best_bad = 1 << 30, best_dy = 0;
            for (int dy = 0; dy <= 1; dy++)
                for (int dx = 0; dx <= 12; dx++) begin
                    automatic int bad = 0;
                    for (int py = 0; py < 384 && bad < best_bad; py++)
                        for (int px = 0; px < 560; px++) begin
                            automatic int y = YO + py + dy, x = XO + px + dx;
                            automatic int col = px / 14, row = py / 16;
                            if (y >= H) continue;
                            if (img[y][x] != glyph_px(page[row * 40 + col], (py % 16) / 2, (px % 14) / 2)) bad++;
                        end
                    if (bad < best_bad) begin best_bad = bad; best = dx; best_dy = dy; end
                end
            $display("best alignment: +%0d px, +%0d line: %0d wrong pixels of 215040", best, best_dy, best_bad);
            if (best_bad != 0) errors++;
        end
        if (other != 0) begin $display("%0d pixels inside the window neither white nor black", other); errors++; end
        $display("VRAM_PIPE equivalence: %0d differing cycles of %0d (%0d white)", pipe_diff, pipe_cycles, pipe_white);
        if (pipe_diff != 0 || pipe_cycles < W2 * H2 || pipe_white < 100000) errors++;
        if (errors == 0) $display("OSD_TEXT_OVERLAY PASS");
        else             $display("OSD_TEXT_OVERLAY FAIL");
        $finish;
    end
endmodule
