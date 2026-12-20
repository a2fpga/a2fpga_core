// tb_hdd_late_ack.sv — what happens when the MCU finishes a block after the
// card has given up on it (hdl/disk/hdd.sv with hdd_ack_gate). Seen on
// hardware 2026-12-16: a USB stick held single writes for 6-7 s against the
// card's 2.5 s limit, and the acknowledge that followed went to whatever the
// Apple had asked for in the meantime.
//
//   1. a write acknowledged within the limit succeeds, one past it is $27
//   2. request A times out, request B goes up, the acknowledge for A arrives:
//      B must stay pending, and B's own acknowledge must complete it
//   3. the same after an Apple reset in the middle of a request
//   4. an acknowledge without a number still completes a request (firmware
//      from before the numbers) - and, as before, the wrong one
//
// Run: sim/disk/run.sh (Verilator --binary --timing).
`timescale 1ns / 1ps

module tb_hdd_late_ack;

    localparam [7:0] CARD_ID = 8'd6;
    localparam [2:0] SLOT    = 3'd7;
    localparam int   TO_BITS = 14;      // 16384 cycles, so the bench is quick

    reg clk = 1'b0;
    always #9.26 clk = ~clk;          // 54 MHz

    a2bus_if a2bus_if ();
    slot_if  slot_if ();
    mem_port_if #(
        .PORT_ADDR_WIDTH(21), .DATA_WIDTH(32), .DQM_WIDTH(4), .PORT_OUTPUT_WIDTH(32)
    ) ram_if ();
    drive_volume_if volumes[4] ();

    wire [7:0] data_o;
    wire       rd_en_o;

    HDD #(.ID(CARD_ID), .ENABLE(1'b1), .SMARTPORT(1'b1), .UNITS(4),
          .ACK_TIMEOUT_BITS(TO_BITS)) dut (
        .a2bus_if(a2bus_if), .slot_if(slot_if), .data_o(data_o), .rd_en_o(rd_en_o),
        .ram_hdd_if(ram_if), .volumes(volumes),
        .storage_settled_i(1'b1), .smartport_en_i(1'b1)
    );

    // ---- bus interface defaults ------------------------------------------
    reg reset_n = 1'b0;
    assign a2bus_if.clk_logic      = clk;
    assign a2bus_if.clk_pixel      = clk;
    assign a2bus_if.system_reset_n = reset_n;
    assign a2bus_if.device_reset_n = reset_n;
    reg        phi0 = 1'b0;
    reg [15:0] addr = 16'h0000;
    reg        rw_n = 1'b1;
    reg [7:0]  data = 8'h00;
    assign a2bus_if.phi0 = phi0;
    assign a2bus_if.phi1 = ~phi0;
    assign a2bus_if.addr = addr;
    assign a2bus_if.rw_n = rw_n;
    assign a2bus_if.data = data;
    assign a2bus_if.phi0_posedge = 1'b0;
    assign a2bus_if.phi0_negedge = 1'b0;
    assign a2bus_if.phi1_posedge = 1'b0;
    assign a2bus_if.phi1_negedge = 1'b0;
    assign a2bus_if.clk_q3 = 1'b0;
    assign a2bus_if.clk_q3_posedge = 1'b0;
    assign a2bus_if.clk_q3_negedge = 1'b0;
    assign a2bus_if.clk_7M = 1'b0;
    assign a2bus_if.clk_7M_posedge = 1'b0;
    assign a2bus_if.clk_7M_negedge = 1'b0;
    assign a2bus_if.clk_14M_posedge = 1'b0;
    assign a2bus_if.m2sel_n = 1'b0;      // slot bus cycle valid
    assign a2bus_if.m2b0 = 1'b0;
    assign a2bus_if.data_in_strobe = 1'b0;
    assign a2bus_if.sw_gs = 1'b0;
    assign a2bus_if.extended_cycle = 1'b0;
    assign a2bus_if.control_inh_n = 1'b1;
    assign a2bus_if.control_irq_n = 1'b1;
    assign a2bus_if.control_rdy_n = 1'b1;
    assign a2bus_if.control_dma_n = 1'b1;
    assign a2bus_if.control_nmi_n = 1'b1;
    assign a2bus_if.control_reset_n = reset_n;

    reg        dev_select_n = 1'b1;
    reg        config_select_n = 1'b1;
    reg        card_enable = 1'b0;
    reg        io_select_n = 1'b1;
    reg        io_strobe_n = 1'b1;
    // as slotmaker does: slot 0 / no card while $C800-$CFFF is addressed
    assign slot_if.slot            = io_strobe_n ? SLOT : 3'd0;
    assign slot_if.card_id         = (io_strobe_n || config_select_n == 1'b0) ? CARD_ID : 8'd0;
    assign slot_if.io_select_n     = io_select_n;
    assign slot_if.dev_select_n    = dev_select_n;
    assign slot_if.io_strobe_n     = io_strobe_n;
    assign slot_if.config_select_n = config_select_n;
    assign slot_if.card_config     = 32'd0;
    assign slot_if.card_enable     = card_enable;


    // ---- memory window model ---------------------------------------------
    reg [31:0] win [0:255];
    reg [31:0] q_r;
    reg        ready_r;
    always @(posedge clk) begin
        ready_r <= ram_if.rd | ram_if.wr;
        if (ram_if.wr) win[ram_if.addr[7:0]] <= ram_if.data;
        if (ram_if.rd) q_r <= win[ram_if.addr[7:0]];
    end
    assign ram_if.q = q_r;
    assign ram_if.ready = ready_r;
    assign ram_if.available = 1'b1;

    // ---- the MCU connector's side: numbers and acknowledges ----------------
    reg        mcu_reset_n = 1'b0;      // not reset with the Apple
    reg        ack_wr = 1'b0;
    reg  [7:0] ack_data = 8'h00;
    reg        ack_r = 1'b0;
    wire [2:0] tag;
    wire       ack_ok;
    wire [3:0] v_req;
    wire       pending = |v_req;
    hdd_ack_gate gate (
        .clk(clk), .rst_n(mcu_reset_n), .pending_i(pending),
        .ack_wr_i(ack_wr), .ack_data_i(ack_data), .tag_o(tag), .ack_o(ack_ok)
    );
    always @(posedge clk) ack_r <= ack_ok;
    for (genvar g = 0; g < 4; g++) begin : g_vol
        assign volumes[g].ready    = 1'b1;
        assign volumes[g].mounted  = 1'b1;
        assign volumes[g].readonly = 1'b0;
        assign volumes[g].size     = 32'd65535;
        assign volumes[g].ack      = ack_r;      // worst case: one strobe for all
        assign v_req[g]            = volumes[g].rd | volumes[g].wr;
    end

    // ---- 6502 bus cycles ---------------------------------------------------
    task automatic cpu_write(input [3:0] reg_a, input [7:0] d);
        begin
            addr = 16'hC080 | {8'h00, 1'b0, SLOT, 4'h0} | {12'h0, reg_a};
            rw_n = 1'b0; data = d; dev_select_n = 1'b0;
            repeat (27) @(posedge clk);
            phi0 = 1'b1;
            repeat (27) @(posedge clk);
            phi0 = 1'b0;
            dev_select_n = 1'b1; rw_n = 1'b1; addr = 16'h0000;
            repeat (54) @(posedge clk);
        end
    endtask

    task automatic cpu_read(input [3:0] reg_a, output [7:0] d);
        begin
            addr = 16'hC080 | {8'h00, 1'b0, SLOT, 4'h0} | {12'h0, reg_a};
            rw_n = 1'b1; dev_select_n = 1'b0;
            repeat (27) @(posedge clk);
            phi0 = 1'b1;
            repeat (26) @(posedge clk);
            d = data_o;
            @(posedge clk);
            phi0 = 1'b0;
            dev_select_n = 1'b1; addr = 16'h0000;
            repeat (54) @(posedge clk);
        end
    endtask

    integer errors = 0;
    reg [7:0] st, res;

    task automatic check(input bit ok, input string what);
        begin
            $display("%s %s", ok ? "ok  " : "FAIL", what);
            if (!ok) errors = errors + 1;
        end
    endtask

    task automatic request(input [7:0] cmd, input [7:0] unit_sel, input [7:0] blk);
        begin
            cpu_write(4'h2, cmd);
            cpu_write(4'h3, unit_sel);
            cpu_write(4'h6, blk);
            cpu_write(4'h7, 8'h00);
            cpu_write(4'hC, 8'h00);
            cpu_read(4'h0, st);                  // EXECUTE
            wait_pending();
        end
    endtask
    task automatic wait_pending;
        integer n;
        begin
            n = 0;
            while (!pending && n < 20000) begin @(posedge clk); n = n + 1; end
            repeat (4) @(posedge clk);
        end
    endtask
    task automatic mcu_ack(input [7:0] d);
        begin
            @(posedge clk); ack_data <= d; ack_wr <= 1'b1;
            @(posedge clk); ack_wr <= 1'b0;
            repeat (4) @(posedge clk);
        end
    endtask
    function automatic [7:0] ack_for(input [2:0] t);
        ack_for = {2'b00, 1'b1, t, 2'b01};       // A2HDD_ACK_FOR
    endfunction
    task automatic finish_status;                // until not busy
        integer n;
        begin
            n = 0;
            do begin cpu_read(4'h1, st); n = n + 1; end while (st[7] && n < 2000);
            cpu_read(4'hB, res);
        end
    endtask

    reg [2:0] tag_a, tag_b;

    initial begin
        for (int i = 0; i < 256; i++) win[i] = 32'h0;
        repeat (4) @(posedge clk);
        reset_n = 1'b1; mcu_reset_n = 1'b1;
        repeat (4) @(posedge clk);
        card_enable = 1'b1; config_select_n = 1'b0;
        repeat (2) @(posedge clk);
        config_select_n = 1'b1;
        repeat (4) @(posedge clk);

        // ---- 1. inside and outside the limit ----
        request(8'h02, 8'h00, 8'd10);
        repeat ((1 << TO_BITS) - 600) @(posedge clk);
        check(pending, "write still waiting just inside the limit");
        mcu_ack(ack_for(tag));
        finish_status();
        check(!st[7] && !st[0] && res == 8'h00, "write acknowledged inside the limit: no error");

        request(8'h02, 8'h00, 8'd11);
        tag_a = tag;
        repeat ((1 << TO_BITS) + 100) @(posedge clk);
        finish_status();
        check(!pending && st[0] && res == 8'h27, "write past the limit: $27");
        mcu_ack(ack_for(tag_a));
        request(8'h01, 8'h00, 8'd12);
        check(pending, "a late acknowledge while idle is not kept for the next request");

        // ---- 2. read A (unit 1) given up, read B (unit 3, same window) up ----
        tag_a = tag;
        repeat ((1 << TO_BITS) + 100) @(posedge clk);
        finish_status();
        request(8'h01, 8'h01, 8'd2);
        tag_b = tag;
        check(tag_b != tag_a, "the new request has a new number");
        mcu_ack(ack_for(tag_a));
        cpu_read(4'h1, st);
        check(pending && st[7], "late acknowledge for read A leaves read B waiting");
        for (int i = 0; i < 128; i++) win[i] = 32'hB5B5B5B5;
        mcu_ack(ack_for(tag_b));
        finish_status();
        cpu_read(4'h8, res);
        check(!st[0] && res == 8'hB5, "read B completes with its own block");

        // the same with writes: B must not be reported stored
        request(8'h02, 8'h00, 8'd20);
        tag_a = tag;
        repeat ((1 << TO_BITS) + 100) @(posedge clk);
        finish_status();
        request(8'h02, 8'h00, 8'd20);            // the retry of the same block
        tag_b = tag;
        mcu_ack(ack_for(tag_a));
        cpu_read(4'h1, st);
        check(pending && st[7], "late acknowledge for write A leaves its retry waiting");
        mcu_ack(ack_for(tag_b));
        finish_status();
        check(!st[0] && !pending, "the retry completes with its own acknowledge");

        // ---- 3. Apple reset in the middle of a request ----
        request(8'h02, 8'h00, 8'd30);
        tag_a = tag;
        reset_n = 1'b0;
        repeat (20) @(posedge clk);
        reset_n = 1'b1;
        repeat (4) @(posedge clk);
        card_enable = 1'b1; config_select_n = 1'b0;
        repeat (2) @(posedge clk);
        config_select_n = 1'b1;
        repeat (4) @(posedge clk);
        request(8'h01, 8'h00, 8'd0);
        tag_b = tag;
        mcu_ack(ack_for(tag_a));
        cpu_read(4'h1, st);
        check(pending && st[7], "after a reset, the old write's acknowledge leaves the boot read waiting");
        mcu_ack(ack_for(tag_b));
        finish_status();
        check(!st[0] && !pending, "the boot read completes");

        // ---- 4. acknowledge without a number ----
        request(8'h01, 8'h00, 8'd40);
        mcu_ack(8'h01);
        finish_status();
        check(!st[0] && !pending, "an acknowledge without a number completes a request");
        request(8'h01, 8'h00, 8'd41);
        repeat ((1 << TO_BITS) + 100) @(posedge clk);
        finish_status();
        request(8'h01, 8'h01, 8'd42);
        mcu_ack(8'h01);
        cpu_read(4'h1, st);
        check(!pending, "(old behaviour, for the record: without numbers the late one completes the wrong request)");

        $display("HDD LATE ACK RESULT: %s", errors == 0 ? "PASS" : "FAIL");
        $finish;
    end

endmodule
