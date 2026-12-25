// vgc_gen: the first frame after SHR is switched on must render scanline 0.
//
// Stimulus mimics scan_timer (vsync is the same cycle as scanline 0's hsync) and the
// board's output mux (use_vgc latched from the SHR switch at vsync). SHR is toggled
// during vertical blanking every other frame. In every frame the mux gives to this
// generator, line 0 must produce as many active pixels as line 1.
`timescale 1ns/1ps
module tb_shr_line0;
    localparam LINE_CYCLES = 3432;   // 63.5 us at 54 MHz
    localparam LINES = 262;

    reg clk = 0; always #5 clk = ~clk;
    reg reset_n = 0;

    a2mem_if mem_if();
    video_control_if vc_if();
    pixel_stream_if ps();

    wire vactive, vrd; wire [12:0] vaddr; wire [7:0] dbg_missed, dbg_starved;

    vgc_gen dut (
        .clk_i(clk), .reset_n_i(reset_n),
        .a2mem_if(mem_if), .video_control_if(vc_if),
        .pixel_stream(ps),
        .vgc_active_o(vactive), .vgc_address_o(vaddr), .vgc_rd_o(vrd),
        .vgc_data_i(32'h0), .vgc_ready_i(1'b1),
        .dbg_missed_hsync_o(dbg_missed), .dbg_starved_o(dbg_starved)
    );

    integer cyc = 0, line = 256, frame = 0, errors = 0, shr_frames = 0;
    integer pix0 = 0, pix1 = 0, last_pix = 0;
    reg gap = 0;
    reg use_vgc = 0;     // the board mux

    initial begin
        vc_if.enable = 0;
        mem_if.SHRG_MODE = 0;
        ps.hsync = 0; ps.vsync = 0; ps.scanline = 9'd256; ps.pixel_clk_en = 0;
        repeat (4) @(posedge clk);
        reset_n = 1;
    end

    always @(posedge clk) if (reset_n) begin
        ps.hsync <= 0; ps.vsync <= 0;
        gap <= ~gap; ps.pixel_clk_en <= gap;
        cyc <= cyc + 1;
        if (cyc == LINE_CYCLES - 1) begin
            cyc <= 0; gap <= 0;
            ps.hsync <= 1;
            if (line == LINES - 1) begin
                line <= 0; ps.scanline <= 0; ps.vsync <= 1; frame <= frame + 1;
            end else begin
                line <= line + 1; ps.scanline <= 9'(line + 1);
            end
        end
        if (ps.vsync) begin use_vgc <= mem_if.SHRG_MODE; pix0 <= 0; pix1 <= 0; end

        // Apple-side SHR toggle in vertical blanking, every other frame
        if (line == 210 && cyc == 10 && frame[0]) mem_if.SHRG_MODE <= ~mem_if.SHRG_MODE;

        if (ps.active && ps.pixel_clk_en) begin
            if (line == 0) pix0 <= pix0 + 1;
            if (line == 1) pix1 <= pix1 + 1;
        end

        if (line == 2 && cyc == 0 && use_vgc) begin
            shr_frames <= shr_frames + 1; last_pix <= pix0;
            if (pix1 == 0 || pix0 != pix1) begin
                errors <= errors + 1;
                $display("FAIL frame %0d: SHR frame rendered %0d active pixels on line 0, %0d on line 1",
                         frame, pix0, pix1);
            end
        end

        if (frame == 9) begin
            if (shr_frames == 0) begin $display("FAIL: no SHR frames seen"); $fatal; end
            if (errors) begin $display("FAIL: %0d SHR frames with line 0 not rendered", errors); $fatal; end
            $display("PASS: %0d SHR frames, line 0 rendered in every one (%0d active pixels)", shr_frames, last_pix);
            $finish;
        end
    end
endmodule
