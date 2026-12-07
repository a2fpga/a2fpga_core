// A2MEGA - IIgs CPU socket accelerator: the accelerator domain
//
// (c) 2026 Ed Anuff <ed@a2fpga.com>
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
// Description
// -----------
// Everything of the S7 accelerator that runs on the pin-sequencer clock, as
// one module (docs/gs_socket_s7_accelerator_scoping.md, and the exploration
// log's "Rung 5"): gs_socket_phy, gs_accel_broker with the near memory and
// the two-clk step, the F65C816 core with its microcode in block RAM (build
// with F65C816_MCODE_ROM), the near memory, the card's two memories of
// record - banks 00/01 and the ROM image, 128 KB each - and
// gs_accel_romcopy, which reads the image through the socket.  It is the
// wiring of the timing probe (accel_probe_138b/accel_probe_top.sv), which
// keeps its stand-ins; the broker bench runs this module beside its own
// hand-wired design, pin for pin (ACCEL_SHADOW).
//
// One clock (clk).  The control inputs are quasi-static and already in its
// domain.  What they ask for is granted only when it is safe:
//
//   cfg_cardmem_i  the card's memory is the memory of record (native mode:
//                  its byte goes to the core and is compared with the
//                  socket's - verify_count_o).  Needs a valid ROM image.
//   cfg_fast_i     local steps at the clock's rate.  Needs cfg_cardmem_i.
//   cfg_cxrom_i    internal $C100-$CFFF firmware served from the image.  Taken
//                  when the core is in reset or held (a ROM copy), not mid-run.
//   cfg_copy_i     a rising edge copies the ROM image through the socket
//                  (the core is held for about 46 ms).
//
// With all of them low the module is S6 on the broker: every step a socket
// cycle, every byte from the socket.
//
// Expansion memory (EXP_DDR = 1): EXP_BANKS banks from 02 up (126: to 7F) in a
// memory outside this module, behind gs_accel_exp's port (m_*: the DDR3,
// through whatever crosses to its clock).  The near memory then tags every
// bank it must (NEAR_KW = 9 for all of them), a near miss in those banks waits
// for the memory, and cfg_cardmem_i also needs exp_ready_i and a queue that
// never overflowed.  The tag is read whole with the core's next address, so a
// step in an expansion bank is a two-clk step like any other; or, with
// NEAR_SPLIT, its high address bits are read a clk late from blocks of their
// own (the broker's NEAR_SPLIT: fourteen blocks on the core's next address, as
// without the banks, and four clks for a step in them).  Or -
//
// Expansion memory (EXP_BANKS = 2): banks 02/03 in block RAM, beside banks
// 00/01 and on the same terms - the card's memory of record under
// cfg_cardmem_i, following every write of the core from the moment the socket
// is armed.  A stopgap for the DDR3 (scoping 7, S7d): two banks are what the
// near memory's tag reaches (NEAR_KW = 4: A14-A17).  The machine must have
// those banks itself.
//
// The far memories (the banks and the ROM image) are many blocks, anywhere on
// the die, and nothing reaches or leaves them in one clk: the read address is
// presented for two clks (the broker's far path), the data has two clks to the
// broker (FAR_CLKS = 2), each data bit's blocks have their own copy of the read
// and write enables (RA_COPIES = 8), and a RAM write goes through one more
// register per data bit here, a clk later than the broker makes it - three clks
// and more before the broker can launch a read (the bench checks that margin).
//
// Memories: block RAM, zero at power-up.  The near memory's tags are stored
// inverted so that zeros read as "no entry".  Banks 00/01 follow every write
// the core makes from the moment the socket is armed; nothing else loads
// them, so the card's memory matches the machine's only for bytes written
// since then (scoping 2.6).
//
module gs_accel #(
    parameter bit ROM3 = 1'b0,
    parameter int NEAR_KW = 4,           // address bits above A13 in a near-memory tag: 4 = banks 00/01 and the ROM
                                         // image, which is all this module has (the bench also runs it with 10)
    parameter int EXP_BANKS = 0,         // expansion banks held in block RAM: 0, or 2 (banks 02/03)
    parameter bit EXP_DDR   = 1'b0,      // 1 = the EXP_BANKS expansion banks (1..126) are in the memory at the m_* port
    parameter bit NEAR_SPLIT = 1'b0,     // EXP_DDR: the near-memory tag's address bits above A17 in blocks of their own
    parameter bit NEAR_LINE  = 1'b0,     // the near memory holds 16-byte lines under one tag, and every far read is a line:
                                         // the block memories sixteen bytes wide, m_rdata_i the DDR3's sixteen (not NEAR_SPLIT)
    parameter bit FAR_DDR    = 1'b0,     // EXP_DDR, NEAR_LINE: the far memories too - banks 00/01 and the ROM image - are in
                                         // the memory at the m_* port, behind the near memory like the expansion banks; no
                                         // block RAM holds them.  The port's address is then the IIgs physical address in a
                                         // 16 MB window: banks 00-7F at 000000, the Mega II copy at E00000, the ROM at FE0000
                                         // (ROM 3: FC0000); the ROM copy writes the image there.
    parameter bit ROM_BRAM   = 1'b0,     // FAR_DDR: ... except the ROM image, which stays in its block RAM (eight blocks a
                                         // word, written by the ROM copy as without FAR_DDR); banks 00/01 alone are in the
                                         // memory at the m_* port.  A ROM line miss then costs the block memories' two clks,
                                         // not the port's round trip (the benchmark's SANE tests, 2026-11-29)
    parameter bit SLOW_COPY  = 1'b0,     // EXP_DDR: a copy of the Mega II's RAM below $C000 (banks E0/E1) in the expansion
                                         // memory, in the 128K below its bank 02 that nothing else uses; cfg_slow_i then
                                         // has reads of that RAM served from the copy (gs_accel_broker SLOW_COPY)
    parameter bit TRACE      = 1'b0,     // the trace build: a ring of the socket's cycles (gs_accel_trace), read at
                                         // telemetry indices 32 to 63
    parameter bit SIM_ROM_VALID = 1'b0   // SIMULATION ONLY: the bench loaded the ROM image (gs_accel_romcopy SIM_PRESET)
) (
    input  logic        clk,
    input  logic        rst_n,

    // control (clk domain, quasi-static)
    input  logic        arm_i,           // take the socket (gs_socket_phy armed_i)
    input  logic        listen_i,        // control-input shifter only
    input  logic [3:0]  out_extra_i,     // PHY address-delay sweep
    input  logic        cfg_fast_i,
    input  logic        cfg_cardmem_i,
    input  logic        cfg_cxrom_i,
    input  logic        cfg_copy_i,
    input  logic        cfg_slow_i,      // (SLOW_COPY) reads of banks E0/E1 below $C000 from the card's copy; any time, either way
    input  logic        cfg_rules_i,     // fast mode gives way to the machine's pace where gs_accel_rules says so; any time
    input  logic        clear_i,         // hold the PHI2 measurement at zero
    input  logic        trace_freeze_i,  // (TRACE; else tie low) the ring stands still
    input  logic [4:0]  sweep_tap_i,     // (TRACE; else tie low) the read-data sweep's tap, signed: clks from the fall
    input  logic [23:0] trace_rq_i,      // (TRACE; else tie low) window registers {31, 30, 29}: gs_accel_trace's slots

    // keyboard injection (gs_kbd_inject, another clock): a key offered to the core.  While
    // kbd_v_i is high (synchronised here) kbd_d_i holds still; a read of $C000 then returns
    // it with bit 7 set in place of the socket's byte, and an access of $C010 - read or
    // write, the strobe clear - takes it: kbd_ack_o toggles, the offer must drop before the
    // next.  With nothing offered every byte is the socket's.  Else tie kbd_v_i low.
    input  logic        kbd_v_i,
    input  logic [7:0]  kbd_d_i,
    output logic        kbd_ack_o,

    // expansion memory port (EXP_DDR; clk domain; else tie the inputs low): one
    // request at a time, reads answered in the order they were taken
    input  logic        exp_ready_i,     // the memory is initialised (quasi-static)
    output logic        m_req_o,
    input  logic        m_ready_i,
    output logic        m_we_o,
    output logic [23:0] m_addr_o,       // (FAR_DDR: the physical address; else below 800000)
    output logic [7:0]  m_wdata_o,
    input  logic        m_rvalid_i,
    input  logic [(NEAR_LINE ? 128 : 8)-1:0] m_rdata_i,   // (NEAR_LINE: the read's 16-byte line, byte k in bits 8k+7..8k)

    // socket pins
    input  logic        gs_ph2_i,
    input  logic        gs_rdy_i,
    input  logic        gs_irq_n_i,
    input  logic        gs_nmi_n_i,
    input  logic        gs_res_n_i,
    input  logic        gs_abort_n_i,
    input  logic        gs_be_i,
    input  logic [7:0]  gs_d_i,
    output logic [7:0]  gs_d_o,
    output logic        gs_d_oe_o,
    output logic [15:0] gs_a_o,
    output logic        gs_rw_o,
    output logic        gs_vp_o,
    output logic        gs_rdy_out_o,
    output logic        gs_d_dir_o,
    output logic        gs_data_oe_n_o,
    output logic        gs_addr_oe_n_o,
    output logic        gs_ctl_oe_n_o,

    // telemetry (clk domain)
    output logic [7:0]  status_o,        // {ph2_alive, running, enabled, be_ok, res_n, rdy, 0, 0} (as gs_socket_ctl)
    output logic [7:0]  mode_o,          // {rom_valid, copy_busy, held, fast, cardmem, cxrom, slow, 0}: what is in effect
    output logic [31:0] cycle_count_o,   // PHY: bus cycles
    output logic [15:0] stall_count_o,
    output logic [15:0] be_count_o,
    output logic [15:0] ph2_period_o,    // clk ticks per 256 PHI2 cycles
    output logic [15:0] ph2_high_o,
    output logic [23:0] last_addr_o,     // address of the last cycle put on the bus
    output logic [15:0] verify_count_o,
    input  logic [5:0]  tele_idx_i,      // quasi-static: selects tele_word_o
    output logic [4:0]  tele_flags_o,    // 5'b00111 with a telemetry word; with a trace entry (TRACE, indices 32 to 63)
                                         // its {VDA, VPA, VP, /IRQ, R/W}
    output logic [1:0]  trace_stat_o,    // (TRACE) {the ring stands still, the trigger fired}
    // Socket write cycles for the slot-capture check (clk domain, 2026-11-29): one clk at the
    // PHY's ISSUE of a write cycle to bank 00/01/E0/E1 outside $Cxxx - a posted write (the
    // broker's buffer, sock_wr_pw_o = 1) or a sync write (sock_wr_pw_o = 0); the address and the
    // byte written. Taken at the issue, not the PHI2 fall: the slot side reports the cycle at its
    // data sample (~810 ns in), the fall comes ~170 ns later, and an event queued after its own
    // cycle scores against the next one (hardware 2026-12-04: 62 % NOT_SEEN in an idle machine).
    output logic        sock_wr_evt_o,
    output logic        sock_wr_pw_o,
    output logic [23:0] sock_wr_addr_o,
    output logic [7:0]  sock_wr_data_o,
    output logic [2:0]  sock_wr_prev_o,     // the socket cycle BEFORE this write: {class[1:0], its bank bit 0};
                                            //   class 0 park read, 1 sync read, 2 sync write, 3 posted write
    output logic [31:0] tele_word_o      // 0 steps, 1 socket cycles for the core, 2 posted writes, 3 clks waited for
                                         // the write buffer, 4 local reads in place, 5 local reads that waited,
                                         // 6 {verify_count, 8'h00, mode}, 7 {8'h00, verify_addr},
                                         // 8 {copies, 8'h00, ROM image sum}, 9 {shadow, cyareg, sltromsel, statereg},
                                         // 10 {16'h0, motor latches of slots 7-4, 2'b0, speed rules asked, slow by them, switch misc}, 11 PHY bus cycles, 12 {.., EXP_DDR, its queue overflowed, its memory ready, EXP_BANKS},
                                         // 13 {E0/E1 verify count, 8'h00, 4'h0, SLOW_COPY, the copy is whole, asked for, in effect},
                                         // 14 {8'h00, address of the last E0/E1 verify mismatch};
                                         // (TRACE) 15 to 17 the trace's state, 32 to 63 its entries; others 0
);
    localparam int STEP_CLKS = 2, ADDR_CLKS = 2, SLOW_CLKS = 3;
    localparam int NEAR_AW = 14, NTW = NEAR_KW + 2;
    localparam int ROM_BLKS = ROM3 ? 16 : 8;
    localparam int ROM_SELW = $clog2(ROM_BLKS);
    localparam int RAM_BLKS = (EXP_BANKS == 2 && !EXP_DDR) ? 16 : 8;      // 16K x 1 blocks per data bit: banks 00/01 (and 02/03)
    localparam int RAM_SELW = $clog2(RAM_BLKS);
    initial if (!EXP_DDR && EXP_BANKS != 0 && EXP_BANKS != 2) $fatal(1, "gs_accel: EXP_BANKS in block RAM must be 0 or 2");
    initial if (EXP_DDR && !(EXP_BANKS >= 1 && EXP_BANKS <= 126 && NEAR_KW >= 5 && NEAR_KW <= 9 && (2 + EXP_BANKS) <= (1 << (NEAR_KW - 2))))
        $fatal(1, "gs_accel: EXP_DDR needs 1..126 EXP_BANKS and a NEAR_KW (5..9) that reaches them");
    initial if (NEAR_SPLIT && !EXP_DDR) $fatal(1, "gs_accel: NEAR_SPLIT is for EXP_DDR");
    initial if (NEAR_LINE && NEAR_SPLIT) $fatal(1, "gs_accel: NEAR_LINE is not for NEAR_SPLIT");
    initial if (SLOW_COPY && !(EXP_DDR && NEAR_LINE)) $fatal(1, "gs_accel: SLOW_COPY is for EXP_DDR with NEAR_LINE (the only way it has been run)");
    localparam int NM_LO = NEAR_SPLIT ? 14 : 8 + NTW;         // near-memory entry bits read with the core's next address
    localparam int NM_HI = NEAR_SPLIT ? NEAR_KW - 4 : 0;      // ... and a clk later, at the step's address (NEAR_SPLIT)

    // ---- socket PHY
    logic [23:0] phy_a;
    logic [7:0]  phy_d_out;
    logic        phy_we_n, phy_vpa, phy_vda, phy_vp_n;
    logic        enabled, running, fall_evt, issue_evt, ph2_alive, be_ok;
    logic        phy_ended_read, phy_xfall;
    logic [2:0]  phy_state;

    // The issue point: OUT_DELAY 1 + out_extra_i clks after the synchronised fall.  1 is the
    // timing of every build before 2026-12-04 (OUT_DELAY 2); 0 puts the address, R/W and bank
    // byte on the socket one clk (~9 ns) EARLIER and is the power-up value since 2026-12-05:
    // Ed's question of 2026-12-04 - the slot misses writes because the socket drives them late
    // for the FPI's latch, not because the slot samples early - held on the board, A/B/A/B
    // (NOT_SEEN 345 / 476 with dashes at 1, 0 and a clean desktop at 0).  The FPI decides
    // FAST or SYNC at a 14M tick (~70 ns) in PH2's 140 ns low phase, less PH2's own delay; the
    // PHY's tADS at the socket is ~66 ns at 1 by the Sim 1 bench (G65SC816 4 MHz grade: 75 ns,
    // which this FPI does not grant).  A native step needs ADDR_CLKS (2) clks to present its
    // request, so 0 is clamped to 1 there.
    wire [3:0]   phy_oe_w;
    gs_socket_phy #(.OUT_DELAY(1), .CORE_SUBST(1'b0), .WDATA_LATE(1'b1), .PH2_SAMPLED(1'b1)) u_phy (  // the broker substitutes internal I/O cycles itself; no flop on the PH2 pin
        .force_slow_i(1'b0),
        .clk(clk), .rst_n(rst_n), .armed_i(arm_i), .listen_i(listen_i), .out_extra_i(phy_oe_w),
        .cpu_clk_o(), .cpu_rst_n_o(),
        .cpu_a_i(phy_a), .cpu_d_out_i(phy_d_out), .cpu_we_n_i(phy_we_n), .cpu_vp_n_i(phy_vp_n),
        .cpu_vpa_i(phy_vpa), .cpu_vda_i(phy_vda),
        .gs_ph2_i(gs_ph2_i), .gs_rdy_i(gs_rdy_i), .gs_res_n_i(gs_res_n_i), .gs_be_i(gs_be_i),
        .gs_d_o(gs_d_o), .gs_d_oe_o(gs_d_oe_o),
        .gs_a_o(gs_a_o), .gs_rw_o(gs_rw_o), .gs_vp_o(gs_vp_o), .gs_rdy_out_o(gs_rdy_out_o),
        .gs_d_dir_o(gs_d_dir_o), .gs_data_oe_n_o(gs_data_oe_n_o), .gs_addr_oe_n_o(gs_addr_oe_n_o),
        .gs_ctl_oe_n_o(gs_ctl_oe_n_o),
        .ph2_alive_o(ph2_alive), .running_o(running), .enabled_o(enabled), .be_ok_o(be_ok),
        .fall_evt_o(fall_evt), .issue_evt_o(issue_evt), .ended_read_o(phy_ended_read),
        .xfall_evt_o(phy_xfall), .state_o(phy_state),
        .cycle_count_o(cycle_count_o), .stall_count_o(stall_count_o), .be_count_o(be_count_o)
    );

    // ---- what the control inputs are granted
    logic        rom_valid, rom_ok, copy_busy, copy_start, cfg_copy_q;
    logic        x_ovf, x_rwait, x_rsel, x_wbusy;
    logic [7:0]  x_rdata;
    wire         cardmem = cfg_cardmem_i & rom_ok & (~EXP_DDR | (exp_ready_i & ~x_ovf));
    // (the machine's speed rules: gs_accel_rules, below.  Paced with the card's memory
    // still the memory of record is the one way out of fast mode that is always coherent.)
    logic        rules_slow;
    logic [3:0]  rules_motor;
    wire         fast    = cfg_fast_i & cardmem & ~rules_slow;
    assign       phy_oe_w = (out_extra_i == 4'd0 && !fast) ? 4'd1 : out_extra_i;   // (see the PHY instance)
    // (SLOW_COPY) The copy of Mega II RAM is whole - it has every byte the machine was
    // given since its last reset - if that reset found the expansion memory ready and
    // nothing has been lost from its queue since.  (What the machine's RAM held from
    // before that reset the copy does not have.  Nothing but this card's core writes
    // the machine's RAM, so that is what was there at power-up - or what the machine
    // was given while the card was being loaded again without a power cycle.)
    // Reads come from the copy when asked, where card memory is in effect - in fast
    // mode, and in paced mode, where each is compared with the socket's byte.
    logic        slow_whole;
    wire         slow    = SLOW_COPY & cfg_slow_i & slow_whole & ~x_ovf & cardmem;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n)          slow_whole <= 1'b0;
        else if (x_ovf)      slow_whole <= 1'b0;
        else if (!cpu_rst_n) slow_whole <= SLOW_COPY & exp_ready_i;
    end
    // (cxrom goes straight into the decode of the step in progress: it is taken only
    // while no step is, with the core in reset or held - so at /RES and at a ROM copy)
    logic        cxrom;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin cfg_copy_q <= 1'b0; copy_start <= 1'b0; cxrom <= 1'b0; end
        else begin
            cfg_copy_q <= cfg_copy_i; copy_start <= cfg_copy_i & ~cfg_copy_q;
            if (!cpu_rst_n | held) cxrom <= cfg_cxrom_i & rom_ok;
        end
    end

    // ---- broker
    logic        cpu_rst_n, cpu_ce, cpu_irq_n, cpu_nmi_n, cpu_abort_n;
    logic [7:0]  cpu_ce_c;          // copies of cpu_ce: [6:0] the core's CE_X, [7] the near memory's read enable
    logic [7:0]  cpu_d_in, cpu_d_out;
    logic [23:0] cpu_a, cpu_na;
    logic [13:0] cpu_na_b;
    logic [2:0]  cpu_nst;
    logic        cpu_we_n, cpu_vp_n, cpu_vpa, cpu_vda, cpu_mlb, cpu_iflag, cpu_rdyo;
    logic [7:0]  lm_ren, lm_wen;                 // (one copy per data bit: RA_COPIES)
    logic [8*17-1:0] lm_ram_ra_c;
    logic [8*18-1:0] lm_rom_ra_c;
    logic [23:0] lm_raddr, lm_waddr;
    logic [16:0] lm_ram_ra;
    logic [17:0] lm_rom_ra;
    logic [7:0]  lm_wdata, lm_ram_rdata, lm_rom_rdata;
    logic               nm_ren, nm_wen;
    logic [NEAR_AW-1:0] nm_ra, nm_wa;
    logic [7:0]         nm_rdata, nm_wdata;
    logic [NTW-1:0]     nm_rtag, nm_wtag;
    logic        nm_ren_hi, lm_rexp;
    logic [NEAR_AW-1:0] nm_ra_hi;
    logic        nm_dwen, nm_lfill, lm_risrom;   // (NEAR_LINE)
    logic [127:0] far_line, x_rline;             // ... the line of the last far read; the expansion memory's
    logic        brk_fast, held, idle_stb, hold, nm_flush;
    logic [7:0]  idle_d;
    logic [23:0] idle_a, verify_addr, verify_saddr;
    logic [15:0] verify_scount;
    logic        vm_evt;
    logic [15:0] verify_rcount;
    logic [23:0] verify_laddr;
    logic [7:0]  vm_card, vm_sock, vm_src;
    logic [23:0] vm_phys;
    logic        lm_wfwd, brk_slow;
    logic        kb_inj;                         // keyboard injection: this cycle's $C000 read returns kb_inj_d
    logic [7:0]  kb_inj_d;
    logic [NEAR_AW-1:0] nm_flush_idx;
    logic [31:0] stat_steps, stat_sock, stat_posted, stat_pwwait, stat_rd_hit, stat_rd_miss;
    logic [7:0]  r_shadow, r_cyareg, r_sltromsel, r_statereg, r_misc;
    logic [7:0]  tr_d_f;
    logic        tr_irq_f;
    logic        brk_pw_done;
    logic [23:0] brk_pw_addr;
    logic [7:0]  brk_pw_data;
    logic [1:0]  brk_cyc_kind;
    logic        brk_issue_pw;                   // the cycle being issued is the posted write
    logic [2:0]  sw_prev_q, sw_cur_q;          // {class, bank0} of the last two cycles that ended
    // the socket write cycles the slot capture should see (see the port comment): at the issue clk
    // phy_a / phy_d_out / phy_we_n are the issuing cycle's (as the trace takes them)
    logic        sw_we_n_q;                      // R/W of the cycle on the bus, from its issue
    always_ff @(posedge clk) if (issue_evt) sw_we_n_q <= phy_we_n;
    wire sw_issue_w = issue_evt & ~phy_we_n & enabled & running &
                      ((phy_a[23:17] == 7'h70) | (phy_a[23:17] == 7'h00)) & (phy_a[15:12] != 4'hC);
    // the write data is what the PHY drives: with WDATA_LATE it takes phy_d_out again the clk after the
    // issue (the broker's DATA_LATE path), so the event goes out one clk after the issue with that value
    // (on the board 12-04 the issue-clk value scored half of the sync writes DATA_WRONG)
    logic        sw_issue_q, sw_pw_q;
    logic [23:0] sw_a_q;
    logic [2:0]  sw_prev_q2;
    wire [1:0] sw_class_w = (brk_cyc_kind == 2'd2) ? 2'd3 : (brk_cyc_kind == 2'd1) ? (sw_we_n_q ? 2'd1 : 2'd2) : 2'd0;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            sock_wr_evt_o <= 1'b0; sock_wr_pw_o <= 1'b0; sock_wr_addr_o <= '0; sock_wr_data_o <= '0; sock_wr_prev_o <= '0;
            sw_prev_q <= '0; sw_cur_q <= '0; sw_issue_q <= 1'b0; sw_pw_q <= 1'b0; sw_a_q <= '0; sw_prev_q2 <= '0;
        end else begin
            if (fall_evt) begin sw_prev_q <= sw_cur_q; sw_cur_q <= {sw_class_w, last_addr_o[16]}; end
            sw_issue_q <= sw_issue_w;
            if (sw_issue_w) begin sw_a_q <= phy_a; sw_pw_q <= brk_issue_pw; sw_prev_q2 <= sw_cur_q; end
            sock_wr_evt_o  <= sw_issue_q;
            sock_wr_pw_o   <= sw_pw_q;
            sock_wr_addr_o <= sw_a_q;
            sock_wr_data_o <= phy_d_out;                 // the clk after the issue (see above)
            sock_wr_prev_o <= sw_prev_q2;                // the cycle that ended before this issue
        end
    end

    gs_accel_broker #(.STEP_CLKS(STEP_CLKS), .ADDR_CLKS(ADDR_CLKS), .SLOW_CLKS(SLOW_CLKS), .DATA_LATE(1'b1), .RA_COPIES(8), .CE_COPIES(8),
                      .NEAR(1'b1), .NEAR_AW(NEAR_AW), .NEAR_KW(NEAR_KW), .ROM3(ROM3), .FAR_CLKS(2), .WEN_ONE(1'b1),
                      .EXP_WAIT(EXP_DDR), .FAR_DDR(FAR_DDR), .ROM_BRAM(ROM_BRAM), .NEAR_SPLIT(NEAR_SPLIT), .NEAR_LINE(NEAR_LINE), .SLOW_COPY(SLOW_COPY)) u_brk (
        .clk(clk), .rst_n(rst_n),
        .native_i(~fast), .mem_bypass_i(~cardmem),
        .cxrom_local_i(cxrom), .exp_banks_i(7'(EXP_BANKS)), .slow_local_i(slow),
        .hold_i(hold), .idle_a_i(idle_a), .held_o(held), .idle_stb_o(idle_stb), .idle_d_o(idle_d),
        .nm_flush_i(nm_flush), .nm_flush_idx_i(nm_flush_idx),
        .phy_enabled_i(enabled), .phy_running_i(running),
        .phy_fall_evt_i(fall_evt), .phy_issue_evt_i(issue_evt),
        .phy_a_o(phy_a), .phy_d_out_o(phy_d_out), .phy_we_n_o(phy_we_n),
        .phy_vpa_o(phy_vpa), .phy_vda_o(phy_vda), .phy_vp_n_o(phy_vp_n),
        .gs_d_i(gs_d_i), .gs_rdy_i(gs_rdy_i), .kbd_sel_i(kb_inj), .kbd_d_i(kb_inj_d),
        .gs_irq_n_i(gs_irq_n_i), .gs_nmi_n_i(gs_nmi_n_i), .gs_abort_n_i(gs_abort_n_i),
        .cpu_rst_n_o(cpu_rst_n), .cpu_ce_o(cpu_ce), .cpu_ce_c_o(cpu_ce_c), .cpu_d_in_o(cpu_d_in),
        .cpu_irq_n_o(cpu_irq_n), .cpu_nmi_n_o(cpu_nmi_n), .cpu_abort_n_o(cpu_abort_n),
        .cpu_a_i(cpu_a), .cpu_d_out_i(cpu_d_out), .cpu_we_n_i(cpu_we_n),
        .cpu_vpa_i(cpu_vpa), .cpu_vda_i(cpu_vda), .cpu_vp_n_i(cpu_vp_n), .cpu_na_i(cpu_na), .cpu_nst_i(cpu_nst), .cpu_rdy_i(cpu_rdyo),
        .lm_ren_o(lm_ren), .lm_ram_ra_o(lm_ram_ra_c), .lm_rom_ra_o(lm_rom_ra_c), .lm_raddr_o(lm_raddr),
        .lm_ram_rdata_i(lm_ram_rdata), .lm_rom_rdata_i(lm_rom_rdata),
        .lm_wen_o(lm_wen), .lm_waddr_o(lm_waddr), .lm_wdata_o(lm_wdata), .lm_wfwd_o(lm_wfwd),
        .nm_ren_o(nm_ren), .nm_ra_o(nm_ra), .nm_rdata_i(nm_rdata), .nm_rtag_i(nm_rtag),
        .nm_wen_o(nm_wen), .nm_wa_o(nm_wa), .nm_wdata_o(nm_wdata), .nm_wtag_o(nm_wtag),
        .nm_ren_hi_o(nm_ren_hi), .nm_ra_hi_o(nm_ra_hi),
        .nm_dwen_o(nm_dwen), .nm_lfill_o(nm_lfill), .lm_risrom_o(lm_risrom),
        .lm_rexp_o(lm_rexp), .lm_rwait_i(x_rwait), .lm_wbusy_i(x_wbusy),
        .fast_o(brk_fast), .step_evt_o(), .sock_evt_o(), .sock_idle_o(), .pw_busy_o(),
        .pw_done_o(brk_pw_done), .pw_addr_o(brk_pw_addr), .pw_data_o(brk_pw_data), .cyc_kind_o(brk_cyc_kind), .issue_pw_o(brk_issue_pw),
        .verify_miss_o(), .verify_addr_o(verify_addr), .verify_count_o(verify_count_o),
        .verify_any_o(vm_evt), .verify_rcount_o(verify_rcount), .verify_laddr_o(verify_laddr),
        .verify_card_o(vm_card), .verify_sock_o(vm_sock), .verify_phys_o(vm_phys), .verify_src_o(vm_src),
        .slow_o(brk_slow), .verify_scount_o(verify_scount), .verify_saddr_o(verify_saddr),
        .stat_steps_o(stat_steps), .stat_sock_o(stat_sock), .stat_posted_o(stat_posted),
        .stat_pwwait_o(stat_pwwait), .stat_rd_hit_o(stat_rd_hit), .stat_rd_miss_o(stat_rd_miss),
        .shadow_o(r_shadow), .cyareg_o(r_cyareg), .sltromsel_o(r_sltromsel),
        .statereg_o(r_statereg), .sw_misc_o(r_misc),
        .tr_d_f_o(tr_d_f), .tr_irq_f_o(tr_irq_f)
    );

    // ---- the machine's speed rules, from what the socket shows
    logic issue_q;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) issue_q <= 1'b0;
        else        issue_q <= issue_evt;
    end
    gs_accel_rules u_rules (
        .clk(clk), .rst_n(rst_n), .cpu_rst_n_i(cpu_rst_n), .en_i(cfg_rules_i),
        .bus_evt_i(issue_q), .bus_a_i(last_addr_o), .cyareg_i(r_cyareg), .sel35_i(r_misc[7]), .shadow6_i(r_shadow[6]),
        .motor_o(rules_motor), .slow_o(rules_slow)
    );

    // ---- keyboard injection: keys from the card's console as if typed
    // (docs/BRINGUP_1_0A5_PLAN.md).  Decoded as the rules are: from the registered
    // address (and RWB) a clk after the cycle was issued, so nothing here is in front of
    // the broker.  A read of $C000 in a bank where I/O is (00/01 with I/O shadowed,
    // E0/E1) while a key is offered and not yet taken returns the key with bit 7 set:
    // kb_inj and the byte are latched at issue_q and hold for the cycle, so the
    // substitution cannot change between the two clks the broker reads the pads in.
    // An access of $C010 (read or write) in such a bank takes the offered key: the ack
    // toggles and kb_taken keeps a second ack off the same offer until it drops (the
    // next key arrives as a new offer).  The socket cycle itself runs as before, so the
    // machine's own strobe logic sees the access.  An I/O access is a socket cycle in
    // every mode, so this works in paced and fast mode alike.  Nothing resets with the
    // machine: a key offered across a reset is taken by the first $C010 after it.
    logic [1:0] kb_v_s;
    logic       kb_taken, kb_we_n;
    wire        kb_pend  = kb_v_s[1] & ~kb_taken;
    wire        kb_io    = ((last_addr_o[23:17] == 7'h00) & ~r_shadow[6]) | (last_addr_o[23:17] == 7'h70);
    wire        kb_c000  = kb_io & (last_addr_o[15:0] == 16'hC000) & kb_we_n;
    wire        kb_c010  = kb_io & (last_addr_o[15:0] == 16'hC010);
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            kb_v_s <= '0; kb_taken <= 1'b0; kb_we_n <= 1'b1; kb_inj <= 1'b0; kb_inj_d <= '0; kbd_ack_o <= 1'b0;
        end else begin
            kb_v_s <= {kb_v_s[0], kbd_v_i};
            if (issue_evt) kb_we_n <= phy_we_n;                  // (valid in the issue clk, as the trace takes it)
            if (issue_evt)   kb_inj <= 1'b0;
            else if (issue_q) begin
                kb_inj   <= kb_c000 & kb_pend;
                kb_inj_d <= {1'b1, kbd_d_i[6:0]};
            end
            if (!kb_v_s[1]) kb_taken <= 1'b0;
            else if (issue_q & kb_c010 & kb_pend) begin
                kb_taken  <= 1'b1;
                kbd_ack_o <= ~kbd_ack_o;
            end
        end
    end

    // ---- core
    F65C816 #(.CEX(7)) u_cpu (
        .CLK(clk), .RST_N(cpu_rst_n), .CE(cpu_ce), .CE_X(cpu_ce_c[6:0]), .RDY_IN(1'b1),
        .NMI_N(cpu_nmi_n), .IRQ_N(cpu_irq_n), .ABORT_N(cpu_abort_n),
        .D_IN(cpu_d_in), .D_OUT(cpu_d_out), .A_OUT(cpu_a), .WE(cpu_we_n), .RDY_OUT(cpu_rdyo),
        .VPA(cpu_vpa), .VDA(cpu_vda), .MLB(cpu_mlb), .VPB(cpu_vp_n), .I_FLAG(cpu_iflag),
        .NA_OUT(cpu_na), .NST_OUT(cpu_nst), .NA_OUT_B(cpu_na_b)
    );

    // ---- the ROM image, through the socket
    // the ROM image is in the memory at the m_* port (FAR_DDR, unless ROM_BRAM keeps it in block RAM)
    localparam bit ROM_DDR = FAR_DDR & ~ROM_BRAM;
    logic        rom_we;
    logic [17:0] rom_wa;
    logic [7:0]  rom_wd;
    logic [15:0] rom_sum;
    logic [7:0]  rom_copies;
    gs_accel_romcopy #(.ROM3(ROM3), .NEAR_AW(NEAR_AW), .SIM_PRESET(SIM_ROM_VALID)) u_copy (
        .clk(clk), .rst_n(rst_n),
        .start_i(copy_start), .ready_i(enabled & running),
        .hold_o(hold), .idle_a_o(idle_a), .held_i(held), .idle_stb_i(idle_stb), .idle_d_i(idle_d),
        .nm_flush_o(nm_flush), .nm_flush_idx_o(nm_flush_idx),
        .rom_we_o(rom_we), .rom_wa_o(rom_wa), .rom_wd_o(rom_wd), .wbusy_i(ROM_DDR & x_wbusy),
        .busy_o(copy_busy), .valid_o(rom_valid), .usable_o(rom_ok), .sum_o(rom_sum), .copies_o(rom_copies)
    );

    // ---- the card's memories of record: for every data bit eight blocks of
    // 16K x 1 for banks 00/01 (sixteen with banks 02/03) and eight (ROM 3: sixteen)
    // for the ROM image, all read at once, a registered block select picking one of
    // each.  They are read only from registers (the broker's far path), so they
    // need no floorplan.  (The RAM's block select is from the full physical address,
    // lm_raddr: its low 17 bits are lm_ram_ra, the same registers.)
    wire ram_bank = (lm_waddr[23:14+RAM_SELW] == '0);      // a write to a bank the card holds
    assign lm_ram_ra = lm_ram_ra_c[16:0];
    assign lm_rom_ra = lm_rom_ra_c[17:0];
    // (simulation: the far data reads WRONG in the clk after its launch - it has two
    // clks, and anything that looked at it sooner would show)
    logic far_bad;
`ifdef VERILATOR
    always_ff @(posedge clk) far_bad <= lm_ren[0];
`else
    assign far_bad = 1'b0;
`endif
    for (genvar b = 0; b < (NEAR_LINE ? 0 : 8); b++) begin : g_bit
        logic [RAM_SELW-1:0] ram_sel;
        logic [ROM_SELW-1:0] rom_sel;
        logic [RAM_BLKS-1:0] ram_q;
        logic [ROM_BLKS-1:0] rom_q;
        // this bit's copy of a RAM write, a clk after the broker's
        logic                   wq_we /* synthesis syn_preserve = 1 */;
        logic [13+RAM_SELW:0]   wq_a  /* synthesis syn_preserve = 1 */;
        logic                   wq_d;
        always_ff @(posedge clk) begin
            wq_we <= lm_wen[b] & ram_bank;
            wq_a  <= lm_waddr[13+RAM_SELW:0];
            wq_d  <= lm_wdata[b];
        end
        always_ff @(posedge clk) if (lm_ren[b]) begin
            ram_sel <= lm_raddr[14 +: RAM_SELW];
            rom_sel <= lm_rom_ra[14 +: ROM_SELW];
        end
        for (genvar k = 0; k < RAM_BLKS; k++) begin : g_blk
            logic mram [0:16383];
            always_ff @(posedge clk) if (lm_ren[b]) ram_q[k] <= mram[lm_ram_ra[13:0]];
            always_ff @(posedge clk) if (wq_we && wq_a[14 +: RAM_SELW] == RAM_SELW'(k)) mram[wq_a[13:0]] <= wq_d;
`ifdef VERILATOR
            initial for (int i = 0; i < 16384; i++) mram[i] = 1'b0;
`endif
        end
        for (genvar k = 0; k < ROM_BLKS; k++) begin : g_rblk
            logic mrom [0:16383];
            always_ff @(posedge clk) if (lm_ren[b]) rom_q[k] <= mrom[lm_rom_ra[13:0]];
            always_ff @(posedge clk) if (rom_we && rom_wa[14 +: ROM_SELW] == ROM_SELW'(k)) mrom[rom_wa[13:0]] <= rom_wd[b];
`ifdef VERILATOR
            initial for (int i = 0; i < 16384; i++) mrom[i] = 1'b0;
`endif
        end
        assign lm_ram_rdata[b] = x_rsel ? x_rdata[b] : (ram_q[ram_sel] ^ far_bad);
        assign lm_rom_rdata[b] = rom_q[rom_sel] ^ far_bad;
    end
    // (NEAR_LINE) The same memories sixteen bytes wide: for each of the eight 16-bit
    // words of a line, the same number of blocks, 1K x 16 with a write enable for
    // each byte - block k holds the words of the 16K bytes block k held above.  A read
    // is of all eight words: the line, of which the broker's byte is one; the line is
    // what a near-memory miss is filled with.  (As many blocks as before, and as
    // free to be anywhere.)
    if (NEAR_LINE) begin : g_far16
        logic [3:0]   far_lo;                // the byte of the line that was asked for
        logic [127:0] ram_line, rom_line;
        always_ff @(posedge clk) if (lm_ren[0]) far_lo <= lm_ram_ra[3:0];
        for (genvar w = 0; w < 8; w++) begin : g_w
            logic [RAM_SELW-1:0] ram_sel;
            logic [ROM_SELW-1:0] rom_sel;
            logic [15:0]         ram_q [0:RAM_BLKS-1];
            logic [15:0]         rom_q [0:ROM_BLKS-1];
            // this word's copy of a RAM write, a clk after the broker's
            logic                   wq_we /* synthesis syn_preserve = 1 */;
            logic [13+RAM_SELW:0]   wq_a  /* synthesis syn_preserve = 1 */;
            logic [7:0]             wq_d  /* synthesis syn_preserve = 1 */;
            always_ff @(posedge clk) begin
                wq_we <= lm_wen[w] & ram_bank & (lm_waddr[3:1] == 3'(w));
                wq_a  <= lm_waddr[13+RAM_SELW:0];
                wq_d  <= lm_wdata;
            end
            always_ff @(posedge clk) if (lm_ren[w]) begin
                ram_sel <= lm_raddr[14 +: RAM_SELW];
                rom_sel <= lm_rom_ra[14 +: ROM_SELW];
            end
            for (genvar k = 0; k < (FAR_DDR ? 0 : RAM_BLKS); k++) begin : g_blk
                wire we = wq_we && wq_a[14 +: RAM_SELW] == RAM_SELW'(k);
                gs_bram16be mram (.clk(clk), .wa_i(wq_a[13:4]), .we_i({we & wq_a[0], we & ~wq_a[0]}), .wd_i({2{wq_d}}),
                                  .re_i(lm_ren[w]), .ra_i({lm_ram_ra[13:4], 1'b0}), .q_o(ram_q[k]));
            end
            for (genvar k = 0; k < (ROM_DDR ? 0 : ROM_BLKS); k++) begin : g_rblk
                wire we = rom_we && rom_wa[14 +: ROM_SELW] == ROM_SELW'(k) && rom_wa[3:1] == 3'(w);
                gs_bram16be mrom (.clk(clk), .wa_i(rom_wa[13:4]), .we_i({we & rom_wa[0], we & ~rom_wa[0]}), .wd_i({2{rom_wd}}),
                                  .re_i(lm_ren[w]), .ra_i({lm_rom_ra[13:4], 1'b0}), .q_o(rom_q[k]));
            end
            assign ram_line[16*w +: 16] = FAR_DDR ? 16'h0000 : ram_q[ram_sel];
            assign rom_line[16*w +: 16] = ROM_DDR ? 16'h0000 : rom_q[rom_sel];
        end
        // (FAR_DDR: every far byte and line is the expansion memory's - ROM_BRAM: the ROM's
        // are its block memories' still)
        assign lm_ram_rdata = x_rsel ? x_rdata : (ram_line[8*far_lo +: 8] ^ {8{far_bad}});
        assign lm_rom_rdata = (ROM_DDR & x_rsel) ? x_rdata : (rom_line[8*far_lo +: 8] ^ {8{far_bad}});
        // The line a miss is filled with, through a register: the far memories' two
        // thousand outputs are muxed wherever they are, and what reaches the near
        // memory's blocks, beside the core, is 128 registers' worth.  The far data has
        // its two clks to this register as it has to the broker's alt_q, and the fill is
        // a clk and more after that (it is made the clk before the step ends).
        logic [127:0] fline_q;
        always_ff @(posedge clk) fline_q <= ((ROM_DDR & x_rsel) ? x_rline : lm_risrom ? rom_line : x_rsel ? x_rline : ram_line) ^ {128{far_bad}};
        assign far_line = fline_q;
    end else begin : g_far8
        assign far_line = '0;
    end

    // ---- near memory: one 16K x 1 block per entry bit, no output mux.  The read
    // address is the core's next address, its latest output; the blocks sit in two
    // rows of block RAM, and those of the second take the core's second copy of it
    // (NA_OUT_B) so that neither copy's net spans both rows.
    localparam logic [18:0] ROW_B = 19'b100_1111_0000_1100_1100;     // entry bits placed in the second row (up to 19)
    // With NEAR_SPLIT the entry is {high address bits (A18 up) | ROM, A12, A14-A17, byte}: the
    // fourteen bits after the bar are exactly the entry of a build without it, read as
    // before, and are all the cheap view needs (the broker marks a tag with a high
    // address bit in them: nm_tag); the high address bits are in blocks of their own,
    // read a clk later at the step's address (a register), and need no floorplan.
    // The fourteen are stored inverted and the high address bits as they are: a block
    // RAM powers up all zeros, and that must read as the broker's empty entry
    // (NM_EMPTY: the mark of a high address bit, with none set).  Stored inverted too,
    // the zeros read as RAM at the top of bank 7F: a byte there was read out of an
    // entry that held nothing, after power-up and after every ROM copy.
    // (Without it the entry is {tag, byte}, the tag inverted: the zeros read as all
    // ones, the empty entry of a whole tag.)
    wire [NM_LO-1:0]  nm_wv  = NEAR_SPLIT ? {~nm_wtag[NTW-1:NTW-2], ~nm_wtag[3:0], nm_wdata}
                                          : (NM_LO)'({~nm_wtag, nm_wdata});
    logic [NM_LO-1:0] nm_q;
    for (genvar b = 0; b < (NEAR_LINE ? 0 : NM_LO); b++) begin : g_nb
        localparam bit SECOND = (NM_LO <= 19) ? ROW_B[b] : ((b % 4) >= 2);
        logic nmem [0:(1<<NEAR_AW)-1];
        wire [NEAR_AW-1:0] ra = SECOND ? cpu_na_b[NEAR_AW-1:0] : nm_ra;
        always_ff @(posedge clk) if (nm_ren) nm_q[b] <= nmem[ra];
        always_ff @(posedge clk) if (nm_wen) nmem[nm_wa] <= nm_wv[b];
`ifdef VERILATOR
        initial begin for (int i = 0; i < (1<<NEAR_AW); i++) nmem[i] = 1'b0; nm_q[b] = 1'b0; end
`endif
    end
    // (NEAR_LINE) Lines of sixteen bytes: eight blocks of 1K x 16, one for each word of
    // a line, with a write enable for each byte - a write of the core's is one byte of
    // one of them, a fill is all of all eight in one clk, from the far memories' line -
    // and ONE block of tags, a tag for a line.  Nine blocks where the entries above
    // are nineteen, each with ten address bits where those have fourteen: that is
    // what the core's next address has to reach.  Each block's read port is a byte
    // wide and gives its word's byte of the address; which word's is picked by the
    // address's bits 3 to 1, a register, on the way to the core (a path with the
    // step's two clks).  The tag is stored inverted: zeros read as empty.
    if (NEAR_LINE) begin : g_line
        logic [3:1]  nlo;
        logic [15:0] nq [0:7];
        always_ff @(posedge clk) if (nm_ren) nlo <= nm_ra[3:1];
        initial if (NEAR_AW != 14) $fatal(1, "gs_accel: NEAR_LINE is 1K lines of sixteen bytes (NEAR_AW = 14)");
        initial if (FAR_DDR && !(EXP_DDR && NEAR_LINE)) $fatal(1, "gs_accel: FAR_DDR needs EXP_DDR and NEAR_LINE");
        initial if (ROM_BRAM && !FAR_DDR) $fatal(1, "gs_accel: ROM_BRAM is a variant of FAR_DDR");
        for (genvar w = 0; w < 8; w++) begin : g_nb
            wire [NEAR_AW-1:0] ra = (w % 2) ? cpu_na_b[NEAR_AW-1:0] : nm_ra;
            wire         wsel = nm_lfill | (nm_dwen & (nm_wa[3:1] == 3'(w)));
            wire [15:0]  wd   = nm_lfill ? far_line[16*w +: 16] : {2{nm_wdata}};
            wire [1:0]   be   = nm_lfill ? 2'b11 : nm_wa[0] ? 2'b10 : 2'b01;
            gs_bram16be #(.RD8(1'b1)) nmem (.clk(clk), .wa_i(nm_wa[13:4]), .we_i({2{wsel}} & be), .wd_i(wd),
                                            .re_i(nm_ren), .ra_i({ra[13:4], ra[0]}), .q_o(nq[w]));
        end
        assign nm_rdata = nq[nlo][7:0];
        begin : g_nt
            logic [NTW-1:0] nmem [0:(1<<(NEAR_AW-4))-1];
            logic [NTW-1:0] ntq;
            // (in the second row, with the odd words, on the core's second copy of its next
            // address: the row the broker's compare of it is placed beside)
            always_ff @(posedge clk) if (nm_ren) ntq <= nmem[cpu_na_b[NEAR_AW-1:4]];
            always_ff @(posedge clk) if (nm_wen) nmem[nm_wa[NEAR_AW-1:4]] <= ~nm_wtag;
`ifdef VERILATOR
            initial begin for (int i = 0; i < (1<<(NEAR_AW-4)); i++) nmem[i] = '0; ntq = '0; end
`endif
            assign nm_rtag = ~ntq;
        end
    end else begin : g_byte
        assign nm_rdata = nm_q[7:0];
    end
    if (NEAR_LINE) begin : g_noq
    end else if (NEAR_SPLIT) begin : g_split
        logic [NM_HI-1:0] nh_q;
        // (their write a clk after the rest of the entry's, from a register of its own:
        // they are read a clk after the rest, and an entry written in or since the clk
        // of its launch is not used at all)
        logic               hq_we;
        logic [NEAR_AW-1:0] hq_a;
        logic [NM_HI-1:0]   hq_d;
        always_ff @(posedge clk) begin hq_we <= nm_wen; hq_a <= nm_wa; hq_d <= nm_wtag[NEAR_KW-1:4]; end
        for (genvar b = 0; b < NM_HI; b++) begin : g_nh
            logic nmemh [0:(1<<NEAR_AW)-1];
            always_ff @(posedge clk) if (nm_ren_hi) nh_q[b] <= nmemh[nm_ra_hi];
            always_ff @(posedge clk) if (hq_we) nmemh[hq_a] <= hq_d[b];
`ifdef VERILATOR
            initial begin for (int i = 0; i < (1<<NEAR_AW); i++) nmemh[i] = 1'b0; nh_q[b] = 1'b0; end
`endif
        end
        assign nm_rtag = {~nm_q[13:12], nh_q, ~nm_q[11:8]};
    end else begin : g_whole
        assign nm_rtag = ~nm_q[8 +: NTW];
    end

    // ---- expansion memory (EXP_DDR): the queue the far path waits on
    // (SLOW_COPY) The copy of Mega II RAM is the memory's first 128K - banks 00/01 of
    // its address space, which the card holds in block RAM: E0/E1 + A16-A0 is there at
    // A16-A0.  A forwarded write (lm_wfwd: the FPI shadows it into E0/E1) is made in the
    // copy the clk after the broker makes it - that clk is free: a step is two clks and
    // more, and no read is launched within two clks of a write - so a write that is
    // also the expansion memory's own (a shadowed write in an expansion bank, CYAREG[4])
    // is two writes in two clks.
    if (EXP_DDR) begin : g_exp
        logic        mir_q;
        logic [16:0] mir_a;
        logic [7:0]  mir_d;
        always_ff @(posedge clk or negedge rst_n) begin
            if (!rst_n) begin mir_q <= 1'b0; mir_a <= '0; mir_d <= '0; end
            else begin
                mir_q <= SLOW_COPY & lm_wen[0] & lm_wfwd;
                mir_a <= lm_waddr[16:0];
                mir_d <= lm_wdata;
            end
        end
        wire        x_slow_r = SLOW_COPY & lm_raddr[23];
        wire        x_slow_w = SLOW_COPY & lm_waddr[23];
        // (FAR_DDR) the ROM copy's bytes, one write each (rom_we is two clks wide for the block
        // memories' sake): at the image's physical address, while the core is held
        logic        rom_we_q;
        always_ff @(posedge clk) rom_we_q <= rom_we;
        wire        rc_wr    = ROM_DDR & rom_we & ~rom_we_q;
        wire        x_wr     = lm_wen[0] & (FAR_DDR | (|lm_waddr[23:17]));
        // Without FAR_DDR the memory is 8 MB with the Mega II copy in its first 128K; with it
        // the address is the physical one (the ROM image at FC0000 + the ROM address, which
        // puts ROM 01 at FE0000)
        wire [23:0] x_ra     = FAR_DDR ? (lm_risrom ? {6'b111111, lm_rom_ra[17:0]} : lm_raddr[23:0]) :
                               x_slow_r ? {7'd0, lm_raddr[16:0]} : {1'b0, lm_raddr[22:0]};
        wire [23:0] x_wa     = FAR_DDR ? (mir_q ? {7'h70, mir_a} : rc_wr ? {6'b111111, rom_wa[17:0]} : lm_waddr[23:0]) :
                               mir_q ? {7'd0, mir_a} : x_slow_w ? {7'd0, lm_waddr[16:0]} : {1'b0, lm_waddr[22:0]};
`ifdef VERILATOR
        always @(posedge clk) if (rst_n && mir_q && (x_wr || rc_wr || (lm_ren[0] & lm_rexp))) begin
            $display("ERROR: gs_accel: the Mega II copy's forwarded write met another request of the expansion memory @%0t", $time); $finish;
        end
        always @(posedge clk) if (rst_n && rc_wr && (x_wr || (lm_ren[0] & lm_rexp))) begin
            $display("ERROR: gs_accel: a ROM copy write met the core's request of the expansion memory @%0t", $time); $finish;
        end
`endif
        gs_accel_exp #(.AW(24), .LINE(NEAR_LINE)) u_exp (
            .clk(clk), .rst_n(rst_n), .run_i(cpu_rst_n),
            .rd_i(lm_ren[0] & lm_rexp), .rnx_i(lm_ren[0] & ~lm_rexp), .raddr_i(x_ra),
            .wr_i(x_wr | mir_q | rc_wr), .waddr_i(x_wa), .wdata_i(mir_q ? mir_d : rc_wr ? rom_wd : lm_wdata),
            .rwait_o(x_rwait), .rsel_o(x_rsel), .rdata_o(x_rdata), .rline_o(x_rline), .wbusy_o(x_wbusy), .ovf_o(x_ovf), .busy_o(),
            .m_req_o(m_req_o), .m_ready_i(m_ready_i), .m_we_o(m_we_o), .m_addr_o(m_addr_o), .m_wdata_o(m_wdata_o),
            .m_rvalid_i(m_rvalid_i), .m_rdata_i(m_rdata_i)
        );
    end else begin : g_noexp
        assign {x_rwait, x_rsel, x_wbusy, x_ovf} = '0;
        assign x_rdata = '0; assign x_rline = '0;
        assign m_req_o = 1'b0; assign m_we_o = 1'b0; assign m_addr_o = '0; assign m_wdata_o = '0;
    end

    // ---- telemetry
    // PHI2 period / duty: clk ticks per 256 cycles (as gs_socket_ctl).  per_acc
    // counts from 1, so the period is the register itself and not its increment
    // (that adder into ph2_period_o was the worst path of a placement, 2026-11-14)
    logic [1:0]  ph2_s;
    logic [15:0] per_acc, hi_acc;
    logic [7:0]  cyc256;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            ph2_s <= '0; per_acc <= 16'd1; hi_acc <= '0; ph2_period_o <= '0; ph2_high_o <= '0; cyc256 <= '0;
            last_addr_o <= '0;
        end else begin
            ph2_s <= {ph2_s[0], gs_ph2_i};
            if (issue_evt) last_addr_o <= phy_a;
            if (clear_i) begin
                per_acc <= 16'd1; hi_acc <= '0; ph2_period_o <= '0; ph2_high_o <= '0; cyc256 <= '0;
            end else if (fall_evt) begin
                if (cyc256 == 8'hFF) begin
                    ph2_period_o <= per_acc;
                    ph2_high_o   <= hi_acc + {15'd0, ph2_s[1]};
                    per_acc <= 16'd1;
                    hi_acc  <= '0;
                end else begin
                    per_acc <= per_acc + 1'b1;
                    hi_acc  <= hi_acc + {15'd0, ph2_s[1]};
                end
                cyc256 <= cyc256 + 1'b1;
            end else begin
                per_acc <= per_acc + 1'b1;
                hi_acc  <= hi_acc + {15'd0, ph2_s[1]};
            end
        end
    end

    // ---- (TRACE) the socket's cycles in a ring, read at indices 32 to 63
    logic [31:0] tr_word, tr_s0, tr_s1, tr_s2;
    logic [4:0]  tr_flags;
    if (TRACE) begin : g_trace
        gs_accel_trace u_trace (
            .clk(clk), .rst_n(rst_n),
            .run_i(enabled & running), .issue_evt_i(issue_evt), .fall_evt_i(fall_evt),
            .a_i(last_addr_o), .we_n_i(phy_we_n), .vp_n_i(phy_vp_n), .vpa_i(phy_vpa), .vda_i(phy_vda),
            .d_f_i(tr_d_f), .irq_f_i(tr_irq_f), .shadow6_i(r_shadow[6]),
            .freeze_i(trace_freeze_i), .rq_i(trace_rq_i), .idx_i(tele_idx_i[4:0]),
            .word_o(tr_word), .flags_o(tr_flags), .frozen_o(trace_stat_o[1]), .trigd_o(trace_stat_o[0]),
            .stat0_o(tr_s0), .stat1_o(tr_s1), .stat2_o(tr_s2)
        );
    end else begin : g_notrace
        assign {tr_word, tr_s0, tr_s1, tr_s2} = '0;
        assign tr_flags = 5'b00111;
        assign trace_stat_o = 2'b10;
    end

    // ---- (TRACE) the first verify mismatches since card memory was last taken: each read
    // where the card's byte was not the socket's, with both bytes, where the card read
    // its own and the replica's switches then.  Words 18 to 29, three an entry:
    //   {address, card's byte}, {physical address, socket's byte}, {shadow, state register, speed register, source}
    // and word 30's low bits the number logged.  The log takes every mismatch, of ROM
    // and of RAM (the broker's verify_any_o).  The broker's outputs are registered at
    // the mismatch and its event is a clk behind them.
    localparam int VML = 4;
    logic [31:0] vml_a [0:VML-1], vml_b [0:VML-1], vml_c [0:VML-1];
    logic [2:0]  vml_n;
    // (the log is emptied from registers: card memory's grant is behind the request's key
    // and must not reach these enables in the clk it moves)
    logic        cardmem_q, cardmem_q2, vml_clr;
    if (TRACE) begin : g_vml
        always_ff @(posedge clk or negedge rst_n) begin
            if (!rst_n) begin
                vml_n <= '0; cardmem_q <= 1'b0; cardmem_q2 <= 1'b0; vml_clr <= 1'b0;
                for (int i = 0; i < VML; i++) begin vml_a[i] <= '0; vml_b[i] <= '0; vml_c[i] <= '0; end
            end else begin
                cardmem_q  <= cardmem;
                cardmem_q2 <= cardmem_q;
                vml_clr    <= cardmem_q & ~cardmem_q2;
                if (vml_clr) vml_n <= '0;
                else if (vm_evt && vml_n != 3'(VML)) begin
                    vml_a[vml_n[1:0]] <= {verify_laddr, vm_card};
                    vml_b[vml_n[1:0]] <= {vm_phys, vm_sock};
                    vml_c[vml_n[1:0]] <= {r_shadow, r_statereg, r_cyareg, vm_src};
                    vml_n <= vml_n + 3'd1;
                end
            end
        end
    end else begin : g_novml
        always_comb begin
            vml_n = '0; cardmem_q = 1'b0; cardmem_q2 = 1'b0; vml_clr = 1'b0;
            for (int i = 0; i < VML; i++) begin vml_a[i] = '0; vml_b[i] = '0; vml_c[i] = '0; end
        end
    end
    // ---- (TRACE) two instruments on the socket's read data and clock, read where the
    // statistics are (words 0 to 5) while the ring is told to stand still (`gs trace`):
    //
    // The read-data sweep.  The byte the core takes is the pads' at the last clk edge
    // before the PHI2 fall (the broker's d_h; tap -1 here: it was a flop clocked by the
    // fall itself when the windows were measured).  Here the pads are also sampled in
    // every clk, and for every read cycle the sample of one clk - sweep_tap_i, signed,
    // -12 to +8 - is compared with that byte: tap -1 is the last clk edge before the
    // fall (0 to 1 clk before it), tap 0 the first after it, tap t the one t clks on.
    // Mismatches and cycles are counted by what was read - the ROM (banks FC to FF),
    // RAM of the fast side (banks 00 to 7F below $C000), and the Mega II's side (banks
    // E0/E1 and I/O) - so that the window in which each really holds its byte can be
    // read off tap by tap.  The counts start again when the tap changes and stand when
    // the cycles' count is full.
    //
    // Falls the PHY did not wait for.  A count of them, and of the first since the pins
    // became ours: the PH2 pin as sampled in the 24 clks before the event and the 8
    // after (newest in bit 0), the sequencer's state and the address on the bus.
    logic [31:0] dg_w [0:5];
    if (TRACE) begin : g_diag
        logic [7:0]  dp0, dp1;
        logic [7:0]  dh [0:21];
        logic [4:0]  tap_q;
        logic [3:0]  sw_cnt;
        logic        sw_arm;
        logic [7:0]  sw_ref;
        logic [1:0]  sw_cls;                 // 0 ROM, 1 fast RAM, 2 Mega II side, 3 not counted
        logic [15:0] sw_mis [0:2], sw_n [0:2];
        // (Everything the counters take is a register of its own, a clk behind: the
        // cycle's end, the byte and the class, the tap's change, the compare, the
        // counts being full.  Nothing here is in a hurry, and the PHY's and the
        // broker's flops are not to carry its enables.)
        logic        arm_q, tap_chg, cmp_v, cmp_ne;
        logic [7:0]  ref_q;
        logic [1:0]  cls_q;
        logic [2:0]  sw_full;
        // (tap t is the pad as sampled at the clk edge M + t, M the first edge after the
        // fall; ten clks after the fall event that sample is dh[9 - t])
        wire signed [5:0] tap_s = {tap_q[4], tap_q};
        wire [4:0]   sw_idx = 5'(6'sd9 - tap_s);
        wire [1:0]   cls_n  = (last_addr_o[23:18] == 6'h3F)                               ? 2'd0 :
                              (last_addr_o[23:17] == 7'h70)                               ? 2'd2 :
                              (last_addr_o[23] | (last_addr_o[15:14] == 2'b11))           ? ((last_addr_o[15:8] == 8'hC0 & ~last_addr_o[23]) ? 2'd2 : 2'd3) :
                                                                                            2'd1;
        logic [31:0] ph2_h, xf_h;
        logic [15:0] xf_n;
        logic [3:0]  xf_cnt;
        logic        xf_arm, xf_got, en_q, en_q2, xfall_q, xf_full;
        logic [2:0]  xf_state, xst_q;
        logic [23:0] xf_addr, xad_q;
        always_ff @(posedge clk or negedge rst_n) begin
            if (!rst_n) begin
                dp0 <= '0; dp1 <= '0; tap_q <= '0; sw_cnt <= '0; sw_arm <= 1'b0; sw_ref <= '0; sw_cls <= 2'd3;
                for (int i = 0; i < 22; i++) dh[i] <= '0;
                for (int i = 0; i < 3; i++) begin sw_mis[i] <= '0; sw_n[i] <= '0; end
                ph2_h <= '0; xf_h <= '0; xf_n <= '0; xf_cnt <= '0; xf_arm <= 1'b0; xf_got <= 1'b0; en_q <= 1'b0;
                xf_state <= '0; xf_addr <= '0;
                arm_q <= 1'b0; tap_chg <= 1'b0; cmp_v <= 1'b0; cmp_ne <= 1'b0; ref_q <= '0; cls_q <= 2'd3;
                sw_full <= '0; en_q2 <= 1'b0; xfall_q <= 1'b0; xf_full <= 1'b0; xst_q <= '0; xad_q <= '0;
            end else begin
                dp0 <= gs_d_i; dp1 <= dp0;
                dh[0] <= dp1;
                for (int i = 1; i < 22; i++) dh[i] <= dh[i-1];
                tap_q   <= sweep_tap_i;
                tap_chg <= (tap_q != sweep_tap_i);
                arm_q   <= fall_evt & phy_ended_read & enabled & running;
                ref_q   <= tr_d_f;
                cls_q   <= cls_n;
                cmp_v   <= 1'b0;
                for (int i = 0; i < 3; i++) sw_full[i] <= (sw_n[i] == 16'hFFFF);
                if (tap_chg) begin
                    for (int i = 0; i < 3; i++) begin sw_mis[i] <= '0; sw_n[i] <= '0; end
                    sw_arm <= 1'b0;
                end else begin
                    // (arm_q is the clk after the fall event: the count is one shorter)
                    if (arm_q) begin
                        sw_arm <= 1'b1; sw_cnt <= 4'd8; sw_ref <= ref_q; sw_cls <= cls_q;
                    end else if (sw_arm) begin
                        if (sw_cnt != 4'd0) sw_cnt <= sw_cnt - 4'd1;
                        else begin
                            sw_arm <= 1'b0; cmp_v <= 1'b1; cmp_ne <= (dh[sw_idx] != sw_ref);
                        end
                    end
                    if (cmp_v && sw_cls != 2'd3 && !sw_full[sw_cls]) begin
                        sw_n[sw_cls] <= sw_n[sw_cls] + 16'd1;
                        if (cmp_ne) sw_mis[sw_cls] <= sw_mis[sw_cls] + 16'd1;
                    end
                end
                // the clock pin, and the falls nobody waited for
                ph2_h <= {ph2_h[30:0], ph2_s[1]};
                en_q  <= enabled; en_q2 <= en_q;
                xfall_q <= phy_xfall; xst_q <= phy_state; xad_q <= last_addr_o;
                xf_full <= (xf_n == 16'hFFFF);
                if (en_q & ~en_q2) begin xf_n <= '0; xf_got <= 1'b0; xf_arm <= 1'b0; end
                else begin
                    if (xfall_q && !xf_full) xf_n <= xf_n + 16'd1;
                    if (xfall_q && !xf_got && !xf_arm) begin
                        xf_arm <= 1'b1; xf_cnt <= 4'd6; xf_state <= xst_q; xf_addr <= xad_q;
                    end else if (xf_arm) begin
                        if (xf_cnt != 4'd0) xf_cnt <= xf_cnt - 4'd1;
                        else begin xf_arm <= 1'b0; xf_got <= 1'b1; xf_h <= ph2_h; end
                    end
                end
            end
        end
        assign dg_w[0] = {3'b0, tap_q, 7'b0, xf_got, xf_n};
        assign dg_w[1] = {sw_mis[0], sw_n[0]};
        assign dg_w[2] = {sw_mis[1], sw_n[1]};
        assign dg_w[3] = {sw_mis[2], sw_n[2]};
        assign dg_w[4] = xf_h;
        assign dg_w[5] = {5'b0, xf_state, xf_addr};
    end else begin : g_nodiag
        for (genvar i = 0; i < 6; i++) begin : g_z assign dg_w[i] = 32'h0; end
    end

    logic [31:0] vml_w;
    always_comb begin
        unique case (tele_idx_i)
            6'd18: vml_w = vml_a[0];  6'd19: vml_w = vml_b[0];  6'd20: vml_w = vml_c[0];
            6'd21: vml_w = vml_a[1];  6'd22: vml_w = vml_b[1];  6'd23: vml_w = vml_c[1];
            6'd24: vml_w = vml_a[2];  6'd25: vml_w = vml_b[2];  6'd26: vml_w = vml_c[2];
            6'd27: vml_w = vml_a[3];  6'd28: vml_w = vml_b[3];  6'd29: vml_w = vml_c[3];
            default: vml_w = 32'h0;
        endcase
    end

    assign status_o = {ph2_alive, running, enabled, be_ok, gs_res_n_i, gs_rdy_i, 2'b00};
    assign mode_o   = {rom_valid, copy_busy, held, brk_fast, cardmem, cxrom, brk_slow, 1'b0};
    always_ff @(posedge clk) begin
        unique case (tele_idx_i)
            6'd0:    tele_word_o <= stat_steps;
            6'd1:    tele_word_o <= stat_sock;
            6'd2:    tele_word_o <= stat_posted;
            6'd3:    tele_word_o <= stat_pwwait;
            6'd4:    tele_word_o <= stat_rd_hit;
            6'd5:    tele_word_o <= stat_rd_miss;
            6'd6:    tele_word_o <= {verify_count_o, 8'h00, mode_o};
            6'd7:    tele_word_o <= {8'h00, verify_addr};
            6'd8:    tele_word_o <= {rom_copies, 8'h00, rom_sum};
            6'd9:    tele_word_o <= {r_shadow, r_cyareg, r_sltromsel, r_statereg};
            6'd10:   tele_word_o <= {16'h0, rules_motor, 2'b00, cfg_rules_i, rules_slow, r_misc};
            6'd11:   tele_word_o <= cycle_count_o;
            6'd12:   tele_word_o <= {21'h0, EXP_DDR, x_ovf, exp_ready_i, 8'(EXP_BANKS)};
            6'd13:   tele_word_o <= {verify_scount, 8'h00, 4'h0, SLOW_COPY, slow_whole, cfg_slow_i, brk_slow};
            6'd14:   tele_word_o <= {8'h00, verify_saddr};
            6'd15:   tele_word_o <= tr_s0;        // (TRACE: gs_accel_trace's stat0 to stat2; else 0)
            6'd16:   tele_word_o <= tr_s1;
            6'd17:   tele_word_o <= tr_s2;
            // (every build: mismatches of card RAM, which stop no bring-up - their count and
            // the last one's address; with the trace, the number in the log)
            6'd30:   tele_word_o <= {verify_rcount, 13'h0, vml_n};
            6'd31:   tele_word_o <= {8'h00, verify_laddr};
            default: tele_word_o <= TRACE ? vml_w : 32'h0;
        endcase
        tele_flags_o <= 5'b00111;
        if (TRACE && tele_idx_i[5]) begin tele_word_o <= tr_word; tele_flags_o <= tr_flags; end
        // (TRACE, the ring told to stand still: the instruments in place of the statistics)
        if (TRACE && trace_freeze_i && tele_idx_i < 6'd6) tele_word_o <= dg_w[tele_idx_i[2:0]];
    end
endmodule
