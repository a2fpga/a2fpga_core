`timescale 1ns/1ps
// 9918 raster counter of boards/a2p25/hdl/top.sv (g_ssp): the old free-running
// counter against the one that waits for the Apple generator, with a model of
// the generator start (PIXEL_START_TICK 10, WARMUP 4) and the writer capture.
// The model was derived by reading apple_video_gen / framebuffer_writer; it is
// not the real generator. Run: iverilog -g2012 -o /tmp/t.vvp tb_vdp_raster.sv && vvp -n /tmp/t.vvp
module tb;
  reg clk=0; always #5 clk=~clk;
  reg hsync=0; reg [8:0] scanline=0; integer late=0; // extra clk cycles before primed
  // --- generator/writer timing model
  reg [1:0] gap; wire tick=(gap==0);
  reg [4:0] htick; reg [9:0] pixcnt; reg active; integer since; reg run;
  reg apple_act, cap;
  always @(posedge clk) begin
    if (hsync) begin gap<=0; htick<=0; pixcnt<=0; active<=0; since<=0; run<=(scanline<192); end
    else begin
      gap<=gap+1; since<=since+1;
      if (run && tick && htick<31) htick<=htick+1;
      if (run && tick && htick>=10 && since>=late) begin
        active <= (pixcnt>=4 && pixcnt<564); pixcnt<=pixcnt+1;
        if (pixcnt==564) begin active<=0; run<=0; end
      end
    end
    apple_act <= !hsync && tick && active; cap <= apple_act;
  end
  // --- old
  reg [9:0] o_cx; reg [1:0] o_div;
  always @(posedge clk) if (hsync) begin o_cx<=0;o_div<=0; end else begin o_div<=o_div+1; if (o_div==3 && o_cx<856) o_cx<=o_cx+1; end
  // --- new (copy of top.sv)
  localparam VDP_HMAX=10'd856, VDP_WAIT_X=10'd14, VDP_WAIT_MAX=10'd46;
  reg [9:0] vdp_cx; reg [1:0] vdp_div; reg [9:0] vdp_t; reg [1:0] vdp_tdiv; reg vdp_started;
  wire vdp_wait_w=(vdp_cx==VDP_WAIT_X)&&(vdp_div==2'd1)&&!vdp_started&&!active&&(scanline<9'd192)&&(vdp_t<VDP_WAIT_MAX);
  always @(posedge clk) begin
    if (hsync) begin vdp_cx<=0;vdp_div<=0;vdp_t<=0;vdp_tdiv<=0;vdp_started<=0; end
    else begin
      vdp_tdiv<=vdp_tdiv+1;
      if (vdp_tdiv==3 && vdp_t<VDP_HMAX) vdp_t<=vdp_t+1;
      if (active) vdp_started<=1;
      if (!vdp_wait_w) begin vdp_div<=vdp_div+1; if (vdp_div==3 && vdp_cx<VDP_HMAX) vdp_cx<=vdp_cx+1; end
      if (vdp_tdiv==3 && vdp_t==VDP_HMAX-1) vdp_cx<=VDP_HMAX;
    end
  end
  integer errs=0, n, first_new, first_old, npx, mism, hmax_seen, linelen, L, k;
  reg first;
  task line(input integer len, input integer lt, input [8:0] sl);
    begin
      late=lt; scanline=sl; @(negedge clk); hsync=1; @(negedge clk); hsync=0; first=1; npx=0; mism=0; hmax_seen=0; first_new=-1; first_old=-1;
      for (n=0;n<len-1;n=n+1) begin
        @(negedge clk);
        if (apple_act) begin  // period in which the mix is sampled
          if (first) begin first_new=vdp_cx; first_old=o_cx; first=0; end
          npx=npx+1;
          if (vdp_cx - first_new != npx-1) mism=mism+1;   // one VDP column per Apple pixel
        end
        if (lt==0 && (vdp_cx!==o_cx)) errs=errs+1;       // on time: identical to the old counter
        if (vdp_cx==VDP_HMAX) hmax_seen=1;
      end
      if (sl<192 && (first_new!=15 || npx!=560 || mism!=0) && lt<=200) begin errs=errs+1; $display("BAD late=%0d first_new=%0d first_old=%0d npx=%0d mism=%0d",lt,first_new,first_old,npx,mism); end
      if (!hmax_seen) begin errs=errs+1; $display("BAD no HMAX late=%0d sl=%0d",lt,sl); end
      if (lt==0 || lt==60 || lt==124) $display("late=%0d cycles: first pixel sees x old=%0d new=%0d, pixels=%0d", lt, first_old, first_new, npx);
    end
  endtask
  initial begin
    repeat(4) @(negedge clk);
    for (L=3430; L<=3434; L=L+1) for (k=0;k<=160;k=k+1) line(L,k,9'd50);
    line(3432,0,9'd200); line(3432,0,9'd261);
    line(3432,300,9'd10);  // generator never starts in the window: timeout, still reaches HMAX
    if (errs==0) $display("VDP_RASTER PASS"); else $display("VDP_RASTER FAIL errs=%0d",errs);
    $finish;
  end
endmodule
