// Bench of the keyboard injection: gs_accel as the board build has it (the F65C816
// core, the broker, the near memory, the card's memories in block RAM) with the
// gs_kbd_inject queue on the connector's clock beside it, against a behavioural IIgs
// at the socket (the S2-S6 bench's FPI clock and level-shifter model, tb_gs_socket.sv,
// with a memory model of ROM, RAM and an I/O page whose $C000/$C010 are the bench's).
//
// The program (kbd_test.s) reads the keyboard as the Monitor does.  The bench queues
// keys, lets the program take them, and checks
//   * every key came out at $C000 with bit 7 set, in order, and $C010 took exactly one
//     each (the ack count; the queue ends empty with nothing offered),
//   * with the queue empty $C000 and $C010 pass the socket's bytes through untouched,
//     and a strobe clear takes nothing,
//   * a key the machine itself has (bit 7 set on the socket's $C000 byte) is read and
//     taken as ever, with a queued key arriving afterwards,
//   * every $C000 and $C010 access of the program was a cycle on the socket, with the
//     machine's byte driven for the reads (the machine saw it as before),
//   * (paced mode) the card's bytes matched the socket's throughout (verify count 0).
//
// Plusargs
//   +rom=<file>     the built test ROM (128 KB)
//   +mode=native    every step a socket cycle, data from the socket (S6)
//         paced     every step a socket cycle, card memory of record (verify)
//         fast      (default) local steps, socket cycles for I/O and the rest
//   +trace +vcd
//
// Run: boards/a2mega/hdl/twgs/sim/kbd/run_gs_kbd_sim.sh
`timescale 1ns/1ps

module tb_gs_kbd;
    localparam real T14    = 69.841;    // 14.31818 MHz
    localparam real TCLK   = 9.524;     // 105 MHz: the accelerator's clock on the board
    localparam real TLOG   = 18.519;    // 54 MHz: the connector's
    localparam real T_XCVR = 5.0;       // 74ALVC164245 / LV1T125 tpd
    localparam real T_XEN  = 6.0;       // enable / disable
    localparam real T_ACC  = 100.0;     // read data driven this long after the rise
    localparam real T_DHR  = 20.0;
    localparam real T_GARB = 35.0;      // garbage driven until fall + T_GARB
    localparam int  NKEYS  = 12;

    logic clk = 1'b0;
    always #(TCLK/2.0) clk = ~clk;
    logic clk_l = 1'b0;
    always #(TLOG/2.0) clk_l = ~clk_l;
    logic rst_n = 1'b0;
    logic tick = 1'b0;
    always #(T14/2.0) tick = ~tick;

    int errors = 0;
    bit trace = 0;
    task automatic err(input string s);
        errors++; if (errors <= 30) $display("ERROR @%0t: %s", $realtime, s);
    endtask

    //---------------------------------------------------------------- the queue (connector clock)
    logic        push = 1'b0, flush = 1'b0;
    logic [7:0]  push_d = 8'h00;
    logic [4:0]  q_count;
    logic        q_full, q_hv, q_ack;
    logic [7:0]  q_hd;
    gs_kbd_inject #(.AW(4)) u_q (
        .clk(clk_l), .rst_n(rst_n), .push_i(push), .push_d_i(push_d), .flush_i(flush),
        .count_o(q_count), .full_o(q_full), .head_v_o(q_hv), .head_d_o(q_hd), .ack_tgl_i(q_ack)
    );
    task automatic push_key(input logic [7:0] k);
        @(negedge clk_l); push = 1'b1; push_d = k;
        @(negedge clk_l); push = 1'b0;
    endtask
    int n_acks = 0;
    always @(q_ack) if (rst_n) n_acks++;

    //---------------------------------------------------------------- the accelerator
    logic        gs_ph2_f, gs_rdy_f, gs_irq_n_f, gs_nmi_n_f, gs_res_n_f, gs_abort_n_f, gs_be_f;
    logic [7:0]  gs_d_i_f, gs_d_o_f;
    logic        gs_d_oe_f;
    logic [15:0] gs_a_f;
    logic        gs_rw_f, gs_vp_f, gs_rdy_out_f, gs_d_dir_f, gs_data_oe_n_f, gs_addr_oe_n_f, gs_ctl_oe_n_f;
    logic        armed = 1'b0, cfg_fast = 1'b0, cfg_cardmem = 1'b0;
    logic [7:0]  acc_status, acc_mode;
    logic [15:0] acc_verify;
    logic [23:0] acc_last;
    wire         running = acc_status[6];

    gs_accel #(.NEAR_KW(4), .SIM_ROM_VALID(1'b1)) u_acc (
        .clk(clk), .rst_n(rst_n),
        .arm_i(armed), .listen_i(1'b0), .out_extra_i(4'd0),
        .cfg_fast_i(cfg_fast), .cfg_cardmem_i(cfg_cardmem), .cfg_cxrom_i(1'b0), .cfg_copy_i(1'b0),
        .cfg_slow_i(1'b0), .cfg_rules_i(1'b0), .clear_i(1'b0),
        .trace_freeze_i(1'b0), .trace_rq_i(24'h0), .sweep_tap_i(5'd0),
        .kbd_v_i(q_hv), .kbd_d_i(q_hd), .kbd_ack_o(q_ack),
        .exp_ready_i(1'b0), .m_req_o(), .m_ready_i(1'b0), .m_we_o(), .m_addr_o(), .m_wdata_o(), .m_rvalid_i(1'b0), .m_rdata_i(8'h00),
        .gs_ph2_i(gs_ph2_f), .gs_rdy_i(gs_rdy_f), .gs_irq_n_i(gs_irq_n_f), .gs_nmi_n_i(gs_nmi_n_f),
        .gs_res_n_i(gs_res_n_f), .gs_abort_n_i(gs_abort_n_f), .gs_be_i(gs_be_f), .gs_d_i(gs_d_i_f),
        .gs_d_o(gs_d_o_f), .gs_d_oe_o(gs_d_oe_f), .gs_a_o(gs_a_f), .gs_rw_o(gs_rw_f), .gs_vp_o(gs_vp_f),
        .gs_rdy_out_o(gs_rdy_out_f), .gs_d_dir_o(gs_d_dir_f), .gs_data_oe_n_o(gs_data_oe_n_f),
        .gs_addr_oe_n_o(gs_addr_oe_n_f), .gs_ctl_oe_n_o(gs_ctl_oe_n_f),
        .status_o(acc_status), .mode_o(acc_mode), .cycle_count_o(), .stall_count_o(), .be_count_o(),
        .ph2_period_o(), .ph2_high_o(), .last_addr_o(acc_last), .verify_count_o(acc_verify),
        .tele_idx_i(6'd0), .tele_flags_o(), .trace_stat_o(), .tele_word_o()
    );
    // injected reads, counted at the fall of the cycle they were made in
    int n_inj = 0;
    always @(posedge clk) if (rst_n && u_acc.fall_evt && u_acc.kb_inj) n_inj++;

    //---------------------------------------------------------------- the ROM image
    logic [7:0] rom [0:(1<<17)-1];
    bit         rom_loaded = 0;
    // into the card's block-shaped ROM memory (bit b of block k, 16K each; bank FE then FF)
    for (genvar b = 0; b < 8; b++) begin : g_accb
        for (genvar k = 0; k < 8; k++) begin : g_acck
            initial begin
                wait (rom_loaded);
                #1;
                for (int i = 0; i < 16384; i++) u_acc.g_bit[b].g_rblk[k].mrom[i] = rom[k * 16384 + i][b];
            end
        end
    end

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

    assign #(T_XCVR) gs_ph2_f     = ph2_bus;
    assign #(T_XCVR) gs_rdy_f     = rdy_bus;
    assign #(T_XCVR) gs_irq_n_f   = irq_n_bus;
    assign #(T_XCVR) gs_nmi_n_f   = nmi_n_bus;
    assign #(T_XCVR) gs_res_n_f   = res_n_bus;
    assign #(T_XCVR) gs_abort_n_f = abort_n_bus;
    assign #(T_XCVR) gs_be_f      = be_bus;
    assign #(T_XCVR) gs_d_i_f = rx_en ? d_bus : (gs_d_oe_f ? gs_d_o_f : 8'h5A);

    //---------------------------------------------------------------- the machine
    logic [7:0] mem [0:(1<<24)-1];
    logic [7:0] kbd_sock  = 8'h41;      // the machine's $C000 byte ('A', no strobe)
    logic [7:0] c010_sock = 8'h00;      // ... and its $C010 byte
    int n_sock_c000 = 0, n_sock_c010 = 0, n_c000_nodrv = 0, n_io_wr = 0;
    bit slow_mode = 1'b0;               // the FPI's speed (the program does not write $C036)

    function automatic bit is_io(input logic [23:0] a);
        return ((a[23:17] == 7'b0000000) || (a[23:17] == 7'b1110000)) && (a[15:8] == 8'hC0);
    endfunction
    // FPI reset state: banks FE/FF are the image; banks 00/01/E0/E1 $C100-$FFFF the FF half
    function automatic int rom_ofs(input logic [23:0] a);
        if (a[23:17] == 7'b1111111) return int'(a[16:0]);
        if (((a[23:17] == 7'b0000000) || (a[23:17] == 7'b1110000)) && (a[15:8] >= 8'hC1)) return int'({1'b1, a[15:0]});
        return -1;
    endfunction
    function automatic logic [7:0] model_read(input logic [23:0] a);
        int ofs;
        if (is_io(a)) begin
            if (a[15:0] == 16'hC000) return kbd_sock;
            if (a[15:0] == 16'hC010) return c010_sock;
            return 8'h00;
        end
        ofs = rom_ofs(a);
        if (ofs >= 0) return rom[ofs];
        return mem[a];
    endfunction
    task automatic model_write(input logic [23:0] a, input logic [7:0] v);
        if (is_io(a)) begin
            n_io_wr++;
            if (a[15:0] == 16'hC010) kbd_sock[7] = 1'b0;      // the strobe clears
        end else mem[a] = v;
    endtask
    function automatic logic is_slow_class(input logic [23:0] a);
        return (a[23:17] == 7'b1110000) || ((a[23:17] == 7'b0000000) && (a[15:8] == 8'hC0));
    endfunction

    //---------------------------------------------------------------- FPI clock (tb_gs_socket.sv)
    int  ph2_ctr = 0, ph0_ctr = 0, line_ctr = 0, refresh_ctr = 0;
    bit  cycle_is_refresh = 0, fast_stretch = 0, this_slow = 0, this_rom = 0, ph0_wrap;
    longint cyc_no = 0;
    logic [7:0]  bank_l;
    logic [15:0] addr_l;
    logic        rw_l, vp_l;
    logic ph2_int = 1'b0;
    assign #(32.0) ph2_bus = ph2_int;
    task automatic be_pulse();
        fork begin be_pulse_n = 1'b0; #(66.0); be_pulse_n = 1'b1; end join_none
    endtask
    always @(posedge tick) begin
        ph0_wrap = (ph0_ctr == ((line_ctr == 64) ? 15 : 13));
        if (ph0_wrap) begin
            ph0_ctr <= 0;
            if (line_ctr == 64) begin line_ctr <= 0; if (!slow_mode) fast_stretch <= 1'b1; end
            else line_ctr <= line_ctr + 1;
        end else ph0_ctr <= ph0_ctr + 1;
        ph2_ctr <= ph2_ctr + 1;
        if (ph2_ctr == 1) ph2_int <= 1'b1;
        begin
            bit end_now = 0;
            if (slow_mode)                       end_now = ph0_wrap && (ph2_ctr >= 4);
            else if (this_slow && ph2_ctr >= 3)  end_now = ph0_wrap && (ph2_ctr >= 13);
            else if (cycle_is_refresh)           end_now = (ph2_ctr >= (fast_stretch ? 11 : 9));
            else                                 end_now = (ph2_ctr >= (fast_stretch ? 6 : 4));
            if (end_now && ph2_int) begin
                ph2_int <= 1'b0; ph2_ctr <= 0;
                be_pulse();
                if (!(this_slow || slow_mode)) fast_stretch <= 1'b0;
                if (this_rom) begin refresh_ctr <= 0; cycle_is_refresh <= 1'b0; end
                else if (this_slow || slow_mode) begin cycle_is_refresh <= 1'b0; refresh_ctr <= (refresh_ctr >= 8) ? 0 : refresh_ctr + 1; end
                else if (refresh_ctr >= 8) begin cycle_is_refresh <= 1'b1; refresh_ctr <= 0; end
                else begin cycle_is_refresh <= 1'b0; refresh_ctr <= refresh_ctr + 1; end
            end
        end
    end

    // the rise: the FPI latches the cycle; memory drives reads after T_ACC
    always @(posedge ph2_bus) begin
        bank_l = d_bus; addr_l = a_bus; rw_l = rw_bus; vp_l = vp_bus;
        this_slow = is_slow_class({bank_l, addr_l});
        this_rom  = rom_ofs({bank_l, addr_l}) >= 0;
        if (running && be_dma && rw_l && {bank_l, addr_l} == 24'h00C000) n_sock_c000++;
        if (running && be_dma && {bank_l, addr_l} == 24'h00C010) n_sock_c010++;
        if (rw_l) begin
            logic [7:0] v = model_read({bank_l, addr_l});
            #(T_ACC);
            if (ph2_bus) begin mem_val = v; mem_drv = 1'b1; end
        end
    end
    // the fall: writes latch
    always @(negedge ph2_bus) begin
        cyc_no++;
        if (running && be_dma) begin
            if (!rw_l) begin
                if (!cpu_drv) err("write cycle: data not driven at the fall");
                model_write({bank_l, addr_l}, cpu_val);
            end else begin
                if (cpu_drv) err("read cycle: card still driving D0-7 at the fall");
                if (!mem_drv) begin err("bench: memory not driving at a read fall"); if ({bank_l, addr_l} == 24'h00C000) n_c000_nodrv++; end
                if (is_io({bank_l, addr_l}) && addr_l == 16'hC010) kbd_sock[7] = 1'b0;    // the strobe clears on a read too
            end
            if (trace) $display("[%0t] cyc %0d %s %02h:%04h %s%02h%s", $realtime, cyc_no, rw_l ? "R" : "W", bank_l, addr_l,
                                rw_l ? "->" : "<-", rw_l ? mem_val : cpu_val, this_slow ? " sync" : "");
        end
    end
    always @(negedge ph2_bus) if (mem_drv) begin
        #(T_DHR); mem_val = ~mem_val; #(T_GARB - T_DHR); mem_drv = 1'b0;
    end

    //---------------------------------------------------------------- stimulus
    task automatic wait_cycles(input int n);
        repeat (n) @(negedge ph2_bus);
    endtask
    // wait for a marker byte on the text page
    task automatic wait_mark(input logic [23:0] a, input logic [7:0] v, input int limit, input string what);
        int c = 0;
        while (mem[a] !== v && c < limit) begin wait_cycles(1); c++; end
        if (mem[a] !== v) err($sformatf("%s: $%06h = %02h, not %02h after %0d cycles", what, a, mem[a], v, limit));
    endtask

    logic [7:0] keys [0:NKEYS-1] = '{8'h43, 8'h41, 8'h4C, 8'h4C, 8'h2D, 8'h31, 8'h35, 8'h31, 8'h0D, 8'h33, 8'h30, 8'h30};   // CALL-151<CR>300

    initial begin
        string mode_s = "fast", rom_path;
        int fd, n;
        if ($test$plusargs("trace")) trace = 1;
        void'($value$plusargs("mode=%s", mode_s));
        if ($test$plusargs("vcd")) begin $dumpfile("gs_kbd.vcd"); $dumpvars(0, tb_gs_kbd); end
        if (!$value$plusargs("rom=%s", rom_path)) begin $display("+rom=<128 KB image> is required"); $finish; end
        fd = $fopen(rom_path, "rb");
        if (fd == 0) begin $display("cannot open ROM %s", rom_path); $finish; end
        n = $fread(rom, fd); $fclose(fd);
        if (n != (1<<17)) begin $display("ROM %s: read %0d bytes, want 131072", rom_path, n); $finish; end
        rom_loaded = 1;
        for (int i = 0; i < 24'h000800; i++) mem[i] = 8'h00;
        case (mode_s)
            "native": begin cfg_fast = 0; cfg_cardmem = 0; end
            "paced":  begin cfg_fast = 0; cfg_cardmem = 1; end
            "fast":   begin cfg_fast = 1; cfg_cardmem = 1; end
            default: begin $display("+mode=native|paced|fast"); $finish; end
        endcase
        $display("---- keyboard injection bench, +mode=%s, reset vector %02h%02h", mode_s, rom[17'h1FFFD], rom[17'h1FFFC]);

        #200 rst_n = 1'b1;
        wait_cycles(20);
        armed = 1'b1;
        wait_cycles(10);
        @(posedge ph2_bus); #30; res_n_bus = 1'b1;
        wait_cycles(40);
        if (!running) err("core not running after the reset release");
        if (cfg_cardmem && !acc_mode[3]) err($sformatf("card memory asked for but not in effect (mode %02h)", acc_mode));
        if (cfg_fast && !acc_mode[4]) err($sformatf("fast mode asked for but not in effect (mode %02h)", acc_mode));
        if (q_hv) err("a key offered before any was queued");

        // ---- phase 1: the queue, loaded in one go
        for (int i = 0; i < NKEYS; i++) push_key(keys[i]);
        @(negedge clk_l);
        if (q_count < NKEYS - 2 || q_count > NKEYS) err($sformatf("queue count %0d right after %0d pushes", q_count, NKEYS));
        wait_mark(24'h0004F0, 8'hA1, 40000, "phase 1/2");
        for (int i = 0; i < NKEYS; i++)
            if (mem[24'h000400 + i] !== (keys[i] | 8'h80))
                err($sformatf("key %0d read as %02h, queued %02h", i, mem[24'h000400 + i], keys[i] | 8'h80));
        if (n_acks != NKEYS) err($sformatf("%0d keys taken for %0d queued", n_acks, NKEYS));
        // ---- phase 2: pass-through
        for (int i = NKEYS; i < NKEYS + 3; i++)
            if (mem[24'h000400 + i] !== 8'h41) err($sformatf("pass-through read %0d = %02h, the socket's byte is 41", i - NKEYS, mem[24'h000400 + i]));
        if (q_count != 0 || q_hv) err($sformatf("queue not empty after phase 2: count %0d offered %b", q_count, q_hv));
        if (n_acks != NKEYS) err("a strobe clear with nothing queued took a key");
        // ---- phase 3: the machine's own key
        kbd_sock = 8'hC9;                         // 'I' with the strobe
        wait_mark(24'h0004F1, 8'hA2, 4000, "phase 3");
        if (mem[24'h000400 + NKEYS + 3] !== 8'hC9) err($sformatf("the machine's key read as %02h, not C9", mem[24'h000400 + NKEYS + 3]));
        if (kbd_sock[7]) err("the machine's strobe was not cleared by the program's $C010 (the socket cycle did not run?)");
        if (n_acks != NKEYS) err("the machine's own key moved the queue");
        // ---- phase 4: one more from the queue, offered while the program polls
        wait_cycles(20);
        push_key(8'h0D);
        wait_mark(24'h0004FF, 8'hA5, 4000, "phase 4");
        if (mem[24'h000400 + NKEYS + 4] !== 8'h8D) err($sformatf("late key read as %02h, not 8D", mem[24'h000400 + NKEYS + 4]));
        wait_cycles(20);
        if (n_acks != NKEYS + 1) err($sformatf("%0d keys taken in all, want %0d", n_acks, NKEYS + 1));
        if (q_count != 0 || q_hv) err($sformatf("queue not empty at the end: count %0d offered %b", q_count, q_hv));
        if (n_inj != NKEYS + 1) err($sformatf("%0d injected $C000 reads, want %0d (one per key)", n_inj, NKEYS + 1));
        // ---- the socket saw every access
        if (n_sock_c000 < NKEYS + 5) err($sformatf("only %0d reads of $C000 reached the socket", n_sock_c000));
        if (n_sock_c010 != NKEYS + 4) err($sformatf("%0d accesses of $C010 reached the socket, want %0d", n_sock_c010, NKEYS + 4));
        if (n_io_wr != 1) err($sformatf("%0d I/O writes reached the socket, want 1 (STA $C010)", n_io_wr));
        if (n_c000_nodrv != 0) err("the machine did not drive its byte on a $C000 read");
        if (cfg_cardmem && acc_verify != 0) err($sformatf("verify count %0d: the card's bytes differed from the socket's", acc_verify));

        $display("---- %0d socket cycles, %0d $C000 reads (%0d injected), %0d $C010 accesses, %0d acks, verify %0d",
                 cyc_no, n_sock_c000, n_inj, n_sock_c010, n_acks, acc_verify);
        if (errors == 0) $display("PASS"); else $display("FAIL: %0d errors", errors);
        $finish;
    end

    initial begin
        #(60_000_000);     // 60 ms
        $display("TIMEOUT"); errors++; $display("FAIL: timeout"); $finish;
    end
endmodule
