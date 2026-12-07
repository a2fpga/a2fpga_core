// slot_capture_check - score the accelerator's socket writes against what the slot capture SAW.
//
// Both ends live in this FPGA. The accelerator (clk_gs) puts a posted write (a shadowed bank-00/01
// store the FPI forwards into E0/E1) or a direct E0/E1 write on the IIgs socket; the FPI drives it
// on the slot bus as a Mega II cycle; apple_bus samples that cycle (address, R/W and /M2SEL at
// ADDR_COUNT, M2B0 at its latch, /M2SEL, M2B0 and the data pins at DATA_COUNT). So for every such
// write the card knows what the slot must show: R/W low, that address, /M2SEL low, M2B0 = the
// bank bit, that byte. The writes are queued here at their PHI2 fall (through an async FIFO) and
// every slot cycle apple_bus reports is held against the queue's head (and the entry behind it, so
// a write that never shows does not desynchronise the queue): the first write cycle with the
// head's address is that write's slot cycle - the idle slow cycles that echo the last address
// come after it and carry no /M2SEL - and it is classified from the samples alone:
//   SEEN_OK        /M2SEL low at the address sample, M2B0 as expected, data as posted
//   M2SEL_EARLY    a write cycle with the address and /M2SEL high at the address sample: NOT the write's
//                  slot cycle but the FPI's always-on slow-bus buffers showing the socket's address before
//                  the Mega II cycle (Krue); counted, the entry is KEPT (2026-12-05 12:00: until then such a
//                  sighting was M2SEL_MISSED and popped the entry, 7-8 % of all writes, which the clean
//                  desktop said were captured later)
//   M2SEL_MISSED   the write was sighted unselected and then never with /M2SEL low: the next write's cycle
//                  or the timeout pops it (a true miss: the card never qualified it)
//   M2B0_WRONG     /M2SEL fine, the latched M2B0 is not the expected bank bit (the dashes' shape:
//                  a bank-01 write read as E0 is dropped, since bank 00 has nothing at $6000-$9FFF)
//   DATA_WRONG     /M2SEL and M2B0 fine, the data pins at the data sample are not the posted byte
//   NOT_SEEN       no write cycle with the address at all within TIMEOUT_CLKS (the FPI never put it
//                  on the bus, or the card's address sample missed it; the next write's cycle or the
//                  timeout pops it)
// The first fault of any kind pulses tl_trig_o (unused since the timeline rows were cut for size, 12-03)
// and the first two faults are held with the slot-cycle stamp, the samples as taken, and the class of the socket cycle
// before the write (Ed's socket-side hypothesis). 2026-12-03, replacing the capture-side matcher:
// this names the failing SAMPLE instead of inferring it from what apple_memory decoded.
module slot_capture_check #(
    parameter int TIMEOUT_CLKS = 432,         // 8 us at 54 MHz: no slot cycle with the address for that long = not seen
    parameter int HC_MIN_CLKS  = 44           // the bus cycle a NOT_SEEN record shows: the first reported this long (~810 ns, a slot
                                              // cycle's data sample) after the head arrived - a report sooner is the PREVIOUS cycle's
) (
    // socket side (clk_gs)
    input  wire        clk_gs,
    input  wire        rst_gs_n,
    input  wire        sock_wr_evt_i,        // one clk: a write cycle ended on the socket
    input  wire        sock_wr_pw_i,         // it was the broker's posted write (else a direct write)
    input  wire [23:0] sock_wr_addr_i,
    input  wire [7:0]  sock_wr_data_i,
    input  wire [2:0]  sock_wr_prev_i,       // {class[1:0], bank0} of the socket cycle before it (gs_accel)
    input  wire        rec_all_i,            // 1: the fault records take any write; 0: posted writes only (the dashes' kind)
    input  wire        rec_ns_i,             // 1: the fault records take NOT_SEEN / M2SEL_MISSED faults only (on the board the posted $07F8 writes at the
                                             // prompt, M2SEL_MISSED, filled both records before the transition began, 2026-12-05 00:10)
    // slot side (clk_logic): the cycle as apple_bus sampled it
    input  wire        clk,
    input  wire        rst_n,
    input  wire        clr_i,                // window-58 clear: counters, records, trigger
    input  wire        cyc_evt_i,
    input  wire [15:0] cyc_addr_i,
    input  wire        cyc_wr_i,
    input  wire        cyc_m2sel_n_a_i,
    input  wire        cyc_m2sel_n_d_i,
    input  wire        cyc_m2b0_q_i,
    input  wire        cyc_m2b0_d_i,
    input  wire [7:0]  cyc_data_i,
    input  wire [15:0] stamp_i,              // apple_bus's PH1-rise counter: the records' time stamp
    output reg  [23:0] ok_cnt_o,
    output reg  [23:0] m2sel_missed_cnt_o,
    output reg  [23:0] m2sel_early_cnt_o,    // unselected sightings of a queued write (the entry kept; window bytes 40-42, M2SEL_LATE before 12-05)
    output reg  [23:0] m2b0_wrong_cnt_o,
    output reg  [23:0] data_wrong_cnt_o,
    output reg  [23:0] not_seen_cnt_o,
    output reg  [23:0] echo_cnt_o,           // write cycles repeating the last scored address with /M2SEL high (idle slow cycles)
    // the first 4 faults after a clear, 64 bits each:
    // {samples {m2sel_n_a, m2sel_n_d, m2b0_q, m2b0_d, 0000}, sampled data, stamp[15:0],
    //  flags {valid, class[2:0] (1 M2SEL_MISSED, 2 M2B0_WRONG, 3 DATA_WRONG, 4 NOT_SEEN), e1, prev[2:0]}, posted data, addr}
    // (1 and 4 have no slot cycle of their own: their record carries the bus cycle in the write's place, as NOT_SEEN's)
    output reg  [127:0] fault_rec_o,
    output reg  [3:0]   fault_n_o,           // records held (0-2)
    output reg  [15:0]  first_ok_stamp_o,    // the stamp of the first SEEN_OK after a clear (0xFFFF = none yet)
    output reg  [63:0]  ok_prev_o,           // SEEN_OK by the predecessor's class, 16 bits each: {posted, sync write, sync read, park}
    output reg         tl_trig_o,            // one clk at the first fault after a clear
    output wire [3:0]  fifo_level_o
);
    // ---- socket -> slot: a 16-deep async FIFO (gray pointers, two-flop synchronisers), registered push
    localparam int W = 3 + 1 + 1 + 1 + 16 + 8;   // {prev, posted, E bank, e1 side, addr, data}
    wire        in_range_w = (sock_wr_addr_i[15:10] inside {6'b000001, 6'b000010}) ||      // $0400-$0BFF
                             (sock_wr_addr_i[15:13] inside {3'b001, 3'b010, 3'b011, 3'b100}); // $2000-$9FFF
    wire        bank01_w   = sock_wr_addr_i[23:17] == 7'h00;    // banks 00/01
    wire        banke_w    = sock_wr_addr_i[23:17] == 7'h70;    // banks E0/E1
    wire        push_w     = sock_wr_evt_i && in_range_w && ((sock_wr_pw_i && bank01_w) || (!sock_wr_pw_i && banke_w));
    wire [W-1:0] push_d_w  = {sock_wr_prev_i, sock_wr_pw_i, banke_w, sock_wr_addr_i[16], sock_wr_addr_i[15:0], sock_wr_data_i};

    reg [W-1:0] mem [0:15];
    reg [4:0]   wptr_g = 5'd0, wptr_b = 5'd0;
    reg [4:0]   rptr_g = 5'd0, rptr_b = 5'd0;
    reg [4:0]   wptr_g_s0 = 5'd0, wptr_g_s1 = 5'd0;
    reg [4:0]   rptr_g_s0 = 5'd0, rptr_g_s1 = 5'd0;
    function automatic [4:0] bin2gray(input [4:0] b); bin2gray = b ^ (b >> 1); endfunction
    function automatic [4:0] gray2bin(input [4:0] g); gray2bin = g ^ (g >> 1) ^ (g >> 2) ^ (g >> 3) ^ (g >> 4); endfunction
    wire [4:0] rptr_b_gs_w = gray2bin(rptr_g_s1);
    wire       full_w      = (wptr_b[3:0] == rptr_b_gs_w[3:0]) && (wptr_b[4] != rptr_b_gs_w[4]);
    reg          push_q = 1'b0;
    reg [W-1:0]  push_d_q = '0;
    always @(posedge clk_gs or negedge rst_gs_n) begin
        if (!rst_gs_n) begin
            wptr_b <= 5'd0; wptr_g <= 5'd0; rptr_g_s0 <= 5'd0; rptr_g_s1 <= 5'd0; push_q <= 1'b0; push_d_q <= '0;
        end else begin
            rptr_g_s0 <= rptr_g; rptr_g_s1 <= rptr_g_s0;
            push_q   <= push_w && !full_w;
            push_d_q <= push_d_w;
            if (push_q) begin
                mem[wptr_b[3:0]] <= push_d_q;
                wptr_b <= wptr_b + 5'd1;
                wptr_g <= bin2gray(wptr_b + 5'd1);
            end
        end
    end
    wire [4:0] wptr_b_lg_w = gray2bin(wptr_g_s1);
    wire       empty_w     = (wptr_b_lg_w == rptr_b);
    wire [3:0] level_w     = wptr_b_lg_w[3:0] - rptr_b[3:0];
    wire       two_w       = level_w >= 4'd2;
    assign fifo_level_o = level_w;
    reg  [15:0]  seen_r;                     // per slot: the entry was sighted unselected (set on the sighting, cleared at its pop)
    wire [3:0]   next_i_w = rptr_b[3:0] + 4'd1;
    wire [W-1:0] head_w = mem[rptr_b[3:0]];
    wire [W-1:0] next_w = mem[rptr_b[3:0] + 4'd1];
    wire [2:0]   head_prev_w = head_w[W-1:W-3];
    wire         head_pw_w   = head_w[W-4];
    wire         head_eb_w   = head_w[W-5];
    wire         head_e1_w   = head_w[W-6];
    wire [15:0]  head_a_w    = head_w[23:8];
    wire [7:0]   head_d_w    = head_w[7:0];
    wire [2:0]   next_prev_w = next_w[W-1:W-3];
    wire         next_pw_w   = next_w[W-4];
    wire         next_eb_w   = next_w[W-5];
    wire         next_e1_w   = next_w[W-6];
    wire [15:0]  next_a_w    = next_w[23:8];
    wire [7:0]   next_d_w    = next_w[7:0];

    // ---- the scoreboard (clk): the slot cycle is held for a clk, the decision registered, the pop a clk later
    reg        cyc_q;                  // a write cycle waits to be scored
    reg [15:0] cyc_a_q;
    reg [7:0]  cyc_d_q;
    reg [3:0]  cyc_s_q;                // {m2sel_n_a, m2sel_n_d, m2b0_q, m2b0_d}
    reg [15:0] last_a_r;               // the last scored address (echo detection)
    reg [9:0]  age_r;
    reg        pop_r, pop2_r;          // pop the head / pop two
    // the head's cycle as the bus showed it: the first slot cycle (write or read) reported after the head
    // arrived; a NOT_SEEN record carries it in place of the samples/stamp (Ed's question 2026-12-04)
    reg        hc_v;
    reg [15:0] hc_a;
    reg        hc_wr;
    reg [3:0]  hc_s;
    reg [7:0]  hc_d;
    reg        rec_we_q;
    reg        rec_idx_q;
    reg [63:0] rec_d_q;
    reg [3:0]  op_inc_q;
    wire hit_head_w = cyc_q && !empty_w && (cyc_a_q == head_a_w);
    wire hit_next_w = cyc_q && two_w && !hit_head_w && (cyc_a_q == next_a_w);
    // the class of a scored write from its samples: 0 ok, 1 m2sel missed, 2 m2b0 wrong, 3 data wrong
    function automatic [2:0] score(input e1, input [7:0] d);
        if (cyc_s_q[3])                 score = 3'd1;
        else if (cyc_s_q[1] != e1)      score = 3'd2;
        else if (cyc_d_q != d)          score = 3'd3;
        else                            score = 3'd0;
    endfunction
    // record: {samples[4], posted, E bank, 00, sampled data, stamp, valid, class[3], e1, prev[3], posted data, addr}
    // NOT_SEEN (no cycle of its own): {bus cycle's samples[4], posted, E bank, bus cycle was a write, bus cycle
    //   valid, bus cycle's data, bus cycle's ADDRESS (in the stamp field), valid, 4, e1, prev[3], posted data, addr}
    function automatic [63:0] rec(input [2:0] cls, input has_cyc, input pw, input eb, input e1, input [2:0] prev, input [7:0] d, input [15:0] a);
        if (has_cyc) rec = {cyc_s_q, pw, eb, 2'b0, cyc_d_q, stamp_i, 1'b1, cls, e1, prev, d, a};
        else         rec = {hc_s & {4{hc_v}}, pw, eb, hc_wr & hc_v, hc_v, hc_d & {8{hc_v}}, hc_v ? hc_a : stamp_i, 1'b1, cls, e1, prev, d, a};
    endfunction
    task automatic fault(input [2:0] cls, input has_cyc, input pw, input eb, input e1, input [2:0] prev, input [7:0] d, input [15:0] a);
        if ((pw || rec_all_i) && (!rec_ns_i || cls == 3'd4 || cls == 3'd1)) begin
            if (fault_n_o == 4'd0) tl_trig_o <= 1'b1;
            if (fault_n_o < 4'd2) begin
                rec_we_q <= 1'b1; rec_idx_q <= fault_n_o[0]; rec_d_q <= rec(cls, has_cyc, pw, eb, e1, prev, d, a);
                fault_n_o <= fault_n_o + 4'd1;
            end
        end
    endtask
    task automatic count(input [2:0] cls, input [2:0] prev);
        case (cls)
            3'd0: begin ok_cnt_o <= ok_cnt_o + 24'd1; op_inc_q <= 4'b0001 << prev[2:1];
                        if (first_ok_stamp_o == 16'hFFFF) first_ok_stamp_o <= stamp_i; end
            3'd1: m2sel_missed_cnt_o <= m2sel_missed_cnt_o + 24'd1;
            3'd2: m2b0_wrong_cnt_o <= m2b0_wrong_cnt_o + 24'd1;
            3'd3: data_wrong_cnt_o <= data_wrong_cnt_o + 24'd1;
            default: ;
        endcase
    endtask
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rptr_b <= 5'd0; rptr_g <= 5'd0; wptr_g_s0 <= 5'd0; wptr_g_s1 <= 5'd0;
            cyc_q <= 1'b0; cyc_a_q <= '0; cyc_d_q <= '0; cyc_s_q <= '0; last_a_r <= 16'hFFFF; age_r <= 10'd0;
            hc_v <= 1'b0; hc_a <= '0; hc_wr <= 1'b0; hc_s <= '0; hc_d <= '0;
            pop_r <= 1'b0; pop2_r <= 1'b0; rec_we_q <= 1'b0; rec_idx_q <= 1'b0; rec_d_q <= '0; op_inc_q <= 4'd0; tl_trig_o <= 1'b0;
            ok_cnt_o <= '0; m2sel_missed_cnt_o <= '0; m2sel_early_cnt_o <= '0; m2b0_wrong_cnt_o <= '0; data_wrong_cnt_o <= '0;
            not_seen_cnt_o <= '0; echo_cnt_o <= '0; fault_rec_o <= '0; fault_n_o <= 4'd0; first_ok_stamp_o <= 16'hFFFF; ok_prev_o <= '0;
            seen_r <= '0;
        end else begin
            wptr_g_s0 <= wptr_g; wptr_g_s1 <= wptr_g_s0;
            pop_r <= 1'b0; pop2_r <= 1'b0; rec_we_q <= 1'b0; op_inc_q <= 4'd0; tl_trig_o <= 1'b0; cyc_q <= 1'b0;
            if (pop_r)  begin rptr_b <= rptr_b + 5'd1; rptr_g <= bin2gray(rptr_b + 5'd1); seen_r[rptr_b[3:0]] <= 1'b0; end
            if (pop2_r) begin rptr_b <= rptr_b + 5'd2; rptr_g <= bin2gray(rptr_b + 5'd2); seen_r[rptr_b[3:0]] <= 1'b0; seen_r[next_i_w] <= 1'b0; end
            if (rec_we_q) fault_rec_o[64*rec_idx_q +: 64] <= rec_d_q;
            if (op_inc_q[0]) ok_prev_o[15:0]  <= ok_prev_o[15:0]  + 16'd1;
            if (op_inc_q[1]) ok_prev_o[31:16] <= ok_prev_o[31:16] + 16'd1;
            if (op_inc_q[2]) ok_prev_o[47:32] <= ok_prev_o[47:32] + 16'd1;
            if (op_inc_q[3]) ok_prev_o[63:48] <= ok_prev_o[63:48] + 16'd1;
            if (clr_i) begin
                ok_cnt_o <= '0; m2sel_missed_cnt_o <= '0; m2sel_early_cnt_o <= '0; m2b0_wrong_cnt_o <= '0; data_wrong_cnt_o <= '0;
                not_seen_cnt_o <= '0; echo_cnt_o <= '0; fault_rec_o <= '0; fault_n_o <= 4'd0; first_ok_stamp_o <= 16'hFFFF; ok_prev_o <= '0;
            end
            // the head's own bus cycle: the first one reported after the head arrived (any R/W)
            if (pop_r || pop2_r || empty_w) hc_v <= 1'b0;
            else if (cyc_evt_i && !hc_v && age_r >= HC_MIN_CLKS[9:0]) begin
                hc_v <= 1'b1; hc_a <= cyc_addr_i; hc_wr <= cyc_wr_i; hc_d <= cyc_data_i;
                hc_s <= {cyc_m2sel_n_a_i, cyc_m2sel_n_d_i, cyc_m2b0_q_i, cyc_m2b0_d_i};
            end
            // a slot write cycle arrives: hold it for the decision clk
            if (cyc_evt_i && cyc_wr_i) begin
                cyc_q <= 1'b1; cyc_a_q <= cyc_addr_i; cyc_d_q <= cyc_data_i;
                cyc_s_q <= {cyc_m2sel_n_a_i, cyc_m2sel_n_d_i, cyc_m2b0_q_i, cyc_m2b0_d_i};
            end
            // the decision
            if (cyc_q && !pop_r && !pop2_r) begin
                if ((hit_head_w || hit_next_w) && cyc_s_q[3]) begin
                    // an unselected sighting: the socket's address through the always-on buffers, not the
                    // write's cycle - count it, mark the entry, keep waiting for the selected cycle
                    m2sel_early_cnt_o <= m2sel_early_cnt_o + 24'd1;
                    seen_r[hit_head_w ? rptr_b[3:0] : next_i_w] <= 1'b1;
                end else if (hit_head_w) begin
                    count(score(head_e1_w, head_d_w), head_prev_w);
                    if (score(head_e1_w, head_d_w) != 3'd0) fault(score(head_e1_w, head_d_w), 1'b1, head_pw_w, head_eb_w, head_e1_w, head_prev_w, head_d_w, head_a_w);
                    last_a_r <= head_a_w; pop_r <= 1'b1; age_r <= 10'd0;
                end else if (hit_next_w) begin
                    // the head never showed selected: M2SEL_MISSED if it was sighted unselected, else NOT_SEEN;
                    // the cycle is the next write's
                    if (seen_r[rptr_b[3:0]]) m2sel_missed_cnt_o <= m2sel_missed_cnt_o + 24'd1;
                    else                     not_seen_cnt_o <= not_seen_cnt_o + 24'd1;
                    fault(seen_r[rptr_b[3:0]] ? 3'd1 : 3'd4, 1'b0, head_pw_w, head_eb_w, head_e1_w, head_prev_w, head_d_w, head_a_w);
                    count(score(next_e1_w, next_d_w), next_prev_w);
                    // (a second fault in the same clk would need a second record write: the next write's own
                    //  fault, if any, is counted but not recorded)
                    last_a_r <= next_a_w; pop2_r <= 1'b1; age_r <= 10'd0;
                end else if (cyc_a_q == last_a_r && cyc_s_q[3]) begin
                    echo_cnt_o <= echo_cnt_o + 24'd1;      // the idle slow cycle repeating the last write
                end
            end
            // nothing with the head's address for TIMEOUT_CLKS: not seen
            if (!empty_w && !pop_r && !pop2_r) begin
                if (age_r == TIMEOUT_CLKS[9:0]) begin
                    if (seen_r[rptr_b[3:0]]) m2sel_missed_cnt_o <= m2sel_missed_cnt_o + 24'd1;
                    else                     not_seen_cnt_o <= not_seen_cnt_o + 24'd1;
                    fault(seen_r[rptr_b[3:0]] ? 3'd1 : 3'd4, 1'b0, head_pw_w, head_eb_w, head_e1_w, head_prev_w, head_d_w, head_a_w);
                    pop_r <= 1'b1; age_r <= 10'd0;
                end else if (!(cyc_q && (hit_head_w || hit_next_w))) age_r <= age_r + 10'd1;
            end else if (empty_w) age_r <= 10'd0;
        end
    end
endmodule
