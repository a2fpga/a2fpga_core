
module sdpram32 #(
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

    // force pipeline read mode, per GowinSynthesis Coding Templates
    // Necessary to avoid potential glitches in read data if
    // write address and read address are the same
    reg [31:0] read_data_r;

    // One 8-bit array per byte lane. A single 32-bit array with per-byte
    // writes is not inferred as BSRAM by Gowin V1.9.12.04-1 when the byte
    // enables are one-hot by construction (error IF0008); see "Gowin synthesis
    // quirks" in docs/gotchas.md and the check in sim/sdpram32.
    for (genvar lane = 0; lane < 4; lane++) begin : g_lane
        reg [7:0] mem [2**ADDR_WIDTH-1:0];

        always_ff @(posedge clk) begin
            // Keep write and read paths independent so scan reads can continue
            // during CPU writes (critical for VGC animation stability).
            if (write_enable && byte_enable[lane])
                mem[write_addr] <= write_data[8*lane +: 8];
            if (read_enable)
                read_data_r[8*lane +: 8] <= mem[read_addr];
        end
    end

    always_ff @(posedge clk)
        read_data <= read_data_r;

endmodule
