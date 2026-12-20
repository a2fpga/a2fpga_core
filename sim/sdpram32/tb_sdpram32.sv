// Equivalence check for hdl/support/sdpram32.sv: the byte-lane RAM against the
// single 32-bit array it replaced (2026-12-15), compared on every clock with
// `===`. Small address space so same-address read/write collisions are common.
`timescale 1ns/1ps

// The module as it was before the split into byte lanes.
module sdpram32_ref #(
        parameter ADDR_WIDTH = 10
) (
        input clk,
        input [ADDR_WIDTH-1:0] write_addr,
        input [31:0] write_data,
        input write_enable,
        input [3:0] byte_enable,
        input [ADDR_WIDTH-1:0] read_addr,
        input read_enable,
        output reg [31:0] read_data
);
    reg [31:0] mem [2**ADDR_WIDTH-1:0];
    reg [31:0] read_data_r;

    always_ff @(posedge clk) begin
            if (write_enable) begin
                if (byte_enable[0])
                    mem[write_addr][7:0] <= write_data[7:0];
                if (byte_enable[1])
                    mem[write_addr][15:8] <= write_data[15:8];
                if (byte_enable[2])
                    mem[write_addr][23:16] <= write_data[23:16];
                if (byte_enable[3])
                    mem[write_addr][31:24] <= write_data[31:24];
            end
            if (read_enable) begin
                    read_data_r <= mem[read_addr];
            end
            read_data <= read_data_r;
    end
endmodule

module tb_sdpram32;
    localparam AW = 4;
    localparam CYCLES = 200000;

    reg clk = 0;
    always #5 clk = ~clk;

    reg [AW-1:0] wa, ra;
    reg [31:0] wd;
    reg we = 0, re = 0;
    reg [3:0] be = 0;
    wire [31:0] q_new, q_ref;

    sdpram32     #(.ADDR_WIDTH(AW)) u_new (.clk(clk), .write_addr(wa), .write_data(wd),
        .write_enable(we), .byte_enable(be), .read_addr(ra), .read_enable(re), .read_data(q_new));
    sdpram32_ref #(.ADDR_WIDTH(AW)) u_ref (.clk(clk), .write_addr(wa), .write_data(wd),
        .write_enable(we), .byte_enable(be), .read_addr(ra), .read_enable(re), .read_data(q_ref));

    integer i, errors = 0, collisions = 0, be_seen = 0, known = 0;

    task tick; begin
        @(posedge clk);
        if (we && re && wa == ra && be != 0) collisions = collisions + 1;
        if (we) be_seen = be_seen | (1 << be);
        @(negedge clk);
        if (q_new !== q_ref) begin
            errors = errors + 1;
            if (errors < 10) $display("MISMATCH t=%0t new=%h ref=%h", $time, q_new, q_ref);
        end
        if (^q_ref !== 1'bx) known = known + 1;
    end endtask

    initial begin
        @(negedge clk);
        // Two-clock read latency: write, read strobe, one more clock.
        wa = 3; wd = 32'h89ABCDEF; be = 4'hF; we = 1; ra = 3; re = 0; tick;
        we = 0; re = 1; tick;
        if (q_new === 32'h89ABCDEF) begin errors = errors + 1; $display("data one clock early"); end
        re = 0; tick;
        if (q_new !== 32'h89ABCDEF) begin errors = errors + 1; $display("latency is not two clocks"); end
        // Collision returns the old word.
        wd = 32'h11223344; be = 4'b0100; we = 1; re = 1; tick;
        we = 0; re = 0; tick;
        if (q_new !== 32'h89ABCDEF) begin errors = errors + 1; $display("collision read is not old data"); end
        re = 1; tick; re = 0; tick;
        if (q_new !== 32'h8922CDEF) begin errors = errors + 1; $display("byte write wrong: %h", q_new); end

        for (i = 0; i < CYCLES; i = i + 1) begin
            wa = $urandom; wd = $urandom; we = $urandom; be = $urandom;
            re = ($urandom % 4) != 0;
            ra = ($urandom % 3) == 0 ? wa : $urandom;
            tick;
        end

        if (be_seen != 32'hFFFF || collisions < 1000 || known < CYCLES/2) begin
            errors = errors + 1; $display("stimulus did not cover the cases");
        end
        $display("%0d cycles, %0d same-address collisions, %0d mismatches", CYCLES, collisions, errors);
        if (errors != 0) begin $display("FAIL"); $fatal(1); end
        $display("PASS");
        $finish;
    end
endmodule
