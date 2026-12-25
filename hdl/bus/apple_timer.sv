//
// Apple II bus clock recovery (predictive DPLL)
//
// (c) 2023,2024,2025,2026 Ed Anuff <ed@a2fpga.com>
//
// Permission to use, copy, modify, and/or distribute this software for any
// purpose with or without fee is hereby granted, provided that the above
// copyright notice and this permission notice appear in all copies.
//
// THE SOFTWARE IS PROVIDED "AS IS" AND THE AUTHOR DISCLAIMS ALL WARRANTIES
// WITH REGARD TO THIS SOFTWARE INCLUDING ALL IMPLIED WARRANTIES OF
// MERCHANTABILITY AND FITNESS. IN NO EVENT SHALL THE AUTHOR BE LIABLE FOR
// ANY SPECIAL, DIRECT, INDIRECT, OR CONSEQUENTIAL DAMAGES OR ANY DAMAGES
// WHATSOEVER RESULTING FROM LOSS OF USE, DATA OR PROFITS, WHETHER IN AN
// ACTION OF CONTRACT, NEGLIGENCE OR OTHER TORTIOUS ACTION, ARISING OUT OF
// OR IN CONNECTION WITH THE USE OR PERFORMANCE OF THIS SOFTWARE.
//
// Description:
//
// Regenerates clean, pad-aligned Apple II bus clocks in the logic clock
// domain.  Instead of synchronizing the raw PHI1/7M pads through a CDC
// chain (which adds 2-3 logic ticks of latency and a full tick of
// sampling jitter to every edge), this module behaves like a digital PLL:
//
//   * A fractional-phase NCO (20-bit phase per 7M period) free-runs at the
//     nominal 7M rate and is phase-compared against latency-compensated
//     pad 7M rising edges.  Once locked it predicts each edge, so the
//     regenerated edge fires at the logic tick nearest the actual pad
//     edge - zero average latency - and keeps flywheeling through input
//     noise.  A slow integral trim absorbs the difference between the
//     nominal frequency and whatever the machine actually runs at.
//
//   * PHI1 is derived from the NCO's 14M event stream by a self
//     calibrating cycle tracker: it counts 14 events per CPU cycle,
//     measures the actual PHI1 duty, detects the stretched "long cycle"
//     (16 events, every 65th cycle on real machines), learns where in the
//     cycle the two extra 14M periods are inserted and on what interval
//     the long cycle recurs, and then *predicts* long cycles so the
//     regenerated PHI1 does not mis-fire on them.
//
//   * Noise is rejected in two layers: PHI1 (whose edges on some machines
//     - notably Apple II+ - are "choppy", with several threshold crossings
//     spread over tens of ns) passes through a 2-of-3 majority vote that
//     removes sub-tick bounce pulses outright, and any edge observed
//     outside a small accept window around the prediction is ignored.
//     The plain CDC path double-fires phi1_posedge on such chopped edges;
//     this module provably never does (see tests/bus/apple_timer_tb.sv
//     +chop mode).
//
// Until both loops lock, the outputs transparently fall back to the plain
// cdc path (identical timing to the legacy a2bus_timing behavior), and
// they fall back again if lock is lost for a sustained period, so the
// module is safe as a drop-in replacement.  lock_o reports lock status.
//
// Output edge strobes follow the cdc convention: the *_posedge/_negedge
// strobe is asserted for one tick while the level output still holds the
// old value; the level changes on the following tick.
//
// PHASE_OFFSET_Q8 shifts all regenerated edges relative to the pad edges
// in units of 1/256 of a logic tick (positive = later).  The nearest whole
// number of ticks is applied as a registered delay line on the generated
// outputs (so the tracker's internal event ordering never depends on the
// offset) and only the +/-0.5-tick remainder shifts the NCO.  Positive
// offsets up to several ticks are supported (e.g. +1664 mimics the legacy
// cdc_denoise phase so tuned bus sample points are preserved); negative
// offsets are NCO-only and must stay above -384 (-1.5 ticks).
//
// clk_2M_o is a Q3-style 2MHz clock (4 events high / 3 low, twice per
// cycle) generated from the recovered timebase; it and extended_cycle_o
// are only meaningful while lock_o is high (no fallback source exists).
//
// PAL machines need no configuration.  A Euro Apple's 14.238 MHz master
// puts the 7M clock 5,600 ppm below the NTSC nominal used here - well
// inside the +/-1.5% trim range - so the loop simply measures the machine
// and parks the trim there: pre-lock acquisition snaps phase every edge
// (0.56% frequency error drifts only ~0.04 ticks per 7M period, far
// inside the accept window), and post-lock the integral trim walks the
// offset out in ~20 us.  Output alignment afterwards is identical to a
// matched-nominal machine.  The same mechanism covers 40-year crystal
// aging (+/-20 ppm) and temperature drift as rounding errors.  Anything
// beyond +/-1.5% (exotic clock mods) simply never locks and falls back
// to the CDC path.
//

module apple_timer #(
    parameter int CLOCK_SPEED_HZ  = 54_000_000,
    parameter int APPLE_HZ        = 14_318_181,     // NTSC master; 7M = /2
                                                    // (PAL self-tunes; see above)
    parameter int PHASE_OFFSET_Q8 = 0               // output shift, ticks * 256
) (
    input  logic clk_logic_i,

    input  logic a2_phi1_i,                         // raw pad
    input  logic a2_7M_i,                           // raw pad

    output logic lock_o,

    output logic phi0_o,
    output logic phi0_posedge_o,
    output logic phi0_negedge_o,

    output logic phi1_o,
    output logic phi1_posedge_o,
    output logic phi1_negedge_o,

    output logic clk_7M_o,
    output logic clk_7M_posedge_o,
    output logic clk_7M_negedge_o,

    output logic clk_2M_o,
    output logic clk_2M_posedge_o,
    output logic clk_2M_negedge_o,

    output logic clk_14M_posedge_o,

    output logic extended_cycle_o
);

    // ------------------------------------------------------------------
    // Elaboration constants
    // ------------------------------------------------------------------

    localparam int PB   = 20;                       // phase bits per 7M period
                                                    // (short carry chain; still
                                                    // ~40000x finer than a tick)
    localparam int EVW  = 33 - PB;                  // event counter width so
                                                    // {evcnt, acc[PB-2:0]} = 32b
    localparam int ONE  = 1 << PB;
    localparam int HALF = 1 << (PB - 1);            // one 14M event

    // per-tick NCO phase increment (nominal; the trim tunes to the machine)
    localparam int INC_NOM = int'(real'(ONE) * real'(APPLE_HZ / 2) / real'(CLOCK_SPEED_HZ));

    // Input path latency: pad -> 2FF sync -> edge strobe acted on ~2
    // ticks later (empirically centered in simulation).  The NCO models
    // pad time (+ the configured offset), so at the instant an input
    // strobe is acted on, the NCO phase of a perfectly locked loop is LATP.
    // offset split: nearest integer ticks -> output delay line; remainder
    // (+/-0.5 tick) -> NCO phase shift (safe for internal edge ordering)
    localparam int OFS_TICKS = (PHASE_OFFSET_Q8 > 0) ? (PHASE_OFFSET_Q8 + 128) / 256 : 0;
    localparam int OFS_FRAC  = PHASE_OFFSET_Q8 - OFS_TICKS * 256;

    localparam int LATRAW = 2 * INC_NOM - (OFS_FRAC * INC_NOM) / 256;
    localparam int LATP   = ((LATRAW % ONE) + ONE) % ONE;

    localparam int ACCEPT_PH  = 2 * INC_NOM;        // 7M accept window: +/-2 ticks
    localparam int ACCEPTP_PH = 3 * INC_NOM;        // PHI1 accept window: +/-3 ticks
                                                    // (chopped edges scatter ~2.5 ticks)

    // PHI1 goes through a 2-of-3 majority filter (see below): +1 tick latency
    localparam int LATPS_PHI = LATRAW + INC_NOM;

    localparam int LOCK7_EDGES     = 64;            // clean 7M periods to lock
    localparam int UNLOCK7_MISS    = 8;             // missed periods to unlock
    localparam int LOCKP_EDGES     = 32;            // clean PHI1 cycles to lock
    localparam int UNLOCKP_MISS    = 8;             // missed cycles to unlock
    localparam int FALLBACK_CYCLES = 64;            // lockless cycles -> fall back

    // ------------------------------------------------------------------
    // Input synchronizers.  7M: 2FF + edge detect, no filter (lowest
    // latency; the accept window + first-edge-wins gating denoise it).
    // PHI1: 2FF + 2-of-3 majority vote (see below).
    // ------------------------------------------------------------------

    logic m7_s1 = 1'b0, m7_s2 = 1'b0, m7_s3 = 1'b0;
    logic p1_s1 = 1'b0, p1_s2 = 1'b0, p1_s3 = 1'b0, p1_s4 = 1'b0;
    logic p1_maj = 1'b0;

    always_ff @(posedge clk_logic_i) begin
        m7_s1 <= a2_7M_i;
        m7_s2 <= m7_s1;
        m7_s3 <= m7_s2;
        p1_s1 <= a2_phi1_i;
        p1_s2 <= p1_s1;
        p1_s3 <= p1_s2;
        p1_s4 <= p1_s3;
        p1_maj <= p1_maj_c;
    end

    wire m7_in_pose = m7_s2 & ~m7_s3;

    // PHI1 edges on some machines (notably Apple II+) are "choppy": several
    // threshold crossings spread over tens of ns.  A 2-of-3 majority vote
    // rejects the sub-tick bounce pulses outright (they can never yield two
    // consecutive high samples at 54 MHz), so no spurious edge strobes are
    // ever generated; the extra 2 ticks of latency are folded into LATPS_PHI.
    wire p1_maj_c   = (p1_s2 & p1_s3) | (p1_s3 & p1_s4) | (p1_s2 & p1_s4);
    wire p1_in_pose = p1_maj_c & ~p1_maj;
    wire p1_in_nege = ~p1_maj_c & p1_maj;

    // ------------------------------------------------------------------
    // 7M NCO with phase/frequency tracking
    // ------------------------------------------------------------------

    logic [PB-1:0]      acc     = '0;
    logic signed [31:0] trim    = '0;               // integral frequency trim
    logic               taken7  = 1'b0;             // edge accepted this period
    logic               good7   = 1'b0;             // ... and it was in-window
    logic [6:0]         cnt7    = '0;
    logic [3:0]         miss7   = '0;
    logic               locked7 = 1'b0;
    logic               wrap7_r = 1'b0;            // wrap_full, 1 tick delayed

    wire [PB-1:0]      inc_nom = INC_NOM[PB-1:0];
    wire [PB-1:0]      latp_w  = LATP[PB-1:0];
    wire signed [31:0] latps_phi_w = LATPS_PHI;

    // clamp trim to +/- inc/64 (~1.6%): covers the PAL master (5,600 ppm
    // below NTSC nominal), crystal aging, and temperature with ~3x margin,
    // while still rejecting genuinely out-of-family clocks
    wire signed [31:0] trim_max = $signed({8'b0, inc_nom}) >>> 6;
    wire signed [31:0] inc_eff  = $signed({8'b0, inc_nom}) + trim;

    // phase error at an input strobe (24-bit wrap -> signed)
    wire signed [PB-1:0] err7 = $signed(acc - latp_w);
    wire err7_in_window = (err7 < ACCEPT_PH) && (err7 > -ACCEPT_PH);

    wire accept7 = m7_in_pose && !taken7 && (!locked7 || err7_in_window);

    logic [PB-1:0]      acc_next;
    logic               wrap_full;                  // 7M period boundary (posedge)
    logic               half_cross;                 // half period (negedge)
    logic               ev;                         // 14M event (either)

    // Timing: the three possible next phases (free-running, phase-corrected,
    // acquisition snap) are each carried through to their own wrap / half
    // flags, and accept7 only picks one at the end.  Written as one sum with
    // the correction muxed in ahead of the adder, the window compare behind
    // accept7 sat in series with both adders, the wrap compare and the pos /
    // level muxes that ev steers: 18.2 ns of an 18.5 ns period on a full
    // GW5A-25 (a2p25_ii roll 20261223171157, +0.002 ns).  Same function.
    wire signed [31:0]  corr7_w  = err7 >>> 3;
    wire [PB+1:0]       sum_free = {2'b0, acc} + inc_eff[PB+1:0];
    wire [PB+1:0]       sum_corr = sum_free - corr7_w[PB+1:0];
    // acquisition: snap the NCO phase straight onto the edge
    wire [PB+1:0]       sum_acq  = {2'b0, latp_w} + {2'b0, inc_nom};

    wire                wrap_free = sum_free >= ONE;
    wire                wrap_corr = sum_corr >= ONE;
    wire                wrap_acq  = sum_acq  >= ONE;
    wire [PB-1:0]       next_free = wrap_free ? (sum_free - ONE) : sum_free[PB-1:0];
    wire [PB-1:0]       next_corr = wrap_corr ? (sum_corr - ONE) : sum_corr[PB-1:0];
    wire [PB-1:0]       next_acq  = wrap_acq  ? (sum_acq  - ONE) : sum_acq[PB-1:0];
    wire                half_free = !wrap_free && !acc[PB-1] && next_free[PB-1];
    wire                half_corr = !wrap_corr && !acc[PB-1] && next_corr[PB-1];
    wire                half_acq  = !wrap_acq  && !acc[PB-1] && next_acq[PB-1];
    wire                ev_free   = wrap_free || half_free;
    wire                ev_corr   = wrap_corr || half_corr;
    wire                ev_acq    = wrap_acq  || half_acq;

    always_comb begin
        if (!accept7) begin
            acc_next = next_free; wrap_full = wrap_free; half_cross = half_free; ev = ev_free;
        end else if (locked7) begin
            acc_next = next_corr; wrap_full = wrap_corr; half_cross = half_corr; ev = ev_corr;
        end else begin
            acc_next = next_acq;  wrap_full = wrap_acq;  half_cross = half_acq;  ev = ev_acq;
        end
    end

    // Slow bookkeeping below runs one tick after the wrap (wrap7_r), so the
    // NCO adder's carry chain never feeds the lock counters in one tick.
    // Input strobes arrive 2-3 ticks after a wrap, so ordering is preserved.
    always_ff @(posedge clk_logic_i) begin
        acc     <= acc_next;
        wrap7_r <= wrap_full;

        if (accept7) begin
            taken7 <= 1'b1;
            good7  <= err7_in_window;
            if (locked7) begin
                // slow integral trim; only meaningful once phase-tracking
                if (trim - (err7 >>> 13) > trim_max)
                    trim <= trim_max;
                else if (trim - (err7 >>> 13) < -trim_max)
                    trim <= -trim_max;
                else
                    trim <= trim - (err7 >>> 13);
            end
        end else if (wrap7_r) begin
            taken7 <= 1'b0;
            good7  <= 1'b0;
        end

        if (wrap7_r) begin
            if (taken7 && good7) begin
                if (cnt7 != LOCK7_EDGES)
                    cnt7 <= cnt7 + 1'b1;
                miss7 <= '0;
            end else begin
                cnt7 <= '0;
                if (!taken7)
                    miss7 <= miss7 + 1'b1;
            end
        end

        if (cnt7 == LOCK7_EDGES)
            locked7 <= 1'b1;
        else if (miss7 == UNLOCK7_MISS)
            locked7 <= 1'b0;

    end

    // ------------------------------------------------------------------
    // PHI1 cycle tracker (counts 14M events; learns duty, the long-cycle
    // placement, and the long-cycle interval)
    // ------------------------------------------------------------------

    logic [4:0]  pos       = '0;                    // 14M event within cycle
    logic [3:0]  norm_hi   = 4'd7;                  // PHI1 high events, normal cycle
    logic [3:0]  ext_hi    = 4'd7;                  // PHI1 high events, long cycle
    logic        ext_now   = 1'b0;                  // current cycle is (predicted) long
    logic [EVW-1:0] evcnt  = '0;                    // free-running event counter
    logic [31:0] pos_phase = '0;                    // tot_phase at last accepted posedge
    logic [31:0] neg_phase = '0;                    // tot_phase at last PHI1 negedge
    logic        takenp    = 1'b0;
    logic        goodp     = 1'b0;
    logic [5:0]  cntp      = '0;
    logic [3:0]  missp     = '0;
    logic        lockedp   = 1'b0;
    logic [15:0] wrapcnt   = '0;                    // free-running cycle counter
    logic [15:0] last_long = '0;                    // wrapcnt at last observed long cycle
    logic        long_seen = 1'b0;
    logic [9:0]  interval  = 10'd65;                // cycles between long cycles
    logic [9:0]  interval_cand = 10'd65;            // last measured candidate
    logic        interval_valid = 1'b0;
    logic [9:0]  countdown = '0;                    // cycles until next long cycle
    logic        cwrap_r   = 1'b0;                  // cycle_wrap, 1 tick delayed

    wire [4:0] len_cur  = ext_now ? 5'd16 : 5'd14;
    wire [3:0] hi_len_w = ext_now ? ext_hi : norm_hi;

    wire [31:0] tot_phase = {evcnt, acc[PB-2:0]};

    // position of the pad PHI1 posedge within the generated cycle
    logic signed [31:0] cphase, d_raw, dph, range_c;
    always_comb begin
        range_c = $signed({27'b0, len_cur}) <<< (PB - 1);
        cphase  = ($signed({27'b0, pos}) <<< (PB - 1)) + $signed({9'b0, acc[PB-2:0]});
        d_raw   = cphase - latps_phi_w;
        if (d_raw > (range_c >>> 1))
            dph = d_raw - range_c;
        else if (d_raw < -(range_c >>> 1))
            dph = d_raw + range_c;
        else
            dph = d_raw;
    end

    wire dph_in_window = (dph < ACCEPTP_PH) && (dph > -ACCEPTP_PH);
    // resync windows: an edge exactly 2 events off means the cycle that
    // just ended was long (late) when we generated normal, or normal
    // (early) when we predicted long - accept it so the long-cycle
    // interval keeps being measured after lock, and re-snap on it
    wire dph_late2  = ((dph - 2 * HALF) < ACCEPTP_PH) && ((dph - 2 * HALF) > -ACCEPTP_PH);
    wire dph_early2 = ((dph + 2 * HALF) < ACCEPTP_PH) && ((dph + 2 * HALF) > -ACCEPTP_PH);
    wire acceptp = p1_in_pose && !takenp && locked7
                 && (!lockedp || dph_in_window || dph_late2 || dph_early2);

    // Out-of-position resync: shift pos by the measured error rounded to
    // whole events.  Because dph is measured through the same (stale)
    // registers the tracker itself runs on, a relative correction lands
    // exactly where in-window tracking would settle - unlike recomputing
    // pos from absolute latency constants, which is off-by-one prone.
    //
    // Timing: the resync takes two ticks.  The error is measured on the
    // edge's tick (do_snap) and registered; pos holds for that tick and is
    // shifted on the next one (snap_pend), from registers only.  Done in
    // one tick, acc -> d_raw -> dph -> dph_evs -> pos_rel -> fold ->
    // snap_inc -> level compare -> gp1 strobe was 20 logic levels and
    // missed 54 MHz on a full GW5A-25 (a2p25_ii roll 20261223120851,
    // -0.87 ns).  The NCO adder's carry-out (ev) still enters solely as a
    // final mux select.  From the tick after snap_pend, pos and every
    // other register are what the one-tick resync produced; only pos (and
    // with it the PHI1 / 2M level and strobes) is one tick later across
    // the resync itself, which happens during acquisition and on a
    // mispredicted long cycle.
    wire signed [31:0] dph_evs = (dph + (HALF / 2)) >>> (PB - 1);

    // re-snap only on out-of-position edges; in-window edges let the
    // cycle roll through cycle_wrap so wrapcnt/countdown stay honest
    wire do_snap = acceptp && !dph_in_window;

    logic              snap_pend = 1'b0;            // do_snap, 1 tick delayed
    logic signed [7:0] snap_d    = '0;              // dph_evs at do_snap
    logic              snap_ev   = 1'b0;            // an event fell on the do_snap tick
    logic              snap_ext  = 1'b0;            // ext_now at do_snap
    always_ff @(posedge clk_logic_i) begin
        snap_pend <= do_snap;
        snap_d    <= dph_evs[7:0];
        snap_ev   <= ev;
        snap_ext  <= ext_now;
    end

    // the fold uses the cycle length of the measuring tick
    wire [4:0] len_snap = snap_ext ? 5'd16 : 5'd14;

    logic signed [7:0] pos_rel;
    always_comb begin
        pos_rel = $signed({3'b0, pos}) - snap_d;
        if (pos_rel < 0)
            pos_rel = pos_rel + $signed({3'b0, len_snap});
        else if (pos_rel >= $signed({3'b0, len_snap}))
            pos_rel = pos_rel - $signed({3'b0, len_snap});
    end

    wire [4:0] pos_inc    = (pos >= len_cur - 5'd1) ? 5'd0 : pos + 5'd1;
    wire [4:0] snap_base  = pos_rel[4:0];
    // an event on the measuring tick steps within that tick's cycle length,
    // one on the applying tick within the current one (events are never on
    // consecutive ticks, so at most one of the two applies)
    wire [4:0] snap_inc_m = (snap_base >= len_snap - 5'd1) ? 5'd0 : snap_base + 5'd1;
    wire [4:0] snap_inc_c = (snap_base >= len_cur - 5'd1) ? 5'd0 : snap_base + 5'd1;
    wire [4:0] snap_inc   = snap_ev ? snap_inc_m : snap_inc_c;
    wire       snap_step  = snap_ev | ev;

    logic [4:0] pos_next;
    logic       cycle_wrap;
    always_comb begin
        if (snap_pend)
            pos_next = snap_step ? snap_inc : snap_base;
        else if (do_snap)
            pos_next = pos;
        else if (ev)
            pos_next = pos_inc;
        else
            pos_next = pos;
        cycle_wrap = ev && !do_snap
                   && ((snap_pend ? snap_base : pos) >= len_cur - 5'd1);
    end

    // duty / cycle-length measurement (rounded to whole 14M events)
    wire [31:0] delta_ph = tot_phase - pos_phase;
    wire [31:0] hi_ph    = neg_phase - pos_phase;
    wire [8:0]  delta_ev = (delta_ph + (HALF / 2)) >> (PB - 1);
    wire [8:0]  hi_ev    = (hi_ph + (HALF / 2)) >> (PB - 1);
    wire [9:0]  interval_meas = wrapcnt - last_long;

    always_ff @(posedge clk_logic_i) begin
        pos     <= pos_next;
        cwrap_r <= cycle_wrap;
        if (ev)
            evcnt <= evcnt + 1'b1;

        if (p1_in_nege && locked7)
            neg_phase <= tot_phase;

        if (acceptp) begin
            takenp    <= 1'b1;
            goodp     <= dph_in_window;
            pos_phase <= tot_phase;
            if (dph_in_window) begin
                if (cntp != LOCKP_EDGES)
                    cntp <= cntp + 1'b1;
            end else
                cntp <= '0;

            if (delta_ev == 9'd16) begin
                // the cycle that just ended was a long cycle
                if (long_seen && interval_meas >= 10'd2 && interval_meas <= 10'd511) begin
                    // commit only when two consecutive measurements agree,
                    // so a churn-era mismeasure can't poison the predictor
                    if (interval_meas == interval_cand) begin
                        interval       <= interval_meas;
                        interval_valid <= 1'b1;
                    end
                    interval_cand <= interval_meas;
                end
                long_seen <= 1'b1;
                last_long <= wrapcnt;
                countdown <= interval - 10'd1;
                if (hi_ev >= 9'd5 && hi_ev <= 9'd11)
                    ext_hi <= hi_ev[3:0];
            end else if (delta_ev == 9'd14) begin
                if (!lockedp && hi_ev >= 9'd5 && hi_ev <= 9'd9)
                    norm_hi <= hi_ev[3:0];
            end
        end else if (cwrap_r) begin
            takenp <= 1'b0;
            goodp  <= 1'b0;
        end

        if (cwrap_r) begin
            wrapcnt <= wrapcnt + 1'b1;
            if (countdown == 10'd1) begin
                ext_now   <= interval_valid;
                countdown <= interval;
            end else begin
                ext_now <= 1'b0;
                if (countdown != '0)
                    countdown <= countdown - 1'b1;
            end
            if (takenp && goodp)
                missp <= '0;
            else if (!takenp)
                missp <= missp + 1'b1;
            if (!takenp)
                cntp <= '0;
        end

        if (cntp == LOCKP_EDGES && locked7)
            lockedp <= 1'b1;
        else if (missp == UNLOCKP_MISS || !locked7)
            lockedp <= 1'b0;
    end

    // ------------------------------------------------------------------
    // Regenerated clock outputs (cdc strobe/level convention)
    // ------------------------------------------------------------------

    logic g7m_lvl = 1'b0, g7m_pos = 1'b0, g7m_neg = 1'b0;
    logic gp1_lvl = 1'b0, gp1_pos = 1'b0, gp1_neg = 1'b0;
    logic g2m_lvl = 1'b0, g2m_pos = 1'b0, g2m_neg = 1'b0;
    logic g14_ev  = 1'b0;

    // level lookups are precomputed per pos candidate so the NCO carry
    // (ev) only steers the final mux (same trick as pos_next above)
    wire lvlp_cur   = pos < {1'b0, hi_len_w};
    wire lvlp_inc   = pos_inc < {1'b0, hi_len_w};
    wire lvlp_sbase = snap_base < {1'b0, hi_len_w};
    wire lvlp_sinc  = snap_inc < {1'b0, hi_len_w};
    wire lvlp_next  = snap_pend ? (snap_step ? lvlp_sinc : lvlp_sbase)
                    : do_snap   ? lvlp_cur
                                : (ev ? lvlp_inc : lvlp_cur);

    // Q3-style 2M: high for events 0-3 and 7-10, low elsewhere (the two
    // stretch events of a long cycle stay low)
    function automatic logic lvl2_of(input logic [4:0] p);
        return (p < 5'd4) || (p >= 5'd7 && p < 5'd11);
    endfunction
    wire lvl2_cur  = lvl2_of(pos);
    wire lvl2_next = snap_pend ? (snap_step ? lvl2_of(snap_inc) : lvl2_of(snap_base))
                   : do_snap   ? lvl2_cur
                               : (ev ? lvl2_of(pos_inc) : lvl2_cur);

    always_ff @(posedge clk_logic_i) begin
        g7m_pos <= wrap_full;
        g7m_neg <= half_cross;
        g7m_lvl <= ~acc[PB-1];
        g14_ev  <= ev;

        gp1_pos <= ~lvlp_cur & lvlp_next;
        gp1_neg <= lvlp_cur & ~lvlp_next;
        gp1_lvl <= lvlp_cur;

        g2m_pos <= ~lvl2_cur & lvl2_next;
        g2m_neg <= lvl2_cur & ~lvl2_next;
        g2m_lvl <= lvl2_cur;
    end

    // whole-tick part of PHASE_OFFSET_Q8: registered delay on the generated
    // outputs only (the tracker and its bookkeeping never see the offset)
    wire [10:0] gen_raw = {g7m_lvl, g7m_pos, g7m_neg,
                           gp1_lvl, gp1_pos, gp1_neg,
                           g2m_lvl, g2m_pos, g2m_neg,
                           g14_ev, ext_now};
    wire [10:0] gen_d;
    generate
        if (OFS_TICKS > 0) begin : gen_ofs_delay
            logic [10:0] dline [0:OFS_TICKS-1];
            always_ff @(posedge clk_logic_i) begin
                dline[0] <= gen_raw;
                for (int i = 1; i < OFS_TICKS; i++)
                    dline[i] <= dline[i-1];
            end
            assign gen_d = dline[OFS_TICKS-1];
        end else begin : gen_ofs_none
            assign gen_d = gen_raw;
        end
    endgenerate

    wire d7m_lvl = gen_d[10], d7m_pos = gen_d[9], d7m_neg = gen_d[8];
    wire dp1_lvl = gen_d[7],  dp1_pos = gen_d[6], dp1_neg = gen_d[5];
    wire d2m_lvl = gen_d[4],  d2m_pos = gen_d[3], d2m_neg = gen_d[2];
    wire d14_ev  = gen_d[1],  dext    = gen_d[0];

    // ------------------------------------------------------------------
    // Fallback path and glitch-safe output switchover
    // ------------------------------------------------------------------

    wire c_p1_o, c_p1_pos, c_p1_neg;
    wire c_7m_o, c_7m_pos, c_7m_neg;

    cdc cdc_phi1_fb (
        .clk(clk_logic_i),
        .i(a2_phi1_i),
        .o(c_p1_o),
        .o_n(),
        .o_posedge(c_p1_pos),
        .o_negedge(c_p1_neg)
    );

    cdc cdc_7m_fb (
        .clk(clk_logic_i),
        .i(a2_7M_i),
        .o(c_7m_o),
        .o_n(),
        .o_posedge(c_7m_pos),
        .o_negedge(c_7m_neg)
    );

    wire lock_all = locked7 && lockedp;

    logic       use_gen  = 1'b0;
    logic [6:0] loss_cnt = '0;

    // switch only in the middle of the PHI1 low phase with both sources
    // quiet, so consumers never see a doubled or missing PHI1 edge (the
    // 7M output takes a one-time phase step here, before lock_o is used)
    wire switch_safe = !dp1_lvl && !c_p1_o
                     && (pos == {1'b0, hi_len_w} + 5'd3)
                     && !dp1_pos && !dp1_neg && !c_p1_pos && !c_p1_neg;

    always_ff @(posedge clk_logic_i) begin
        if (!use_gen) begin
            loss_cnt <= '0;
            if (lock_all && switch_safe)
                use_gen <= 1'b1;
        end else begin
            if (lock_all)
                loss_cnt <= '0;
            else if (cwrap_r && loss_cnt != FALLBACK_CYCLES)
                loss_cnt <= loss_cnt + 1'b1;
            if (loss_cnt == FALLBACK_CYCLES && switch_safe)
                use_gen <= 1'b0;
        end
    end

    assign lock_o = lock_all;

    assign phi1_o         = use_gen ? dp1_lvl : c_p1_o;
    assign phi1_posedge_o = use_gen ? dp1_pos : c_p1_pos;
    assign phi1_negedge_o = use_gen ? dp1_neg : c_p1_neg;

    assign phi0_o         = use_gen ? ~dp1_lvl : ~c_p1_o;
    assign phi0_posedge_o = use_gen ? dp1_neg : c_p1_neg;
    assign phi0_negedge_o = use_gen ? dp1_pos : c_p1_pos;

    assign clk_7M_o         = use_gen ? d7m_lvl : c_7m_o;
    assign clk_7M_posedge_o = use_gen ? d7m_pos : c_7m_pos;
    assign clk_7M_negedge_o = use_gen ? d7m_neg : c_7m_neg;

    assign clk_14M_posedge_o = use_gen ? d14_ev : (c_7m_pos | c_7m_neg);

    assign clk_2M_o         = use_gen ? d2m_lvl : 1'b0;
    assign clk_2M_posedge_o = use_gen ? d2m_pos : 1'b0;
    assign clk_2M_negedge_o = use_gen ? d2m_neg : 1'b0;

    assign extended_cycle_o = use_gen ? dext : 1'b0;

endmodule
