// A2MEGA - IIgs CPU socket accelerator: the keyboard-injection queue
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
// Description
// -----------
// Keys typed on the card's console, queued for the accelerator (gs_accel's
// kbd_* port): the ESP32 pushes a byte at a time through the OSPI connector's
// window (esp32_ospi_connector, indices 56/57), this module offers them to the
// accelerator one at a time, and the accelerator takes each when the core
// clears the keyboard strobe ($C010).
//
// Two clocks.  The queue is in the connector's (clk): push_i, flush_i and the
// status are its.  The offer crosses to the accelerator's clock as a level with
// its byte held still (head_v_o / head_d_o: the byte is loaded a clk before the
// level rises and does not move while it is high; gs_accel synchronises the
// level with two flops and reads the byte only while it is high), and the take
// comes back as a toggle (ack_tgl_i, synchronised here).  After a take the
// offer is dropped for a few clks before the next key is offered, so the
// accelerator sees it drop - that is what releases its "taken" state.
//
// A flush empties the queue and withdraws the offer.  An ack for a key the
// flush withdrew (the core took it in the same moment) moves nothing.
//
module gs_kbd_inject #(
    parameter int AW = 4                          // 2^AW entries
) (
    input  logic          clk,
    input  logic          rst_n,
    input  logic          push_i,                 // one clk: queue push_d_i (ignored when full)
    input  logic [7:0]    push_d_i,
    input  logic          flush_i,                // one clk: empty the queue
    output logic [AW:0]   count_o,                // keys queued, the offered one included
    output logic          full_o,
    // to the accelerator's clock
    output logic          head_v_o,               // a key is offered ...
    output logic [7:0]    head_d_o,               // ... this one (still while head_v_o is high)
    input  logic          ack_tgl_i               // toggles (in the accelerator's clock) when the offered key was taken
);
    logic [7:0]  mem [0:(1<<AW)-1];
    logic [AW:0] wp, rp;
    logic [1:0]  ack_s;
    logic        ack_q, ld;
    logic [1:0]  gap;

    wire empty = (wp == rp);
    wire pop   = (ack_s[1] ^ ack_q);
    assign count_o = wp - rp;
    assign full_o  = (count_o == (AW+1)'(1 << AW));

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            wp <= '0; rp <= '0; ack_s <= '0; ack_q <= 1'b0; ld <= 1'b0; gap <= '0;
            head_v_o <= 1'b0; head_d_o <= '0;
        end else begin
            ack_s <= {ack_s[0], ack_tgl_i};
            ack_q <= ack_s[1];
            if (flush_i) begin
                if (pop && !empty) begin rp <= rp + 1'b1; wp <= rp + 1'b1; end   // (a take in the same clk: the key was the core's)
                else                     wp <= rp;
                head_v_o <= 1'b0; ld <= 1'b0; gap <= 2'd3;
            end else begin
                if (push_i && !full_o) begin
                    mem[wp[AW-1:0]] <= push_d_i;
                    wp <= wp + 1'b1;
                end
                if (pop) begin
                    if (!empty) rp <= rp + 1'b1;
                    head_v_o <= 1'b0; ld <= 1'b0; gap <= 2'd3;
                end else if (gap != 2'd0) begin
                    gap <= gap - 2'd1;
                end else if (!head_v_o && !ld && !empty) begin
                    head_d_o <= mem[rp[AW-1:0]];
                    ld <= 1'b1;
                end else if (ld) begin
                    head_v_o <= 1'b1;
                    ld <= 1'b0;
                end
            end
        end
    end
endmodule
