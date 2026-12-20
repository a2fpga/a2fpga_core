// Testbench for hdl/uthernet2/uthernet2_buf_psram.sv against a behavioural
// memory port (hyperram_ports contract). The Apple side moves its pointer and
// reads/writes at bus rate (>= 1 us apart); the host side issues the early
// read-start, then streams bytes at the link rate (one address every
// HBYTE clk, data expected one clk after the address), and writes frames at
// the same rate. Everything is checked against a reference array.
`timescale 1ns / 1ps
module tb;
    reg clk = 0; always #9.26 clk = ~clk;   // 54 MHz
    reg rst_n = 0;

    reg         a_valid = 0; reg [13:0] a_ptr = 0; wire [7:0] a_q; wire a_ok;
    reg         a_wr = 0; reg [7:0] a_wdata = 0;
    reg         h_start = 0; reg [13:0] h_start_addr = 0;
    reg         h_sel = 0; reg [13:0] h_addr = 0; wire [7:0] h_q; wire h_ok;
    reg         h_wr = 0; reg [13:0] h_waddr = 0; reg [7:0] h_wdata = 0;
    wire        m_rd, m_wr; wire [20:0] m_addr; wire [31:0] m_data; wire [3:0] m_be;
    wire        m_avail; reg m_ready = 0; reg [31:0] m_q = 0;
    wire [7:0]  drops;

    uthernet2_buf_psram dut (
        .clk(clk), .rst_n(rst_n),
        .a_ptr_valid_i(a_valid), .a_ptr_i(a_ptr), .a_q_o(a_q), .a_ok_o(a_ok),
        .a_wr_i(a_wr), .a_wdata_i(a_wdata),
        .h_start_i(h_start), .h_start_addr_i(h_start_addr),
        .h_rd_sel_i(h_sel && !h_wr), .h_rd_addr_i(h_wr ? h_waddr : h_addr), .h_q_o(h_q), .h_ok_o(h_ok),
        .h_wr_i(h_wr), .h_waddr_i(h_waddr), .h_wdata_i(h_wdata),
        .mem_rd_o(m_rd), .mem_wr_o(m_wr), .mem_addr_o(m_addr), .mem_data_o(m_data), .mem_be_o(m_be),
        .mem_available_i(m_avail), .mem_ready_i(m_ready), .mem_q_i(m_q),
        .dbg_wr_drop_o(drops)
    );

    // ---- memory port model: read 14 clk, write 10 clk ----
    // The arbiter is static-priority and non-preemptive, and this client sits
    // above the framebuffer ports: a request that finds the port idle may
    // wait for one foreign transaction already in flight (0..STALL clk, the
    // 8-word framebuffer burst is ~21); a request already queued behind our
    // own transaction is picked next and does not. STALL_ALL=1 charges every
    // transaction instead (a client BELOW a saturated port).
    integer STALL = 0; integer STALL_ALL = 0; integer was_idle = 1;
    reg [31:0] mem [0:4095];
    reg [57:0] q [0:1]; integer qn = 0; integer busy = 0;
    reg [57:0] act;
    assign m_avail = (qn < 2);
    integer i, seed = 7;
    always @(posedge clk) begin
        m_ready <= 0;
        if (m_rd || m_wr) begin
            if (qn == 2) begin $display("FAIL: request while not available"); $finish; end
            q[qn] = {m_wr, m_be, m_addr, m_data}; qn = qn + 1;
        end
        if (busy > 0) begin
            busy = busy - 1;
            if (busy == 0) begin
                if (act[57]) begin
                    for (i = 0; i < 4; i = i + 1)
                        if (act[53+i]) mem[act[43:32]][8*i +: 8] = act[8*i +: 8];
                end else begin
                    m_ready <= 1; m_q <= mem[act[43:32]];
                end
            end
        end else if (qn > 0) begin
            act = q[0]; q[0] = q[1]; qn = qn - 1;
            busy = (act[57] ? 10 : 14) + ((STALL && (was_idle || STALL_ALL)) ? ($urandom(seed) % (STALL + 1)) : 0);
            was_idle = 0;
        end else was_idle = 1;
    end

    // ---- reference ----
    reg [7:0] ref_m [0:16383];
    integer errors = 0, a_late = 0, h_late = 0, a_reads = 0, h_reads = 0;
    integer ABUS = 54;        // clk per Apple bus cycle
    // A 6502 cannot touch the data port on consecutive cycles: the tightest
    // unrolled loop (LDA/STA abs) reaches it every 4th cycle. AGAP is the
    // spacing used here, with the pointer increment early in it.
    integer AGAP = 3 * 54;
    integer HBYTE = 13;       // clk per host link byte (4 MHz -> 13.5)

    // Apple: set the pointer (two register writes a bus cycle apart in real
    // life: model the transient with the low byte landing a cycle later)
    task automatic a_set(input [13:0] p);
        begin
            @(posedge clk); a_valid <= 1; a_ptr <= {p[13:8], a_ptr[7:0]};
            repeat (ABUS) @(posedge clk);
            a_ptr <= p;
            repeat (2 * ABUS) @(posedge clk);       // next instruction's fetch at least
        end
    endtask
    // Apple data read at the pointer, then auto-increment at cycle end
    task automatic a_read;
        begin
            a_reads = a_reads + 1;
            if (!a_ok) a_late = a_late + 1;
            else if (a_q !== ref_m[a_ptr]) begin
                errors = errors + 1;
                $display("APPLE READ MISMATCH p=%h got %h want %h t=%0t", a_ptr, a_q, ref_m[a_ptr], $time);
            end
            repeat (10) @(posedge clk);
            a_ptr <= a_ptr + 14'd1;
            repeat (AGAP - 10) @(posedge clk);
        end
    endtask
    task automatic a_write(input [7:0] d);
        begin
            a_wr <= 1; a_wdata <= d; ref_m[a_ptr] = d;
            @(posedge clk); a_wr <= 0;
            repeat (10) @(posedge clk);
            a_ptr <= a_ptr + 14'd1;
            repeat (AGAP - 11) @(posedge clk);
        end
    endtask

    // Host XFER read of n bytes from a: start notice, 4 byte slots, then data
    task automatic h_read(input [13:0] a, input integer n);
        integer k; reg [13:0] x;
        begin
            @(posedge clk); h_start <= 1; h_start_addr <= a;
            @(posedge clk); h_start <= 0;
            repeat (4 * HBYTE) @(posedge clk);
            h_sel <= 1;
            for (k = 0; k < n; k = k + 1) begin
                x = a + k;
                h_addr <= x;
                @(posedge clk); @(posedge clk); #1;     // data one clk after the address
                h_reads = h_reads + 1;
                if (!h_ok) begin h_late = h_late + 1; $display("HOST LATE a=%h k=%0d t=%0t", x, k, $time); end
                else if (h_q !== ref_m[x]) begin
                    errors = errors + 1;
                    $display("HOST READ MISMATCH a=%h got %h want %h t=%0t", x, h_q, ref_m[x], $time);
                end
                repeat (HBYTE - 2) @(posedge clk);
            end
        end
    endtask
    task automatic h_write(input [13:0] a, input integer n);
        integer k; reg [13:0] x; reg [7:0] d;
        begin
            for (k = 0; k < n; k = k + 1) begin
                x = a + k; d = $urandom(seed);
                @(posedge clk); h_wr <= 1; h_waddr <= x; h_wdata <= d; ref_m[x] = d;
                @(posedge clk); h_wr <= 0;
                repeat (HBYTE - 2) @(posedge clk);
            end
        end
    endtask

    integer k, pass;
    initial begin
        for (k = 0; k < 16384; k = k + 1) ref_m[k] = k * 5 + 1;
        for (k = 0; k < 4096; k = k + 1)
            mem[k] = {ref_m[4*k+3], ref_m[4*k+2], ref_m[4*k+1], ref_m[4*k]};
        repeat (5) @(posedge clk); rst_n = 1;

        for (pass = 0; pass < 3; pass = pass + 1) begin
            STALL = (pass == 0) ? 0 : 21; STALL_ALL = (pass == 2);

            // 1. Apple reads a run (RX side), unaligned start
            a_set(14'h2003 + pass); for (k = 0; k < 300; k = k + 1) a_read;

            // 2. Apple writes a TX frame, then the host reads it back
            a_set(14'h0101); for (k = 0; k < 200; k = k + 1) a_write($urandom(seed));
            repeat (200) @(posedge clk);
            h_read(14'h0101, 200);

            // 3. Host writes an RX frame, then the Apple reads it
            h_write(14'h2401 + pass, 333);
            repeat (100) @(posedge clk);
            a_set(14'h2401 + pass); for (k = 0; k < 333; k = k + 1) a_read;

            // 4. Apple's pointer is parked where the host writes next (stale
            //    cache hazard), and it reads WITHOUT setting the pointer again
            a_set(14'h3000); a_read;                 // pointer now 0x3001, word cached
            h_write(14'h3000, 64);
            repeat (ABUS) @(posedge clk);
            for (k = 0; k < 60; k = k + 1) a_read;

            // 5. Both at once: host streams a frame out of TX while the Apple
            //    reads RX; then host writes RX while the Apple writes TX
            fork
                h_read(14'h0101, 200);
                begin a_set(14'h2401 + pass); for (k = 0; k < 50; k = k + 1) a_read; end
            join
            fork
                h_write(14'h2800, 400);
                begin a_set(14'h0800); for (k = 0; k < 90; k = k + 1) a_write($urandom(seed)); end
            join
            repeat (200) @(posedge clk);
            h_read(14'h0800, 90);
            a_set(14'h2800); for (k = 0; k < 400; k = k + 1) a_read;

            // 6. Host read crossing nothing in between two XFERs (ring wrap is
            //    two XFERs in the firmware)
            h_read(14'h1FF0, 16); h_read(14'h0000, 16);

            $display("pass %0d STALL<=%0d all=%0d: apple reads %0d (late %0d), host reads %0d (late %0d), drops %0d, errors %0d",
                     pass, STALL, STALL_ALL, a_reads, a_late, h_reads, h_late, drops, errors);
        end
        // memory must equal the reference at the end (all writes landed)
        repeat (400) @(posedge clk);
        for (k = 0; k < 16384; k = k + 1)
            if (mem[k >> 2][8*(k & 3) +: 8] !== ref_m[k]) begin
                errors = errors + 1;
                if (errors < 10) $display("FINAL MEM MISMATCH a=%h mem %h ref %h", k, mem[k >> 2][8*(k & 3) +: 8], ref_m[k]);
            end
        if (errors == 0 && a_late == 0 && h_late == 0 && drops == 0) $display("PASS");
        else $display("FAIL errors=%0d a_late=%0d h_late=%0d drops=%0d", errors, a_late, h_late, drops);
        $finish;
    end
    initial begin #2_000_000_000; $display("FAIL: timeout"); $finish; end
endmodule
