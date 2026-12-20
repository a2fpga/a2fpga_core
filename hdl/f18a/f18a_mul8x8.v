//
// F18A tile engine: the bitmap layer's 8 x 8 unsigned multiply (line number
// times row width), as its own module so a board can choose how it is built.
// This is the portable version: an inferred product. GW5A boards list
// f18a_mul8x8_gw5a.v instead, where it is a named DSP cell that a placement
// constraint can reach.
//
module f18a_mul8x8 (
    input  wire [7:0]  a,
    input  wire [7:0]  b,
    output wire [15:0] p
);
    assign p = a * b;
endmodule
