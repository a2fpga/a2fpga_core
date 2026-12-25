// S7b bench - the accelerator broker (gs_accel_broker + gs_mmu_replica) and
// the unchanged socket PHY (gs_socket_phy) with a 65C816 core stepped in the
// PHY's clock domain, against a behavioural IIgs at the socket.
// Bench for Verilator --timing (see run_gs_broker_sim.sh).
//
// The socket side is the S2-S6 bench (tb_gs_socket.sv): the FPI PHI2 model
// (5-tick fast cycles, refresh, the 65th-PH0 stretch, sync cycles on the PH0
// grid, 1 MHz slow mode), the level-shifter delays and the W65C816S timing
// checks (tADS, tBAS, tAH, tBH, tMDS, tDHW, contention, RDY repeats, BE).
// What is new:
//
//  * The machine behind the socket is the golden model (sim/mmu/
//    iigs_mmu_model.h through DPI): soft switches, language card, aux
//    memory, shadow copies into E0/E1, ROM, an I/O register file.  The FPI's
//    choice of fast or sync cycle follows slow_class_now of the MiSTer
//    rtl/clock_divider.v (I/O, E0/E1 and SHADOWED WRITES are sync cycles).
//  * A REFERENCE core (stock P65C816) is stepped with the same clock enable
//    as the core under test, on a second, ideal instance of the machine
//    model.  Every step is compared (address, R/W, VPA/VDA/VPB, write data)
//    and every byte the broker delivers to the core - from the card's memory
//    or from the socket - must be the byte the ideal machine holds.
//  * EXPECTED SOCKET CYCLES.  From the reference side alone (golden decode,
//    not the RTL replica) the bench derives which steps must appear on the
//    socket and queues them in program order.  Every PHI2 cycle on the
//    socket must then be either the cycle at the head of the queue
//    (address, direction, write data) or an idle read of the park address.
//    That one check covers: no cycle the machine should not see, none
//    missing, none twice, I/O and Mega II cycles in program order, and a
//    posted write never overtaken by a later cycle.
//  * Whenever nothing is outstanding, the motherboard model's Mega II RAM,
//    I/O registers and soft switches must equal the ideal machine's; at the
//    end the card's banks 00/01 (and expansion) must equal the ideal
//    machine's fast RAM.
//  * NEAR builds (the near memory and the two-clk step): the near memory is
//    modelled as the block RAM it will be (a read launched in the clk of a
//    write to the same index returns the new tag with the wrong byte), and
//    at the end every entry must be the byte of the card's memory its tag
//    names.
//  * +mode=native|paced: an S6 PHY + PHI2-clocked core run beside the
//    design under test on the same socket inputs, and every pin the card
//    drives is compared every clk (native mode = S6, pin for pin).
//
// Plusargs
//   +rom=<file>     128 KB ROM image (the built test ROM, or a ROM 01)
//   +mode=native    every step a socket cycle, data from the socket (S6)
//         paced     every step a socket cycle, card memory of record (verify)
//         fast      (default) local steps at STEP_CLKS, socket cycles as needed
//         toggle    paced <-> fast switched at pseudo-random points
//   +steps=N        core steps to run (default 60000)
//   +exp=N          expansion banks backed by the card and present in the machine
//   +mbexp=N        expansion banks in the machine (default = +exp)
//   +cxrom=1        serve internal $C100-$CFFF firmware from the card
//   +irq            raise /IRQ twice once the test program reaches its loop
//   +recopy         (+mode=copy) a second copy of the ROM image, asked for from fast mode after step 20000
//                   (+recopyat=N: after step N; +holdstall: with RDY low on the idle cycle the hold begins in)
//   +reset          a warm reset (/RES low for 12 cycles) half way through
//   +resetw         the same, with /RES falling in the middle of a socket write cycle
//   +resetx         the same, with /RES falling while a step waits for the expansion memory (EXP_DDR)
//   +resetpw        the same, with /RES falling in the cycle before a native-mode write
//                   (FAST_CORE builds, +mode=native: the bench waits for such a cycle)
//   +nostall +nobe  no RDY stalls / no BE (DMA) pause
//   +stallp=N       a RDY stall every N PHI2 cycles (default 311)
//   +wbforce        the expansion queue's "nearly full" forced high in long bursts (it only ever holds
//                   steps: nothing may change but the time; gs_accel beside the design is not compared)
//   +slow=1         (SLOW_COPY builds) reads of Mega II RAM below $C000 come from the card's copy
//   +slow=2         ... the request switched on and off at pseudo-random points
//                   (the copy itself is kept in every run of such a build, and checked at the end)
//   +noturbo        ignore $C036 bit 7: the FPI stays at 1 MHz
//   +rules          fast mode gives way to paced where the machine's speed rules say so (gs_accel_rules:
//                   the bench's own instance decides for the design, gs_accel's for gs_accel beside it)
//   +expect         check the test program's result table
//   +wlog=<file>    write the socket-visible write stream (I/O, Mega II,
//                   shadowed ranges, slot space) to <file>
//   +trace +vcd
//
`timescale 1ns/1ps

module tb_gs_broker #(
    parameter int STEP_CLKS = 4,
    parameter int ADDR_CLKS = 1,
    parameter bit DATA_LATE = 1'b0,    // broker launches reads one step ahead (FAST_CORE builds only)
    parameter int RA_COPIES = 1,       // copies of the read addresses the broker puts out
    parameter bit NEAR      = 1'b0,    // near memory and the two-clk step (DATA_LATE builds, ADDR_CLKS = 2)
    parameter int NEAR_AW   = 14,
    parameter int NEAR_KW   = 10,
    parameter bit SOCK_PRE  = 1'b1,    // broker: socket-only steps requested in their first clk (0: for comparison)
    parameter int FAR_CLKS  = 1,       // broker: clks the far memories' data has to reach it (2 with gs_accel beside)
    parameter bit EXP_DDR   = 1'b0,    // the card's expansion banks are in a memory of varying latency behind
                                       // gs_accel_exp (the DDR3): here gs_exp_mem_sim; the near memory's tag is split
    parameter bit NEAR_SPLIT = 1'b0,   // EXP_DDR: the near memory's tag is split, its address bits above A17 read
                                       // a clk late (the broker's and gs_accel's NEAR_SPLIT); else the tag is whole
    parameter bit NEAR_LINE = 1'b0,    // the near memory holds 16-byte lines under one tag, and a far read brings
                                       // a line (the broker's and gs_accel's NEAR_LINE)
    parameter bit SLOW_COPY = 1'b0,    // EXP_DDR, not NEAR_SPLIT: the card keeps a copy of the Mega II's RAM below $C000
                                       // in the expansion memory's first 128K, and serves reads of it with +slow
    parameter bit FAR_DDR   = 1'b0,    // EXP_DDR, NEAR_LINE: banks 00/01 and the ROM image are in the expansion memory too
                                       // (the broker's and gs_accel's FAR_DDR): every far read and write goes through the
                                       // queue at the physical address (16 MB: the Mega II copy at E00000, the ROM at FE0000)
    parameter bit ROM_BRAM  = 1'b0,    // FAR_DDR: ... except the ROM image, which stays in block RAM (the broker's and
                                       // gs_accel's ROM_BRAM): ROM reads are its block memories', banks 00/01 the queue's
    parameter int ACC_EXP   = 0,       // ACCEL_SHADOW: gs_accel's expansion banks; it is compared in runs with +exp= this
    parameter bit ACC_TRACE = 1'b0,    // ACCEL_SHADOW: gs_accel with its trace of the socket's cycles (gs_accel_trace);
                                       // every entry is compared with the cycle the machine saw
    parameter bit ROM_PRESET = 1'b1    // 1 = the bench loads the card's ROM image; 0 = it starts empty and
                                       // +mode=copy has the design read it through the socket
);

    import "DPI-C" function int  mach_load_rom(input string path);
    import "DPI-C" function void mach_config(input int ram_banks);
    import "DPI-C" function void mach_reset(input int m);
    import "DPI-C" function void mach_poke(input int addr, input int data);
    import "DPI-C" function int  mach_peek(input int m, input int addr, input int vpb_n);
    import "DPI-C" function void mach_commit(input int m, input int addr, input int we, input int data, input int vpb_n);
    import "DPI-C" function int  mach_class(input int m, input int addr, input int we, input int vpb_n);
    import "DPI-C" function int  mach_ext(input int m, input int addr, input int we, input int vpb_n,
                                          input int cxrom_local, input int exp_banks);
    import "DPI-C" function int  mach_get(input int m, input int space, input int addr);
    import "DPI-C" function int  mach_diff(input int space, input int lo, input int hi);
    import "DPI-C" function int  mach_diff_where();
    import "DPI-C" function int  mach_stat(input int m, input int which);
    import "DPI-C" function void mach_sync_slow();
    import "DPI-C" function void mach_slow(input int copy, input int loc);

    //---------------------------------------------------------------- params
    localparam real T14    = 69.841;   // 14.31818 MHz
`ifdef CLK100
    localparam real TCLK   = 10.0;     // 100 MHz accelerator domain
`elsif CLK105
    localparam real TCLK   = 9.524;    // 105 MHz: the accelerator-only build's alternative (gowin_acc_pll)
`elsif CLK110
    localparam real TCLK   = 9.091;    // 110 MHz: the socket PLL of the board builds (gowin_gs_pll)
`else
    localparam real TCLK   = 9.259;    // 108 MHz
`endif
    localparam real T_XCVR = 5.0;      // 74ALVC164245 / LV1T125 tpd
    localparam real T_XEN  = 6.0;      // enable / disable
    // W65C816S, 4 MHz grade (datasheet table 4-2)
    localparam real T_ADS = 75.0, T_BAS = 75.0, T_AH = 20.0, T_BH = 20.0;
    localparam real T_MDS = 70.0, T_DHW = 20.0, T_DHR = 20.0;
    localparam real T_BVD = 200.0;     // see tb_gs_socket.sv
    localparam real T_ACC   = 100.0;   // read data driven this long after the rise
    localparam real T_GARB  = 35.0;    // garbage driven until fall + T_GARB
    localparam logic [23:0] PARK = 24'hFF0000;
    localparam int EXP_MAX = 126;      // expansion banks the bench can back (02-7F)
    // RAM does not power up empty: one byte of bank 7F, where the machine has it, that
    // nothing writes (T24 reads it: out of the memory, not out of an entry that holds nothing)
    localparam logic [23:0] TOP_A = 24'h7FD955;
    localparam logic [7:0]  TOP_D = 8'hD9;

    //---------------------------------------------------------------- clocks
    logic clk = 1'b0;
    always #(TCLK/2.0) clk = ~clk;
    logic rst_n = 1'b0;

    logic tick = 1'b0;
    always #(T14/2.0) tick = ~tick;

    //---------------------------------------------------------------- configuration
    string       mode_s = "fast";
    bit          cfg_native = 0, cfg_bypass = 0, cfg_toggle = 0;
    int          cfg_exp = 0, cfg_mbexp = 0, cfg_cxrom = 0;
    int          stall_period = 311;      // PHI2 cycles between RDY stalls (+stallp=)
    bit          do_irq = 0, do_stall = 1, do_be = 1, do_expect = 0, s6cmp = 0, do_reset = 0, do_resetw = 0, do_resetpw = 0, do_resetx = 0;
    int          n_dropped = 0;      // posted writes dropped by a reset (documented: at most one each)
    int          n_kept = 0;         // local writes of a step cut short by a reset (documented: they stay written)
    longint      max_steps = 60000;
    int          wlog = 0;
    logic        native_i = 1'b1, mem_bypass_i = 1'b1;
    // +mode=copy: native with every byte from the socket until the ROM image has been
    // copied through the socket, then fast (what gs_accel grants its control inputs)
    bit          cfg_copy = 0;
    logic        copy_req = 1'b0, copy_q = 1'b0, copy_start = 1'b0;
    logic        copy_hold, copy_held, copy_stb, copy_flush, copy_we, copy_busy, copy_valid, copy_usable;
    logic [23:0] copy_a;
    logic [7:0]  copy_d, copy_wd, copy_copies;
    logic [17:0] copy_wa;
    logic [15:0] copy_sum;
    logic [NEAR_AW-1:0] copy_fidx;
    longint      n_copy = 0, n_copy_tail = 0, n_copy_cur = 0;
    int          n_copies_want = 1;
    bit          do_recopy = 0, do_holdstall = 0, recopy_done = 0, hold_cyc_q = 0;
    int          recopy_at = 20000;       // +recopyat=N: the second copy is asked for after step N
    logic        held_q = 1'b0, copy_busy_q = 1'b0;
    // +rules: the machine's speed rules, from what the socket shows - wired as gs_accel wires its own
    bit          cfg_rules = 0;
    logic        tr_issue_q = 1'b0, tr_slow;
    logic [23:0] tr_last = '0;
    logic [7:0]  tr_cyareg, tr_misc, tr_shadow;
    logic [3:0]  tr_motor;
    wire         native_w = (cfg_copy ? ~copy_usable : native_i) | tr_slow;
    wire         bypass_w = cfg_copy ? ~copy_usable : mem_bypass_i;
    // +slow: the request (what gs_accel is asked); it is granted where card memory is in effect
    int          cfg_slow = 0;
    logic        slow_req = 1'b0;
    wire         slow_w   = SLOW_COPY & slow_req & ~bypass_w;
    logic        lm_wfwd, brk_slow;
    logic [15:0] verify_scount;
    logic [23:0] verify_saddr;
    longint      n_slow_rd = 0, n_slow_wr = 0, n_slow_fwd = 0, n_slow_tog = 0, n_slow_sock = 0, n_slow_vfy = 0, n_slow_far = 0;

    //---------------------------------------------------------------- DUT pins
    logic        gs_ph2_f, gs_rdy_f, gs_irq_n_f, gs_nmi_n_f, gs_res_n_f, gs_abort_n_f, gs_be_f;
    logic [7:0]  gs_d_i_f, gs_d_o_f;
    logic        gs_d_oe_f;
    logic [15:0] gs_a_f;
    logic        gs_rw_f, gs_vp_f, gs_rdy_out_f, gs_d_dir_f, gs_data_oe_n_f, gs_addr_oe_n_f, gs_ctl_oe_n_f;
    logic        armed = 1'b0;
    logic        ph2_alive, running, enabled, fall_evt, issue_evt;
    int          ph2_pulse_n = 0;     // +ph2pulse=<n> (below, at the socket nets)
    wire         gs_ph2_s6;
    wire         run_tb;
    logic [31:0] cycle_count;
    logic [15:0] stall_count, be_count;

    // broker <-> PHY
    logic [23:0] phy_a;
    logic [7:0]  phy_d_out;
    logic        phy_we_n, phy_vpa, phy_vda, phy_vp_n;
    // broker <-> core
    logic        cpu_rst_n, cpu_ce, cpu_irq_n, cpu_nmi_n, cpu_abort_n;
    logic [3:0]  cpu_ce_c;
    logic [7:0]  cpu_d_in, cpu_d_out;
    logic [23:0] cpu_a;
    logic        cpu_we_n, cpu_vp_n, cpu_rdy_out, cpu_vpa, cpu_vda, cpu_mlb, cpu_iflag;
    // broker <-> local memory
    logic [RA_COPIES-1:0] lm_ren_c, lm_wen_c;
    wire         lm_ren = lm_ren_c[0], lm_wen = lm_wen_c[0];
    logic [23:0] lm_raddr, lm_waddr, cpu_na;
    logic [RA_COPIES*17-1:0] lm_ram_ra_c;
    logic [RA_COPIES*18-1:0] lm_rom_ra_c;
    wire  [16:0] lm_ram_ra = lm_ram_ra_c[16:0];
    wire  [17:0] lm_rom_ra = lm_rom_ra_c[17:0];
    logic [7:0]  lm_wdata, lm_ram_rdata, lm_rom_rdata;
    // FAR_CLKS = 2: the far memories' data has two clks to reach the broker - it reads
    // WRONG in the clk after its launch, so that a broker that looked at it then shows
    logic        far_bad = 1'b0;
    // (a build may make a RAM write a clk or two after the broker does - gs_accel one:
    // no read may be launched within two clks of a write)
    logic        lm_wen_q1 = 1'b0, lm_wen_q2 = 1'b0;
    localparam int NTW = NEAR_KW + 2;
    // the tag of an entry that holds nothing (the broker's NM_EMPTY)
    localparam logic [NTW-1:0] NM_EMPTY = NEAR_SPLIT ? NTW'((3 << NEAR_KW) | 15) : '1;
    logic               nm_ren, nm_wen;
    logic [NEAR_AW-1:0] nm_ra, nm_wa;
    logic [7:0]         nm_rdata, nm_wdata;
    logic [NTW-1:0]     nm_rtag, nm_wtag;
    logic               nm_ren_hi;
    logic [NEAR_AW-1:0] nm_ra_hi;
    logic               nm_dwen, nm_lfill, lm_risrom;      // (NEAR_LINE)
    logic [127:0]       ram_line, rom_line, xq_rline;      // ... the line of the last far read
    // (through a register, as a build has it: the far memories' data has two clks to it -
    // it reads WRONG in the clk after the launch, like their bytes - and a fill is made
    // from the register)
    logic [127:0]       far_line = '0;
    localparam bit ROM_DDR = FAR_DDR & ~ROM_BRAM;    // the ROM image is in the expansion memory
    always_ff @(posedge clk) far_line <= ((ROM_DDR & xq_rsel) ? xq_rline : lm_risrom ? rom_line : xq_rsel ? xq_rline : ram_line) ^ {128{far_bad}};
    // expansion memory behind gs_accel_exp (EXP_DDR)
    logic               lm_rexp, xq_rwait, xq_rsel, xq_wbusy, xq_ovf, xq_req, xq_skip_w, xq_mir;
    bit                 wb_en = 0;                    // +wbforce
    logic [15:0]        wb_lfsr = 16'hACE1;
    logic [4:0]         wb_div = '0;
    always @(posedge clk) begin
        wb_div <= wb_div + 5'd1;
        if (wb_div == '0) wb_lfsr <= {wb_lfsr[14:0], wb_lfsr[15] ^ wb_lfsr[13] ^ wb_lfsr[12] ^ wb_lfsr[10]};
    end
    wire                wb_force = wb_en & (wb_lfsr[1:0] != 2'b00);
    bit                 x_check = 1'b0;
    logic [7:0]         xq_rdata;
    logic [31:0] stat_rd_hit, stat_rd_miss;
    logic [2:0]  cpu_nst;
    // telemetry
    logic        brk_fast, verify_miss;
    logic [23:0] verify_addr;
    logic [15:0] verify_count;
    // (verify_miss, verify_addr and verify_count are of the ROM image alone; a mismatch
    // of card RAM is in these - and this bench's memories begin alike, so that it must
    // see neither kind where the card's memory is still a copy)
    logic        verify_any;
    logic [23:0] verify_laddr;
    logic [15:0] verify_rcount;
    int          n_any_slow = 0;
    logic [4:0]  tb_tap = 5'd0;       // gs_accel's read-data sweep (its instrument is not checked here)
    logic [31:0] stat_steps, stat_sock, stat_posted, stat_pwwait;

    gs_socket_phy #(.CORE_SUBST(1'b0), .WDATA_LATE(1'b1), .PH2_SAMPLED(1'b1)) u_phy (  // the broker substitutes internal I/O cycles itself; no flop on the PH2 pin
        .force_slow_i(1'b0),
        .clk(clk), .rst_n(rst_n), .armed_i(armed), .listen_i(1'b0), .out_extra_i(4'd0),
        .cpu_clk_o(), .cpu_rst_n_o(),
        .cpu_a_i(phy_a), .cpu_d_out_i(phy_d_out), .cpu_we_n_i(phy_we_n), .cpu_vp_n_i(phy_vp_n),
        .cpu_vpa_i(phy_vpa), .cpu_vda_i(phy_vda),
        .gs_ph2_i(gs_ph2_f), .gs_rdy_i(gs_rdy_f), .gs_res_n_i(gs_res_n_f), .gs_be_i(gs_be_f),
        .gs_d_o(gs_d_o_f), .gs_d_oe_o(gs_d_oe_f),
        .gs_a_o(gs_a_f), .gs_rw_o(gs_rw_f), .gs_vp_o(gs_vp_f), .gs_rdy_out_o(gs_rdy_out_f),
        .gs_d_dir_o(gs_d_dir_f), .gs_data_oe_n_o(gs_data_oe_n_f), .gs_addr_oe_n_o(gs_addr_oe_n_f),
        .gs_ctl_oe_n_o(gs_ctl_oe_n_f),
        .ph2_alive_o(ph2_alive), .running_o(running), .enabled_o(enabled), .be_ok_o(),
        .fall_evt_o(fall_evt), .issue_evt_o(issue_evt), .ended_read_o(),
        .cycle_count_o(cycle_count), .stall_count_o(stall_count), .be_count_o(be_count)
    );

    gs_accel_broker #(.STEP_CLKS(STEP_CLKS), .ADDR_CLKS(ADDR_CLKS), .PARK_ADDR(PARK), .DATA_LATE(DATA_LATE), .RA_COPIES(RA_COPIES), .CE_COPIES(4),
                      .NEAR(NEAR), .NEAR_AW(NEAR_AW), .NEAR_KW(NEAR_KW), .SOCK_PRE(SOCK_PRE), .FAR_CLKS(FAR_CLKS),
                      .EXP_WAIT(EXP_DDR), .FAR_DDR(FAR_DDR), .ROM_BRAM(ROM_BRAM), .NEAR_SPLIT(NEAR_SPLIT), .NEAR_LINE(NEAR_LINE), .SLOW_COPY(SLOW_COPY)) u_brk (
        .clk(clk), .rst_n(rst_n),
        .native_i(native_w), .mem_bypass_i(bypass_w),
        .cxrom_local_i(cfg_cxrom[0]), .exp_banks_i(cfg_exp[6:0]), .slow_local_i(slow_w),
        .hold_i(copy_hold), .idle_a_i(copy_a), .held_o(copy_held), .idle_stb_o(copy_stb), .idle_d_o(copy_d),
        .nm_flush_i(copy_flush), .nm_flush_idx_i(copy_fidx),
        .phy_enabled_i(enabled), .phy_running_i(running),
        .phy_fall_evt_i(fall_evt), .phy_issue_evt_i(issue_evt),
        .phy_a_o(phy_a), .phy_d_out_o(phy_d_out), .phy_we_n_o(phy_we_n),
        .phy_vpa_o(phy_vpa), .phy_vda_o(phy_vda), .phy_vp_n_o(phy_vp_n),
        .gs_d_i(gs_d_i_f), .gs_rdy_i(gs_rdy_f), .kbd_sel_i(1'b0), .kbd_d_i(8'h00),
        .gs_irq_n_i(gs_irq_n_f), .gs_nmi_n_i(gs_nmi_n_f), .gs_abort_n_i(gs_abort_n_f),
        .cpu_rst_n_o(cpu_rst_n), .cpu_ce_o(cpu_ce), .cpu_ce_c_o(cpu_ce_c), .cpu_d_in_o(cpu_d_in),
        .cpu_irq_n_o(cpu_irq_n), .cpu_nmi_n_o(cpu_nmi_n), .cpu_abort_n_o(cpu_abort_n),
        .cpu_a_i(cpu_a), .cpu_d_out_i(cpu_d_out), .cpu_we_n_i(cpu_we_n),
        .cpu_vpa_i(cpu_vpa), .cpu_vda_i(cpu_vda), .cpu_vp_n_i(cpu_vp_n), .cpu_na_i(cpu_na), .cpu_nst_i(cpu_nst), .cpu_rdy_i(cpu_rdy_out),
        .lm_ren_o(lm_ren_c), .lm_ram_ra_o(lm_ram_ra_c), .lm_rom_ra_o(lm_rom_ra_c), .lm_raddr_o(lm_raddr),
        .lm_ram_rdata_i(xq_rsel ? xq_rdata : (lm_ram_rdata ^ {8{far_bad}})),
        .lm_rom_rdata_i((ROM_DDR & xq_rsel) ? xq_rdata : (lm_rom_rdata ^ {8{far_bad}})),
        .lm_rexp_o(lm_rexp), .lm_rwait_i(xq_rwait), .lm_wbusy_i(xq_wbusy | wb_force),
        .nm_ren_hi_o(nm_ren_hi), .nm_ra_hi_o(nm_ra_hi),
        .nm_dwen_o(nm_dwen), .nm_lfill_o(nm_lfill), .lm_risrom_o(lm_risrom),
        .lm_wen_o(lm_wen_c), .lm_waddr_o(lm_waddr), .lm_wdata_o(lm_wdata), .lm_wfwd_o(lm_wfwd),
        .nm_ren_o(nm_ren), .nm_ra_o(nm_ra), .nm_rdata_i(nm_rdata), .nm_rtag_i(nm_rtag),
        .nm_wen_o(nm_wen), .nm_wa_o(nm_wa), .nm_wdata_o(nm_wdata), .nm_wtag_o(nm_wtag),
        .fast_o(brk_fast), .step_evt_o(), .sock_evt_o(), .sock_idle_o(), .pw_busy_o(),
        .verify_miss_o(verify_miss), .verify_addr_o(verify_addr), .verify_count_o(verify_count),
        .verify_any_o(verify_any), .verify_rcount_o(verify_rcount), .verify_laddr_o(verify_laddr),
        .slow_o(brk_slow), .verify_scount_o(verify_scount), .verify_saddr_o(verify_saddr),
        .stat_steps_o(stat_steps), .stat_sock_o(stat_sock), .stat_posted_o(stat_posted),
        .stat_pwwait_o(stat_pwwait), .stat_rd_hit_o(stat_rd_hit), .stat_rd_miss_o(stat_rd_miss),
        .shadow_o(tr_shadow), .cyareg_o(tr_cyareg), .sltromsel_o(), .statereg_o(), .sw_misc_o(tr_misc)
    );

    // The core under test, through its port list: stock P65C816, or the
    // restructured F65C816 (+define+FAST_CORE)
`ifdef FAST_CORE
    F65C816 u_cpu (
`else
    P65C816 u_cpu (
`endif
        .CLK(clk), .RST_N(cpu_rst_n), .CE(cpu_ce), .RDY_IN(1'b1),
        .NMI_N(cpu_nmi_n), .IRQ_N(cpu_irq_n), .ABORT_N(cpu_abort_n),
        .D_IN(cpu_d_in), .D_OUT(cpu_d_out), .A_OUT(cpu_a), .WE(cpu_we_n), .RDY_OUT(cpu_rdy_out),
        .VPA(cpu_vpa), .VDA(cpu_vda), .MLB(cpu_mlb), .VPB(cpu_vp_n), .I_FLAG(cpu_iflag)
`ifdef FAST_CORE
        , .CE_X(cpu_ce_c)
        , .NA_OUT(cpu_na), .NST_OUT(cpu_nst)
`endif
    );
`ifndef FAST_CORE
    assign cpu_na = 24'd0;
    assign cpu_nst = 3'b110;
    initial if (DATA_LATE) begin $display("DATA_LATE needs the FAST_CORE build"); $finish; end
`endif

    // The ROM image through the socket (gs_accel_romcopy), as gs_accel has it: the
    // request is registered into a one-clk start, the image is the bench's lrom.
    always_ff @(posedge clk) begin
        copy_q     <= copy_req;
        copy_start <= copy_req & ~copy_q;
        // a copy ends with the near memory empty, and the step that was held does not
        // trust the byte launched for it
        held_q      <= copy_held;
        copy_busy_q <= copy_busy;
        if (held_q && !copy_held && rst_n && u_brk.run_c && u_brk.nl_ok) begin
            $display("ERROR: the near memory's byte is trusted in the step after a hold"); $finish;
        end
        if (copy_busy_q && !copy_busy && copy_valid) begin
            int n_left;
            n_left = 0;
            for (int i = 0; i < (1<<NEAR_AW); i++) if (nmt[i] != NM_EMPTY) n_left++;
            if (n_left != 0) begin $display("ERROR: %0d near memory entries left after a ROM copy", n_left); $finish; end
        end
    end
    gs_accel_romcopy #(.NEAR_AW(NEAR_AW), .SIM_PRESET(ROM_PRESET)) u_copy (
        .clk(clk), .rst_n(rst_n),
        .start_i(copy_start), .ready_i(enabled & running),
        .hold_o(copy_hold), .idle_a_o(copy_a), .held_i(copy_held), .idle_stb_i(copy_stb), .idle_d_i(copy_d),
        .wbusy_i(ROM_DDR & xq_wbusy),
        .nm_flush_o(copy_flush), .nm_flush_idx_o(copy_fidx),
        .rom_we_o(copy_we), .rom_wa_o(copy_wa), .rom_wd_o(copy_wd),
        .busy_o(copy_busy), .valid_o(copy_valid), .usable_o(copy_usable), .sum_o(copy_sum), .copies_o(copy_copies)
    );

    //---------------------------------------------------------------- expansion memory of varying latency (EXP_DDR)
    logic        xm_req, xm_ready, xm_we, xm_rvalid;
    logic [23:0] xm_addr;
    // a byte of the card's memory by its 24-bit expansion-memory address (FAR_DDR: the
    // physical address; else the 8 MB map with the Mega II copy first)
    function automatic logic [7:0] xmem_ref(input logic [23:0] a);
        if (FAR_DDR) xmem_ref = (a[23:18] == 6'h3F) ? lrom[a[17:0]] : (a[23:17] == 7'h70) ? lslow[a[16:0]] :
                                (a[23:17] == 7'd0) ? lram[a[16:0]] : lexp[23'(a - 24'h020000)];
        else         xmem_ref = (a[23:17] == 7'd0) ? lslow[a[16:0]] : lexp[23'(a - 24'h020000)];
    endfunction
    logic [7:0]  xm_wdata;
    logic [(NEAR_LINE ? 128 : 8)-1:0] xm_rdata;
    if (EXP_DDR) begin : g_x
        // (SLOW_COPY, as gs_accel has it: the copy of Mega II RAM is the memory's first
        // 128K, E0/E1 + A16-A0 at A16-A0, and a forwarded write is made in it the clk
        // after the broker makes it)
        logic        mir_q = 1'b0;
        logic [16:0] mir_a = '0;
        logic [7:0]  mir_d = '0;
        always_ff @(posedge clk) begin
            mir_q <= SLOW_COPY & lm_wen & lm_wfwd;
            mir_a <= lm_waddr[16:0];
            mir_d <= lm_wdata;
        end
        // (FAR_DDR) the ROM copy's bytes go to the queue too, one write each (copy_we is two
        // clks wide), at the image's physical address, while the core is held
        logic        copy_we_q = 1'b0;
        always_ff @(posedge clk) copy_we_q <= copy_we;
        wire        rc_wr = ROM_DDR & copy_we & ~copy_we_q;
        wire        x_wr = lm_wen & (FAR_DDR | (|lm_waddr[23:17]));
        wire [23:0] x_ra = FAR_DDR ? (lm_risrom ? {6'b111111, lm_rom_ra[17:0]} : lm_raddr) :
                           (SLOW_COPY & lm_raddr[23]) ? {7'd0, lm_raddr[16:0]} : {1'b0, lm_raddr[22:0]};
        wire [23:0] x_wa = FAR_DDR ? (mir_q ? {7'h70, mir_a} : rc_wr ? {6'b111111, copy_wa[17:0]} : lm_waddr) :
                           mir_q ? {7'd0, mir_a} : (SLOW_COPY & lm_waddr[23]) ? {7'd0, lm_waddr[16:0]} : {1'b0, lm_waddr[22:0]};
        always @(posedge clk) if (rst_n && mir_q && (x_wr || rc_wr || (lm_ren & lm_rexp))) begin
            $display("ERROR: the Mega II copy's forwarded write met another request of the expansion memory"); $finish;
        end
        always @(posedge clk) if (rst_n && rc_wr && (x_wr || (lm_ren & lm_rexp))) begin
            $display("ERROR: a ROM copy write met the core's request of the expansion memory"); $finish;
        end
        // the addresses of the reads the queue took, in order (the memory answers in order)
        logic [23:0] xa_q [$];
        always @(posedge clk) if (rst_n && lm_ren && lm_rexp) xa_q.push_back(x_ra);
        gs_accel_exp #(.AW(24), .LINE(NEAR_LINE)) u_xq (
            .clk(clk), .rst_n(rst_n), .run_i(cpu_rst_n),
            .rd_i(lm_ren & lm_rexp), .rnx_i(lm_ren & ~lm_rexp), .raddr_i(x_ra),
            .wr_i(x_wr | mir_q | rc_wr), .waddr_i(x_wa), .wdata_i(mir_q ? mir_d : rc_wr ? copy_wd : lm_wdata),
            .rwait_o(xq_rwait), .rsel_o(xq_rsel), .rdata_o(xq_rdata), .rline_o(xq_rline), .wbusy_o(xq_wbusy), .ovf_o(xq_ovf), .busy_o(xq_req),
            .m_req_o(xm_req), .m_ready_i(xm_ready), .m_we_o(xm_we), .m_addr_o(xm_addr), .m_wdata_o(xm_wdata),
            .m_rvalid_i(xm_rvalid), .m_rdata_i(xm_rdata)
        );
        gs_exp_mem_sim #(.AW(24), .LINE(NEAR_LINE)) u_xmem (
            .clk(clk), .rst_n(rst_n), .m_req_i(xm_req), .m_ready_o(xm_ready), .m_we_i(xm_we), .m_addr_i(xm_addr),
            .m_wdata_i(xm_wdata), .m_rvalid_o(xm_rvalid), .m_rdata_o(xm_rdata)
        );
        assign xq_skip_w = (u_xq.skip != 4'd0);
        assign xq_mir    = mir_q | (SLOW_COPY & lm_wen & lm_wfwd);
        initial begin #100; if (cfg_exp >= 126) u_xmem.mem[TOP_A] = TOP_D; end
        // (FAR_DDR) the ROM image is in the memory from the start where the bench presets it
        initial begin wait (rom_loaded); #1; if (ROM_DDR && ROM_PRESET) for (int i = 0; i < (1<<17); i++) u_xmem.mem[24'hFE0000 + i] = rom_ref[i]; end
        always @(posedge clk) if (rst_n && xq_ovf) begin $display("ERROR: the expansion memory's queue overflowed"); $finish; end
        // every byte the broker takes from it is the byte the mirror holds (at the address the
        // queue took the read at; the memory answers in order)
        always @(posedge clk) if (rst_n && xm_rvalid) begin
            logic [23:0] ra;
            if (xa_q.size() == 0) begin $display("ERROR: the expansion memory answered a read nobody launched"); $finish; end
            ra = xa_q.pop_front();
            if (u_xq.skip == 4'd0 && u_xq.pend)
                for (int k = 0; k < (NEAR_LINE ? 16 : 1); k++) begin
                    logic [23:0] a;
                    a = NEAR_LINE ? {ra[23:4], 4'(k)} : ra;
                    if (xm_rdata[8*k +: 8] !== xmem_ref(a))
                        begin $display("ERROR: expansion memory gave %02h for %06h, the mirror has %02h", xm_rdata[8*k +: 8], a, xmem_ref(a)); $finish; end
                end
        end
        // at the end of the run: the memory holds what was written to it
        always @(posedge x_check) begin
            int k; k = 0;
            for (int a = 0; a < cfg_exp * 65536; a++) if (u_xmem.mem[24'h020000 + a] !== lexp[a]) begin
                if (k < 2) $display("   expansion %06h: memory %02h, written %02h", 24'h020000 + a, u_xmem.mem[24'h020000 + a], lexp[a]);
                k++;
            end
            if (k != 0) err($sformatf("the expansion memory differs from what was written to it in %0d bytes", k));
            k = 0;
            if (SLOW_COPY) for (int a = 0; a < (1<<17); a++) if (u_xmem.mem[(FAR_DDR ? 24'hE00000 : 24'h0) + a] !== lslow[a]) begin
                if (k < 2) $display("   copy %05h: memory %02h, written %02h (queue busy %b, %0d reads pending)", a, u_xmem.mem[(FAR_DDR ? 24'hE00000 : 24'h0) + a], lslow[a], xq_req, xa_q.size());
                k++;
            end
            if (k != 0) err($sformatf("the expansion memory's copy of Mega II RAM differs from what was written to it in %0d bytes", k));
            if (FAR_DDR) begin
                k = 0;
                for (int a = 0; a < (1<<17); a++) if (u_xmem.mem[a] !== lram[a]) k++;
                if (k != 0) err($sformatf("the expansion memory's banks 00/01 differ from what was written to them in %0d bytes", k));
                k = 0;
                if (ROM_DDR) for (int a = 0; a < (1<<18); a++) if (u_xmem.mem[24'hFC0000 + a] !== lrom[a]) k++;
                if (k != 0) err($sformatf("the expansion memory's ROM image differs from the design's in %0d bytes", k));
            end
        end
    end else begin : g_x
        assign {xq_rwait, xq_rsel, xq_wbusy, xq_ovf, xq_req, xq_skip_w, xq_mir} = '0;
        assign xq_rdata = '0; assign xq_rline = '0;
        assign {xm_req, xm_ready, xm_we, xm_rvalid} = '0;
        assign xm_addr = '0; assign xm_wdata = '0; assign xm_rdata = '0;
    end
    longint n_xrd = 0, n_xwait = 0, n_xrep = 0, n_xrd_nat = 0, n_xbusy = 0, n_resetx = 0, n_xskip = 0;
    // clks in a row with nothing in either design's expansion queue and no write on its
    // way in (the queue's busy is a register a clk behind a write; the end-of-run checks
    // compare the memories' contents and want every write applied)
    logic am_busy_w;
    int   xq_idle_n = 0;
    always @(posedge clk) xq_idle_n <= (!xq_req && !lm_wen && !xq_mir && !am_busy_w) ? xq_idle_n + 1 : 0;
    logic [23:0] last_real_a = '0;
    bit          last_real_r = 0;
    always @(posedge clk) begin
        if (lm_ren && lm_rexp) n_xrd <= n_xrd + 1;
        if (lm_ren && lm_rexp && u_brk.mode_native) n_xrd_nat <= n_xrd_nat + 1;
        if (lm_ren && lm_rexp && lm_raddr[23] && !u_brk.mode_native) n_slow_far <= n_slow_far + 1;
        if (xq_rwait) n_xwait <= n_xwait + 1;
        if (xq_wbusy) n_xbusy <= n_xbusy + 1;
        if (xm_rvalid && xq_skip_w) n_xskip <= n_xskip + 1;
    end

    //---------------------------------------------------------------- the card's memories (behavioural)
    logic [7:0] lram [0:(1<<17)-1];              // banks 00/01
    logic [7:0] lrom [0:(1<<18)-1];              // ROM image, FC0000-FFFFFF
    logic [7:0] lexp [0:EXP_MAX*65536-1];        // expansion banks 02.. (EXP_DDR: a mirror of what was written)
    logic [7:0] lslow [0:(1<<17)-1];             // (SLOW_COPY) the copy of Mega II RAM, E0/E1 (likewise a mirror)
    initial for (int i = 0; i < (1<<17); i++) lslow[i] = 8'h00;
    // a byte of the card's RAM by its physical address
    function automatic logic [7:0] lmem(input logic [23:0] a);
        lmem = (a[23:17] == 7'd0) ? lram[a[16:0]] : a[23] ? lslow[a[16:0]] : lexp[23'(a - 24'h020000)];
    endfunction
    // Synchronous, as the block RAMs will be: a read launch registers the data
    // of BOTH memories as they are at that edge; a write is a separate port.
    // The broker never launches and writes in the same clk (checked).
    wire [23:0] lexp_ridx = lm_raddr - 24'h020000;
    wire [23:0] lexp_widx = lm_waddr - 24'h020000;
    always_ff @(posedge clk) begin
        if (lm_ren) begin
            // the 128 KB RAM and the ROM image each read at their own address; the
            // expansion memory at the physical address.  (The bench returns whichever
            // RAM the physical address names, as a build's data mux will.)
            lm_rom_rdata <= lrom[lm_rom_ra];
            lm_ram_rdata <= (lm_raddr[23:17] == 7'd0) ? lram[lm_ram_ra] : lm_raddr[23] ? lslow[lm_raddr[16:0]] : lexp[lexp_ridx[22:0]];
            // (NEAR_LINE) ... and the sixteen bytes of each one's line
            for (int k = 0; k < 16; k++) begin
                rom_line[8*k +: 8] <= lrom[{lm_rom_ra[17:4], 4'(k)}];
                ram_line[8*k +: 8] <= (lm_raddr[23:17] == 7'd0) ? lram[{lm_ram_ra[16:4], 4'(k)}] :
                                      lm_raddr[23] ? lslow[{lm_raddr[16:4], 4'(k)}] : lexp[{lexp_ridx[22:4], 4'(k)}];
            end
        end
        if (lm_wen) begin
            if (lm_waddr[23:17] == 7'd0) lram[lm_waddr[16:0]] <= lm_wdata;
            else if (lm_waddr[23])       lslow[lm_waddr[16:0]] <= lm_wdata;
            else                         lexp[lexp_widx[22:0]] <= lm_wdata;
            // (a forwarded write is the copy's too)
            if (lm_wfwd)                 lslow[lm_waddr[16:0]] <= lm_wdata;
            if (lm_waddr[23] && !SLOW_COPY) begin $display("ERROR: a write of the card's memory in a Mega II bank without SLOW_COPY"); $finish; end
            if (lm_wfwd && (!SLOW_COPY || lm_waddr[23])) begin $display("ERROR: a forwarded write of the Mega II copy: SLOW_COPY %0d, address %06h", SLOW_COPY, lm_waddr); $finish; end
            if (lm_waddr[23] && lm_waddr[23:17] != 7'h70) begin $display("ERROR: a write of the card's memory at %06h", lm_waddr); $finish; end
            if (lm_waddr[23]) n_slow_wr <= n_slow_wr + 1;
            if (lm_wfwd)      n_slow_fwd <= n_slow_fwd + 1;
        end
        if (copy_we) lrom[copy_wa] <= copy_wd;
        far_bad   <= (FAR_CLKS == 2) & lm_ren;
        lm_wen_q1 <= lm_wen; lm_wen_q2 <= lm_wen_q1;
        if (NEAR && lm_ren && (lm_wen_q1 || lm_wen_q2)) begin $display("ERROR: local memory read launched within two clks of a write"); $finish; end
        if (copy_we && lm_ren) begin $display("ERROR: ROM image written in the clk of a read launch"); $finish; end
        if (lm_ren && lm_wen) begin $display("ERROR: local memory read launch and write in the same clk"); $finish; end
        if (lm_ren && (lm_ram_ra_c != {RA_COPIES{lm_ram_ra}} || lm_rom_ra_c != {RA_COPIES{lm_rom_ra}})) begin
            $display("ERROR: the read-address copies differ at a launch"); $finish;
        end
        if (lm_ren_c != {RA_COPIES{lm_ren}} || lm_wen_c != {RA_COPIES{lm_wen}}) begin
            $display("ERROR: the memory enable copies differ"); $finish;
        end
    end

    // The near memory: {tag, byte} entries, one read port and one write port,
    // every entry empty at power-up (and its byte one the memories do not hold: it
    // is never the core's).  A read launched in the clk of a
    // write to the same index is undefined in a block RAM: here it returns the
    // NEW tag with the wrong byte, the worst case for a broker that used it.
    logic [7:0]     nmd [0:(1<<NEAR_AW)-1];
    logic [NTW-1:0] nmt [0:(1<<NEAR_AW)-1];
    longint n_nm_fill = 0, n_nm_wr = 0, n_fast2 = 0, n_loc_other = 0;
    always_ff @(posedge clk) if (cpu_ce && brk_fast) begin
        if (u_brk.fast_q) n_fast2 <= n_fast2 + 1;
        else if (u_brk.st != 2'd3) n_loc_other <= n_loc_other + 1;      // (not a socket step)
    end
    // step lengths in fast mode, by what the step was (statistics): clks from one
    // step of the core to the next.  0 two-clk; other local steps: 1 internal, 2 / 3
    // read below bank 04 (and ROM) / in banks 04-7F, 4 / 5 write likewise; 6 socket
    longint sl_n [0:6], sl_c [0:6], sl_h [0:6][0:8];
    longint t_step = 0;
    longint n_w29 = 0, n_w29_two = 0;       // fast mode: writes in $2000-$9FFF of banks 00/01; of them two-clk steps
    initial for (int k = 0; k < 7; k++) begin sl_n[k] = 0; sl_c[k] = 0; for (int j = 0; j < 9; j++) sl_h[k][j] = 0; end
    always_ff @(posedge clk) if (cpu_ce) begin
        t_step <= clk_no;
        if (brk_fast && cpu_rst_n) begin
            int k, len;
            bit hi;
            len = int'(clk_no - t_step);
            hi  = (u_brk.eff_addr[23:16] >= 8'h04) && !u_brk.eff_addr[23];
            k   = u_brk.fast_q ? 0 : (u_brk.st == 2'd3) ? 6 : u_brk.internal ? 1 :
                  u_brk.eff_we ? (hi ? 5 : 4) : (hi ? 3 : 2);
            sl_n[k] <= sl_n[k] + 1;
            if (u_brk.eff_we && !u_brk.internal && u_brk.eff_addr[23:17] == 7'd0 &&
                u_brk.eff_addr[15:0] >= 16'h2000 && u_brk.eff_addr[15:0] <= 16'h9FFF) begin
                n_w29 <= n_w29 + 1;
                if (u_brk.fast_q) n_w29_two <= n_w29_two + 1;
            end
            sl_c[k] <= sl_c[k] + longint'(len);
            sl_h[k][(len > 9) ? 8 : (len < 2) ? 0 : len - 2] <= sl_h[k][(len > 9) ? 8 : (len < 2) ? 0 : len - 2] + 1;
        end
    end
    task automatic step_lengths();
        static string nm [0:6] = '{"two-clk", "local internal", "local read, banks 00-03 and ROM", "local read, banks 04-7F",
                                   "local write, banks 00-03", "local write, banks 04-7F", "socket"};
        for (int k = 0; k < 7; k++) if (sl_n[k] != 0)
            $display("---- step lengths: %-32s %8d steps, %6.2f clks each; of 2..9 clks and more: %0d %0d %0d %0d %0d %0d %0d %0d %0d",
                     nm[k], sl_n[k], real'(sl_c[k]) / real'(sl_n[k]),
                     sl_h[k][0], sl_h[k][1], sl_h[k][2], sl_h[k][3], sl_h[k][4], sl_h[k][5], sl_h[k][6], sl_h[k][7], sl_h[k][8]);
    endtask
    initial begin
        for (int i = 0; i < (1<<NEAR_AW); i++) begin nmd[i] = 8'hEE; nmt[i] = NM_EMPTY; end
        nm_rdata = 8'h00; nm_rtag = NM_EMPTY;
    end
    // (NEAR_LINE) Lines: the bytes as before, ONE tag for sixteen (nmt[line]).  A read
    // launched in the clk of a write to the same 16-bit word of the data blocks, or of a
    // write of its line's tag, returns the tag as it was and a wrong byte.
    longint n_nm_inv = 0;
    always_ff @(posedge clk) if (NEAR_LINE) begin
        if (nm_ren) begin
            nm_rdata <= ((nm_dwen && nm_wa[NEAR_AW-1:1] == nm_ra[NEAR_AW-1:1]) || (nm_lfill && nm_wa[NEAR_AW-1:4] == nm_ra[NEAR_AW-1:4]) ||
                         (nm_wen && nm_wa[NEAR_AW-1:4] == nm_ra[NEAR_AW-1:4])) ? ~nmd[nm_ra] : nmd[nm_ra];
            nm_rtag  <= nmt[nm_ra >> 4];
        end
        if (nm_dwen)  nmd[nm_wa] <= nm_wdata;
        if (nm_lfill) for (int k = 0; k < 16; k++) nmd[{nm_wa[NEAR_AW-1:4], 4'(k)}] <= far_line[8*k +: 8];
        if (nm_wen)   nmt[nm_wa >> 4] <= nm_wtag;
        if (nm_lfill) n_nm_fill <= n_nm_fill + 1;
        if (nm_dwen)  n_nm_wr   <= n_nm_wr + 1;
        if (nm_wen && !nm_lfill && !copy_flush) n_nm_inv <= n_nm_inv + 1;
        if (nm_wen && copy_flush && (nm_wtag != NM_EMPTY || nm_wa != copy_fidx || nm_lfill || nm_dwen)) begin
            $display("ERROR: near memory flush wrote %04h tag %03h", nm_wa, nm_wtag); $finish;
        end
        if (nm_lfill && (lm_wen || clk_no - t_launch < 2)) begin
            $display("ERROR: near memory filled %0d clks after the far launch", clk_no - t_launch); $finish;
        end
        if (nm_ren_hi) begin $display("ERROR: split near-memory read with NEAR_LINE"); $finish; end
    end else begin
        if (nm_ren) begin
            nm_rdata <= (nm_wen && nm_wa == nm_ra) ? ~nm_wdata : nmd[nm_ra];
            if (!NEAR_SPLIT) nm_rtag <= (nm_wen && nm_wa == nm_ra) ? nm_wtag : nmt[nm_ra];
            else begin
                // split tag: {ROM, A12} and A14-A17 now
                logic [NTW-1:0] t;
                t = (nm_wen && nm_wa == nm_ra) ? nm_wtag : nmt[nm_ra];
                nm_rtag[NTW-1:NTW-2] <= t[NTW-1:NTW-2];
                nm_rtag[3:0]         <= t[3:0];
            end
        end
        // ... the high address bits a clk later, at the step's own address (a read in the clk
        // of a write to that entry returns the other value, the worst case)
        if (NEAR_SPLIT && nm_ren_hi) begin
            logic [NTW-1:0] t;
            t = nmt[nm_ra_hi];
            nm_rtag[NEAR_KW-1:4] <= (nm_wen && nm_wa == nm_ra_hi) ? ~t[NEAR_KW-1:4] : t[NEAR_KW-1:4];
        end
        if (nm_ren_hi && !NEAR_SPLIT) begin $display("ERROR: split near-memory read without NEAR_SPLIT"); $finish; end
        if (nm_wen) begin
            nmd[nm_wa] <= nm_wdata;
            nmt[nm_wa] <= nm_wtag;
            if (copy_flush) begin
                if (nm_wtag != NM_EMPTY || nm_wa != copy_fidx) begin $display("ERROR: near memory flush wrote %04h tag %03h", nm_wa, nm_wtag); $finish; end
            end else if (u_brk.nfill_r) n_nm_fill <= n_nm_fill + 1; else n_nm_wr <= n_nm_wr + 1;
        end
        if ((nm_ren || nm_wen) && !NEAR) begin $display("ERROR: near memory used without NEAR"); $finish; end
        if (nm_wen && !copy_flush && u_brk.nfill_r && (lm_wen || clk_no - t_launch < 2)) begin
            $display("ERROR: near memory filled %0d clks after the far launch", clk_no - t_launch); $finish;
        end
    end
    // every entry of the near memory is the byte of the card's memory its tag names
    task automatic near_check();
        int n_bad, n_valid, a12;
        logic [23:0] ph;
        logic [7:0]  want;
        n_bad = 0; n_valid = 0;
        for (int i = 0; i < (1<<NEAR_AW); i++) begin
            logic [NTW-1:0] tg;
            tg = NEAR_LINE ? nmt[i >> 4] : nmt[i];      // (NEAR_LINE: every byte of a line that is there)
            if (tg != NM_EMPTY) begin
                n_valid++;
                if (SLOW_COPY && tg[NTW-1] && !tg[NTW-2] && tg[4]) begin
                    // (the copy of Mega II RAM: {1, 0 | 1, A16-A14})
                    if (tg[NEAR_KW-1:5] != '0 || tg[3]) begin
                        if (n_bad < 4) $display("   near memory entry %04h: tag %03h is no byte's", i, tg);
                        n_bad++;
                    end
                    want = lslow[{tg[2:0], 14'(i)}];
                end else if (tg[NTW-1] && !(NEAR_SPLIT && tg[NTW-2])) begin
                    want = lrom[{tg[3:0], 14'(i)}];
                end else begin
                    // (split tag: {1, 1} marks RAM above bank 03, where nothing moves A12)
                    a12  = (NEAR_SPLIT && tg[NTW-1]) ? i[12] : i[12] ^ tg[NTW-2];
                    ph   = 24'({tg[NEAR_KW-1:0], 14'(i)});
                    ph[12] = a12[0];
                    want = (ph[23:17] == 7'd0) ? lram[ph[16:0]] : lexp[23'(ph - 24'h020000)];
                end
                if (nmd[i] !== want) begin
                    if (n_bad < 4) $display("   near memory entry %04h tag %03h = %02h, the card's memory has %02h", i, tg, nmd[i], want);
                    n_bad++;
                end
            end
        end
        if (n_bad != 0) err($sformatf("the near memory differs from the card's memory in %0d of %0d entries", n_bad, n_valid));
        if (NEAR_LINE) $display("---- near memory lines: %0d line fills, %0d bytes written into lines that were there, %0d lines emptied by a write", n_nm_fill, n_nm_wr, n_nm_inv);
        $display("---- near memory: %0d of %0d entries in use, %0d fills, %0d writes; %0d two-clk steps, %0d other local steps (%.1f %% two-clk)",
                 n_valid, 1<<NEAR_AW, n_nm_fill, n_nm_wr, n_fast2, n_loc_other,
                 (n_fast2 + n_loc_other) ? 100.0 * real'(n_fast2) / real'(n_fast2 + n_loc_other) : 0.0);
    endtask

    // The timing contract the build's multicycle constraints will rely on, checked
    // in clks: in fast mode consecutive core steps are at least STEP_CLKS apart
    // (core register -> register paths), and local read data is taken no sooner
    // after its launch than the memory -> core path is allowed (STEP_CLKS with
    // DATA_LATE, STEP_CLKS - ADDR_CLKS in the two-edge step).
    longint clk_no = 0, t_launch = 0, t_nlaunch = 0, t_ce = -100, t_sel = 0, t_sw = -100;
    logic [2:0] sel_q = 3'b000;
    logic       rdy_q = 1'b1;
    logic [7:0] alt_qq = 8'h00;
    longint     t_alt = 0;
    logic [2:0] il_q = 3'b111;
    longint     t_il = 0;
    wire  [2:0] il_now = {cpu_irq_n, cpu_nmi_n, cpu_abort_n};
    wire  [2:0] sel_now = {u_brk.near_r, u_brk.use_lm_r, u_brk.rom_r};
    always_ff @(posedge clk) begin
        clk_no <= clk_no + 1;
        if (lm_ren) t_launch <= clk_no;
        if (nm_ren) t_nlaunch <= clk_no;
        // the data-source select (as the core sees it this clk) and when it last changed
        sel_q <= sel_now;
        if (sel_q != sel_now) t_sel <= clk_no;
        // nothing is registered from the core's outputs before the strobe clk
        // (the two-clk paths of a build with ADDR_CLKS = 2)
        // (near memory: the write is made from registers, in the clk after the decision)
        if ((u_brk.strobe || u_brk.mem_evt || (lm_wen && !NEAR)) && u_brk.run_c && clk_no - t_ce < ADDR_CLKS) begin
            $display("ERROR: step decision %0d clks after the core stepped (ADDR_CLKS %0d)", clk_no - t_ce, ADDR_CLKS); $finish;
        end
        // ... and the registered copy of the decode (a step that was not decoded ahead)
        // is not acted on before it has had SLOW - 1 clks to settle
        if (DATA_LATE && u_brk.run_c && !u_brk.fresh_ok &&
            ((u_brk.strobe && !u_brk.mode_native) || u_brk.mem_evt) && clk_no - t_ce < u_brk.SLOW) begin
            $display("ERROR: registered decode used %0d clks after the core stepped (needs %0d)", clk_no - t_ce, u_brk.SLOW); $finish;
        end
        // ... and the memory-map switches (changed by a socket cycle that touches I/O
        // or $Cxxx) have two clks to reach that registered decode and three to reach
        // a launch (read address, the decode registered with it)
        if (DATA_LATE && u_brk.sw_touch) t_sw <= clk_no;
        if (DATA_LATE && u_brk.run_c && !u_brk.fresh_ok &&
            ((u_brk.strobe && !u_brk.mode_native) || u_brk.mem_evt) && clk_no - t_sw < 3) begin
            $display("ERROR: registered decode used %0d clks after the switches changed (needs 3)", clk_no - t_sw); $finish;
        end
        // (near memory: the first-clk decision is made from the decode itself, one clk after
        // the switches changed at the soonest - ordinary one-clk paths in a build)
        // ... and with RDY high (RDY low at the last PHI2 fall holds local steps)
        rdy_q <= u_brk.rdy_c;
        if (NEAR && u_brk.fast_q && !rdy_q) begin
            $display("ERROR: a local step completed at once, decided while RDY was low"); $finish;
        end
        if (NEAR && u_brk.fast_q && clk_no - t_sw < 2) begin
            $display("ERROR: first-clk decision made in the clk the switches changed"); $finish;
        end
        if (DATA_LATE && ((u_brk.pf_launch && !NEAR) || lm_ren) && clk_no - t_sw < 3) begin
            $display("ERROR: read launched %0d clks after the switches changed (needs 3)", clk_no - t_sw); $finish;
        end
        // near memory: the core's other data source (far data or the socket byte,
        // registered) and the first clk it showed its present value
        alt_qq <= u_brk.alt_q;
        if (alt_qq != u_brk.alt_q) t_alt <= clk_no;
        // near memory: the interrupt lines the core sees (held from step to step in
        // fast mode; in native mode the pads of the PHI2 fall, registered) and the
        // first clk they showed their present value
        il_q <= il_now;
        if (il_q != il_now) t_il <= clk_no;
        if (cpu_ce) begin
            t_ce <= clk_no;
            if (NEAR && u_brk.rd_step && !u_brk.near_r && u_brk.run_c &&
                (alt_qq != u_brk.alt_q || clk_no - t_alt < 1)) begin
                $display("ERROR: the core's data register changed %0d clks before the step (socket %0d)",
                         clk_no - t_alt, !u_brk.use_lm_r); $finish;
            end
            if (NEAR && u_brk.run_c && (il_q != il_now || clk_no - t_il < 1)) begin
                $display("ERROR: the core's interrupt lines changed %0d clks before the step (native %0d)",
                         clk_no - t_il, u_brk.mode_native); $finish;
            end
            if (brk_fast && clk_no - t_ce < STEP_CLKS) begin
                $display("ERROR: fast-mode steps %0d clks apart (STEP_CLKS %0d)", clk_no - t_ce, STEP_CLKS); $finish;
            end
            // (near memory: its own launch; the far memories' data goes through a register)
            if (u_brk.use_lm_r && brk_fast && u_brk.rd_step &&
                (NEAR ? (u_brk.near_r ? clk_no - t_nlaunch < 2 : clk_no - t_launch < STEP_CLKS + 1)
                      : clk_no - t_launch < (DATA_LATE ? STEP_CLKS : STEP_CLKS - ADDR_CLKS))) begin
                $display("ERROR: local read data taken %0d clks after its launch (near %0d: %0d)",
                         clk_no - t_launch, u_brk.near_r, clk_no - t_nlaunch); $finish;
            end
            // data-late: on a step whose data the core uses, the select has been
            // steady for a whole step (t_sel is the first clk it showed its new value)
            if (DATA_LATE && brk_fast && u_brk.rd_step &&
                (sel_q != sel_now || clk_no - t_sel < STEP_CLKS - 1)) begin
                $display("ERROR: data-source select changed %0d clks before the step", clk_no - t_sel); $finish;
            end
        end
    end

    //---------------------------------------------------------------- reference core on the ideal machine
    logic [7:0]  ref_din = 8'h00, ref_dout;
    logic [23:0] ref_a;
    logic        ref_we_n, ref_vp_n, ref_rdy_out, ref_vpa, ref_vda, ref_mlb, ref_iflag;

    P65C816 u_ref (
        .CLK(clk), .RST_N(cpu_rst_n), .CE(cpu_ce), .RDY_IN(1'b1),
        .NMI_N(cpu_nmi_n), .IRQ_N(cpu_irq_n), .ABORT_N(cpu_abort_n),
        .D_IN(ref_din), .D_OUT(ref_dout), .A_OUT(ref_a), .WE(ref_we_n), .RDY_OUT(ref_rdy_out),
        .VPA(ref_vpa), .VDA(ref_vda), .MLB(ref_mlb), .VPB(ref_vp_n), .I_FLAG(ref_iflag)
    );

    //---------------------------------------------------------------- S6 beside it (native modes)
    logic        s6_clk, s6_rst_n, s6_we_n, s6_vp_n, s6_vpa, s6_vda;
    logic [7:0]  s6_dout, s6_d_o;
    logic [23:0] s6_cpu_a;
    logic [15:0] s6_a;
    logic        s6_d_oe, s6_rw, s6_vp, s6_d_dir, s6_data_oe_n, s6_addr_oe_n, s6_ctl_oe_n;

    gs_socket_phy u_s6phy (
        .force_slow_i(1'b0),
        .clk(clk), .rst_n(rst_n), .armed_i(armed), .listen_i(1'b0), .out_extra_i(4'd0),
        .cpu_clk_o(s6_clk), .cpu_rst_n_o(s6_rst_n),
        .cpu_a_i(s6_cpu_a), .cpu_d_out_i(s6_dout), .cpu_we_n_i(s6_we_n), .cpu_vp_n_i(s6_vp_n),
        .cpu_vpa_i(s6_vpa), .cpu_vda_i(s6_vda),
        .gs_ph2_i(gs_ph2_s6), .gs_rdy_i(gs_rdy_f), .gs_res_n_i(gs_res_n_f), .gs_be_i(gs_be_f),
        .gs_d_o(s6_d_o), .gs_d_oe_o(s6_d_oe),
        .gs_a_o(s6_a), .gs_rw_o(s6_rw), .gs_vp_o(s6_vp), .gs_rdy_out_o(),
        .gs_d_dir_o(s6_d_dir), .gs_data_oe_n_o(s6_data_oe_n), .gs_addr_oe_n_o(s6_addr_oe_n),
        .gs_ctl_oe_n_o(s6_ctl_oe_n),
        .ph2_alive_o(), .running_o(), .enabled_o(), .be_ok_o(),
        .fall_evt_o(), .issue_evt_o(), .ended_read_o(),
        .cycle_count_o(), .stall_count_o(), .be_count_o()
    );
    P65C816 u_s6cpu (
        .CLK(s6_clk), .RST_N(s6_rst_n), .CE(1'b1), .RDY_IN(gs_rdy_f),
        .NMI_N(gs_nmi_n_f), .IRQ_N(gs_irq_n_f), .ABORT_N(gs_abort_n_f),
        .D_IN(gs_d_i_f), .D_OUT(s6_dout), .A_OUT(s6_cpu_a), .WE(s6_we_n), .RDY_OUT(),
        .VPA(s6_vpa), .VDA(s6_vda), .MLB(), .VPB(s6_vp_n), .I_FLAG()
    );

    //---------------------------------------------------------------- socket nets
    logic ph2_bus;
    logic rdy_bus = 1'b1, irq_n_bus = 1'b1, nmi_n_bus = 1'b1, res_n_bus = 1'b0, abort_n_bus = 1'b1;
    logic be_dma = 1'b1, be_pulse_n = 1'b1;
    wire  be_bus = be_dma & be_pulse_n;

    logic        addr_en;
    logic [15:0] a_bus;
    logic        rw_bus, vp_bus;
    logic        cpu_drv;
    logic [7:0]  cpu_val;
    logic        rx_en;
    assign #(T_XEN)  addr_en = ~gs_addr_oe_n_f;
    assign #(T_XCVR) a_bus   = gs_a_f;
    assign #(T_XCVR) rw_bus  = gs_rw_f;
    assign #(T_XCVR) vp_bus  = gs_vp_f;
    assign #(T_XEN)  cpu_drv = ~gs_data_oe_n_f & gs_d_dir_f & gs_d_oe_f;
    assign #(T_XCVR) cpu_val = gs_d_o_f;
    assign #(T_XEN)  rx_en   = ~gs_data_oe_n_f & ~gs_d_dir_f;

    logic       mem_drv = 1'b0;
    logic [7:0] mem_val = 8'h00;

    logic [7:0] d_bus;
    always_comb d_bus = cpu_drv ? cpu_val : (mem_drv ? mem_val : 8'hFF);

    // the FPGA's PH2 input: the socket's clock through the transceiver and, with +ph2pulse, a
    // pulse narrower than a clk on that input alone (the machine's clock does not have it):
    // what the card's pin showed with its USB fed, 2026-11-24 - a falling edge more in the
    // low phase, a clk or so after the cycle was issued, the pin sampled low throughout
    logic ph2_pulse = 1'b0;
    wire  gs_ph2_x;
    assign gs_ph2_s6 = (ph2_pulse_n != 0) ? gs_ph2_x : gs_ph2_f;
    assign #(T_XCVR) gs_ph2_x     = ph2_bus;
    assign gs_ph2_f               = gs_ph2_x | ph2_pulse;
    // (The S6 design beside it is the reference of the native runs and its core is clocked by
    // the pin itself: in a pulse run it has the socket's clock, as do the bench's own checks
    // of "the core is running" - run_tb, the S6 PHY's pin-clocked flops on that clock.)
    logic       run_res_q = 1'b0, run_res_ok = 1'b0;
    logic [1:0] run_en = 2'b00;
    always @(negedge gs_ph2_x) begin
        run_res_q  <= gs_res_n_f;
        run_res_ok <= run_res_q & gs_res_n_f;
        run_en     <= {run_en[0], enabled};
    end
    assign run_tb    = (ph2_pulse_n != 0) ? (rst_n & run_en[1] & run_res_ok) : running;
    assign #(T_XCVR) gs_rdy_f     = rdy_bus;
    assign #(T_XCVR) gs_irq_n_f   = irq_n_bus;
    assign #(T_XCVR) gs_nmi_n_f   = nmi_n_bus;
    assign #(T_XCVR) gs_res_n_f   = res_n_bus;
    assign #(T_XCVR) gs_abort_n_f = abort_n_bus;
    assign #(T_XCVR) gs_be_f      = be_bus;
    assign #(T_XCVR) gs_d_i_f = rx_en ? d_bus : (gs_d_oe_f ? gs_d_o_f : 8'h5A);

    //---------------------------------------------------------------- FPI clock (tb_gs_socket.sv)
    bit  noturbo = 0;
    logic slow_mode = 1'b1;     // the machine comes out of reset at 1 MHz
    int  ph2_ctr = 0;
    int  ph0_ctr = 0;
    int  line_ctr = 0;
    int  refresh_ctr = 0;
    bit  cycle_is_refresh = 0;
    bit  fast_stretch = 0;
    bit  this_slow = 0;
    bit  this_rom  = 0;
    longint cyc_no = 0;
    bit  ph0_wrap;

    logic [7:0]  bank_l;
    logic [15:0] addr_l;
    logic        rw_l, vp_l;
    real         t_fall = 0, t_rise = 0, t_prev_fall = 0;

    logic ph2_int = 1'b0;
    assign #(32.0) ph2_bus = ph2_int;
    // +ph2pulse=<n>: a 3 ns pulse on the FPGA's PH2 input after every n-th issue of a cycle,
    // a clk and 2 to 8 ns after the issue's clk edge (the outputs just out); with
    // +ph2pulsefall=<ns> that long after every n-th fall of the input instead
    real ph2_pulse_fall = 0.0;
    int  n_pulse_ev = 0, n_pulse = 0;
    real ph2_pulse_d = 0.0;      // (one pulse pending at most: the calls are a cycle apart)
    task automatic ph2_pulse_go();
        fork
            begin
                #(ph2_pulse_d);
                if (!gs_ph2_x && !ph2_pulse) begin
                    ph2_pulse = 1'b1;
                    #(3.0);
                    ph2_pulse = 1'b0;
                    n_pulse = n_pulse + 1;
                end
            end
        join_none
    endtask
    always @(posedge clk) if (ph2_pulse_n != 0 && ph2_pulse_fall == 0.0 && enabled && issue_evt) begin
        n_pulse_ev <= n_pulse_ev + 1;
        if ((n_pulse_ev % ph2_pulse_n) == 0) begin
            ph2_pulse_d = TCLK + 2.0 + (n_pulse_ev % 7);
            ph2_pulse_go();
        end
    end
    always @(negedge gs_ph2_x) if (ph2_pulse_n != 0 && ph2_pulse_fall != 0.0 && enabled) begin
        n_pulse_ev <= n_pulse_ev + 1;
        if ((n_pulse_ev % ph2_pulse_n) == 0) begin
            ph2_pulse_d = ph2_pulse_fall;
            ph2_pulse_go();
        end
    end

    task automatic be_pulse();
        fork
            begin
                be_pulse_n = 1'b0;
                #(66.0);
                be_pulse_n = 1'b1;
            end
        join_none
    endtask

    always @(posedge tick) begin
        ph0_wrap = (ph0_ctr == ((line_ctr == 64) ? 15 : 13));
        if (ph0_wrap) begin
            ph0_ctr <= 0;
            if (line_ctr == 64) begin
                line_ctr <= 0;
                if (!slow_mode) fast_stretch <= 1'b1;
            end else line_ctr <= line_ctr + 1;
        end else ph0_ctr <= ph0_ctr + 1;

        ph2_ctr <= ph2_ctr + 1;

        if (ph2_ctr == 1) ph2_int <= 1'b1;

        begin
            bit end_now = 0;
            if (slow_mode) begin
                end_now = ph0_wrap && (ph2_ctr >= 4);
            end else if (this_slow && ph2_ctr >= 3) begin
                end_now = ph0_wrap && (ph2_ctr >= 13);
            end else if (cycle_is_refresh) begin
                end_now = (ph2_ctr >= (fast_stretch ? 11 : 9));
            end else begin
                end_now = (ph2_ctr >= (fast_stretch ? 6 : 4));
            end
            if (end_now && ph2_int) begin
                ph2_int <= 1'b0;
                ph2_ctr <= 0;
                be_pulse();
                if (!(this_slow || slow_mode)) fast_stretch <= 1'b0;
                if (this_rom) begin
                    refresh_ctr <= 0; cycle_is_refresh <= 1'b0;
                end else if (this_slow || slow_mode) begin
                    cycle_is_refresh <= 1'b0;
                    refresh_ctr <= (refresh_ctr >= 8) ? 0 : refresh_ctr + 1;
                end else if (refresh_ctr >= 8) begin
                    cycle_is_refresh <= 1'b1; refresh_ctr <= 0;
                end else begin
                    cycle_is_refresh <= 1'b0; refresh_ctr <= refresh_ctr + 1;
                end
            end
        end
    end

    //---------------------------------------------------------------- checkers
    int errors = 0;
    bit trace = 0;
    longint steps = 0;          // core steps (clock enables)
    real    t_run_start = 0, t_run_end = 0;   // reset release, and the step that ends the run
    int     irqs_done = 0;
    real st_max_tads = 0, st_max_tbas = 0, st_min_tah = 1e9, st_min_tbh = 1e9, st_max_tmds = 0, st_min_tdhw = 1e9, st_max_rel = 0;
    bit  bh_pending = 0, dhw_pending = 0;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin tr_issue_q <= 1'b0; tr_last <= '0; end
        else begin tr_issue_q <= issue_evt; if (issue_evt) tr_last <= phy_a; end
    end
    gs_accel_rules u_rules_tb (
        .clk(clk), .rst_n(rst_n), .cpu_rst_n_i(cpu_rst_n), .en_i(cfg_rules),
        .bus_evt_i(tr_issue_q), .bus_a_i(tr_last), .cyareg_i(tr_cyareg), .sel35_i(tr_misc[7]), .shadow6_i(tr_shadow[6]),
        .motor_o(tr_motor), .slow_o(tr_slow)
    );
    // (a cycle at slot 5's motor-on address in bank 00/01 while I/O shadowing is inhibited there
    // is RAM: the latch must not have moved a clk later)
    int n_rule_ram = 0, n_rule_ram_set = 0;
    bit rule_ram_q = 0;
    always @(posedge clk) begin
        rule_ram_q <= rst_n && tr_issue_q && tr_shadow[6] && tr_last[23:17] == 7'h00 && tr_last[15:0] == 16'hC0D9;
        if (rule_ram_q) begin n_rule_ram++; if (tr_motor[1]) n_rule_ram_set++; end
    end
    // what the rules did: a step is paced within three steps of slow rising and fast again
    // within three of its falling; which causes paced a stretch; and the case that must not
    int       n_rule_nat = 0, rule_hi = 0, rule_lo = 0;
    bit [4:0] rule_seen = '0;            // {$C026/$C027 a moment ago, slot 6 by its detect bit, slot 5 by its detect bit, slot 6 with the 3.5 drive
                                         // selected, CYAREG bit 7 clear}: each as the only cause of a paced step
    wire [4:0] rule_now = {u_rules_tb.adb_slow, tr_motor[2] & tr_cyareg[2], tr_motor[1] & tr_cyareg[1], tr_motor[2] & tr_misc[7], ~tr_cyareg[7]};
    int       n_rule_free = 0;           // fast steps with slot 5's latch set and its detect bit clear (more than the
                                         // few a change of mode takes: a planted "any latch paces" passed a yes/no check)
    int       n_rule_free6 = 0;          // ... and with slot 6's set, its detect bit clear and the 5.25 drive selected
                                         // (register 9 of a card in slot 6: no rule)

    // the time from one poll of $C027 to the next: the machine's, from the second poll on (the ROM
    // counts 7500 of them as its time limit for the keyboard micro; in fast mode a poll is 1.96 us)
    real      t_poll = 0, poll_min = 1e9;
    int       n_poll = 0;                // polls in a row (less than 19 us apart: the rule's 19.5; 13 us with the FPI held at 1 MHz)

    task automatic err(input string s);
        errors++;
        $display("[%0t] ERROR cyc=%0d step=%0d: %s", $realtime, cyc_no, steps, s);
        if (errors > 30) begin $display("too many errors"); $display("FAIL: %0d errors", errors); $finish; end
    endtask

    bit          wr_l_valid = 0;
    bit          stall_req = 0;

    // what the broker handed to the PHY for the cycle on the bus
    logic [23:0] iss_a;
    logic [7:0]  iss_d;
    logic        iss_we_n, iss_vp_n;
    logic        iss_hold = 1'b0;         // an idle cycle of a hold: a read the ROM copy asked for
    int          n_holdstall = 0;         // holds that began while RDY stalled the idle cycle on the bus
    // (the PHY takes the write data again the clk after the issue: WDATA_LATE)
    logic issue_evt_q = 1'b0;
    always @(posedge clk) begin
        issue_evt_q <= issue_evt;
        if (issue_evt_q) iss_d <= phy_d_out;
    end
    // (the step in progress: a read or a write, not a vector pull, in a Mega II bank,
    // an expansion bank the card does not back, or any other non-ROM bank from $80 up)
    wire [7:0] step_bank = u_brk.ea_r[23:16];
    // (not a read of Mega II RAM below $C000 while the card serves those from its copy)
    wire sock_only_step = !u_brk.pl_int && u_brk.pl_vp_n &&
                          (step_bank[7] ? (step_bank < 8'hFE) : (step_bank >= 8'd2 + 8'(cfg_exp))) &&
                          !(brk_slow && !u_brk.pl_we && step_bank[7:1] == 7'h70 && u_brk.ea_r[15:14] != 2'b11);
    logic   rdy_c_q = 1'b1, last_step_sock = 1'b0, last_iss_idle = 1'b0;
    longint n_ss = 0, n_ss_idle = 0;
    always @(posedge clk) begin
        rdy_c_q <= u_brk.rdy_c;
        if (cpu_ce) last_step_sock <= (u_brk.st == 2'd3) && !u_brk.held_r;
    end
    always @(posedge clk) if (issue_evt) begin
        iss_a <= phy_a; iss_d <= phy_d_out; iss_we_n <= phy_we_n; iss_vp_n <= phy_vp_n;
        // (the repeat of a stalled cycle is the cycle it was: the PHY drives no new bank byte, so
        // a hold that began or ended during the stall does not change whose cycle it is)
        if (!stall_req) iss_hold <= u_brk.held_r && (u_brk.sel == 2'd0);
        else if (u_brk.held_r && !iss_hold && u_brk.sel == 2'd0) n_holdstall++;
        if (trace) $display("[%0t]   issue %06h rw%b kind %0d (0 idle, 1 core, 2 posted) core %s", $realtime, phy_a, phy_we_n,
                             u_brk.sel, cpu_rst_n ? "running" : "in reset");
        // the broker substitutes internal I/O cycles itself; the PHY must
        // never be asked to
        if (run_tb && !phy_vpa && !phy_vda && phy_a[15:8] == 8'hC0 &&
            (phy_a[23:17] == 7'd0 || phy_a[23:17] == 7'h70))
            err($sformatf("internal I/O-space cycle handed to the PHY: %06h", phy_a));
        // Near memory, fast mode: a step that is a read or a write in a bank that is
        // never the card's has its request at the PHY by the issue point two clks
        // after the core stepped - no idle cycle goes out in front of it.  (The bank
        // test is the bench's own, not the decode's.)
        if (NEAR && SOCK_PRE && cpu_rst_n && !u_brk.mode_native && !u_brk.held_r && u_brk.st == 2'd1 && u_brk.ph == 4'd1 &&
            u_brk.sel == 2'd0 && !u_brk.fl_busy && u_brk.rdy_c && rdy_c_q && sock_only_step)
            err($sformatf("idle cycle issued in front of a socket-only step at %06h", u_brk.ea_r));
        // statistics: a core cycle issued for a step that follows a socket step
        if (cpu_rst_n && u_brk.sel == 2'd1 && !u_brk.fl_busy && last_step_sock) begin
            n_ss <= n_ss + 1;
            if (last_iss_idle) n_ss_idle <= n_ss_idle + 1;
        end
        if (!u_brk.fl_busy) last_iss_idle <= (u_brk.sel == 2'd0);
    end

    real t_addr_change = -1;
    logic [15:0] a_bus_p; logic rw_bus_p; logic addr_en_p;
    always @(a_bus or rw_bus or addr_en) begin
        if (addr_en && addr_en_p && ((a_bus != a_bus_p) || (rw_bus != rw_bus_p))) begin
            t_addr_change = $realtime;
            if (ph2_bus) err($sformatf("address/RWB changed while PHI2 high (%04h rw=%b)", a_bus, rw_bus));
            else begin
                if ($realtime - t_fall < T_AH) err($sformatf("tAH: address changed %.1f ns after the fall", $realtime - t_fall));
                if (run_tb && ($realtime - t_fall) < st_min_tah) st_min_tah = $realtime - t_fall;
            end
        end
        a_bus_p = a_bus; rw_bus_p = rw_bus; addr_en_p = addr_en;
    end

    real t_cpu_d_change = -1;
    real t_cpu_release = -1;
    logic cpu_drv_p; logic [7:0] cpu_val_p;
    always @(cpu_drv or cpu_val or mem_drv) begin
        if (cpu_drv && mem_drv) err($sformatf("BUS CONTENTION: card and memory both driving D0-7 (%.1f ns after fall, %.1f ns after rise, ph2=%b)", $realtime - t_fall, $realtime - t_rise, ph2_bus));
        if ((cpu_drv != cpu_drv_p) || (cpu_drv && cpu_val != cpu_val_p)) begin
            t_cpu_d_change = $realtime;
            if (cpu_drv_p && !cpu_drv) t_cpu_release = $realtime;
            if (ph2_bus && ($realtime - t_rise) < T_BH && t_rise > t_fall)
                err($sformatf("tBH: bank byte changed/released %.1f ns after the rise", $realtime - t_rise));
            if (!ph2_bus && ($realtime - t_fall) < T_DHW && wr_l_valid)
                err($sformatf("tDHW: write data changed %.1f ns after the fall", $realtime - t_fall));
            if (run_tb) begin
                if (ph2_bus && bh_pending && t_rise > t_fall) begin
                    if (($realtime - t_rise) < st_min_tbh) st_min_tbh = $realtime - t_rise;
                    bh_pending = 0;
                end
                if (!ph2_bus && dhw_pending && wr_l_valid) begin
                    if (($realtime - t_fall) < st_min_tdhw) st_min_tdhw = $realtime - t_fall;
                    dhw_pending = 0;
                end
            end
        end
        cpu_drv_p = cpu_drv; cpu_val_p = cpu_val;
    end

    logic [7:0] exp_rd;
    logic [15:0] prev_addr_l; logic [7:0] prev_bank_l; logic prev_rw_l;
    int   stall_checks = 0, be_checks = 0, sync_cycles = 0, refresh_cycles = 0, vp_fetches = 0;

    // ---- expected socket cycles, in program order (from the reference side)
    typedef struct packed { logic [31:0] step; logic [23:0] a; logic we; logic [7:0] d; } exp_t;
    exp_t   expq [$];
    longint n_real = 0, n_idle = 0, n_sock_wr = 0, n_wlog = 0;
    int     expq_max = 0;
    bit     seen_real = 0;

    // the FPI at the rise: latch bank/address/RWB, classify, start memory
    always @(posedge ph2_bus) begin
        int cls;
        t_rise = $realtime;
        bh_pending = 1;
        bank_l = d_bus; addr_l = a_bus; rw_l = rw_bus; vp_l = vp_bus;
        if (stall_req) bank_l = prev_bank_l;
        if (run_tb && be_dma) begin
            if (!addr_en) err("address shifters not enabled at the rise");
            if (t_addr_change > t_fall && (t_addr_change - t_fall) > T_ADS)
                err($sformatf("tADS: address settled %.1f ns after the fall", t_addr_change - t_fall));
            if (t_addr_change > t_fall && (t_addr_change - t_fall) > st_max_tads) st_max_tads = t_addr_change - t_fall;
            if (addr_l != iss_a[15:0]) err($sformatf("latched address %04h != issued %06h", addr_l, iss_a));
            if (rw_l != iss_we_n) err($sformatf("latched RWB %b != issued %b", rw_l, iss_we_n));
            if (vp_l != iss_vp_n) err($sformatf("VP %b != issued %b", vp_l, iss_vp_n));
            if (!vp_l) vp_fetches++;
            if (!stall_req) begin
                if (!cpu_drv) err("bank byte not driven at the rise");
                if (t_cpu_d_change > t_fall && (t_cpu_d_change - t_fall) > T_BAS)
                    err($sformatf("tBAS: bank byte settled %.1f ns after the fall", t_cpu_d_change - t_fall));
                if (t_cpu_d_change > t_fall && (t_cpu_d_change - t_fall) > st_max_tbas) st_max_tbas = t_cpu_d_change - t_fall;
                if (bank_l != iss_a[23:16]) err($sformatf("latched bank %02h != issued %06h", bank_l, iss_a));
            end
        end
        cls = mach_class(0, {8'd0, bank_l, addr_l}, {31'd0, ~rw_l}, {31'd0, vp_l});
        this_slow = cls[1];
        this_rom  = cls[2];
        if (this_slow && !slow_mode) sync_cycles++;
        if (cycle_is_refresh) refresh_cycles++;
        if (rw_l) begin
            cls = mach_peek(0, {8'd0, bank_l, addr_l}, {31'd0, vp_l});
            exp_rd = cls[7:0];
            #(T_ACC);
            if (ph2_bus) begin
                mem_val = exp_rd;
                mem_drv = 1'b1;
            end
        end
    end

    // the bench's interrupting "device": releases /IRQ shortly after its
    // acknowledge register ($C047) is written
    task automatic irq_release();
        fork
            begin
                #20;
                irq_n_bus = 1'b1;
                irqs_done++;
            end
        join_none
    endtask

    // the fall: the cycle completes (or repeats)
    always @(negedge ph2_bus) begin
        logic [23:0] a24;
        bit          done, in_run;
        t_prev_fall = t_fall;
        t_fall = $realtime;
        cyc_no++;
        a24  = {bank_l, addr_l};
        done = rdy_bus;                     // RDY high at the fall: the cycle completes
        if (!res_n_bus) mach_reset(0);
        // a cycle that ends on the fall where /RES is sampled low is void
        if (run_tb && be_dma && res_n_bus) begin
            if (!rw_l) begin
                if (!cpu_drv) err("write cycle: data not driven at the fall");
                if (t_cpu_d_change > t_rise + T_MDS)
                    err($sformatf("tMDS: write data settled %.1f ns after the rise", t_cpu_d_change - t_rise));
                if (t_cpu_d_change > t_rise && (t_cpu_d_change - t_rise) > st_max_tmds) st_max_tmds = t_cpu_d_change - t_rise;
                dhw_pending = 1;
                if (cpu_val != iss_d) err($sformatf("write data %02h != issued %02h", cpu_val, iss_d));
            end else begin
                if (cpu_drv) err("read cycle: card still driving D0-7 at the fall");
                if (!rx_en) err("read cycle: transceiver not in receive at the fall");
                if (!mem_drv) err("bench: memory not driving at a read fall");
                if (t_cpu_release > t_rise && (t_cpu_release - t_rise) > st_max_rel) st_max_rel = t_cpu_release - t_rise;
            end
            if (done) begin
                // ---- is this the cycle the program is owed, or an idle one?
                in_run = 1;
                if (iss_hold && !hold_cyc_q) n_copy_cur = 0;      // the first cycle of a hold: a new copy
                hold_cyc_q = iss_hold;
                if (iss_hold) begin
                    // the ROM copy: reads of the image's addresses, in order, nothing else
                    // (and while the near memory is emptied afterwards: reads of its first byte again)
                    if (n_copy_cur >= (1 << 17)) begin
                        if (!rw_l || a24 != 24'hFE0000)
                            err($sformatf("held after the copy: socket cycle %s %06h", rw_l ? "R" : "W", a24));
                        n_copy_tail++;
                    end else begin
                        if (!rw_l || a24 != 24'hFE0000 + 24'(n_copy_cur))
                            err($sformatf("held: socket cycle %s %06h is not the next byte of the ROM image (%0d read)", rw_l ? "R" : "W", a24, n_copy_cur));
                        n_copy++;
                        n_copy_cur++;
                    end
                end else if (expq.size() > 0 && expq[0].a == a24 && expq[0].we == ~rw_l &&
                    (rw_l || expq[0].d == cpu_val)) begin
                    in_run = (longint'(expq[0].step) < max_steps);   // owed by a step inside the run
                    void'(expq.pop_front());
                    n_real++;
                    seen_real = 1;
                    last_real_a = a24; last_real_r = rw_l;
                end else if (EXP_DDR && rw_l && last_real_r && a24 == last_real_a && u_brk.mode_native &&
                             (FAR_DDR ||
                              (a24[23:16] >= 8'h02 && a24[23:16] < 8'h02 + 8'(cfg_exp)) ||
                              (brk_slow && a24[23:17] == 7'h70 && a24[15:14] != 2'b11))) begin
                    // a native step waiting for its byte from the expansion memory: its
                    // socket cycle, a read of that RAM, issued again
                    // (... or of Mega II RAM below $C000, where the card's copy of it is
                    // in that memory and its reads are the card's: a read of RAM there too;
                    // FAR_DDR: every far read is of that memory - the ROM's and banks 00/01's too)
                    n_xrep++;
                end else if (rw_l && a24 == PARK) begin
                    n_idle++;
                    if (seen_real && !cfg_toggle && cfg_native)
                        err("idle cycle on the socket in native mode");
                end else if (expq.size() > 0) begin
                    err($sformatf("socket cycle %s %06h %02h is not the next one owed (%s %06h %02h, %0d queued)",
                                  rw_l ? "R" : "W", a24, cpu_val, expq[0].we ? "W" : "R", expq[0].a, expq[0].d, expq.size()));
                end else begin
                    err($sformatf("socket cycle %s %06h %02h that the program never made", rw_l ? "R" : "W", a24, cpu_val));
                end
                // ---- the write stream the machine sees: I/O, Mega II, shadowed ranges, slots
                if (!rw_l) begin
                    int cls, ext;
                    n_sock_wr++;
                    cls = mach_class(0, {8'd0, a24}, 1, {31'd0, vp_l});
                    if (cls[0] || cls[3] || cls[4] || cls[5]) begin
                        if (in_run) begin
                            n_wlog++;
                            if (wlog != 0) $fdisplay(wlog, "%06h %02h", a24, cpu_val);
                        end
                    end else if (brk_fast) begin
                        // fast mode never sends the machine a write to memory the card owns
                        // unless the machine shadows it
                        ext = mach_ext(0, {8'd0, a24}, 1, {31'd0, vp_l}, cfg_cxrom, cfg_exp);
                        if (ext[0] && !ext[1])
                            err($sformatf("fast mode: write %06h %02h on the socket is card memory and not shadowed", a24, cpu_val));
                    end
                    if (a24[15:0] == 16'hC036 && cls[0] && !noturbo) slow_mode = ~cpu_val[7];
                    if (a24[15:0] == 16'hC047 && cls[0] && !irq_n_bus) irq_release();
                end
                mach_commit(0, {8'd0, a24}, {31'd0, ~rw_l}, {24'd0, cpu_val}, {31'd0, vp_l});
                if (a24 == 24'h00C027 && rw_l) begin
                    if ($realtime - t_poll < 19000.0) begin
                        n_poll++;
                        if (n_poll > 1 && $realtime - t_poll < poll_min) poll_min = $realtime - t_poll;
                    end else n_poll = 0;
                    t_poll = $realtime;
                end
            end
            if (trace) $display("[%0t] cyc %0d %s %02h:%04h %s%02h%s%s%s", $realtime, cyc_no,
                                rw_l ? "R" : "W", bank_l, addr_l, rw_l ? "->" : "<-",
                                rw_l ? (mem_drv ? mem_val : 8'hxx) : cpu_val,
                                this_slow ? " sync" : "", cycle_is_refresh ? " refresh" : "",
                                done ? "" : " STALL");
        end
        wr_l_valid = run_tb && !rw_l;
        stall_req = ~rdy_bus;
        prev_addr_l = addr_l; prev_bank_l = bank_l; prev_rw_l = rw_l;
    end

    always @(negedge ph2_bus) begin
        if (mem_drv) begin
            #(T_DHR);
            mem_val = ~mem_val;          // garbage
            #(T_GARB - T_DHR);
            mem_drv = 1'b0;
        end
    end

    always @(posedge ph2_bus) if (run_tb && be_dma && stall_req) begin
        stall_checks++;
        if (addr_l != prev_addr_l || bank_l != prev_bank_l || rw_l != prev_rw_l)
            err($sformatf("stalled cycle did not repeat: %02h:%04h rw%b vs %02h:%04h rw%b", bank_l, addr_l, rw_l, prev_bank_l, prev_addr_l, prev_rw_l));
    end

    //---------------------------------------------------------------- lockstep with the reference
    bit          need_eval = 1;
    bit          ref_reset_done = 0;
    logic [23:0] r_eff_addr, r_prev_addr = 24'd0;
    logic        r_eff_we, r_eff_vp, r_internal;
    longint      hash = 64'hcbf29ce484222325;
    longint      n_cmp = 0, n_local_steps = 0, n_state_checks = 0;
    int          distinct_pcs = 0;
    bit          seen_pc [0:(1<<24)-1];
    logic [23:0] last_pcs [0:15];
    int          last_pcs_i = 0;
    bit          final_req = 0, final_done = 0;

    task automatic check_state_equal(input string why);
        int n;
        n = mach_diff(1, 0, 0);
        n_state_checks++;
        if (n != 0) begin
            int w;
            w = mach_diff_where();
            err($sformatf("%s: the motherboard's Mega II RAM / I/O / switches differ from the ideal machine in %0d places (first %05h: %02h vs %02h)",
                          why, n, w, w < 131072 ? mach_get(0, 1, w) : mach_get(0, 2, w - 131072),
                          w < 131072 ? mach_get(1, 1, w) : mach_get(1, 2, w - 131072)));
        end
    endtask

    // the access the reference core is about to make, what the broker owes
    // the socket for it, and the byte the ideal machine returns
    // end-of-run comparisons, taken between two steps with nothing outstanding
    task automatic final_checks();
        int n_ram, n_exp, n_mb, a, v;
        n_ram = 0; n_exp = 0;
        for (a = 0; a < (1<<17); a++) begin
            v = mach_get(1, 0, a);
            if (lram[a] != v[7:0]) begin
                if (n_ram < 4) $display("   card RAM %05h = %02h, ideal %02h", a, lram[a], v[7:0]);
                n_ram++;
            end
        end
        if (n_ram != 0) err($sformatf("card banks 00/01 differ from the ideal machine in %0d bytes", n_ram));
        if (NEAR) begin near_check(); step_lengths(); end
        for (a = 0; a < cfg_exp * 65536; a++) begin
            v = mach_get(1, 0, 24'h020000 + a);
            if (lexp[a] != v[7:0]) n_exp++;
        end
        if (n_exp != 0 && !(cfg_native && cfg_bypass))
            err($sformatf("card expansion RAM differs from the ideal machine in %0d bytes", n_exp));
        // (SLOW_COPY) the copy of Mega II RAM below $C000 is the ideal machine's, in
        // every mode: it follows every write from the first
        if (SLOW_COPY) begin
            int n_sl;
            n_sl = 0;
            for (a = 0; a < (1<<17); a++) if (a[15:14] != 2'b11) begin
                v = mach_get(1, 1, a);
                if (lslow[a] != v[7:0]) begin
                    if (n_sl < 4) $display("   copy of Mega II RAM %05h = %02h, ideal %02h", a, lslow[a], v[7:0]);
                    n_sl++;
                end
            end
            if (n_sl != 0) err($sformatf("the card's copy of Mega II RAM differs from the ideal machine in %0d bytes", n_sl));
        end
        // (the expansion memories are compared from the stimulus, once every queued
        // write has been applied: x_check)
        if (cfg_native && !cfg_toggle) begin
            // every write went out: the motherboard's fast RAM is complete too
            n_mb = mach_diff(0, 0, (2 + cfg_mbexp) * 65536);
            if (n_mb != 0) err($sformatf("motherboard fast RAM differs from the ideal machine in %0d bytes", n_mb));
        end
    endtask

    task automatic eval_step();
        int ext, pk;
        bit io_int;
        r_internal = ~ref_vpa & ~ref_vda;
        io_int     = r_internal && ref_a[15:8] == 8'hC0 && (ref_a[23:17] == 7'd0 || ref_a[23:17] == 7'h70);
        r_eff_addr = io_int ? r_prev_addr : ref_a;
        r_eff_we   = io_int ? 1'b0 : ~ref_we_n;
        r_eff_vp   = io_int ? 1'b1 : ref_vp_n;
        // (the copy of Mega II RAM: kept by a SLOW_COPY build; its reads the card's in
        // the steps the broker has taken the request for - as the mode is the broker's)
        mach_slow({31'd0, SLOW_COPY}, {31'd0, brk_slow});
        ext = mach_ext(1, {8'd0, r_eff_addr}, {31'd0, r_eff_we}, {31'd0, r_eff_vp}, cfg_cxrom, cfg_exp);
        if (!r_internal && !r_eff_we && r_eff_addr[23:17] == 7'h70 && r_eff_addr[15:14] != 2'b11) begin
            if (!ext[0])                  n_slow_sock++;
            else if (u_brk.mode_native)   n_slow_vfy++;
            else                          n_slow_rd++;
        end
        pk  = mach_peek(1, {8'd0, r_eff_addr}, {31'd0, r_eff_vp});
        ref_din = pk[7:0];
        // nothing outstanding: the two machines must agree
        // (the final moment also wants no write of the card's memory in flight: with the
        // near memory the write of the step that just completed is made in this clk)
        // (... nor a forwarded write on its way into the copy of Mega II RAM, a clk behind it)
        if (expq.size() == 0 && (steps[7:0] == 8'd0 || (final_req && !final_done && !lm_wen && !xq_req && !xq_mir && xq_idle_n >= 4))) begin
            check_state_equal("no socket cycle outstanding");
            if (final_req) begin final_checks(); final_done = 1; end
        end
        if (u_brk.mode_native) begin
            expq.push_back('{step: steps[31:0], a: r_eff_addr, we: r_eff_we, d: ref_dout});
        end else if (r_internal) begin
            if (ext[2]) expq.push_back('{step: steps[31:0], a: r_eff_addr, we: 1'b0, d: 8'h00});
        end else if (!ext[0]) begin
            expq.push_back('{step: steps[31:0], a: r_eff_addr, we: r_eff_we, d: ref_dout});
        end else begin
            n_local_steps++;
            if (ext[1]) expq.push_back('{step: steps[31:0], a: r_eff_addr, we: 1'b1, d: ref_dout});
        end
        if (expq.size() > expq_max) expq_max = expq.size();
    endtask

    // steps the core spent waiting in WAI (it does not take them)
    always @(posedge clk) if (rst_n && cfg_rules && cpu_rst_n && cpu_ce) begin
        if (tr_slow) begin rule_hi++; rule_lo = 0; end else begin rule_lo++; rule_hi = 0; end
        if (rule_hi > 3 && !u_brk.mode_native) err("+rules: slow for more than three steps and the step is not paced");
        if (rule_lo > 3 && u_brk.mode_native && !cfg_native && !cfg_toggle && !cfg_copy)
            err("+rules: not slow for more than three steps and the step is still paced");
        if (u_brk.mode_native && tr_slow) begin
            n_rule_nat++;
            if ($onehot(rule_now)) rule_seen |= rule_now;
        end
        if (!u_brk.mode_native && tr_motor[1] && !tr_cyareg[1] && tr_cyareg[7] && !tr_motor[2]) n_rule_free++;
        if (!u_brk.mode_native && tr_motor[2] && !tr_cyareg[2] && tr_cyareg[7] && !tr_misc[7] && !tr_motor[1]) n_rule_free6++;
    end
    int n_wai = 0;
    always @(posedge clk) if (cpu_rst_n && cpu_ce && !cpu_rdy_out) n_wai++;

    // the local write of the step in progress, until the step completes
    logic        wr_pend = 1'b0;
    logic [23:0] wr_pa;
    logic [7:0]  wr_pd;
    always_ff @(posedge clk) begin
        if (cpu_ce || !cpu_rst_n) wr_pend <= 1'b0;
        // (near memory: the write is registered at the decision and made a clk later; a
        // step that completes at its decision is not "in progress" when it lands)
        else if (NEAR ? u_brk.wen_set : lm_wen) begin
            wr_pend <= 1'b1; wr_pa <= u_brk.eff_addr; wr_pd <= NEAR ? cpu_d_out : lm_wdata;
        end
    end

    always @(posedge clk) begin
        if (!cpu_rst_n) begin
            if (!ref_reset_done) begin
                // A posted write still in the broker's buffer when /RES falls is
                // dropped (the PHY cannot write during reset): at most one byte of
                // a shadowed page.  Count it and keep the two models comparable.
                int nd, e;
                nd = 0;
                for (int i = 0; i < expq.size(); i++)
                    if (expq[i].we && expq[i].step < steps[31:0]) begin
                        e = mach_ext(1, {8'd0, expq[i].a}, 1, 1, cfg_cxrom, cfg_exp);
                        if (e[0]) nd++;
                    end
                if (nd > 1) err($sformatf("%0d posted writes outstanding at reset", nd));
                if (nd == 1) begin n_dropped++; mach_sync_slow(); end
                // A step that had already written the card's memory when /RES cut it
                // short: the byte stays written (the same as the reset arriving a
                // step later).  Give the ideal machine the same write.
                if (wr_pend) begin
                    // (fast mode only: a native-mode write reaches the card's copy when
                    // its socket cycle completes, so the two cannot come apart)
                    if (u_brk.mode_native) err($sformatf("native-mode write at %06h reached the card's RAM, its socket cycle cut short by /RES", wr_pa));
                    mach_commit(1, {8'd0, wr_pa}, 1, {24'd0, wr_pd}, 1);
                    mach_sync_slow();       // (if it was a forwarded write, its socket half was dropped)
                    n_kept++;
                end
                mach_reset(1);
                ref_reset_done = 1;
            end
            expq.delete();
            need_eval = 1;
        end else begin
            ref_reset_done = 0;
            if (cpu_ce) begin
                n_cmp++;
                if (cpu_a != ref_a || cpu_we_n != ref_we_n || cpu_vp_n != ref_vp_n ||
                    cpu_vpa != ref_vpa || cpu_vda != ref_vda || (!cpu_we_n && cpu_d_out != ref_dout))
                    err($sformatf("DIVERGENCE from the reference core: dut %06h rw%b vp%b va%b%b d%02h  ref %06h rw%b vp%b va%b%b d%02h",
                                  cpu_a, cpu_we_n, cpu_vp_n, cpu_vpa, cpu_vda, cpu_d_out,
                                  ref_a, ref_we_n, ref_vp_n, ref_vpa, ref_vda, ref_dout));
                if (ref_we_n && !r_internal && cpu_d_in != ref_din)
                    err($sformatf("read data at %06h: the broker delivered %02h, the ideal machine holds %02h (%s)",
                                  r_eff_addr, cpu_d_in, ref_din, u_brk.use_lm_r ? "card memory" : "socket"));
                mach_commit(1, {8'd0, r_eff_addr}, {31'd0, r_eff_we}, {24'd0, ref_dout}, {31'd0, r_eff_vp});
                r_prev_addr = r_eff_addr;
                // every step of the run folded into one number: runs in
                // different modes must agree (the run is the first max_steps steps)
                if (steps < max_steps) begin
                    hash = (hash ^ {31'd0, ref_we_n, ref_vpa, ref_vda, ref_vp_n, ref_we_n ? ref_din : ref_dout, ref_a}) * 64'h100000001b3;
                    if (ref_vpa && ref_vda && ref_we_n) begin
                        if (!seen_pc[ref_a]) begin seen_pc[ref_a] = 1; distinct_pcs++; end
                        last_pcs[last_pcs_i] = ref_a; last_pcs_i = (last_pcs_i + 1) % 16;
                    end
                end
                steps++;
                if (steps == max_steps) t_run_end = $realtime;
                need_eval = 1;
            end
        end
    end
    always @(negedge clk) if (cpu_rst_n && need_eval) begin
        eval_step();
        need_eval = 0;
    end

    // verify mode must stay silent - as long as fast mode has never run: after
    // that the motherboard copy of banks 00/01 is stale by design (only shadowed
    // writes are forwarded), and a mismatch says nothing
    always @(posedge clk) if (verify_any && !cfg_toggle && !(cfg_rules && !cfg_native))
        err($sformatf("verify: card memory and socket disagree at %06h", verify_laddr));
    // (the ROM image is the machine's ROM in every run: never, whatever the mode has been)
    always @(posedge clk) if (verify_miss)
        err($sformatf("verify: the ROM image and the socket disagree at %06h", verify_addr));
    // ... in the copy of Mega II RAM, always: the machine's is never stale
    always @(posedge clk) if (verify_any && verify_laddr[23:17] == 7'h70) begin
        n_any_slow++;
        err($sformatf("verify: the card's copy of Mega II RAM and the socket disagree at %06h", verify_laddr));
    end

    // ---- S6 beside the design: every pin, every clk (native modes)
    longint n_s6cmp = 0;
    always @(negedge clk) if (s6cmp && rst_n) begin
        n_s6cmp++;
        if (gs_a_f !== s6_a || gs_rw_f !== s6_rw || gs_vp_f !== s6_vp || gs_d_o_f !== s6_d_o ||
            gs_d_oe_f !== s6_d_oe || gs_d_dir_f !== s6_d_dir || gs_data_oe_n_f !== s6_data_oe_n ||
            gs_addr_oe_n_f !== s6_addr_oe_n || gs_ctl_oe_n_f !== s6_ctl_oe_n)
            err($sformatf("pins differ from S6: A %04h/%04h RW %b/%b VP %b/%b D %02h/%02h oe %b/%b dir %b/%b doe_n %b/%b aoe_n %b/%b",
                          gs_a_f, s6_a, gs_rw_f, s6_rw, gs_vp_f, s6_vp, gs_d_o_f, s6_d_o, gs_d_oe_f, s6_d_oe,
                          gs_d_dir_f, s6_d_dir, gs_data_oe_n_f, s6_data_oe_n, gs_addr_oe_n_f, s6_addr_oe_n));
    end

    //---------------------------------------------------------------- gs_accel beside the design
    // (ACCEL_SHADOW, near-memory builds) The accelerator domain as the board build has
    // it - one module, block-RAM-shaped memories, its own ROM copy - on the same socket
    // inputs and the same requests.  Every output pin must equal the hand-wired design's
    // in every clk.  Its expansion memory is a build parameter (ACC_EXP banks): it is
    // compared in the runs whose +exp is that.
    logic [7:0] rom_ref [0:(1<<17)-1];
    bit         rom_loaded = 0;
`ifdef ACCEL_SHADOW
    logic [7:0]  acc_d_o;
    logic        acc_d_oe, acc_rw, acc_vp, acc_rdy_out, acc_d_dir, acc_data_oe_n, acc_addr_oe_n, acc_ctl_oe_n;
    logic [15:0] acc_a;
    logic [7:0]  acc_status, acc_mode;
    logic [15:0] acc_verify;
    longint      n_acc_cmp = 0;
    logic        am_req, am_ready, am_we, am_rvalid;
    logic [23:0] am_addr;
    logic [7:0]  am_wdata;
    logic [(NEAR_LINE ? 128 : 8)-1:0] am_rdata;
    if (EXP_DDR) begin : g_am
        gs_exp_mem_sim #(.AW(24), .LINE(NEAR_LINE)) u_amem (
            .clk(clk), .rst_n(rst_n), .m_req_i(am_req), .m_ready_o(am_ready), .m_we_i(am_we), .m_addr_i(am_addr),
            .m_wdata_i(am_wdata), .m_rvalid_o(am_rvalid), .m_rdata_o(am_rdata)
        );
        initial begin #100; if (cfg_exp >= 126) u_amem.mem[TOP_A] = TOP_D; end
        initial begin wait (rom_loaded); #1; if (ROM_DDR && ROM_PRESET) for (int i = 0; i < (1<<17); i++) u_amem.mem[24'hFE0000 + i] = rom_ref[i]; end
        assign am_busy_w = u_acc.g_exp.u_exp.busy_o;
        // at the end of the run: gs_accel's expansion memory holds what the design's does -
        // the expansion banks, and (SLOW_COPY) the copy of Mega II RAM in its first 128K
        always @(posedge x_check) begin
            int k, k2;
            k = 0; k2 = 0;
            if (cfg_exp == ACC_EXP && !wb_en) begin
                for (int a = 0; a < cfg_exp * 65536; a++) if (u_amem.mem[24'h020000 + a] !== lexp[a]) k++;
                if (SLOW_COPY) for (int a = 0; a < (1<<17); a++) if (u_amem.mem[(FAR_DDR ? 24'hE00000 : 24'h0) + a] !== lslow[a]) k2++;
                if (FAR_DDR) begin
                    for (int a = 0; a < (1<<17); a++) if (u_amem.mem[a] !== lram[a]) k++;
                    if (ROM_DDR) for (int a = 0; a < (1<<18); a++) if (u_amem.mem[24'hFC0000 + a] !== lrom[a]) k++;
                end
            end
            if (k != 0) err($sformatf("gs_accel's expansion memory differs from the design's in %0d bytes", k));
            if (k2 != 0) err($sformatf("gs_accel's copy of Mega II RAM differs from the design's in %0d bytes", k2));
        end
    end else begin : g_noam
        assign {am_ready, am_rvalid} = '0; assign am_rdata = '0;
        assign am_busy_w = 1'b0;
    end
    gs_accel #(.NEAR_KW(NEAR_KW), .EXP_BANKS(ACC_EXP), .EXP_DDR(EXP_DDR), .NEAR_SPLIT(NEAR_SPLIT), .NEAR_LINE(NEAR_LINE), .SLOW_COPY(SLOW_COPY), .FAR_DDR(FAR_DDR), .ROM_BRAM(ROM_BRAM), .TRACE(ACC_TRACE), .SIM_ROM_VALID(ROM_PRESET)) u_acc (
        .exp_ready_i(1'b1), .m_req_o(am_req), .m_ready_i(am_ready), .m_we_o(am_we), .m_addr_o(am_addr),
        .m_wdata_o(am_wdata), .m_rvalid_i(am_rvalid), .m_rdata_i(am_rdata),
        .clk(clk), .rst_n(rst_n),
        .arm_i(armed), .listen_i(1'b0), .out_extra_i(4'd1),   // (= the issue point of OUT_DELAY 2, every build before 2026-12-04)
        .cfg_fast_i(cfg_copy | ~native_i), .cfg_cardmem_i(cfg_copy | ~mem_bypass_i),
        .cfg_cxrom_i(cfg_cxrom[0]), .cfg_copy_i(copy_req), .cfg_slow_i(slow_req), .cfg_rules_i(cfg_rules), .clear_i(1'b0),
        .trace_freeze_i(1'b0), .trace_rq_i(24'h0), .sweep_tap_i(tb_tap),
        .gs_ph2_i(gs_ph2_f), .gs_rdy_i(gs_rdy_f), .gs_irq_n_i(gs_irq_n_f), .gs_nmi_n_i(gs_nmi_n_f),
        .gs_res_n_i(gs_res_n_f), .gs_abort_n_i(gs_abort_n_f), .gs_be_i(gs_be_f), .gs_d_i(gs_d_i_f),
        .kbd_v_i(1'b0), .kbd_d_i(8'h00), .kbd_ack_o(),
        .gs_d_o(acc_d_o), .gs_d_oe_o(acc_d_oe), .gs_a_o(acc_a), .gs_rw_o(acc_rw), .gs_vp_o(acc_vp),
        .gs_rdy_out_o(acc_rdy_out), .gs_d_dir_o(acc_d_dir), .gs_data_oe_n_o(acc_data_oe_n),
        .gs_addr_oe_n_o(acc_addr_oe_n), .gs_ctl_oe_n_o(acc_ctl_oe_n),
        .status_o(acc_status), .mode_o(acc_mode), .cycle_count_o(), .stall_count_o(), .be_count_o(),
        .ph2_period_o(), .ph2_high_o(), .last_addr_o(), .verify_count_o(acc_verify),
        .tele_idx_i(6'd0), .tele_flags_o(), .trace_stat_o(), .tele_word_o()
    );
    // (ACC_TRACE) gs_accel's trace: each entry, as its own register has it two clks after the
    // fall, against the cycle the machine saw end - the bank, address, RWB and VP it latched -
    // and against the hand-wired design's own record: VPA and VDA as its broker issued them,
    // the data pads and /IRQ as it took them at the fall (its copies of the fall event)
    longint      n_trc_cmp = 0;
    logic [23:0] mt_a;
    logic        mt_rw, mt_vp, mt_ok = 1'b0, iss_vpa, iss_vda;
    always @(posedge clk) if (issue_evt) {iss_vpa, iss_vda} <= {phy_vpa, phy_vda};
    always @(negedge ph2_bus) begin
        mt_a = {bank_l, addr_l}; mt_rw = rw_l; mt_vp = vp_l;
        mt_ok = run_tb && be_dma && res_n_bus;
    end
`ifdef ACC_TRACE_TB     // (with -GACC_TRACE=1: the scope is not there without it)
        always @(posedge clk) if (rst_n && u_acc.g_trace.u_trace.f2 && mt_ok) begin
            logic [36:0] e;
            e = u_acc.g_trace.u_trace.rec_q;
            if (e !== {iss_vda, iss_vpa, mt_vp, u_brk.irq_c, mt_rw, mt_a, u_brk.d_c})
                err($sformatf("gs_accel trace entry %010h, the cycle was %010h", e,
                              {iss_vda, iss_vpa, mt_vp, u_brk.irq_c, mt_rw, mt_a, u_brk.d_c}));
            n_trc_cmp++;
        end
        // the log of verify mismatches: the first four of the run, as this bench's own
        // broker made them (its compare, its two bytes, its address in the clk of the miss)
        logic [23:0] tl_a [0:3];
        logic [7:0]  tl_c [0:3], tl_s [0:3];
        int          tl_n = 0;
        always @(posedge clk) if (rst_n && u_brk.vfy_miss && tl_n < 4) begin
            tl_a[tl_n] = u_brk.eff_addr; tl_c[tl_n] = u_brk.vfy_d; tl_s[tl_n] = u_brk.d_p2;
            tl_n++;
        end
`endif
    // the bench's ROM image into its block-shaped ROM memory
    for (genvar b = 0; b < (NEAR_LINE ? 0 : 8); b++) begin : g_accb
        for (genvar k = 0; k < 8; k++) begin : g_acck
            initial begin
                wait (rom_loaded);
                #1;
                if (ROM_PRESET) for (int i = 0; i < 16384; i++) u_acc.g_bit[b].g_rblk[k].mrom[i] = rom_ref[k * 16384 + i][b];
            end
        end
    end
    // (NEAR_LINE: sixteen bytes wide - word w of a line in block [w][k])
    for (genvar w = 0; w < ((NEAR_LINE && !ROM_DDR) ? 8 : 0); w++) begin : g_accw
        for (genvar k = 0; k < 8; k++) begin : g_acck
            initial begin
                wait (rom_loaded);
                #1;
                if (ROM_PRESET) for (int i = 0; i < 1024; i++)
                    u_acc.g_far16.g_w[w].g_rblk[k].mrom.mem[i] = {rom_ref[k * 16384 + i * 16 + 2 * w + 1], rom_ref[k * 16384 + i * 16 + 2 * w]};
            end
        end
    end
    always @(negedge clk) if (rst_n && cfg_exp == ACC_EXP && !wb_en) begin
        n_acc_cmp++;
        if (native_i == 1'b0 && mem_bypass_i == 1'b1 && !cfg_copy) begin
            $display("ERROR: bench: fast with bypass is not a request gs_accel has"); $finish;
        end
        if (gs_a_f !== acc_a || gs_rw_f !== acc_rw || gs_vp_f !== acc_vp || gs_d_o_f !== acc_d_o ||
            gs_d_oe_f !== acc_d_oe || gs_d_dir_f !== acc_d_dir || gs_data_oe_n_f !== acc_data_oe_n ||
            gs_addr_oe_n_f !== acc_addr_oe_n || gs_ctl_oe_n_f !== acc_ctl_oe_n || gs_rdy_out_f !== acc_rdy_out)
            err($sformatf("pins differ from gs_accel: A %04h/%04h RW %b/%b VP %b/%b D %02h/%02h oe %b/%b dir %b/%b doe_n %b/%b aoe_n %b/%b",
                          gs_a_f, acc_a, gs_rw_f, acc_rw, gs_vp_f, acc_vp, gs_d_o_f, acc_d_o, gs_d_oe_f, acc_d_oe,
                          gs_d_dir_f, acc_d_dir, gs_data_oe_n_f, acc_data_oe_n, gs_addr_oe_n_f, acc_addr_oe_n));
    end
`else
    assign am_busy_w = 1'b0;
`endif

    //---------------------------------------------------------------- stimulus
    task automatic wait_cycles(input int n);
        repeat (n) @(negedge ph2_bus);
    endtask

    task automatic stall_one();
        @(posedge ph2_bus); #20; rdy_bus = 1'b0;
        @(posedge ph2_bus); #20; rdy_bus = 1'b1;
    endtask

    // expected test-program results ($0300...): -1 = depends on the configuration
    int expect_tab [0:123] = '{
        'hFF, 'h00, 'h5C, 'h3F, 'h11, 'hC3, 'h3C, 'hA5, 'hA6, 'hA7,
        'h77, 'h5A, 'h5A, 'h00, 'h30, 'hEE, 'h00, 'h11, 'h00, 'hB1,
        'hB1, 'hB1, 'h00, 'hB2, 'h00, 'hB3, 'hC8, 'h00, 'hC9, 'hD1,
        'hE2, 'hD2, 'hD2, 'hD0, 'hD3, 'hD4, 'h00, 'h00, 'h0C, 'hD1,
        'h5E, 'hE1, 'hE2, 'hE1, -1,   -1,   'hFF, 'h05, 'hC3, 'hC1,
        'hC3, 'hC8, 'hCF, 'hFF, 'hC4, 'hC8, 'hFF, 'hC5, 'h1C, 'h1C,
        'h1C, 'h08, 'hA1, 'hA7, 'h28, 'h01, 'hA7, 'hA5, 'h5A, 'h5A,
        'h00, 'h22, 'h11, 'hE1, -1,   'hE1, 'hE2, 'h01, 'h36, 'h13, -1, 'h00, -1, -1, -1, -1,
        'h71, 'h72, 'h12, 'h33, 'h66, 'h55, 'h66, 'h44, 'h88, 'hA4,
        'h00, 'h16, 'h00, 'h00, 'h1C, 'h00, 'h1A, 'h00, 'hD1, 'hD4, 'hD1, 'h1E,
        'h00,
        'hC7, 'hC7, 'hC7,
        'hAA, 'h55, 'h5A, 'hA5, 'h3C, 'hC3, 'h34, 'h12, 'h78, 'h56, 'hBC, 'h9A };

    initial begin
        string  rom_path, wpath;
        int     kind, i, j;
        longint next_stall, next_toggle, irq_at, next_slow;
        int     lfsr_s;
        bit     be_done, reset_done;
        int     lfsr;

        if ($test$plusargs("trace")) trace = 1;
        if ($test$plusargs("noturbo")) noturbo = 1;
        if ($test$plusargs("rules")) cfg_rules = 1;
        if ($test$plusargs("irq")) do_irq = 1;
        if ($test$plusargs("nostall")) do_stall = 0;
        void'($value$plusargs("stallp=%d", stall_period));
        if ($test$plusargs("wbforce")) wb_en = 1;
        if ($test$plusargs("nobe")) do_be = 0;
        if ($test$plusargs("expect")) do_expect = 1;
        if ($test$plusargs("reset")) do_reset = 1;
        if ($test$plusargs("resetw")) begin do_reset = 1; do_resetw = 1; end
        if ($test$plusargs("resetpw")) begin do_reset = 1; do_resetpw = 1; end
        if ($test$plusargs("resetx")) begin do_reset = 1; do_resetx = 1; end
        if ($test$plusargs("recopy")) begin do_recopy = 1; n_copies_want = 2; end
        if ($test$plusargs("holdstall")) do_holdstall = 1;
        void'($value$plusargs("recopyat=%d", recopy_at));
        void'($value$plusargs("mode=%s", mode_s));
        void'($value$plusargs("tap=%d", tb_tap));
        void'($value$plusargs("ph2pulse=%d", ph2_pulse_n));
        void'($value$plusargs("ph2pulsefall=%f", ph2_pulse_fall));
        void'($value$plusargs("steps=%d", max_steps));
        void'($value$plusargs("exp=%d", cfg_exp));
        cfg_mbexp = cfg_exp;
        void'($value$plusargs("mbexp=%d", cfg_mbexp));
        void'($value$plusargs("cxrom=%d", cfg_cxrom));
        void'($value$plusargs("slow=%d", cfg_slow));
        if (cfg_slow != 0 && !SLOW_COPY) begin $display("+slow needs a build with SLOW_COPY"); $finish; end
        if ($test$plusargs("vcd")) begin $dumpfile("gs_broker.vcd"); $dumpvars(0, tb_gs_broker); end
        if ($value$plusargs("wlog=%s", wpath)) begin
            wlog = $fopen(wpath, "w");
            if (wlog == 0) begin $display("cannot open %s", wpath); $finish; end
        end
        case (mode_s)
            "native": begin cfg_native = 1; cfg_bypass = 1; s6cmp = 1; end
            // (EXP_DDR: a paced step may have its socket cycle issued again while its byte
            // comes from the expansion memory - S6 does not, so the pins are not S6's)
            "paced":  begin cfg_native = 1; cfg_bypass = 0; s6cmp = !EXP_DDR; end
            "fast":   begin cfg_native = 0; cfg_bypass = 0; end
            "toggle": begin cfg_native = 0; cfg_bypass = 0; cfg_toggle = 1; end
            "copy":   begin cfg_native = 0; cfg_bypass = 0; cfg_copy = 1; end
            default:  begin $display("unknown +mode=%s", mode_s); $finish; end
        endcase
        if (cfg_copy == ROM_PRESET) begin
            $display("+mode=%s needs a build with ROM_PRESET = %0d", mode_s, !cfg_copy); $finish;
        end
        if (cfg_exp > EXP_MAX || cfg_exp > cfg_mbexp) begin
            $display("+exp=%0d: at most %0d, and not more than +mbexp", cfg_exp, EXP_MAX); $finish;
        end
        if (!$value$plusargs("rom=%s", rom_path)) begin $display("+rom=<128 KB image> is required"); $finish; end
        kind = mach_load_rom(rom_path);
        if (kind != 1) begin $display("cannot load %s as a 128 KB ROM image", rom_path); $finish; end
        begin
            int fd, n;
            logic [7:0] buf8 [0:(1<<17)-1];
            fd = $fopen(rom_path, "rb");
            n = $fread(buf8, fd);
            $fclose(fd);
            for (i = 0; i < (1<<17); i++) begin
                rom_ref[i] = buf8[i];
                lrom[(1<<17) + i] = ROM_PRESET ? buf8[i] : 8'h00;           // banks FE/FF
            end
        end
        rom_loaded = 1;
        for (i = 0; i < (1<<17); i++) lram[i] = 8'h00;
        for (i = 0; i < EXP_MAX*65536; i++) lexp[i] = 8'h00;
        mach_config(2 + cfg_mbexp);
        native_i = cfg_native; mem_bypass_i = cfg_bypass;
        slow_req = (cfg_slow == 1);
        $display("---- gs_broker: mode %s, STEP_CLKS %0d at %.1f MHz (%.2f MHz steps), ADDR_CLKS %0d, core %s, card expansion %0d banks (machine %0d), cxrom_local %0d",
                 mode_s, STEP_CLKS, 1000.0 / TCLK, 1000.0 / TCLK / STEP_CLKS, ADDR_CLKS,
`ifdef FAST_CORE
                 "F65C816",
`else
                 "P65C816",
`endif
                 cfg_exp, cfg_mbexp, cfg_cxrom);

        cpu_drv_p = 0; cpu_val_p = 0; a_bus_p = 0; rw_bus_p = 1; addr_en_p = 0;

        if (cfg_mbexp >= 126) begin
            mach_poke({8'd0, TOP_A}, {24'd0, TOP_D});
            if (cfg_exp >= 126) lexp[23'(TOP_A - 24'h020000)] = TOP_D;
        end

        #200 rst_n = 1'b1;
        wait_cycles(20);
        if (addr_en || cpu_drv) err("unarmed card is driving the socket");
        armed = 1'b1;
        wait_cycles(10);
        if (!ph2_alive) err("PH2 not detected alive");
        if (cpu_drv) err("card drove data while /RES low");
        @(posedge ph2_bus); #30; res_n_bus = 1'b1;
        t_run_start = $realtime;

        next_stall = cyc_no + stall_period; next_toggle = cyc_no + 97; irq_at = 0; be_done = 0; reset_done = 0;
        lfsr = 32'h1ACE5;
        lfsr_s = 32'h2B7E1; next_slow = cyc_no + 61;
        while (steps < max_steps) begin
            wait_cycles(1);
            if (do_stall && cyc_no >= next_stall) begin stall_one(); next_stall = cyc_no + stall_period; end
            if (do_be && !be_done && steps > max_steps / 3) begin
                be_done = 1;
                @(posedge ph2_bus); #20; rdy_bus = 1'b0; be_dma = 1'b0;
                #(T_BVD); be_checks++;
                if (addr_en) err("BE low: address shifters still enabled after tBVD");
                if (cpu_drv) err("BE low: data still driven after tBVD");
                wait_cycles(5);
                @(posedge ph2_bus); #20; be_dma = 1'b1; rdy_bus = 1'b1;
            end
            if (do_reset && !reset_done && steps > max_steps / 2 && irq_n_bus && (!do_irq || irqs_done >= 2)) begin
                reset_done = 1;
                if (do_resetw) begin
                    // +resetw: /RES falls in the middle of a write cycle on the socket
                    int g;
                    g = 0;
                    do begin @(posedge ph2_bus); g++; end while (rw_bus && g < 4000);
                    if (rw_bus) err("+resetw: no write cycle on the socket to drop the reset on");
                end else if (do_resetpw) begin
                    // +resetpw: /RES falls in the socket cycle BEFORE a native-mode write
                    // (the write step is then decided, and cut short before its cycle);
                    // needs the F65C816's next-step status
                    int g;
                    g = 0;
                    do begin @(posedge ph2_bus); g++; end
                    while (!(u_brk.mode_native && cpu_nst[1:0] == 2'b00) && g < 200000);
                    if (!(u_brk.mode_native && cpu_nst[1:0] == 2'b00)) err("+resetpw: no native step before a write found");
                end else if (do_resetx) begin
                    // +resetx (EXP_DDR): /RES falls while a step waits for its byte from the
                    // expansion memory - the byte still comes back, to nobody
                    int g;
                    g = 0;
                    // (in fast mode, where the loop's reads of the expansion bank miss the near
                    // memory: a toggling run stays fast until the reset has been dropped)
                    if (cfg_toggle) native_i = 1'b0;
                    do begin @(posedge clk); g++; end while (!xq_rwait && g < 4000000);
                    if (!xq_rwait) err("+resetx: no read of the expansion memory to drop the reset on");
                    n_resetx++;
                end else begin
                    @(posedge ph2_bus);
                end
                #30; res_n_bus = 1'b0;
                wait_cycles(12);
                if (cpu_drv && !rw_bus) err("card writing while /RES low");
                @(posedge ph2_bus); #30; res_n_bus = 1'b1;
                if (cfg_native && !cfg_toggle) begin
                    // native: release with RDY low across the first falls - the first
                    // cycle after reset must wait for it exactly as S6 does.  (Not in
                    // fast mode: this bench's FPI keeps the bank byte of the last
                    // completed cycle while RDY is low, so the first idle cycle would
                    // be classified with the reset-time bank instead of the park bank.)
                    rdy_bus = 1'b0;
                    wait_cycles(4);
                    @(posedge ph2_bus); #20; rdy_bus = 1'b1;
                end else if (next_stall < cyc_no + 8) begin
                    // ... so keep the periodic stall clear of the release too
                    next_stall = cyc_no + 8;
                end
                irqs_done = 0; irq_at = 0;          // the program starts over: interrupt it twice again
            end
            // +mode=copy: ask for the ROM image a little way into the program
            if (cfg_copy && !copy_req && steps > 3000 && !recopy_done) copy_req = 1'b1;
            // +recopy: and once more from fast mode, with idle cycles on the socket
            if (cfg_copy && do_recopy && !recopy_done && copy_valid && steps > recopy_at) begin
                recopy_done = 1;
                copy_req = 1'b0;
                wait_cycles(2);
                // (in the middle of a PHI2 cycle: an idle cycle that is not the copy's is on the bus)
                @(posedge ph2_bus); #20;
                // (+holdstall: and RDY stalls it, so the hold begins under a stalled idle cycle - whose
                // repeat is a read of the park address still, and no byte of the image)
                if (do_holdstall) rdy_bus = 1'b0;
                #30;
                copy_req = 1'b1;
                if (do_holdstall) begin @(posedge ph2_bus); #20; rdy_bus = 1'b1; end
            end
            // (+slow=2: the request for E0/E1 reads from the copy, on and off, on a
            // schedule of its own)
            if (cfg_slow == 2 && cyc_no >= next_slow) begin
                lfsr_s = (lfsr_s >> 1) ^ ((lfsr_s & 1) != 0 ? 32'h80200003 : 0);
                slow_req = ~slow_req;
                n_slow_tog++;
                next_slow = cyc_no + 15 + (lfsr_s & 127);
            end
            if (cfg_toggle && cyc_no >= next_toggle) begin
                lfsr = (lfsr >> 1) ^ ((lfsr & 1) != 0 ? 32'h80200003 : 0);
                native_i = ~native_i;
                // native stretches are short (they are slow), fast ones longer
                next_toggle = cyc_no + (native_i ? 20 + (lfsr & 63) : 40 + (lfsr & 255));
            end
            if (do_irq && irq_n_bus && irqs_done < 2 && mach_get(1, 0, 24'h00037F) == 8'hA5) begin
                if (irq_at == 0) irq_at = cyc_no + 150;
                if (cyc_no >= irq_at) begin
                    @(posedge ph2_bus); #20; irq_n_bus = 1'b0;
                    irq_at = cyc_no + 600;
                end
            end
        end

        // ---- wind down: wait for a moment with nothing outstanding
        final_req = 1;
        i = 0;
        while (!final_done && i < 2000) begin @(posedge clk); i++; end
        if (!final_done) err("no quiet moment at the end of the run (socket cycles still outstanding)");
        // the expansion memories' contents: compared once every write queued in either
        // design has been applied (a queue's busy is a register a clk behind the write
        // that enters it; the gate above samples the broker's write enable in the clk it
        // changes)
        // The core keeps stepping its loop meanwhile, so the compare has to land in a
        // moment with nothing in flight: eight clks in a row without a write issued or
        // queued (the memories apply a write within four of its queue going idle), and the
        // check in that same clk - a check four clks after the drain could see a loop write
        // issued in between (T30, 2026-11-29: 04/6201 one write behind at step 60007).
        i = 0; j = 0;
        while (j < 8 && i < 4000) begin
            @(posedge clk); i++;
            if (xq_req || xq_mir || lm_wen || am_busy_w) j = 0; else j++;
        end
        if (j < 8) err("the expansion memory's queue never drained at the end of the run");
        x_check = 1'b1;
        repeat (2) @(posedge clk);

        if (do_expect) begin
            for (i = 0; i <= 123; i++) begin
                int want, got;
                want = expect_tab[i];
                if (i == 44) want = (cfg_mbexp >= 1) ? 'h21 : 'hFF;
                if (i == 45) want = (cfg_mbexp >= 2) ? 'h22 : 'hFF;
                if (i == 46) want = (cfg_mbexp >= 63) ? 'h00 : 'hFF;      // (bank 40)
                if (i == 80) want = (cfg_mbexp >= 1) ? 'h5A : 'h00;
                if (i == 82) want = (cfg_mbexp >= 1) ? 'h34 : 'h00;
                if (i == 83) want = (cfg_mbexp >= 3) ? 'h11 : 'h00;
                if (i == 84) want = (cfg_mbexp >= 7) ? 'hC3 : 'h00;
                if (i == 85) want = (cfg_mbexp >= 126) ? 'h7E : 'h00;
                got = mach_get(1, 0, 24'h000300 + i);
                if (want >= 0 && got != want) err($sformatf("test program result %0d ($%04h) = %02h, want %02h", i, 16'h0300 + i, got, want));
            end
            if (mach_get(1, 0, 24'h00037F) != 8'hA5) err("test program did not reach its loop (signature missing)");
            if (mach_get(1, 0, 24'h000390) == 8'h00 && mach_get(1, 0, 24'h000391) == 8'h00) err("test program loop not running");
            if (mach_get(1, 0, 24'h000381) != 8'h01) err("BRK handler did not run exactly once");
            if (do_irq && mach_get(1, 0, 24'h000380) != 8'h02)
                err($sformatf("IRQ handler ran %0d times, want 2", mach_get(1, 0, 24'h000380)));
            // the loop waits in WAI between the two interrupts: about 300 PHI2 cycles
            if (do_irq && (mach_get(1, 0, 24'h000382) != 8'h01 || n_wai < 100))
                err($sformatf("WAI: flag %02h, %0d steps waited (want 01, at least 100)", mach_get(1, 0, 24'h000382), n_wai));
            if (!cfg_native || cfg_toggle) begin
                if (stat_posted == 0) err("no posted write happened");
                // (+mode=copy runs the part of the program that forwards back to back in native mode, before the copy)
                if (stat_pwwait == 0 && !cfg_copy) err("the posted-write buffer was never full (back-to-back forwarding not exercised)");
                if (n_idle == 0) err("no idle cycle seen in fast mode");
            end
        end
        if (do_reset && !reset_done) err("the warm reset never happened");
        if (do_resetx && n_xskip == 0) err("+resetx: no byte of the expansion memory came back to a step that was gone");
        if (cfg_copy) begin
            int n_bad;
            n_bad = 0;
            for (i = 0; i < (1<<17); i++) if (lrom[(1<<17) + i] !== rom_ref[i]) n_bad++;
            if (!copy_valid || copy_busy || copy_copies != 8'(n_copies_want)) err($sformatf("ROM copy: valid %b busy %b copies %0d", copy_valid, copy_busy, copy_copies));
            if (n_bad != 0) err($sformatf("ROM copy: %0d bytes of the image differ from the machine's ROM", n_bad));
            if (n_copy != n_copies_want * (1 << 17)) err($sformatf("ROM copy: %0d socket reads, want %0d", n_copy, n_copies_want * (1 << 17)));
            if (!brk_fast) err("ROM copy: the design did not go on in fast mode");
            if (do_holdstall) begin
                $display("---- ROM copy: %0d holds began under a stalled idle cycle", n_holdstall);
                if (n_holdstall == 0) err("+holdstall: no hold began under a stalled idle cycle");
            end
            $display("---- ROM copy: %0d bytes through the socket, sum %04h, image identical to the machine's ROM: %s",
                     n_copy, copy_sum, n_bad == 0 ? "yes" : "NO");
        end
        if (cfg_rules) begin
            $display("---- speed rules: %0d steps paced by them (causes seen %05b: $C026/$C027 a moment ago, slot 6 by its detect bit, slot 5 by its detect bit, slot 6 with the 3.5 drive selected, CYAREG bit 7 clear); fast steps with a latch set and no rule: slot 5's %0d, slot 6's %0d; polls of $C027 %0.2f us apart or more",
                     n_rule_nat, rule_seen, n_rule_free, n_rule_free6, poll_min / 1000.0);
            if (do_expect && !cfg_native && !do_reset) begin
                if (rule_seen != 5'b11111) err($sformatf("+rules: causes that paced a stretch %05b, want all five", rule_seen));
                if (n_rule_free6 < 100 && !cfg_toggle) err($sformatf("+rules: %0d fast steps with slot 6's motor latch set, its detect bit clear and the 5.25 drive selected, want 100 or more", n_rule_free6));
                if (n_rule_free < 100 && !cfg_toggle) err($sformatf("+rules: %0d fast steps with slot 5's motor latch set and its detect bit clear, want 100 or more", n_rule_free));
                if (!cfg_toggle && (poll_min < 5000.0 || poll_min > 1e8)) err($sformatf("+rules: polls of $C027 %0.2f us apart, want the machine's 5 us or more", poll_min / 1000.0));
                if (n_rule_ram == 0) err("+rules: no cycle at 00:C0D9 with I/O shadowing inhibited");
                if (n_rule_ram_set != 0) err($sformatf("+rules: slot 5's motor latch set by RAM at $C0D9 (I/O shadowing inhibited), %0d times", n_rule_ram_set));
                if (n_rule_nat < 400) err($sformatf("+rules: %0d steps paced by the rules, want 300 or more", n_rule_nat));
            end
        end
        if (verify_rcount != 0 && !cfg_toggle && !(cfg_rules && !cfg_native)) err($sformatf("verify count of card RAM %0d", verify_rcount));
        if (verify_count != 0) err($sformatf("verify count of the ROM image %0d (last at %06h)", verify_count, verify_addr));
        if (verify_scount != 0 || n_any_slow != 0) err($sformatf("E0/E1 verify count %0d, %0d seen (last at %06h)", verify_scount, n_any_slow, verify_saddr));
        if (SLOW_COPY) begin
            $display("---- copy of Mega II RAM: %0d writes to E0/E1 stored, %0d forwarded writes repeated in it; reads of that RAM: %0d from the copy, %0d from it and compared with the socket's byte (paced), %0d on the socket; request %s",
                     n_slow_wr, n_slow_fwd, n_slow_rd, n_slow_vfy, n_slow_sock,
                     cfg_slow == 0 ? "off" : cfg_slow == 1 ? "on" : $sformatf("switched %0d times", n_slow_tog));
            if (cfg_slow == 1 && !cfg_bypass && !cfg_copy && n_slow_sock != 0 && !do_reset)
                err($sformatf("+slow=1: %0d reads of Mega II RAM below $C000 went to the socket", n_slow_sock));
            if (cfg_slow == 1 && !cfg_bypass && (n_slow_rd + n_slow_vfy) == 0) err("+slow=1: no read of Mega II RAM came from the copy");
            if (cfg_slow == 1 && cfg_native && !cfg_bypass && n_slow_vfy == 0) err("+slow=1, paced: no read of the copy was compared with the socket's byte");
            if ((cfg_slow == 0 || cfg_bypass) && (n_slow_rd + n_slow_vfy) != 0)
                err($sformatf("%0d reads of Mega II RAM came from the copy without the request", n_slow_rd + n_slow_vfy));
            if (cfg_slow == 2 && n_slow_tog < 4) err("+slow=2: the request was hardly switched");
            // (the copy is behind the near memory like any other memory of the card's: in
            // fast mode most reads of it find their line there)
            if (NEAR) $display("---- fast mode, writes in $2000-$9FFF of banks 00/01: %0d, of them %0d two-clk steps", n_w29, n_w29_two);
            if (NEAR && do_expect && !cfg_native && !cfg_bypass && !cfg_toggle && !do_reset && n_w29_two < 5)
                err($sformatf("the test program's writes in $2000-$9FFF with nothing shadowed there: %0d two-clk steps, want 5 or more", n_w29_two));
            if (NEAR) $display("---- copy of Mega II RAM, fast mode: %0d of the %0d reads from it were far reads (the rest found their line in the near memory)", n_slow_far, n_slow_rd);
            if (NEAR && cfg_slow == 1 && !cfg_native && !cfg_toggle && n_slow_rd > 100 && 2 * n_slow_far > n_slow_rd)
                err($sformatf("+slow=1: %0d of %0d reads of the copy of Mega II RAM were far reads", n_slow_far, n_slow_rd));
        end
        if (stall_checks == 0 && do_stall) err("no stalled cycle was checked");
        if (ph2_pulse_n != 0) begin
            $display("---- +ph2pulse: %0d pulses on the FPGA's PH2 input", n_pulse);
            if (n_pulse < 100) err($sformatf("+ph2pulse: only %0d pulses were made", n_pulse));
        end
        if (s6cmp && n_s6cmp == 0) err("S6 comparison did not run");
`ifdef ACCEL_SHADOW
        if (cfg_exp == ACC_EXP && !wb_en) begin
            if (n_acc_cmp == 0) err("gs_accel comparison did not run");
`ifdef ACC_TRACE_TB
            if (n_trc_cmp < 1000) err($sformatf("gs_accel trace: only %0d entries compared", n_trc_cmp));
            if (u_acc.g_trace.u_trace.count == 0) err("gs_accel trace kept nothing");
            $display("---- gs_accel trace: %0d entries compared with the machine's cycles, %0d kept", n_trc_cmp, u_acc.g_trace.u_trace.count);
            // the read-data sweep and the falls the PHY did not wait for (an instrument: shown,
            // and held to this - reads were counted, and the bench's clock has no fall too many)
            $display("---- sweep tap %0d: ROM %0d of %0d, RAM %0d of %0d, Mega II side %0d of %0d differ from the byte at the fall; unexpected falls %0d",
                     $signed(tb_tap), u_acc.g_diag.sw_mis[0], u_acc.g_diag.sw_n[0], u_acc.g_diag.sw_mis[1], u_acc.g_diag.sw_n[1],
                     u_acc.g_diag.sw_mis[2], u_acc.g_diag.sw_n[2], u_acc.g_diag.xf_n);
            if (u_acc.g_diag.sw_n[0] + u_acc.g_diag.sw_n[1] + u_acc.g_diag.sw_n[2] == 0) err("gs_accel read-data sweep counted no read");
            // (with +ph2pulse the count is the bench's own count of its pulses; the last of
            // them may still be on its way through the instrument's registers)
            if (u_acc.g_diag.xf_n != 16'((n_pulse > 65535) ? 65535 : n_pulse) &&
                !(n_pulse != 0 && n_pulse <= 65535 && u_acc.g_diag.xf_n == 16'(n_pulse - 1)))
                err($sformatf("gs_accel counted %0d falls the PHY did not wait for, the bench made %0d", u_acc.g_diag.xf_n, n_pulse));
            // (a second ROM copy takes card memory again and empties gs_accel's log: not compared then)
            if (!cfg_copy) begin
                if (u_acc.vml_n != 3'(tl_n)) err($sformatf("gs_accel mismatch log has %0d entries, the design made %0d (of the first four)", u_acc.vml_n, tl_n));
                for (int i = 0; i < tl_n; i++) begin
                    if (u_acc.vml_a[i] !== {tl_a[i], tl_c[i]} || u_acc.vml_b[i][7:0] !== tl_s[i] || tl_c[i] === tl_s[i])
                        err($sformatf("gs_accel mismatch log entry %0d: %08h / %08h, the design's %06h card %02h socket %02h",
                                      i, u_acc.vml_a[i], u_acc.vml_b[i], tl_a[i], tl_c[i], tl_s[i]));
                    $display("---- mismatch log %0d: %06h card %02h socket %02h, read at %06h, switches/source %08h", i,
                             u_acc.vml_a[i][31:8], u_acc.vml_a[i][7:0], u_acc.vml_b[i][7:0], u_acc.vml_b[i][31:8], u_acc.vml_c[i]);
                end
                if (cfg_toggle && tl_n == 0) err("gs_accel mismatch log: a toggling run made no verify mismatch to log");
            end
`endif
            if (acc_verify != verify_count) err($sformatf("gs_accel verify count %0d, the design's %0d", acc_verify, verify_count));
            if (u_acc.verify_rcount != verify_rcount) err($sformatf("gs_accel verify count of card RAM %0d, the design's %0d", u_acc.verify_rcount, verify_rcount));
            if (acc_mode[7] != copy_valid || acc_mode[4] != brk_fast || acc_mode[1] != brk_slow)
                err($sformatf("gs_accel mode %02h: ROM image valid %b, fast %b, E0/E1 from the copy %b in the design", acc_mode, copy_valid, brk_fast, brk_slow));
            if (u_acc.verify_scount != verify_scount) err($sformatf("gs_accel E0/E1 verify count %0d, the design's %0d", u_acc.verify_scount, verify_scount));
            $display("---- gs_accel beside the design: %0d clks of pin comparison, mode %02h", n_acc_cmp, acc_mode);
        end
`endif
        if (wlog != 0) $fclose(wlog);

        $display("---- run: %0d core steps, %0d socket cycles (%0d for the program, %0d idle), %0d local steps; %.2f steps per PHI2 cycle",
                 steps, cyc_no, n_real, n_idle, n_local_steps, real'(steps) / real'(cyc_no));
        $display("---- time: %.3f ms from the reset release to step %0d: %.3f MHz average step rate",
                 (t_run_end - t_run_start) / 1.0e6, max_steps, real'(max_steps) * 1000.0 / (t_run_end - t_run_start));
        $display("---- socket steps behind a socket step: %0d, %0d of them behind an idle cycle", n_ss, n_ss_idle);
        if (EXP_DDR) $display("---- expansion memory: %0d reads behind the queue (%0d by native steps), %0d clks waited (%.1f per read), %0d native cycles issued again, %0d clks with the queue nearly full", n_xrd, n_xrd_nat, n_xwait,
                              n_xrd ? real'(n_xwait) / real'(n_xrd) : 0.0, n_xrep, n_xbusy);
        $display("---- broker: %0d synchronous socket cycles, %0d posted writes, %0d clks waiting for the write buffer, queue depth max %0d",
                 stat_sock, stat_posted, stat_pwwait, expq_max);
        $display("---- local reads: %0d served by a read launched ahead, %0d launched at the strobe (%.1f %% ahead); DATA_LATE %0d",
                 stat_rd_hit, stat_rd_miss,
                 (stat_rd_hit + stat_rd_miss) ? 100.0 * real'(stat_rd_hit) / real'(stat_rd_hit + stat_rd_miss) : 0.0, DATA_LATE);
        $display("---- socket: %0d stalls checked, %0d sync, %0d refresh, %0d VP fetches, %0d BE checks; FPI %s",
                 stall_checks, sync_cycles, refresh_cycles, vp_fetches, be_checks, slow_mode ? "slow" : "fast");
        $display("---- machine: %0d writes on the socket, %0d in the write stream (I/O, Mega II, shadowed, slots); model: %0d I/O writes, %0d shadow copies, %0d language-card accesses, %0d $C028",
                 n_sock_wr, n_wlog, mach_stat(0, 0), mach_stat(0, 1), mach_stat(0, 2), mach_stat(0, 3));
        $display("---- checks: %0d steps compared with the reference, %0d machine-state comparisons, %0d clks of S6 pin comparison, %0d posted writes dropped and %0d local writes kept by a reset",
                 n_cmp, n_state_checks, n_s6cmp, n_dropped, n_kept);
        $display("---- socket timing (ns): tADS max %.1f  tBAS max %.1f  tAH min %.1f  tBH min %.1f  tMDS max %.1f  tDHW min %.1f  read release after rise max %.1f",
                 st_max_tads, st_max_tbas, st_min_tah, st_min_tbh, st_max_tmds, st_min_tdhw, st_max_rel);
        $display("---- point reached: step hash %016h, %0d distinct opcode addresses, last %06h %06h %06h %06h",
                 hash, distinct_pcs, last_pcs[(last_pcs_i+12)%16], last_pcs[(last_pcs_i+13)%16],
                 last_pcs[(last_pcs_i+14)%16], last_pcs[(last_pcs_i+15)%16]);
        if (errors == 0) $display("PASS");
        else $display("FAIL: %0d errors", errors);
        $finish;
    end

    // global timeout: a step can take a whole slow cycle
    initial begin
        #1;
        #(2_000_000.0 + real'(max_steps) * 1300.0 + (cfg_copy ? 120_000_000.0 : 0.0));
        $display("TIMEOUT at step %0d", steps); $display("FAIL: timeout"); $finish;
    end

endmodule
