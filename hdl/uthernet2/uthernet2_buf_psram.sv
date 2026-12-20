//
// Uthernet II (W5100) 16 KB TX/RX packet buffers held in external
// PSRAM/HyperRAM instead of 8 block RAMs (Uthernet2 BUF_EXTERNAL=1). The
// 2 KB register page stays in a block RAM inside the card.
//
// One mem_port client (flat signals, 32-bit words, byte-enable writes) for
// four users, all on clk:
//
//   Apple read   The card always shows the byte at its indirect-address
//                pointer, and the pointer is set (or auto-incremented at the
//                end of a bus cycle) at least one bus cycle before the next
//                access. One cached word, refetched whenever the pointer
//                moves to another word.
//   Apple write  At most one byte per bus cycle: 4-entry queue, byte-enable
//                writes.
//   Host read    The MCU streams a frame out with an XFER read, one byte per
//                link clock, and expects each byte one clk after its address.
//                The link announces the start address a few bytes early
//                (h_start_i); the word in use and the next two are kept
//                fetched ahead (cur / nxt / pre).
//   Host write   An XFER write delivers consecutive bytes; they are gathered
//                into one byte-masked word write per word (flushed when the
//                address leaves the word, or after a short idle).
//
// Coherence: every write patches the Apple-side cached word; a host write
// that hits a word whose Apple-side fetch is in flight makes that fetch
// re-run, and an Apple-side fetch of the word still being gathered waits for
// its flush. Host read slots are discarded at every h_start_i (the MCU reads
// TX data only after the Apple II has finished writing it).
//
// Port contract: hdl/hyperram/hyperram_ports.sv (rd/wr one cycle while
// available; ready once per read, in issue order; writes silent).
//
`timescale 1ns / 1ps

module uthernet2_buf_psram #(
    parameter int MEM_ADDR_WIDTH = 21,
    parameter int FLUSH_IDLE = 48          // clk cycles without a host write
) (
    input  wire        clk,
    input  wire        rst_n,

    // Apple side
    input  wire        a_ptr_valid_i,      // pointer is inside the buffers
    input  wire [13:0] a_ptr_i,
    output wire [7:0]  a_q_o,              // byte at the pointer
    output wire        a_ok_o,             // ... and it is valid
    input  wire        a_wr_i,
    input  wire [7:0]  a_wdata_i,          // written at a_ptr_i

    // Host (MCU link) side
    input  wire        h_start_i,          // a read XFER will start at h_start_addr_i
    input  wire [13:0] h_start_addr_i,
    input  wire        h_rd_sel_i,         // the link's read address is ours (level)
    input  wire [13:0] h_rd_addr_i,        // current read address (level)
    output reg  [7:0]  h_q_o,              // byte at h_rd_addr_i, one clk later
    output reg         h_ok_o,
    input  wire        h_wr_i,
    input  wire [13:0] h_waddr_i,
    input  wire [7:0]  h_wdata_i,

    // memory port (client side)
    output reg                       mem_rd_o,
    output reg                       mem_wr_o,
    output reg  [MEM_ADDR_WIDTH-1:0] mem_addr_o,
    output reg  [31:0]               mem_data_o,
    output reg  [3:0]                mem_be_o,
    input  wire                      mem_available_i,
    input  wire                      mem_ready_i,
    input  wire [31:0]               mem_q_i,

    output reg  [7:0]  dbg_wr_drop_o       // writes lost to a full queue (saturating)
);

    function automatic [31:0] patch(input [31:0] d, input [1:0] b, input [7:0] v);
        patch = d;
        case (b)
            2'd0: patch[7:0]   = v;
            2'd1: patch[15:8]  = v;
            2'd2: patch[23:16] = v;
            2'd3: patch[31:24] = v;
        endcase
    endfunction

    function automatic [7:0] pick(input [31:0] d, input [1:0] b);
        case (b)
            2'd0: pick = d[7:0];
            2'd1: pick = d[15:8];
            2'd2: pick = d[23:16];
            2'd3: pick = d[31:24];
        endcase
    endfunction

    // ---------------- Apple-side cached word ----------------
    //   v valid, p fetch in flight, r fetch to issue, x in-flight fetch stale
    reg        ac_v_r, ac_p_r, ac_r_r, ac_x_r;
    reg [11:0] ac_a_r;
    reg [31:0] ac_d_r;

    wire [11:0] a_word_w = a_ptr_i[13:2];
    assign a_ok_o = ac_v_r && (ac_a_r == a_word_w);
    assign a_q_o  = pick(ac_d_r, a_ptr_i[1:0]);

    // ---------------- Apple write queue (4 entries) ----------------
    reg [21:0] aw_r [0:3];
    reg [2:0]  aw_wp_r, aw_rp_r;
    wire       aw_empty_w = (aw_wp_r == aw_rp_r);
    wire       aw_full_w  = (aw_wp_r[1:0] == aw_rp_r[1:0]) && (aw_wp_r[2] != aw_rp_r[2]);
    wire [21:0] aw_head_w = aw_r[aw_rp_r[1:0]];

    // ---------------- Host write gather + flush register ----------------
    reg        wb_v_r;
    reg [11:0] wb_a_r;
    reg [31:0] wb_d_r;
    reg [3:0]  wb_be_r;
    reg [5:0]  wb_idle_r;

    reg        fl_v_r;
    reg [11:0] fl_a_r;
    reg [31:0] fl_d_r;
    reg [3:0]  fl_be_r;

    wire [11:0] hw_word_w = h_waddr_i[13:2];
    wire        wb_leave_w = h_wr_i && wb_v_r && (hw_word_w != wb_a_r);
    wire        wb_idle_w  = wb_v_r && !h_wr_i && (wb_idle_r == FLUSH_IDLE[5:0]);
    // an Apple-side fetch wants the word being gathered: get it out first
    wire        wb_need_w  = wb_v_r && !h_wr_i && ac_r_r && (ac_a_r == wb_a_r);
    wire        wb_flush_w = wb_leave_w || wb_idle_w || wb_need_w;

    // ---------------- Host read slots ----------------
    reg        hc_v_r;
    reg [11:0] hc_a_r;
    reg [31:0] hc_d_r;
    reg        hn_v_r, hn_p_r, hn_r_r;
    reg [11:0] hn_a_r;
    reg [31:0] hn_d_r;
    reg        hp_v_r, hp_p_r, hp_r_r;     // one more word ahead
    reg [11:0] hp_a_r;
    reg [31:0] hp_d_r;

    wire [11:0] h_word_w = h_rd_addr_i[13:2];

    // ---------------- outstanding-read tags ----------------
    //   {kind, word}: kind 0 = Apple cache, 1 = host nxt slot
    reg [12:0] tq_r [0:3];
    reg [2:0]  tq_wp_r, tq_rp_r;
    wire [2:0] tq_cnt_w  = tq_wp_r - tq_rp_r;
    wire       tq_room_w = (tq_cnt_w < 3'd3);
    wire [12:0] tq_head_w = tq_r[tq_rp_r[1:0]];

    // ---------------- issue ----------------
    // writes first and in arrival order per side, then reads. An Apple-side
    // read never passes a host write of its own word (flush register or
    // gather buffer).
    wire can_issue_w = mem_available_i && !mem_rd_o && !mem_wr_o;
    wire ac_block_w  = (fl_v_r && fl_a_r == ac_a_r) || (wb_v_r && wb_a_r == ac_a_r);
    wire iss_fl_w    = can_issue_w && fl_v_r;
    wire iss_aw_w    = can_issue_w && !fl_v_r && !aw_empty_w;
    wire rd_ok_w     = can_issue_w && !fl_v_r && aw_empty_w && tq_room_w;
    wire iss_ac_w    = rd_ok_w && ac_r_r && !ac_block_w;
    wire iss_hn_w    = rd_ok_w && !iss_ac_w && hn_r_r;
    wire iss_hp_w    = rd_ok_w && !iss_ac_w && !hn_r_r && hp_r_r;

    wire arr_w    = mem_ready_i && (tq_cnt_w != 3'd0);
    wire arr_ac_w = arr_w && !tq_head_w[12] && ac_p_r && (tq_head_w[11:0] == ac_a_r);
    wire arr_hn_w = arr_w &&  tq_head_w[12] && hn_p_r && (tq_head_w[11:0] == hn_a_r);
    wire arr_hp_w = arr_w &&  tq_head_w[12] && !arr_hn_w && hp_p_r && (tq_head_w[11:0] == hp_a_r);

    // Apple pointer moved to a word the cache is not on (or not after)
    wire ac_retarget_w = a_ptr_valid_i && !a_wr_i &&
                         ((ac_a_r != a_word_w) || !(ac_v_r || ac_p_r || ac_r_r));

    // host read slot promotion
    wire hn_take_w = hn_v_r && (!hc_v_r || (h_rd_sel_i && h_word_w == hn_a_r));

    always @(posedge clk) begin
        if (!rst_n) begin
            mem_rd_o <= 1'b0; mem_wr_o <= 1'b0;
            mem_addr_o <= '0; mem_data_o <= 32'd0; mem_be_o <= 4'd0;
            ac_v_r <= 1'b0; ac_p_r <= 1'b0; ac_r_r <= 1'b0; ac_x_r <= 1'b0; ac_a_r <= 12'd0;
            aw_wp_r <= 3'd0; aw_rp_r <= 3'd0;
            wb_v_r <= 1'b0; wb_idle_r <= 6'd0; fl_v_r <= 1'b0;
            hc_v_r <= 1'b0; hn_v_r <= 1'b0; hn_p_r <= 1'b0; hn_r_r <= 1'b0;
            hp_v_r <= 1'b0; hp_p_r <= 1'b0; hp_r_r <= 1'b0;
            tq_wp_r <= 3'd0; tq_rp_r <= 3'd0;
            h_q_o <= 8'hFF; h_ok_o <= 1'b0;
            dbg_wr_drop_o <= 8'd0;
        end else begin
            mem_rd_o <= 1'b0;
            mem_wr_o <= 1'b0;

            // ---- arrivals ----
            if (arr_w) tq_rp_r <= tq_rp_r + 3'd1;
            if (arr_ac_w) begin
                ac_p_r <= 1'b0;
                if (ac_x_r) begin ac_x_r <= 1'b0; ac_r_r <= 1'b1; end
                else        begin ac_v_r <= 1'b1; ac_d_r <= mem_q_i; end
            end
            if (arr_hn_w) begin
                hn_p_r <= 1'b0; hn_v_r <= 1'b1; hn_d_r <= mem_q_i;
            end
            if (arr_hp_w) begin
                hp_p_r <= 1'b0; hp_v_r <= 1'b1; hp_d_r <= mem_q_i;
            end

            // ---- issue ----
            if (iss_fl_w) begin
                mem_wr_o   <= 1'b1;
                mem_addr_o <= {{(MEM_ADDR_WIDTH-12){1'b0}}, fl_a_r};
                mem_data_o <= fl_d_r;
                mem_be_o   <= fl_be_r;
                fl_v_r     <= 1'b0;
            end
            if (iss_aw_w) begin
                mem_wr_o   <= 1'b1;
                mem_addr_o <= {{(MEM_ADDR_WIDTH-12){1'b0}}, aw_head_w[21:10]};
                mem_data_o <= {4{aw_head_w[7:0]}};
                mem_be_o   <= 4'b0001 << aw_head_w[9:8];
                aw_rp_r    <= aw_rp_r + 3'd1;
            end
            if (iss_ac_w) begin
                mem_rd_o   <= 1'b1;
                mem_addr_o <= {{(MEM_ADDR_WIDTH-12){1'b0}}, ac_a_r};
                tq_r[tq_wp_r[1:0]] <= {1'b0, ac_a_r};
                tq_wp_r    <= tq_wp_r + 3'd1;
                ac_r_r     <= 1'b0;
                ac_p_r     <= 1'b1;
            end
            if (iss_hn_w) begin
                mem_rd_o   <= 1'b1;
                mem_addr_o <= {{(MEM_ADDR_WIDTH-12){1'b0}}, hn_a_r};
                tq_r[tq_wp_r[1:0]] <= {1'b1, hn_a_r};
                tq_wp_r    <= tq_wp_r + 3'd1;
                hn_r_r     <= 1'b0;
                hn_p_r     <= 1'b1;
            end
            if (iss_hp_w) begin
                mem_rd_o   <= 1'b1;
                mem_addr_o <= {{(MEM_ADDR_WIDTH-12){1'b0}}, hp_a_r};
                tq_r[tq_wp_r[1:0]] <= {1'b1, hp_a_r};
                tq_wp_r    <= tq_wp_r + 3'd1;
                hp_r_r     <= 1'b0;
                hp_p_r     <= 1'b1;
            end

            // ---- Apple-side cache follows the pointer ----
            if (ac_retarget_w) begin
                ac_a_r <= a_word_w;
                ac_v_r <= 1'b0; ac_p_r <= 1'b0; ac_x_r <= 1'b0; ac_r_r <= 1'b1;
            end

            // ---- Apple write ----
            if (a_wr_i) begin
                if (!aw_full_w) begin
                    aw_r[aw_wp_r[1:0]] <= {a_ptr_i, a_wdata_i};
                    aw_wp_r <= aw_wp_r + 3'd1;
                end else if (dbg_wr_drop_o != 8'hFF) begin
                    dbg_wr_drop_o <= dbg_wr_drop_o + 8'd1;
                end
                if (ac_a_r == a_word_w) begin
                    if (arr_ac_w && !ac_x_r)            ac_d_r <= patch(mem_q_i, a_ptr_i[1:0], a_wdata_i);
                    else if (ac_v_r)                    ac_d_r <= patch(ac_d_r, a_ptr_i[1:0], a_wdata_i);
                    else if ((ac_p_r && !arr_ac_w) || iss_ac_w) ac_x_r <= 1'b1;
                end
            end

            // ---- host write: gather into a word ----
            if (wb_flush_w) begin
                if (fl_v_r && !iss_fl_w) begin
                    if (dbg_wr_drop_o != 8'hFF) dbg_wr_drop_o <= dbg_wr_drop_o + 8'd1;
                end
                fl_v_r  <= 1'b1;
                fl_a_r  <= wb_a_r;
                fl_d_r  <= wb_d_r;
                fl_be_r <= wb_be_r;
                wb_v_r  <= 1'b0;
            end
            if (h_wr_i) begin
                wb_idle_r <= 6'd0;
                wb_v_r    <= 1'b1;
                wb_a_r    <= hw_word_w;
                if (wb_v_r && hw_word_w == wb_a_r) begin
                    wb_d_r  <= patch(wb_d_r, h_waddr_i[1:0], h_wdata_i);
                    wb_be_r <= wb_be_r | (4'b0001 << h_waddr_i[1:0]);
                end else begin
                    wb_d_r  <= {4{h_wdata_i}};
                    wb_be_r <= 4'b0001 << h_waddr_i[1:0];
                end
                // keep the Apple-side word coherent (a_wr_i and h_wr_i in the
                // same cycle on the same word: the Apple byte patch above is
                // overridden only if both hit; different bytes in practice,
                // and the Apple cache is re-read on its next pointer move)
                if (ac_a_r == hw_word_w && !(a_wr_i && ac_a_r == a_word_w)) begin
                    if (arr_ac_w && !ac_x_r)            ac_d_r <= patch(mem_q_i, h_waddr_i[1:0], h_wdata_i);
                    else if (ac_v_r)                    ac_d_r <= patch(ac_d_r, h_waddr_i[1:0], h_wdata_i);
                    else if ((ac_p_r && !arr_ac_w) || iss_ac_w) ac_x_r <= 1'b1;
                end
            end else if (wb_v_r && wb_idle_r != FLUSH_IDLE[5:0]) begin
                wb_idle_r <= wb_idle_r + 6'd1;
            end

            // ---- host read slots ----
            h_q_o  <= (hc_v_r && hc_a_r == h_word_w) ? pick(hc_d_r, h_rd_addr_i[1:0]) :
                      (hn_v_r && hn_a_r == h_word_w) ? pick(hn_d_r, h_rd_addr_i[1:0]) : 8'hFF;
            h_ok_o <= (hc_v_r && hc_a_r == h_word_w) || (hn_v_r && hn_a_r == h_word_w);

            if (h_start_i) begin
                // new stream: the first two words at once (reads in flight
                // for the old targets are dropped by their tags)
                hc_v_r <= 1'b0;
                hn_a_r <= h_start_addr_i[13:2];
                hn_v_r <= 1'b0; hn_p_r <= 1'b0; hn_r_r <= 1'b1;
                hp_a_r <= h_start_addr_i[13:2] + 12'd1;
                hp_v_r <= 1'b0; hp_p_r <= 1'b0; hp_r_r <= 1'b1;
            end else if (hn_take_w) begin
                // cur <- nxt <- pre, and ask for one more word
                hc_v_r <= 1'b1; hc_a_r <= hn_a_r; hc_d_r <= hn_d_r;
                hn_a_r <= hp_a_r; hn_d_r <= hp_d_r;
                hn_v_r <= hp_v_r; hn_p_r <= hp_p_r; hn_r_r <= hp_r_r;
                if (arr_hp_w) begin hn_p_r <= 1'b0; hn_v_r <= 1'b1; hn_d_r <= mem_q_i; end
                if (iss_hp_w) begin hn_r_r <= 1'b0; hn_p_r <= 1'b1; end
                hp_a_r <= hp_a_r + 12'd1;
                hp_v_r <= 1'b0; hp_p_r <= 1'b0; hp_r_r <= 1'b1;
            end
        end
    end

endmodule
