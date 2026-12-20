`timescale 1ns/1ps
module tb;
  GSR GSR(.GSRI(1'b1));
  reg wclk=0, rclk=0; always #6.173 wclk=~wclk; always #4.938 rclk=~rclk;
  reg we=0, re=0; reg [3:0] wa=0, ra=0; reg [79:0] wd=0;
  wire [79:0] qa, qb;
  dphy_sym_fifo_mem #(.REGS(1)) a(.wclk(wclk),.we(we),.waddr(wa),.wdata(wd),.rclk(rclk),.re(re),.raddr(ra),.rdata(qa));
  dphy_sym_fifo_mem #(.REGS(0)) b(.wclk(wclk),.we(we),.waddr(wa),.wdata(wd),.rclk(rclk),.re(re),.raddr(ra),.rdata(qb));
  // FIFO-like stimulus: the read address trails the write address by 2..12
  integer nw=0, nr=0, err=0, chk=0, lag;
  always @(posedge wclk) begin
    we <= ($random % 8) != 0;
    if (we) begin wa <= wa + 1; nw = nw + 1; end
    wd <= {$random, $random, $random};
  end
  always @(posedge rclk) begin
    lag = nw - nr;
    re <= (lag > 3) && (($random % 4) != 0);
    if (re) begin ra <= ra + 1; nr = nr + 1; end
  end
  always @(negedge rclk) begin
    chk = chk + 1;
    if (qa !== qb) begin err = err + 1; if (err < 6) $display("MISMATCH t=%0t regs=%h bsram=%h", $time, qa, qb); end
  end
  initial begin
    #2_000_000;
    $display("%s: %0d checks, %0d writes, %0d reads, %0d mismatches", err ? "FAIL" : "PASS", chk, nw, nr, err);
    $finish;
  end
endmodule
