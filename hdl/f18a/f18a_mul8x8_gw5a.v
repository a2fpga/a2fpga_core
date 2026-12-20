//
// F18A tile engine: the bitmap layer's 8 x 8 unsigned multiply, GW5A version
// (see f18a_mul8x8.v for the portable one; a project lists exactly one).
//
// An explicitly instantiated MULT12X12 named m_bml. Inferred, the cell gets a
// synthesizer-generated name that changes from build to build (n836_s,
// n914_s, ...), so no placement constraint can hold it; and on a device whose
// DSP blocks are one row (GW5A-25) an unpinned DSP cell lands wherever the
// row is free and its logic follows. Pin it as
//   INS_LOC "<path>/inst_tiles/u_bml_mul/m_bml" DSP_Rr[k][A];
// Operands are unsigned 8-bit, zero-extended into the signed 12-bit inputs.
//
module f18a_mul8x8 (
    input  wire [7:0]  a,
    input  wire [7:0]  b,
    output wire [15:0] p
);
    wire [23:0] d_w;
    MULT12X12 #(.AREG_CLK("BYPASS"), .BREG_CLK("BYPASS"), .PREG_CLK("BYPASS"), .OREG_CLK("BYPASS"))
        m_bml (.DOUT(d_w), .A({4'b0000, a}), .B({4'b0000, b}), .CLK(2'b00), .CE(2'b00), .RESET(2'b00));
    assign p = d_w[15:0];
endmodule
