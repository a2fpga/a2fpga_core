// tb_uthernet2.sv : Uthernet II card (hdl/uthernet2/uthernet2.sv) on an
// Apple II bus whose data strobe lands EARLY in phi0, as the a2p25/a2mega bus
// module raises it (~15 of 27 ticks), with the CPU latching read data at the
// END of phi0. The 2026-11-17 defect: the indirect address auto-incremented at
// the strobe, so every data-port read returned the byte AFTER the one
// addressed (IP65 "No device found" on the a2p25).
//
// Checks, each with a single strobe and with two strobes per cycle:
//   1. IP65's probe: MR |= 03, addr 0017, two data reads -> 07 D0 (the RTR
//      seeded through the host port), and read data is constant across phi0.
//   2. Write path with auto-increment: six bytes at 0009, read back through
//      the Apple side and the host side.
//   3. Doorbell: write 01 to 0401 raises cmd_pending[0]; clear drops it.
//   4. MR without AI: two reads of the data port return the same byte.
//   5. MR RST: reads back 00, address pointer back at 0000.
// Run: sim/uthernet2/run.sh
`timescale 1ns/1ps
// Card-level bench with the packet buffers in external memory
// (BUF_EXTERNAL=1, uthernet2_buf_psram behind a simple memory model).
module tb_uthernet2_ext;
    localparam [7:0] CARD_ID = 8'd5;
    localparam [2:0] SLOT    = 3'd3;
    localparam int   STROBE_TICK = 15;   // a2mega apple_bus DATA_COUNT
    localparam int   PHI0_TICKS  = 27;

    reg clk = 1'b0;
    always #9.26 clk = ~clk;          // 54 MHz

    a2bus_if a2bus_if ();
    slot_if  slot_if ();

    wire [7:0] data_o;
    wire       rd_en_o, irq_n_o;
    reg        host_wr = 1'b0;
    reg [15:0] host_addr = 16'h0;
    reg [7:0]  host_wdata = 8'h0;
    wire [7:0] host_rdata;
    wire [3:0] cmd_pending;
    reg  [3:0] cmd_clr = 4'b0;

    reg        h_start = 1'b0;
    reg [15:0] h_start_addr = 16'h0;
    reg        h_sel = 1'b0;
    wire mem_rd, mem_wr; wire [20:0] mem_addr; wire [31:0] mem_data; wire [3:0] mem_be;
    reg  mem_ready = 1'b0; reg [31:0] mem_q = 32'd0;
    wire [7:0] dbg_a_late, dbg_h_late, dbg_drop;
    Uthernet2 #(.ID(CARD_ID), .ENABLE(1'b1), .BUF_EXTERNAL(1'b1)) dut (
        .a2bus_if(a2bus_if), .slot_if(slot_if),
        .data_o(data_o), .rd_en_o(rd_en_o), .irq_n_o(irq_n_o),
        .w5100_host_wr(host_wr), .w5100_host_addr(host_addr),
        .w5100_host_wdata(host_wdata), .w5100_host_rdata(host_rdata),
        .w5100_host_rd_start(h_start), .w5100_host_rd_start_addr(h_start_addr), .w5100_host_rd_sel(h_sel),
        .mem_rd_o(mem_rd), .mem_wr_o(mem_wr), .mem_addr_o(mem_addr), .mem_data_o(mem_data), .mem_be_o(mem_be),
        .mem_available_i(mem_avail), .mem_ready_i(mem_ready), .mem_q_i(mem_q),
        .dbg_buf_a_late(dbg_a_late), .dbg_buf_h_late(dbg_h_late), .dbg_buf_wr_drop(dbg_drop),
        .cmd_pending_o(cmd_pending), .cmd_pending_clr(cmd_clr),
        .dbg_portb_wr_count(), .dbg_portb_last_addr(), .dbg_portb_last_wdata()
    );
    // memory model: 2-deep request queue, each request LAT clk, in order
    integer LAT = 22;
    reg [31:0] mem [0:4095];
    reg [57:0] q [0:1]; integer qn = 0; integer busy = 0;
    wire mem_avail = (qn < 2);
    integer mi;
    initial for (mi = 0; mi < 4096; mi++) mem[mi] = 32'hDEADBEEF;
    always @(posedge clk) begin
        mem_ready <= 1'b0;
        if (mem_rd || mem_wr) begin
            if (qn == 2) begin $display("FAIL: request while not available"); $finish; end
            q[qn] = {mem_wr, mem_addr, mem_data, mem_be}; qn = qn + 1;
        end
        if (qn > 0) begin
            busy = busy + 1;
            if (busy >= LAT) begin
                busy = 0;
                if (q[0][57]) begin
                    for (mi = 0; mi < 4; mi++) if (q[0][mi]) mem[q[0][47:36]][8*mi +: 8] = q[0][4+8*mi +: 8];
                end else begin mem_ready <= 1'b1; mem_q <= mem[q[0][47:36]]; end
                q[0] = q[1]; qn = qn - 1;
            end
        end
    end

    // ---- bus interface defaults ------------------------------------------
    reg reset_n = 1'b0;
    reg        phi0 = 1'b0;
    reg [15:0] addr = 16'h0;
    reg        rw_n = 1'b1;
    reg [7:0]  data = 8'h0;
    reg        strobe = 1'b0;
    reg        dev_select_n = 1'b1;
    reg        config_select_n = 1'b1;
    reg        card_enable = 1'b0;
    assign a2bus_if.clk_logic      = clk;
    assign a2bus_if.clk_pixel      = clk;
    assign a2bus_if.system_reset_n = reset_n;
    assign a2bus_if.device_reset_n = reset_n;
    assign a2bus_if.phi0 = phi0;
    assign a2bus_if.phi1 = ~phi0;
    assign a2bus_if.addr = addr;
    assign a2bus_if.rw_n = rw_n;
    assign a2bus_if.data = data;
    assign a2bus_if.phi0_posedge = 1'b0;
    assign a2bus_if.phi0_negedge = 1'b0;
    assign a2bus_if.phi1_posedge = 1'b0;
    assign a2bus_if.phi1_negedge = 1'b0;
    assign a2bus_if.clk_q3 = 1'b0;
    assign a2bus_if.clk_q3_posedge = 1'b0;
    assign a2bus_if.clk_q3_negedge = 1'b0;
    assign a2bus_if.clk_7M = 1'b0;
    assign a2bus_if.clk_7M_posedge = 1'b0;
    assign a2bus_if.clk_7M_negedge = 1'b0;
    assign a2bus_if.clk_14M_posedge = 1'b0;
    assign a2bus_if.m2sel_n = 1'b0;
    assign a2bus_if.m2b0 = 1'b0;
    assign a2bus_if.data_in_strobe = strobe;
    assign a2bus_if.sw_gs = 1'b1;
    assign a2bus_if.extended_cycle = 1'b0;
    assign a2bus_if.control_inh_n = 1'b1;
    assign a2bus_if.control_irq_n = 1'b1;
    assign a2bus_if.control_rdy_n = 1'b1;
    assign a2bus_if.control_dma_n = 1'b1;
    assign a2bus_if.control_nmi_n = 1'b1;
    assign a2bus_if.control_reset_n = reset_n;
    assign slot_if.slot            = SLOT;
    assign slot_if.card_id         = CARD_ID;
    assign slot_if.io_select_n     = 1'b1;
    assign slot_if.dev_select_n    = dev_select_n;
    assign slot_if.io_strobe_n     = 1'b1;
    assign slot_if.config_select_n = config_select_n;
    assign slot_if.card_config     = 32'd0;
    assign slot_if.card_enable     = card_enable;

    integer errors = 0;
    bit double_strobe = 0;

    // ---- host (ESP32 / SPACE 3) port ---------------------------------------
    task automatic host_write(input [15:0] a, input [7:0] d);
        begin
            @(posedge clk); host_addr = a; host_wdata = d; host_wr = 1'b1;
            @(posedge clk); host_wr = 1'b0;
            @(posedge clk);
        end
    endtask
    task automatic host_read(input [15:0] a, output [7:0] d);
        begin
            @(posedge clk); host_addr = a; host_wr = 1'b0;
            @(posedge clk); @(posedge clk); #1 d = host_rdata;
        end
    endtask

    // ---- 6502/65816 bus cycle: strobe at STROBE_TICK, CPU latches at the end --
    task automatic bus_cycle(input [3:0] reg_a, input wr, input [7:0] wd, output [7:0] rd, output bit stable);
        reg [7:0] first;
        integer t;
        begin
            addr = 16'hC080 | {12'h0, SLOT, 4'h0} | {12'h0, reg_a};
            rw_n = !wr; data = wr ? wd : 8'hxx; dev_select_n = 1'b0;
            repeat (PHI0_TICKS) @(posedge clk);
            phi0 = 1'b1; stable = 1;
            for (t = 0; t < PHI0_TICKS; t++) begin
                @(posedge clk);
                strobe <= (t == STROBE_TICK) || (double_strobe && t == STROBE_TICK + 5);
                #1;
                if (!wr) begin
                    if (t == 3) first = data_o;
                    else if (t > 3 && data_o !== first) stable = 0;
                end
            end
            #1 rd = data_o;                 // end of phi0: the CPU's latch point
            strobe <= 1'b0;
            @(posedge clk);
            phi0 = 1'b0; dev_select_n = 1'b1; rw_n = 1'b1; addr = 16'h0; data = 8'h0;
            repeat (PHI0_TICKS * 2) @(posedge clk);
        end
    endtask
    task automatic cpu_write(input [3:0] r, input [7:0] d);
        reg [7:0] x; bit s; begin bus_cycle(r, 1, d, x, s); end
    endtask
    task automatic cpu_read(input [3:0] r, output [7:0] d);
        bit s; begin bus_cycle(r, 0, 8'h0, d, s);
            if (!s) begin $display("FAIL: read of reg %0d changed during phi0", r); errors++; end
        end
    endtask
    task automatic set_addr(input [15:0] a);
        begin cpu_write(4'h5, a[15:8]); cpu_write(4'h6, a[7:0]); end
    endtask
    task automatic expect8(input string what, input [7:0] got, input [7:0] exp);
        begin
            if (got !== exp) begin $display("FAIL: %s = %02x, expected %02x", what, got, exp); errors++; end
        end
    endtask

    integer HB = 13;
    // host XFER write: bytes every HB clk
    task automatic hx_write(input [15:0] a, input integer n, input [7:0] seed);
        integer k; begin
            for (k = 0; k < n; k++) begin
                @(posedge clk); host_addr = a + k[15:0]; host_wdata = seed + k[7:0]; host_wr = 1'b1;
                @(posedge clk); host_wr = 1'b0;
                repeat (HB - 2) @(posedge clk);
            end
        end
    endtask
    // host XFER read: start announced 4 byte slots early
    task automatic hx_read(input [15:0] a, input integer n, input [7:0] seed, input string what);
        integer k; reg [7:0] d; begin
            @(posedge clk); h_start = 1'b1; h_start_addr = a;
            @(posedge clk); h_start = 1'b0;
            repeat (4 * HB) @(posedge clk);
            h_sel = 1'b1;
            for (k = 0; k < n; k++) begin
                @(posedge clk); host_addr = a + k[15:0];
                @(posedge clk); @(posedge clk); #1 d = host_rdata;
                if (d !== (seed + k[7:0])) begin
                    if (errors < 40) $display("FAIL: %s host byte %0d @%04x = %02x exp %02x", what, k, a + k[15:0], d, seed + k[7:0]);
                    errors++;
                end
                repeat (HB - 3) @(posedge clk);
            end
            h_sel = 1'b0;
        end
    endtask
    task automatic run_suite(input string name);
        reg [7:0] b; integer i;
        begin
            $display("--- %s ---", name);
            cpu_write(4'h4, 8'h03);
            // Apple writes a 100-byte frame into TX at 0x4000, host reads it
            set_addr(16'h4000);
            for (i = 0; i < 100; i++) cpu_write(4'h7, 8'h10 + i[7:0]);
            repeat (200) @(posedge clk);
            hx_read(16'h4000, 100, 8'h10, "TX");
            // host writes a 100-byte frame into RX at 0x6000, Apple reads it
            hx_write(16'h6000, 100, 8'h80);
            repeat (200) @(posedge clk);
            set_addr(16'h6000);
            for (i = 0; i < 100; i++) begin cpu_read(4'h7, b);
                if (b !== (8'h80 + i[7:0])) begin if (errors < 40) $display("FAIL: RX apple byte %0d = %02x exp %02x", i, b, 8'h80 + i[7:0]); errors++; end end
            // Apple reads a 2-byte header then jumps (IP65 style), unaligned
            hx_write(16'h6103, 40, 8'h30);
            set_addr(16'h6103); cpu_read(4'h7, b); expect8("hdr0", b, 8'h30); cpu_read(4'h7, b); expect8("hdr1", b, 8'h31);
            set_addr(16'h6105);
            for (i = 2; i < 40; i++) begin cpu_read(4'h7, b); expect8($sformatf("rx2[%0d]", i), b, 8'h30 + i[7:0]); end
            // second TX frame right after, unaligned, and read in two chunks
            set_addr(16'h4067);
            for (i = 0; i < 61; i++) cpu_write(4'h7, 8'hC0 + i[7:0]);
            hx_read(16'h4067, 30, 8'hC0, "TX2a");
            hx_read(16'h4067 + 30, 31, 8'hC0 + 30, "TX2b");
            // Apple write then immediate Apple read-back
            set_addr(16'h5001); cpu_write(4'h7, 8'h5A); cpu_write(4'h7, 8'hA5);
            set_addr(16'h5001); cpu_read(4'h7, b); expect8("rb0", b, 8'h5A); cpu_read(4'h7, b); expect8("rb1", b, 8'hA5);
            $display("    late: apple %0d host %0d drops %0d errors %0d", dbg_a_late, dbg_h_late, dbg_drop, errors);
        end
    endtask

    initial begin
        repeat (4) @(posedge clk);
        reset_n = 1'b1;
        repeat (4) @(posedge clk);
        card_enable = 1'b1; config_select_n = 1'b0;
        repeat (2) @(posedge clk);
        config_select_n = 1'b1;
        repeat (4) @(posedge clk);
        double_strobe = 0; LAT = 12; run_suite("single strobe, LAT 12");
        double_strobe = 1; LAT = 22; run_suite("double strobe, LAT 22");
        // LAT is clk per memory request. hyperram_ctrl measures 14 for a
        // one-word read; 12 and 22 bracket that with one foreign transaction
        // ahead. The host read side has no back-pressure: at ~40 clk per
        // request it returns 0xFF for words that are not there yet (known
        // limit, counted by dbg_buf_h_late on hardware).
        if (errors == 0) $display("UTHERNET2 EXT RESULT: PASS");
        else $display("UTHERNET2 EXT RESULT: FAIL (%0d)", errors);
        $finish;
    end
endmodule
