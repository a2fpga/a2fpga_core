//
// Behavioural stand-in for hyperram_ctrl's user side (the hr_* interface of
// hyperram_ports), for benches that need the arbiter and its clients but
// not the pins: one transaction at a time, word-addressed memory, the
// transaction lengths hyperram_ctrl's header gives for CK 108 / L = 6
// (clk cycles from req to the next possible req):
//     write 1 / 4 / 16 words: 10 / 13 / 25       read 1 / 4 / 16: 14 / 17 / 29
// plus, on STRETCH_PCT % of the transactions, STRETCH extra cycles (a
// refresh collision's doubled latency).
//
// The pin-level controller, PHY and device are covered by the iverilog
// suites in boards/a2p25/tests (make hyperram_ports / xccela).
//
`timescale 1ns / 1ps

module hr_ctrl_model #(
    parameter AW          = 21,
    parameter WR_BASE     = 10,
    parameter RD_BASE     = 14,
    parameter STRETCH_PCT = 5,
    parameter STRETCH     = 6
) (
    input  wire          clk,
    input  wire          rst_n,

    output logic         ready,
    output logic         init_done,
    input  wire          req,
    input  wire          we,
    input  wire [AW-1:0] addr,
    input  wire [4:0]    len,
    input  wire [31:0]   wdata,
    input  wire [3:0]    wbe,
    input  wire          wbuf_we,
    input  wire [3:0]    wbuf_idx,
    input  wire [31:0]   wbuf_data,
    input  wire [3:0]    wbuf_be,
    output logic         rvalid,
    output logic [31:0]  rdata,
    output logic         done
);
    // Power-up content: a pattern no test writes (the address in the low
    // half), so a read of a never-written word is recognisable.
    logic [31:0] mem     [0:(1<<AW)-1];
    bit          written [0:(1<<AW)-1];
    initial for (int i = 0; i < (1<<AW); i++) mem[i] = {16'hDEAD, i[15:0]};

    logic [31:0] wbuf    [0:15];
    logic [3:0]  wbuf_en [0:15];

    logic          busy;
    logic          c_we;
    logic [AW-1:0] c_addr;
    logic [4:0]    c_len;
    int            cnt, total, init_cnt;

    function automatic [31:0] merge(input [31:0] old, input [31:0] nw, input [3:0] be);
        merge = {be[3] ? nw[31:24] : old[31:24], be[2] ? nw[23:16] : old[23:16],
                 be[1] ? nw[15:8]  : old[15:8],  be[0] ? nw[7:0]   : old[7:0]};
    endfunction

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            ready     <= 1'b0;
            init_done <= 1'b0;
            rvalid    <= 1'b0;
            done      <= 1'b0;
            busy      <= 1'b0;
            init_cnt  <= 0;
        end else begin
            rvalid <= 1'b0;
            done   <= 1'b0;
            if (init_cnt < 200) begin
                init_cnt <= init_cnt + 1;
                if (init_cnt == 199) begin init_done <= 1'b1; ready <= 1'b1; end
            end
            if (wbuf_we) begin
                wbuf[wbuf_idx]    <= wbuf_data;
                wbuf_en[wbuf_idx] <= wbuf_be;
            end
            if (!busy) begin
                if (req && ready) begin
                    busy   <= 1'b1;
                    ready  <= 1'b0;
                    c_we   <= we;
                    c_addr <= addr;
                    c_len  <= len;
                    cnt    <= 0;
                    total  <= (we ? WR_BASE : RD_BASE) + int'(len) - 1 +
                              (($urandom_range(99) < STRETCH_PCT) ? STRETCH : 0);
                    if (we) begin
                        mem[addr]     <= merge(mem[addr], wdata, wbe);
                        written[addr] <= 1'b1;
                        for (int k = 1; k < int'(len); k++) begin
                            mem[addr + AW'(k)]     <= merge(mem[addr + AW'(k)], wbuf[k], wbuf_en[k]);
                            written[addr + AW'(k)] <= 1'b1;
                        end
                    end
                end
            end else begin
                cnt <= cnt + 1;
                if (!c_we && cnt >= total - 2 - int'(c_len) && cnt < total - 2) begin
                    rvalid <= 1'b1;
                    rdata  <= mem[c_addr + AW'(cnt - (total - 2 - int'(c_len)))];
                end
                if (cnt == total - 2) done <= 1'b1;
                if (cnt == total - 1) begin busy <= 1'b0; ready <= 1'b1; end
            end
        end
    end
endmodule
