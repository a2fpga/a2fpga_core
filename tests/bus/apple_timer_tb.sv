//
// apple_timer testbench
//
// Drives apple_timer with a cycle-accurate model of the Apple II bus
// clocks: 14.318181 MHz (or 14.238 MHz PAL with +euro - the DUT has no
// PAL configuration input; the run proves the trim self-tunes) master, 7M and
// PHI1 derived the way the timing HAL does, including the stretched
// "long cycle" (16 x 14M periods every 65th CPU cycle, extension in the
// PHI1-low phase), per-edge jitter of up to +/-1 ns, and injected ringing
// pulses after edges.  +chop makes every PHI1 edge "choppy" (five
// threshold crossings over ~28 ns straddling the nominal transition, as
// seen on a scope on some Apple II+ machines).  The 54 MHz logic clock
// deliberately runs +28 ppm off nominal to exercise the frequency trim.
//
// Checks (after lock):
//   * lock_o asserts within 1 ms
//   * every regenerated 7M / PHI1 edge lands within 1.5 logic ticks of
//     the true pad edge (the plain cdc baseline is reported for
//     comparison; it is expected to be ~2.5 ticks late)
//   * no doubled or missing edges
//   * extended_cycle_o matches the model's long-cycle schedule
//   * edge strobe / level output convention matches cdc
//   * the DUT never emits doubled PHI1 posedge strobes (the cdc baseline
//     double-fires thousands of times in +chop mode)
//
// Run:
//   iverilog -g2012 -o apple_timer_tb tests/bus/apple_timer_tb.sv \
//       hdl/bus/apple_timer.sv hdl/support/cdc.sv && ./apple_timer_tb
//   (run all of: no args, +chop, +euro, and +chop +euro)
//

`timescale 1ps / 1ps

module apple_timer_tb;

    localparam real TCLK    = 18518.0;      // ps; 54.0015 MHz (+28 ppm)
    localparam real SIM_END = 12.0e9;       // 12 ms
    localparam real SETTLE  = 0.5e9;        // ignore first 0.5 ms after lock

    // ------------------------------------------------------------------
    // clocks and pads
    // ------------------------------------------------------------------

    logic clk = 1'b0;
    always #(TCLK / 2.0) clk = ~clk;

    logic m7 = 1'b0, p1 = 1'b0;
    bit   euro;
    real  t14;

    // truth records
    localparam int MAXE = 400000;
    real t7_t [0:MAXE-1]; int t7_n = 0;     // true 7M rising edges
    real tp_t [0:MAXE-1]; int tp_n = 0;     // true PHI1 rising edges
    real tn_t [0:MAXE-1]; int tn_n = 0;     // true PHI1 falling edges
    real tl_t [0:8191];   int tl_n = 0;     // long-cycle start times

    bit chop;                                   // +chop: II+-style chopped PHI1 edges

    // 7M driver: toggles every 14M period, never stretched
    int unsigned m_cyc, m_sub, gsub, m_len;
    real m_tnext, dt, jit;
    logic m7_new;

    initial begin
        euro = $test$plusargs("euro");
        chop = $test$plusargs("chop");
        t14  = 1.0e12 / (euro ? 14238000.0 : 14318181.0);

        #200000;
        m_tnext = $realtime;
        m_cyc   = 0;
        gsub    = 0;
        forever begin
            m_len = ((m_cyc % 65) == 64) ? 16 : 14;
            for (m_sub = 0; m_sub < m_len; m_sub++) begin
                jit = $random % 1000;               // +/- 999 ps
                dt  = (m_tnext + jit) - $realtime;
                if (dt > 0.0) #(dt);

                m7_new = ((gsub % 2) == 0);
                if (m7_new && !m7 && t7_n < MAXE) begin
                    t7_t[t7_n] = $realtime; t7_n++;
                end
                m7 = m7_new;

                // ringing: brief wrong-level pulse shortly after an edge
                if (m7_new && (($random & 3) == 0)) begin
                    #6000 m7 = 1'b0;
                    #4000 m7 = 1'b1;
                end

                gsub++;
                m_tnext = m_tnext + t14;
            end
            m_cyc++;
        end
    end

    // PHI1 driver: rises at cycle start, falls 7 x 14M later (stretch in low).
    // In +chop mode every edge is "choppy": five threshold crossings spread
    // over ~28 ns straddling the nominal transition (as seen on a scope on
    // some Apple II+ machines); truth time is the nominal edge.
    task automatic drive_p1(input logic val, input real target);
        real j;
        begin
            j = $random % 1000;
            if (chop) begin
                dt = (target + j - 10000.0) - $realtime;
                if (dt > 0.0) #(dt);
                p1 = val;          // -10 ns: first crossing
                #4000 p1 = ~val;   //  -6 ns
                #7000 p1 = val;    //  +1 ns
                #5000 p1 = ~val;   //  +6 ns
                #12000 p1 = val;   // +18 ns: settled
            end else begin
                dt = (target + j) - $realtime;
                if (dt > 0.0) #(dt);
                p1 = val;
                if (($random & 7) == 0) begin
                    #7000 p1 = ~val;
                    #3000 p1 = val;
                end
            end
        end
    endtask

    int unsigned p_cyc, p_len;
    real p_tnext;

    initial begin
        #200000;
        p_tnext = $realtime;
        p_cyc   = 0;
        forever begin
            p_len = ((p_cyc % 65) == 64) ? 16 : 14;
            if (tp_n < MAXE) begin
                tp_t[tp_n] = p_tnext; tp_n++;
                if (p_len == 16 && tl_n < 8192) begin
                    tl_t[tl_n] = p_tnext; tl_n++;
                end
            end
            drive_p1(1'b1, p_tnext);
            if (tn_n < MAXE) begin
                tn_t[tn_n] = p_tnext + 7.0 * t14; tn_n++;
            end
            drive_p1(1'b0, p_tnext + 7.0 * t14);
            p_tnext = p_tnext + p_len * t14;
            p_cyc   = p_cyc + 1;
        end
    end

    // ------------------------------------------------------------------
    // DUT and cdc baseline
    // ------------------------------------------------------------------

    logic d_lock;
    logic d_p0, d_p0p, d_p0n;
    logic d_p1, d_p1p, d_p1n;
    logic d_7m, d_7mp, d_7mn;
    logic d_2m, d_2mp, d_2mn;
    logic d_14mp, d_ext;

    apple_timer dut (
        .clk_logic_i(clk),
        .a2_phi1_i(p1),
        .a2_7M_i(m7),
        .lock_o(d_lock),
        .phi0_o(d_p0),
        .phi0_posedge_o(d_p0p),
        .phi0_negedge_o(d_p0n),
        .phi1_o(d_p1),
        .phi1_posedge_o(d_p1p),
        .phi1_negedge_o(d_p1n),
        .clk_7M_o(d_7m),
        .clk_7M_posedge_o(d_7mp),
        .clk_7M_negedge_o(d_7mn),
        .clk_2M_o(d_2m),
        .clk_2M_posedge_o(d_2mp),
        .clk_2M_negedge_o(d_2mn),
        .clk_14M_posedge_o(d_14mp),
        .extended_cycle_o(d_ext)
    );

    // offset-mechanism check: same DUT with a +2.5 tick output offset
    localparam int OFS_Q8 = 640;
    wire o_7mp, o_p1p;
    apple_timer #(.PHASE_OFFSET_Q8(OFS_Q8)) dut_ofs (
        .clk_logic_i(clk),
        .a2_phi1_i(p1),
        .a2_7M_i(m7),
        .lock_o(),
        .phi0_o(), .phi0_posedge_o(), .phi0_negedge_o(),
        .phi1_o(), .phi1_posedge_o(o_p1p), .phi1_negedge_o(),
        .clk_7M_o(), .clk_7M_posedge_o(o_7mp), .clk_7M_negedge_o(),
        .clk_2M_o(), .clk_2M_posedge_o(), .clk_2M_negedge_o(),
        .clk_14M_posedge_o(),
        .extended_cycle_o()
    );

    wire b_7m, b_7mp, b_7mn;
    cdc cdc_base (
        .clk(clk),
        .i(m7),
        .o(b_7m),
        .o_n(),
        .o_posedge(b_7mp),
        .o_negedge(b_7mn)
    );

    wire b_p1, b_p1p, b_p1n;
    cdc cdc_p1_base (
        .clk(clk),
        .i(p1),
        .o(b_p1),
        .o_n(),
        .o_posedge(b_p1p),
        .o_negedge(b_p1n)
    );

    // ------------------------------------------------------------------
    // monitors (sample mid-tick on negedge; strobe tick start = time - TCLK/2)
    // ------------------------------------------------------------------

    real s7_t [0:MAXE-1]; int s7_n = 0;     // DUT 7M posedge strobes
    real sp_t [0:MAXE-1]; int sp_n = 0;     // DUT PHI1 posedge strobes
    real sn_t [0:MAXE-1]; int sn_n = 0;     // DUT PHI1 negedge strobes
    real sb_t [0:MAXE-1]; int sb_n = 0;     // baseline cdc 7M posedge strobes
    real se_t [0:8191];   int se_n = 0;     // extended_cycle_o assertions
    real so7_t [0:MAXE-1]; int so7_n = 0;   // offset DUT 7M posedges (shift removed)
    real sop_t [0:MAXE-1]; int sop_n = 0;   // offset DUT PHI1 posedges (shift removed)
    real t_lock = -1.0;
    logic ext_d = 1'b0, p1p_d = 1'b0, p1n_d = 1'b0;
    int conv_errs = 0;
    int dbl_dut = 0, dbl_cdc = 0;
    real dut_p1p_last = -1.0e9, cdc_p1p_last = -1.0e9;

    always @(negedge clk) begin
        if (d_lock && t_lock < 0.0) t_lock = $realtime;

        if (d_7mp && s7_n < MAXE) begin s7_t[s7_n] = $realtime - TCLK / 2.0; s7_n++; end
        if (d_p1p && sp_n < MAXE) begin sp_t[sp_n] = $realtime - TCLK / 2.0; sp_n++; end
        if (d_p1n && sn_n < MAXE) begin sn_t[sn_n] = $realtime - TCLK / 2.0; sn_n++; end
        if (b_7mp && sb_n < MAXE) begin sb_t[sb_n] = $realtime - TCLK / 2.0; sb_n++; end
        if (o_7mp && so7_n < MAXE) begin
            so7_t[so7_n] = $realtime - TCLK / 2.0 - (OFS_Q8 / 256.0) * TCLK; so7_n++;
        end
        if (o_p1p && sop_n < MAXE) begin
            sop_t[sop_n] = $realtime - TCLK / 2.0 - (OFS_Q8 / 256.0) * TCLK; sop_n++;
        end
        if (d_ext && !ext_d && se_n < 8192) begin se_t[se_n] = $realtime - TCLK / 2.0; se_n++; end
        ext_d <= d_ext;

        // doubled PHI1 posedge strobes (< half a CPU cycle apart): the
        // failure mode chopped edges cause on the plain cdc path
        if (d_p1p) begin
            if ($realtime > 1.0e9 && ($realtime - dut_p1p_last) < 480000.0) dbl_dut++;
            dut_p1p_last = $realtime;
        end
        if (b_p1p) begin
            if ($realtime > 1.0e9 && ($realtime - cdc_p1p_last) < 480000.0) dbl_cdc++;
            cdc_p1p_last = $realtime;
        end

        // strobe/level convention: at the strobe tick the level still holds
        // the old value; it changes on the next tick
        if (d_p1p && d_p1) conv_errs++;
        if (d_p1n && !d_p1) conv_errs++;
        if (p1p_d && !d_p1) conv_errs++;
        if (p1n_d && d_p1) conv_errs++;
        p1p_d <= d_p1p;
        p1n_d <= d_p1n;
        if (d_7mp && d_7m) conv_errs++;
        if (d_7mn && !d_7m) conv_errs++;
    end

    // surprise tracing (+dbg2): post-lock out-of-position accepted edges
    always @(negedge clk) begin
        if ($test$plusargs("dbg2") && dut.acceptp && dut.lockedp && !dut.dph_in_window)
            $display("[%9.1f us] SURPRISE dph=%0.2f evs delta_ev=%0d ext_now=%b countdown=%0d interval=%0d iv=%b wrapcnt=%0d",
                     $realtime / 1.0e6, $itor(dut.dph) / (1 << 23), dut.delta_ev,
                     dut.ext_now, dut.countdown, dut.interval, dut.interval_valid, dut.wrapcnt);
    end

    // debug tracing (+dbg)
    logic l7_d = 1'b0, lp_d = 1'b0, ug_d = 1'b0;
    always @(negedge clk) begin
        if ($test$plusargs("dbg")) begin
            if (dut.locked7 !== l7_d)
                $display("[%9.1f us] locked7=%b cnt7=%0d miss7=%0d trim=%0d",
                         $realtime / 1.0e6, dut.locked7, dut.cnt7, dut.miss7, dut.trim);
            if (dut.lockedp !== lp_d)
                $display("[%9.1f us] lockedp=%b cntp=%0d missp=%0d iv=%b interval=%0d ext_hi=%0d norm_hi=%0d",
                         $realtime / 1.0e6, dut.lockedp, dut.cntp, dut.missp,
                         dut.interval_valid, dut.interval, dut.ext_hi, dut.norm_hi);
            if (dut.use_gen !== ug_d)
                $display("[%9.1f us] use_gen=%b", $realtime / 1.0e6, dut.use_gen);
        end
        l7_d <= dut.locked7;
        lp_d <= dut.lockedp;
        ug_d <= dut.use_gen;
    end

    // ------------------------------------------------------------------
    // end-of-run analysis
    // ------------------------------------------------------------------

    int fails = 0;

    // nearest-truth alignment: implemented as a macro-like task pair using
    // module-scope temps (Icarus has no ref args)
    real an_max, an_sum;
    int  an_cnt;

    task automatic report(input string name, input real bound_ps);
        begin
            $display("  %-18s n=%6d  mean=%8.1f ps  max=|%8.1f| ps  (bound %0.0f)",
                     name, an_cnt, (an_cnt > 0) ? an_sum / an_cnt : 0.0, an_max, bound_ps);
            if (an_cnt < 100) begin
                $display("  FAIL: too few samples for %s", name);
                fails++;
            end
            if (bound_ps > 0.0 && an_max > bound_ps) begin
                $display("  FAIL: %s exceeds alignment bound", name);
                fails++;
            end
        end
    endtask

    // computes stats of (strobe - nearest truth) for entries after t_min
    `define ALIGN(SARR, SN, TARR, TN)                                         \
        begin                                                                 \
            int i, j;                                                         \
            real e, e2;                                                       \
            an_max = 0.0; an_sum = 0.0; an_cnt = 0;                           \
            j = 0;                                                            \
            for (i = 0; i < SN; i++) begin                                    \
                if (SARR[i] < t_min) continue;                                \
                while (j + 1 < TN && TARR[j + 1] < SARR[i]) j++;              \
                e = SARR[i] - TARR[j];                                        \
                if (j + 1 < TN) begin                                         \
                    e2 = SARR[i] - TARR[j + 1];                               \
                    if ((e2 < 0.0 ? -e2 : e2) < (e < 0.0 ? -e : e)) e = e2;   \
                end                                                           \
                an_sum += e;                                                  \
                if ((e < 0.0 ? -e : e) > an_max) an_max = (e < 0.0 ? -e : e); \
                an_cnt++;                                                     \
            end                                                               \
        end

    real t_min;

    initial begin
        #(SIM_END);

        $display("apple_timer_tb: %s run", euro ? "PAL (+euro)" : "NTSC");

        if (t_lock < 0.0) begin
            $display("  FAIL: never locked");
            fails++;
        end else begin
            $display("  lock at %0.1f us", t_lock / 1.0e6);
            if (t_lock > 1.0e9) begin
                $display("  FAIL: lock took longer than 1 ms");
                fails++;
            end
        end
        if (dut.use_gen !== 1'b1) begin
            $display("  FAIL: outputs not switched to generated clocks");
            fails++;
        end

        t_min = t_lock + SETTLE;

        `ALIGN(s7_t, s7_n, t7_t, t7_n)  report("7M posedge", 1.5 * TCLK);
        `ALIGN(sp_t, sp_n, tp_t, tp_n)  report("PHI1 posedge", (chop ? 2.5 : 1.5) * TCLK);
        `ALIGN(sn_t, sn_n, tn_t, tn_n)  report("PHI1 negedge", (chop ? 2.5 : 1.5) * TCLK);
        `ALIGN(sb_t, sb_n, t7_t, t7_n)  report("cdc baseline 7M", -1.0);
        `ALIGN(so7_t, so7_n, t7_t, t7_n) report("7M pos (ofs 640)", 1.5 * TCLK);
        `ALIGN(sop_t, sop_n, tp_t, tp_n) report("PHI1 pos (ofs 640)", (chop ? 2.5 : 1.5) * TCLK);
        `ALIGN(se_t, se_n, tl_t, tl_n)  report("extended cycle", 3.0 * TCLK);

        // doubled/missing edge checks in the analysis window
        begin
            int i, n_win;
            real prev;
            prev = -1.0;
            n_win = 0;
            for (i = 0; i < s7_n; i++) begin
                if (s7_t[i] < t_min) continue;
                if (prev > 0.0 && (s7_t[i] - prev) < 0.6 * 2.0 * t14) begin
                    $display("  FAIL: doubled 7M edge at %0.1f us", s7_t[i] / 1.0e6);
                    fails++;
                end
                if (prev > 0.0 && (s7_t[i] - prev) > 1.5 * 2.0 * t14) begin
                    $display("  FAIL: missing 7M edge before %0.1f us", s7_t[i] / 1.0e6);
                    fails++;
                end
                prev = s7_t[i];
                n_win++;
            end
            $display("  7M edges in window: %0d", n_win);
        end

        // one extended cycle per model long cycle in the window
        begin
            int i, n_model, n_dut;
            n_model = 0; n_dut = 0;
            for (i = 0; i < tl_n; i++) if (tl_t[i] > t_min) n_model++;
            for (i = 0; i < se_n; i++) if (se_t[i] > t_min) n_dut++;
            $display("  long cycles: model=%0d dut=%0d", n_model, n_dut);
            if (n_dut < n_model - 1 || n_dut > n_model + 1) begin
                $display("  FAIL: extended cycle count mismatch");
                fails++;
            end
        end

        // the trim should have settled onto the machine's actual frequency:
        // ~0 ppm for NTSC (logic clock is +28 ppm), ~-5600 ppm for PAL
        begin
            real trim_ppm;
            trim_ppm = $itor(dut.trim) / $itor(dut.INC_NOM) * 1.0e6;
            $display("  frequency trim: %0d LSB (%0.0f ppm; expect %s)",
                     dut.trim, trim_ppm, euro ? "~-5600" : "~0");
            if (euro && (trim_ppm > -4500.0 || trim_ppm < -6700.0)) begin
                $display("  FAIL: trim did not tune to the PAL frequency");
                fails++;
            end
            if (!euro && (trim_ppm > 1000.0 || trim_ppm < -1000.0)) begin
                $display("  FAIL: trim off for NTSC");
                fails++;
            end
        end

        $display("  doubled PHI1 posedges (after 1 ms): dut=%0d  cdc baseline=%0d",
                 dbl_dut, dbl_cdc);
        if (dbl_dut != 0) begin
            $display("  FAIL: DUT emitted doubled PHI1 posedge strobes");
            fails++;
        end

        if (conv_errs != 0) begin
            $display("  FAIL: %0d strobe/level convention errors", conv_errs);
            fails++;
        end

        if (fails == 0) $display("TB PASS");
        else begin
            $display("TB FAIL (%0d)", fails);
            $fatal(1);
        end
        $finish;
    end

endmodule
