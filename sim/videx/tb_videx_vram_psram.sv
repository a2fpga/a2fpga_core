// Testbench for hdl/videx/videx_vram_psram.sv against a behavioural memory
// port (hyperram_ports contract: 2-slot queue, in-order, ready per read).
// A generator model walks scanlines the way videx_gen does (four requests
// per word, a fixed glyph period) while a CPU model writes and reads back at
// bus rate; every answer is checked against a reference array.
`timescale 1ns / 1ps
module tb;
    reg clk = 0; always #9.26 clk = ~clk;   // 54 MHz
    reg rst_n = 0;

    reg         wr = 0;  reg [10:0] wr_addr = 0; reg [7:0] wr_data = 0;
    reg         gen_rd = 0; reg [8:0] gen_addr = 0;
    wire [31:0] gen_data; wire gen_valid;
    reg         cpu_rd = 0; reg [10:0] cpu_addr = 0;
    wire [7:0]  cpu_data; wire cpu_valid;
    wire        m_rd, m_wr; wire [20:0] m_addr; wire [31:0] m_data; wire [3:0] m_be;
    wire        m_avail; reg m_ready = 0; reg [31:0] m_q = 0;

    videx_vram_psram dut (
        .clk(clk), .rst_n(rst_n),
        .wr_i(wr), .wr_addr_i(wr_addr), .wr_data_i(wr_data),
        .gen_rd_i(gen_rd), .gen_addr_i(gen_addr), .gen_data_o(gen_data), .gen_valid_o(gen_valid),
        .cpu_rd_i(cpu_rd), .cpu_addr_i(cpu_addr), .cpu_data_o(cpu_data), .cpu_valid_o(cpu_valid),
        .mem_rd_o(m_rd), .mem_wr_o(m_wr), .mem_addr_o(m_addr), .mem_data_o(m_data), .mem_be_o(m_be),
        .mem_available_i(m_avail), .mem_ready_i(m_ready), .mem_q_i(m_q)
    );

    // ---- memory port model ----
    integer LAT = 16;          // cycles per transaction (~300 ns)
    integer STALL = 0;         // max extra random cycles (other ports' traffic)
    reg [31:0] mem [0:511];
    reg [57:0] q [0:1]; integer qn = 0; integer busy = 0;
    reg [57:0] act;
    assign m_avail = (qn < 2);
    integer i, seed = 1;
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
                        if (act[53+i]) mem[act[40:32]][8*i +: 8] = act[8*i +: 8];
                end else begin
                    m_ready <= 1; m_q <= mem[act[40:32]];
                end
            end
        end else if (qn > 0) begin
            act = q[0]; q[0] = q[1]; qn = qn - 1;
            busy = LAT + (STALL ? ($urandom(seed) % (STALL + 1)) : 0);
        end
    end

    // ---- reference + checks ----
    reg [7:0] ref_m [0:2047];
    integer errors = 0, gen_reqs = 0, gen_lat_max = 0, late = 0, cpu_reads = 0, cpu_lat_max = 0;
    integer GLYPH = 32;        // clk cycles per character (8 ticks x 4 cycles)

    task automatic cpu_write(input [10:0] a, input [7:0] d);
        begin
            @(posedge clk); wr <= 1; wr_addr <= a; wr_data <= d; ref_m[a] = d;
            @(posedge clk); wr <= 0;
        end
    endtask

    task automatic cpu_read(input [10:0] a);
        integer n;
        begin
            @(posedge clk); cpu_rd <= 1; cpu_addr <= a; n = 0;
            @(posedge clk);
            while (!cpu_valid) begin @(posedge clk); n = n + 1; end
            #1 if (cpu_data !== ref_m[a]) begin
                errors = errors + 1;
                $display("CPU READ MISMATCH a=%h got %h want %h", a, cpu_data, ref_m[a]);
            end
            cpu_reads = cpu_reads + 1; if (n > cpu_lat_max) cpu_lat_max = n;
            @(posedge clk); cpu_rd <= 0;
        end
    endtask

    // one scanline: 80 characters from base, one glyph period apart after
    // the first; the first of a line may take as long as it likes
    task automatic gen_line(input [10:0] base);
        integer c, n; reg [10:0] a; reg [7:0] got; reg [31:0] want;
        begin
            for (c = 0; c < 80; c = c + 1) begin
                a = (base + c) & 11'h7FF;
                @(posedge clk); gen_rd <= 1; gen_addr <= a[10:2];
                @(posedge clk); gen_rd <= 0; n = 1;
                while (!gen_valid) begin @(posedge clk); n = n + 1; end
                #1 got = gen_data[8*a[1:0] +: 8];
                gen_reqs = gen_reqs + 1;
                if (c > 0) begin
                    if (n > gen_lat_max) gen_lat_max = n;
                    if (n > GLYPH - 6) late = late + 1;      // fetch FSM overhead
                end
                if (!cpu_busy && got !== ref_m[a]) begin
                    errors = errors + 1;
                    $display("GEN MISMATCH a=%h got %h want %h t=%0t", a, got, ref_m[a], $time);
                end
                if (c > 0) repeat (GLYPH - n - 1) @(posedge clk);
            end
        end
    endtask

    reg cpu_busy = 0;          // CPU writes in progress: generator may see either value
    integer k, ln, pass;

    initial begin
        for (k = 0; k < 2048; k = k + 1) ref_m[k] = k * 7 + 3;
        for (k = 0; k < 512; k = k + 1)
            mem[k] = {ref_m[4*k+3], ref_m[4*k+2], ref_m[4*k+1], ref_m[4*k]};
        repeat (5) @(posedge clk); rst_n = 1;

        for (pass = 0; pass < 3; pass = pass + 1) begin
            STALL = (pass == 0) ? 0 : (pass == 1) ? 24 : 40;
            // quiet CPU: display only, aligned and unaligned bases, wrap
            for (ln = 0; ln < 12; ln = ln + 1) gen_line(ln * 80 + ln);
            gen_line(11'd2000);                         // wraps 0x7FF -> 0
            // CPU writes then read-back with the generator idle
            for (k = 0; k < 64; k = k + 1) begin
                cpu_write($urandom(seed) & 11'h7FF, $urandom(seed));
                repeat (50) @(posedge clk);
            end
            for (k = 0; k < 2048; k = k + 37) begin cpu_read(k); repeat (20) @(posedge clk); end
            // CPU writing into the row being displayed (values may be either
            // old or new while cpu_busy), then settled lines must be exact
            fork
                begin
                    cpu_busy = 1;
                    for (k = 0; k < 60; k = k + 1) begin
                        cpu_write(11'd400 + ($urandom(seed) % 100), $urandom(seed));
                        repeat (214) @(posedge clk);   // ~4 us: as fast as a 6502 loop stores
                    end
                    repeat (200) @(posedge clk); cpu_busy = 0;
                end
                begin
                    for (ln = 0; ln < 9; ln = ln + 1) gen_line(11'd403);
                end
            join
            for (ln = 0; ln < 4; ln = ln + 1) gen_line(11'd403);
            for (k = 400; k < 520; k = k + 1) begin cpu_read(k); repeat (4) @(posedge clk); end
            $display("pass %0d STALL<=%0d: gen reqs %0d, max mid-line latency %0d clk, late %0d; cpu reads %0d, max latency %0d clk; errors %0d",
                     pass, STALL, gen_reqs, gen_lat_max, late, cpu_reads, cpu_lat_max, errors);
        end
        if (errors == 0 && late == 0) $display("PASS"); else $display("FAIL");
        $finish;
    end

    initial begin #200_000_000; $display("FAIL: timeout"); $finish; end
endmodule
