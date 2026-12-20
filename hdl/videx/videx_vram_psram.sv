//
// Videx VideoTerm 2 KB video RAM held in external PSRAM/HyperRAM instead of a
// block RAM (videx_card VRAM_EXTERNAL=1). One mem_port client (flat signals,
// 32-bit words, byte-enable writes) serves three users:
//
//   - CPU writes ($CC00-$CDFF, at most one per bus cycle): queued in a small
//     FIFO and issued in order, ahead of any read, so a later read sees them.
//   - The generator (videx_gen): it asks for the 32-bit word holding each
//     character, four requests per word, and must have its glyph within 8
//     pixel ticks. A PSRAM read is ~300 ns plus arbitration, so the words are
//     fetched AHEAD: three slots (cur / nxt / pre) hold the word in use and the
//     next two; a request is answered from cur, or by promoting nxt, and each
//     promotion asks for one more word. Only the first word of a scanline is a
//     true miss, and the generator has not started shifting pixels then.
//   - CPU read-back of the VRAM: answered from a cached slot if it holds the
//     word, else by a demand read. cpu_rd_i may be raised early (as soon as
//     the address is believed stable); a changed address simply re-reads.
//
// A CPU write patches any slot holding that word; a slot whose read is still
// in flight is re-read after the write.
//
// Port contract (hdl/hyperram/hyperram_ports.sv): rd or wr for one cycle while
// available; ready pulses once per read with the word on q; reads return in
// the order issued; writes complete silently.
//
`timescale 1ns / 1ps

module videx_vram_psram #(
    parameter int MEM_ADDR_WIDTH = 21
) (
    input  wire        clk,
    input  wire        rst_n,

    // CPU write, one-cycle strobe
    input  wire        wr_i,
    input  wire [10:0] wr_addr_i,
    input  wire [7:0]  wr_data_i,

    // generator: one-cycle request, word address; gen_valid_o pulses with data
    input  wire        gen_rd_i,
    input  wire [8:0]  gen_addr_i,
    output reg  [31:0] gen_data_o,
    output reg         gen_valid_o,

    // CPU read-back: level while the address is valid; data on cpu_data_o
    // once cpu_valid_o (holds until cpu_rd_i falls or the address changes)
    input  wire        cpu_rd_i,
    input  wire [10:0] cpu_addr_i,
    output wire [7:0]  cpu_data_o,
    output wire        cpu_valid_o,

    // memory port (client side)
    output reg                       mem_rd_o,
    output reg                       mem_wr_o,
    output reg  [MEM_ADDR_WIDTH-1:0] mem_addr_o,
    output reg  [31:0]               mem_data_o,
    output reg  [3:0]                mem_be_o,
    input  wire                      mem_available_i,
    input  wire                      mem_ready_i,
    input  wire [31:0]               mem_q_i
);

    // ------------------------------------------------------------------
    // CPU write FIFO (4 entries; the bus delivers at most one per ~1 us)
    // ------------------------------------------------------------------
    reg [18:0] wq_r [0:3];
    reg [2:0]  wq_wp_r, wq_rp_r;
    wire       wq_empty_w = (wq_wp_r == wq_rp_r);
    wire       wq_full_w  = (wq_wp_r[1:0] == wq_rp_r[1:0]) && (wq_wp_r[2] != wq_rp_r[2]);
    wire [18:0] wq_head_w = wq_r[wq_rp_r[1:0]];

    // ------------------------------------------------------------------
    // Word slots: cur (in use), nxt, pre (fetched ahead)
    //   *_v data valid   *_p read in flight   *_r read still to be issued
    //   *_x in-flight read is stale (a CPU write hit the word): re-read
    // ------------------------------------------------------------------
    reg        cur_v_r;
    reg [8:0]  cur_a_r;
    reg [31:0] cur_d_r;

    reg        nxt_v_r, nxt_p_r, nxt_r_r, nxt_x_r;
    reg [8:0]  nxt_a_r;
    reg [31:0] nxt_d_r;

    reg        pre_v_r, pre_p_r, pre_r_r, pre_x_r;
    reg [8:0]  pre_a_r;
    reg [31:0] pre_d_r;

    reg        gen_wait_r;       // generator is waiting on nxt
    // After a miss (the first word of a scanline) the answer is held until
    // the word AFTER it has landed too. The generator starts shifting pixels
    // as soon as it gets its first glyph, and a line that begins on the last
    // byte of a word needs the next word one glyph later; holding the first
    // answer costs nothing (the line has ~16 us of slack before it starts).
    reg        gen_miss_r;

    // CPU read-back
    reg        cpu_have_r;       // cpu_d_r holds the word for cpu_a_r
    reg        cpu_p_r;          // demand read in flight
    reg        cpu_r_r;          // demand read to be issued
    reg        cpu_act_r;        // a request for cpu_a_r is open
    reg [8:0]  cpu_a_r;
    reg [31:0] cpu_d_r;
    reg [1:0]  cpu_bs_r;

    assign cpu_valid_o = cpu_have_r;
    assign cpu_data_o  = cpu_bs_r == 2'd0 ? cpu_d_r[7:0]   :
                         cpu_bs_r == 2'd1 ? cpu_d_r[15:8]  :
                         cpu_bs_r == 2'd2 ? cpu_d_r[23:16] :
                                            cpu_d_r[31:24];

    // ------------------------------------------------------------------
    // Outstanding-read tags, in issue order (reads return in order)
    //   tag = {kind, word address}; kind 0 = slot fetch, 1 = CPU read-back
    // ------------------------------------------------------------------
    reg [9:0]  tq_r [0:3];
    reg [2:0]  tq_wp_r, tq_rp_r;
    wire [2:0] tq_cnt_w  = tq_wp_r - tq_rp_r;
    wire       tq_room_w = (tq_cnt_w < 3'd3);
    wire [9:0] tq_head_w = tq_r[tq_rp_r[1:0]];

    // ------------------------------------------------------------------
    // Issue: writes first (order), then CPU read-back, then nxt, then pre
    // ------------------------------------------------------------------
    wire can_issue_w = mem_available_i && !mem_rd_o && !mem_wr_o;
    wire iss_wr_w    = can_issue_w && !wq_empty_w;
    wire iss_cpu_w   = can_issue_w && wq_empty_w && tq_room_w && cpu_r_r;
    wire iss_nxt_w   = can_issue_w && wq_empty_w && tq_room_w && !cpu_r_r && nxt_r_r;
    wire iss_pre_w   = can_issue_w && wq_empty_w && tq_room_w && !cpu_r_r && !nxt_r_r && pre_r_r;

    // arrival routing
    wire        arr_w      = mem_ready_i && (tq_cnt_w != 3'd0);
    wire        arr_cpu_w  = arr_w && tq_head_w[9];
    wire        arr_slot_w = arr_w && !tq_head_w[9];
    wire        arr_nxt_w  = arr_slot_w && nxt_p_r && (tq_head_w[8:0] == nxt_a_r);
    wire        arr_pre_w  = arr_slot_w && !arr_nxt_w && pre_p_r && (tq_head_w[8:0] == pre_a_r);

    // CPU write decode (as seen by the caches, at the strobe)
    wire [8:0]  w_word_w = wr_addr_i[10:2];
    wire [1:0]  w_byte_w = wr_addr_i[1:0];

    function automatic [31:0] patch(input [31:0] d, input [1:0] b, input [7:0] v);
        patch = d;
        case (b)
            2'd0: patch[7:0]   = v;
            2'd1: patch[15:8]  = v;
            2'd2: patch[23:16] = v;
            2'd3: patch[31:24] = v;
        endcase
    endfunction

    wire        cpu_word_chg_w = cpu_rd_i && (!cpu_act_r || cpu_addr_i[10:2] != cpu_a_r);

    always @(posedge clk) begin
        if (!rst_n) begin
            wq_wp_r <= 3'd0; wq_rp_r <= 3'd0;
            tq_wp_r <= 3'd0; tq_rp_r <= 3'd0;
            mem_rd_o <= 1'b0; mem_wr_o <= 1'b0;
            mem_addr_o <= '0; mem_data_o <= 32'd0; mem_be_o <= 4'd0;
            cur_v_r <= 1'b0;
            nxt_v_r <= 1'b0; nxt_p_r <= 1'b0; nxt_r_r <= 1'b0; nxt_x_r <= 1'b0;
            pre_v_r <= 1'b0; pre_p_r <= 1'b0; pre_r_r <= 1'b0; pre_x_r <= 1'b0;
            gen_wait_r <= 1'b0; gen_miss_r <= 1'b0; gen_valid_o <= 1'b0;
            cpu_have_r <= 1'b0; cpu_p_r <= 1'b0; cpu_r_r <= 1'b0; cpu_act_r <= 1'b0;
        end else begin
            mem_rd_o    <= 1'b0;
            mem_wr_o    <= 1'b0;
            gen_valid_o <= 1'b0;

            // ---- arrivals ----
            if (arr_w) tq_rp_r <= tq_rp_r + 3'd1;
            if (arr_nxt_w) begin
                nxt_p_r <= 1'b0;
                if (nxt_x_r) begin nxt_x_r <= 1'b0; nxt_r_r <= 1'b1; end
                else         begin nxt_v_r <= 1'b1; nxt_d_r <= mem_q_i; end
            end
            if (arr_pre_w) begin
                pre_p_r <= 1'b0;
                if (pre_x_r) begin pre_x_r <= 1'b0; pre_r_r <= 1'b1; end
                else         begin pre_v_r <= 1'b1; pre_d_r <= mem_q_i; end
            end
            if (arr_cpu_w) begin
                cpu_p_r <= 1'b0;
                if (cpu_act_r && tq_head_w[8:0] == cpu_a_r && !cpu_r_r) begin
                    cpu_d_r    <= mem_q_i;
                    cpu_have_r <= 1'b1;
                end
            end

            // ---- issue ----
            if (iss_wr_w) begin
                mem_wr_o   <= 1'b1;
                mem_addr_o <= {{(MEM_ADDR_WIDTH-9){1'b0}}, wq_head_w[18:10]};
                mem_data_o <= {4{wq_head_w[7:0]}};
                mem_be_o   <= 4'b0001 << wq_head_w[9:8];
                wq_rp_r    <= wq_rp_r + 3'd1;
            end
            if (iss_cpu_w) begin
                mem_rd_o   <= 1'b1;
                mem_addr_o <= {{(MEM_ADDR_WIDTH-9){1'b0}}, cpu_a_r};
                tq_r[tq_wp_r[1:0]] <= {1'b1, cpu_a_r};
                tq_wp_r    <= tq_wp_r + 3'd1;
                cpu_r_r    <= 1'b0;
                cpu_p_r    <= 1'b1;
            end
            if (iss_nxt_w) begin
                mem_rd_o   <= 1'b1;
                mem_addr_o <= {{(MEM_ADDR_WIDTH-9){1'b0}}, nxt_a_r};
                tq_r[tq_wp_r[1:0]] <= {1'b0, nxt_a_r};
                tq_wp_r    <= tq_wp_r + 3'd1;
                nxt_r_r    <= 1'b0;
                nxt_p_r    <= 1'b1;
            end
            if (iss_pre_w) begin
                mem_rd_o   <= 1'b1;
                mem_addr_o <= {{(MEM_ADDR_WIDTH-9){1'b0}}, pre_a_r};
                tq_r[tq_wp_r[1:0]] <= {1'b0, pre_a_r};
                tq_wp_r    <= tq_wp_r + 3'd1;
                pre_r_r    <= 1'b0;
                pre_p_r    <= 1'b1;
            end

            // ---- generator ----
            if (gen_rd_i) begin
                if (cur_v_r && gen_addr_i == cur_a_r) begin
                    gen_data_o  <= cur_d_r;
                    gen_valid_o <= 1'b1;
                end else if ((nxt_v_r || nxt_p_r || nxt_r_r) && gen_addr_i == nxt_a_r) begin
                    gen_wait_r <= 1'b1;
                end else begin
                    // miss: retarget nxt at the word, pre at the one after.
                    // Reads already in flight for the old targets are
                    // dropped on arrival (their tag no longer matches).
                    nxt_a_r <= gen_addr_i;
                    nxt_v_r <= 1'b0; nxt_p_r <= 1'b0; nxt_x_r <= 1'b0; nxt_r_r <= 1'b1;
                    pre_a_r <= gen_addr_i + 9'd1;
                    pre_v_r <= 1'b0; pre_p_r <= 1'b0; pre_x_r <= 1'b0; pre_r_r <= 1'b1;
                    gen_wait_r <= 1'b1;
                    gen_miss_r <= 1'b1;
                end
            end else if (gen_wait_r && nxt_v_r && (pre_v_r || !gen_miss_r) && !wr_i) begin
                // promote: cur <- nxt <- pre, and ask for one more word
                gen_data_o  <= nxt_d_r;
                gen_valid_o <= 1'b1;
                gen_wait_r  <= 1'b0;
                gen_miss_r  <= 1'b0;
                cur_v_r <= 1'b1;    cur_a_r <= nxt_a_r; cur_d_r <= nxt_d_r;
                nxt_a_r <= pre_a_r; nxt_d_r <= pre_d_r;
                nxt_v_r <= pre_v_r; nxt_p_r <= pre_p_r; nxt_r_r <= pre_r_r; nxt_x_r <= pre_x_r;
                if (arr_pre_w) begin
                    // pre's word lands this very cycle: carry it into nxt
                    nxt_p_r <= 1'b0;
                    if (pre_x_r) begin nxt_x_r <= 1'b0; nxt_r_r <= 1'b1; end
                    else         begin nxt_v_r <= 1'b1; nxt_d_r <= mem_q_i; end
                end
                if (iss_pre_w) begin
                    // pre's read was issued this very cycle: it is nxt's now
                    nxt_r_r <= 1'b0; nxt_p_r <= 1'b1;
                end
                pre_a_r <= pre_a_r + 9'd1;
                pre_v_r <= 1'b0; pre_p_r <= 1'b0; pre_x_r <= 1'b0; pre_r_r <= 1'b1;
            end

            // ---- CPU read-back ----
            if (!cpu_rd_i) begin
                cpu_act_r  <= 1'b0;
                cpu_have_r <= 1'b0;
                cpu_r_r    <= 1'b0;
            end else begin
                cpu_bs_r <= cpu_addr_i[1:0];
                if (cpu_word_chg_w) begin
                    cpu_act_r <= 1'b1;
                    cpu_a_r   <= cpu_addr_i[10:2];
                    if (cur_v_r && cpu_addr_i[10:2] == cur_a_r) begin
                        cpu_d_r <= cur_d_r; cpu_have_r <= 1'b1; cpu_r_r <= 1'b0;
                    end else if (nxt_v_r && cpu_addr_i[10:2] == nxt_a_r) begin
                        cpu_d_r <= nxt_d_r; cpu_have_r <= 1'b1; cpu_r_r <= 1'b0;
                    end else begin
                        cpu_have_r <= 1'b0; cpu_r_r <= 1'b1;
                    end
                end
            end

            // ---- CPU write: queue it and keep the caches coherent ----
            if (wr_i) begin
                if (!wq_full_w) begin
                    wq_r[wq_wp_r[1:0]] <= {wr_addr_i, wr_data_i};
                    wq_wp_r <= wq_wp_r + 3'd1;
                end
                // (no promotion happens in a write cycle, so the slot
                // addresses tested here are the ones the data belongs to)
                if (cur_v_r && w_word_w == cur_a_r)
                    cur_d_r <= patch(cur_d_r, w_byte_w, wr_data_i);
                if (w_word_w == nxt_a_r) begin
                    if (arr_nxt_w && !nxt_x_r)           nxt_d_r <= patch(mem_q_i, w_byte_w, wr_data_i);
                    else if (nxt_v_r)                    nxt_d_r <= patch(nxt_d_r, w_byte_w, wr_data_i);
                    else if ((nxt_p_r && !arr_nxt_w) || iss_nxt_w) nxt_x_r <= 1'b1;
                end
                if (w_word_w == pre_a_r) begin
                    if (arr_pre_w && !pre_x_r)           pre_d_r <= patch(mem_q_i, w_byte_w, wr_data_i);
                    else if (pre_v_r)                    pre_d_r <= patch(pre_d_r, w_byte_w, wr_data_i);
                    else if ((pre_p_r && !arr_pre_w) || iss_pre_w) pre_x_r <= 1'b1;
                end
                if (cpu_have_r && w_word_w == cpu_a_r)
                    cpu_d_r <= patch(cpu_d_r, w_byte_w, wr_data_i);
            end
        end
    end

endmodule
