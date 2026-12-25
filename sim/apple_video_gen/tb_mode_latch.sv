// apple_video_gen: a scanline must be fetched from the memory that matches the mode it
// is rendered in, and (MODE_LATCH_PER_LINE = 1) a soft switch flipped mid-frame must take
// effect on the next scanline.
//
// Stimulus mimics scan_timer: vsync is the same cycle as the hsync of scanline 0.
//   frames 1-4: TEXT flips at the start of VBL (as Total Replay's Home does)
//   frames 5-8: split screen, HGR from line 96, back to TEXT at line 200
// PER_LINE=0 runs the once-per-frame latch against the same stimulus (consistency only).
`timescale 1ns/1ps
module tb_mode_latch #(parameter bit PER_LINE = 1);
    localparam LINE_CYCLES = 1300;   // >= 2 * 564 pixel ticks at GAP_CYCLES = 2
    localparam LINES = 262;

    reg clk = 0; always #5 clk = ~clk;
    reg reset_n = 0;

    a2mem_if mem_if();
    video_control_if vc_if();
    pixel_stream_if ps();

    wire [15:0] vaddr; wire vbank, vrd;

    apple_video_gen #(.MODE_LATCH_PER_LINE(PER_LINE)) dut (
        .clk_i(clk), .reset_n_i(reset_n),
        .a2mem_if(mem_if), .video_control_if(vc_if), .sw_gs_i(1'b0),
        .pixel_stream(ps),
        .video_address_o(vaddr), .video_bank_o(vbank), .video_rd_o(vrd),
        .video_data_i(32'h0), .video_ready_i(1'b1)
    );

    integer cyc = 0, line = 256, frame = 0, errors = 0, reads0 = 0, frames_checked = 0;
    integer late = 0, split_hgr = 0, split_text = 0;
    reg line_text = 1;   // TEXT as the Apple had it when the current line started
    reg gap = 0;

    initial begin
        vc_if.enable = 0;
        mem_if.TEXT_MODE = 1; mem_if.MIXED_MODE = 0; mem_if.PAGE2 = 0; mem_if.HIRES_MODE = 1;
        mem_if.AN3 = 1; mem_if.STORE80 = 0; mem_if.COL80 = 0; mem_if.ALTCHAR = 0;
        mem_if.TEXT_COLOR = 4'hF; mem_if.BACKGROUND_COLOR = 0;
        mem_if.MONOCHROME_MODE = 0; mem_if.MONOCHROME_DHIRES_MODE = 0; mem_if.SHRG_MODE = 0;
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
        if (cyc == LINE_CYCLES - 1) line_text <= mem_if.TEXT_MODE;

        // Apple-side mode flips
        if (frame < 5) begin
            if (line == 192 && cyc == 10 && frame[0]) mem_if.TEXT_MODE <= ~mem_if.TEXT_MODE;
        end else begin
            if (line == 95  && cyc == 700) mem_if.TEXT_MODE <= 0;
            if (line == 200 && cyc == 10)  mem_if.TEXT_MODE <= 1;
        end

        if (line < 192 && vrd) begin
            if (line == 0) reads0 <= reads0 + 1;
            if (dut.text_mode_r ? (vaddr[15:10] != 6'b000001) : (vaddr[15:13] != 3'b001)) begin
                errors <= errors + 1;
                if (errors < 4)
                    $display("FAIL frame %0d line %0d: rendered as %s but fetched $%04x",
                             frame, line, dut.text_mode_r ? "TEXT" : "HGR", vaddr);
            end
            if (PER_LINE && dut.text_mode_r != line_text) begin
                late <= late + 1;
                if (late < 4)
                    $display("FAIL frame %0d line %0d: Apple had TEXT=%0d at line start, rendered TEXT=%0d",
                             frame, line, line_text, dut.text_mode_r);
            end
            if (frame >= 6) begin
                if (dut.text_mode_r) split_text <= split_text + 1; else split_hgr <= split_hgr + 1;
            end
        end
        if (line == 1 && cyc == 0) frames_checked <= frames_checked + 1;

        if (frame == 9) begin
            if (reads0 == 0) begin $display("FAIL: no scanline-0 reads seen"); $fatal; end
            if (errors) begin $display("FAIL: %0d fetches from the wrong mode's memory", errors); $fatal; end
            if (late) begin $display("FAIL: %0d fetches on lines rendered in a stale mode", late); $fatal; end
            if (PER_LINE && (split_hgr == 0 || split_text == 0)) begin
                $display("FAIL: split screen not rendered (text %0d, hgr %0d)", split_text, split_hgr); $fatal;
            end
            $display("PASS (PER_LINE=%0d): %0d frames; split frames fetched %0d text / %0d hgr chunks",
                     PER_LINE, frames_checked, split_text, split_hgr);
            $finish;
        end
    end
endmodule
