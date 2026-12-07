//
// OSD text bank mux — answers the Apple II renderer's video-bank-1 fetches
// from the OSD text page RAM, everything else from the shadow memory.
//
// (c) 2026 Ed Anuff <ed@a2fpga.com>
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
// The a2fpga OSD is the video-bank mechanism: with video_control_if.enable
// the shared renderer (apple_video_gen) fetches text from video bank 1 with
// forced modes. On the a2mega PSRAM-spine cores bank 1 is not in the shadow
// memory: it is the OSD text page RAM inside esp32_ospi_connector (XFER
// SPACE 1), which the ESP32 writes in Apple II text page 1 layout, byte
// address {A[9:0], aux} for Apple address $0400 + A. This module sits on the
// renderer's fetch interface:
//
//   - bank 0: passed to apple_memory unchanged (which then only ever sees
//     bank 0, so its text read stays in the Apple's own page);
//   - bank 1: never reaches the memory. The four bytes of the word (main A,
//     aux A, main A+1, aux A+1 at RAM byte address {A[9:1], 2'b00} + k, A =
//     the Apple text address within page 1) are read in turn and returned in
//     the shadow's lane order {aux A+1, main A+1, aux A, main A} — what the
//     40- and 80-column renderers expect.
//
// Contract with apple_video_gen: at most one fetch outstanding; ready is a
// one-cycle pulse; the data must stay valid after the pulse until the next
// fetch (the renderer samples it the cycle after ready). A bank-1 fetch
// takes six cycles; a shadow fetch takes twenty or more.
//
// Bank 1 is text page 1 only: a bank-1 fetch of any other address returns
// the page byte at the same offset (the forced modes are text, page 1).
//
module osd_text_bank_mux (
    input  wire        clk,
    input  wire        rst_n,

    // Renderer side
    input  wire [15:0] gen_addr_i,
    input  wire        gen_bank_i,
    input  wire        gen_rd_i,
    output wire [31:0] gen_data_o,
    output wire        gen_ready_o,

    // Shadow memory side (apple_memory video port, bank 0 only)
    output wire        mem_rd_o,
    input  wire [31:0] mem_data_i,
    input  wire        mem_ready_i,

    // OSD text page RAM read port (registered read on clk)
    output reg  [10:0] vram_addr_o,
    input  wire [7:0]  vram_data_i
);

    reg        sel_r;          // the outstanding / last fetch is bank 1
    reg  [2:0] issue_r;        // addresses still to present (4..0)
    reg  [1:0] lane_d1_r, lane_d2_r;
    reg        valid_d1_r, valid_d2_r;
    reg [31:0] word_r;
    reg        ready_r;

    assign mem_rd_o    = gen_rd_i && !gen_bank_i;
    assign gen_data_o  = sel_r ? word_r  : mem_data_i;
    assign gen_ready_o = sel_r ? ready_r : mem_ready_i;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            sel_r       <= 1'b0;
            issue_r     <= 3'd0;
            lane_d1_r   <= 2'd0;
            lane_d2_r   <= 2'd0;
            valid_d1_r  <= 1'b0;
            valid_d2_r  <= 1'b0;
            vram_addr_o <= 11'd0;
            word_r      <= 32'd0;
            ready_r     <= 1'b0;
        end else begin
            ready_r <= 1'b0;

            // Address presented at edge n is read by the RAM at n+1 and
            // captured here at n+2: lane tags follow two stages behind
            valid_d1_r <= 1'b0;
            if (gen_rd_i) begin
                sel_r <= gen_bank_i;
                if (gen_bank_i) begin
                    vram_addr_o <= {gen_addr_i[9:1], 2'b00};
                    lane_d1_r   <= 2'd0;
                    valid_d1_r  <= 1'b1;
                    issue_r     <= 3'd3;
                end
            end else if (issue_r != 3'd0) begin
                vram_addr_o <= vram_addr_o + 11'd1;
                lane_d1_r   <= vram_addr_o[1:0] + 2'd1;
                valid_d1_r  <= 1'b1;
                issue_r     <= issue_r - 3'd1;
            end

            valid_d2_r <= valid_d1_r;
            lane_d2_r  <= lane_d1_r;
            if (valid_d2_r) begin
                word_r[lane_d2_r*8 +: 8] <= vram_data_i;
                if (lane_d2_r == 2'd3)
                    ready_r <= 1'b1;
            end
        end
    end

endmodule
