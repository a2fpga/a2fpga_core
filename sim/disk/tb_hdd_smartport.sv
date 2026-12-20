// tb_hdd_smartport.sv — HDD card (hdl/disk/hdd.sv) built with SMARTPORT = 1:
// the 2 KB firmware image served as the slot page plus the shared expansion
// ROM space (ownership taken by a $Cnxx access, given up at $CFFF), the $Cn07
// signature switch, the unit flags in STATUS, the 24-bit size registers, and
// a block number past 65535 reaching the volume interface. Built with
// UNITS = 4: the second unit-select bit, the four-unit flag, and a request
// on unit 3 reaching only its own volume through unit 1's block window.
//
// The firmware itself (hdd_sp_rom.a65) runs on an emulated 6502 in
// test_hdd_sp_rom.py.
//
// Run: sim/disk/run.sh (Verilator --binary --timing).
`timescale 1ns / 1ps

module tb_hdd_smartport;

    localparam [7:0] CARD_ID = 8'd6;
    localparam [2:0] SLOT    = 3'd7;

    reg clk = 1'b0;
    always #9.26 clk = ~clk;          // 54 MHz

    a2bus_if a2bus_if ();
    slot_if  slot_if ();
    mem_port_if #(
        .PORT_ADDR_WIDTH(21), .DATA_WIDTH(32), .DQM_WIDTH(4), .PORT_OUTPUT_WIDTH(32)
    ) ram_if ();
    drive_volume_if volumes[4] ();

    reg        sp_en = 1'b1;
    wire [7:0] data_o;
    wire       rd_en_o;

    HDD #(.ID(CARD_ID), .ENABLE(1'b1), .SMARTPORT(1'b1), .UNITS(4)) dut (
        .a2bus_if(a2bus_if),
        .slot_if(slot_if),
        .data_o(data_o),
        .rd_en_o(rd_en_o),
        .ram_hdd_if(ram_if),
        .volumes(volumes),
        .storage_settled_i(1'b1),
        .smartport_en_i(sp_en)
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

    // ---- volume model: unit 0 = the 177 MB volume, unit 1 small, read-only
    localparam [31:0] SIZE0 = 32'd346070;
    reg ack0 = 1'b0;
    reg [31:0] lba_seen;
    assign volumes[0].ready = 1'b1;    assign volumes[1].ready = 1'b1;
    assign volumes[0].mounted = 1'b1;  assign volumes[1].mounted = 1'b1;
    assign volumes[0].readonly = 1'b0; assign volumes[1].readonly = 1'b1;
    assign volumes[0].size = SIZE0;    assign volumes[1].size = 32'd1600;
    assign volumes[0].ack = ack0;      assign volumes[1].ack = 1'b0;
    // unit 2 (SmartPort unit 3): 70000 blocks, writable; unit 3: nothing
    reg ack2 = 1'b0;
    reg [31:0] lba_seen2 = 32'hFFFFFFFF;
    integer other_req = 0;             // requests seen on the wrong volumes
    assign volumes[2].ready = 1'b1;    assign volumes[3].ready = 1'b0;
    assign volumes[2].mounted = 1'b1;  assign volumes[3].mounted = 1'b0;
    assign volumes[2].readonly = 1'b0; assign volumes[3].readonly = 1'b0;
    assign volumes[2].size = 32'd70000; assign volumes[3].size = 32'd0;
    assign volumes[2].ack = ack2;      assign volumes[3].ack = 1'b0;
    always @(posedge clk) begin
        ack2 <= 1'b0;
        if (volumes[2].rd | volumes[2].wr) begin
            lba_seen2 = volumes[2].lba;
            if (volumes[0].rd | volumes[0].wr | volumes[1].rd | volumes[1].wr |
                volumes[3].rd | volumes[3].wr)
                other_req = other_req + 1;
            repeat (100) @(posedge clk);
            ack2 <= 1'b1;
            @(posedge clk);
            ack2 <= 1'b0;
        end
    end
    always @(posedge clk) begin
        ack0 <= 1'b0;
        if (volumes[0].rd | volumes[0].wr) begin
            lba_seen = volumes[0].lba;
            repeat (100) @(posedge clk);
            ack0 <= 1'b1;
            @(posedge clk);
            ack0 <= 1'b0;
        end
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

    // A read anywhere in $C100-$CFFF: the slot page raises IO SELECT, the
    // expansion space IO STROBE. drv = did the card drive the bus.
    task automatic rom_read(input [15:0] a, output [7:0] d, output drv);
        begin
            addr = a; rw_n = 1'b1;
            if (a[15:11] == 5'b11001) io_strobe_n = 1'b0;
            else if (a[15:8] == {5'b11000, SLOT}) io_select_n = 1'b0;
            repeat (27) @(posedge clk);
            phi0 = 1'b1;
            repeat (26) @(posedge clk);
            d = data_o; drv = rd_en_o;
            @(posedge clk);
            phi0 = 1'b0;
            io_strobe_n = 1'b1; io_select_n = 1'b1; addr = 16'h0000;
            repeat (54) @(posedge clk);
        end
    endtask

    reg [7:0] rom [0:2047];
    integer i, errors;
    reg [7:0] st, rb;
    reg drv;

    task automatic expect_rom(input [15:0] a, input [7:0] want, input want_drv, input string what);
        begin
            rom_read(a, rb, drv);
            if (drv !== want_drv || (want_drv && rb !== want)) begin
                $display("FAIL: %s: $%04x = %02x drive=%0d, expected %02x drive=%0d",
                         what, a, rb, drv, want, want_drv);
                errors = errors + 1;
            end
        end
    endtask

    task automatic expect_reg(input [3:0] r, input [7:0] want, input string what);
        begin
            cpu_read(r, rb);
            if (rb !== want) begin
                $display("FAIL: %s: $C0s%1x = %02x, expected %02x", what, r, rb, want);
                errors = errors + 1;
            end
        end
    endtask

    initial begin
        $readmemh("hdd_sp_rom.hex", rom);
        errors = 0;
        repeat (4) @(posedge clk);
        reset_n = 1'b1;
        repeat (4) @(posedge clk);
        card_enable = 1'b1; config_select_n = 1'b0;
        repeat (2) @(posedge clk);
        config_select_n = 1'b1;
        repeat (4) @(posedge clk);

        // ---- expansion ROM is not ours until the slot page is touched ----
        expect_rom(16'hC800, 8'h00, 1'b0, "C800 before ownership");

        // ---- slot page = last page of the image ----
        for (i = 0; i < 256; i = i + 1)
            expect_rom({5'b11000, SLOT, 8'(i)}, rom[11'h700 + i], 1'b1, "slot page");
        if (rom[11'h707] !== 8'h00) begin
            $display("FAIL: image $Cn07 = %02x", rom[11'h707]); errors = errors + 1;
        end
        sp_en = 1'b0;
        expect_rom({5'b11000, SLOT, 8'h07}, 8'h3C, 1'b1, "$Cn07 with SmartPort hidden");
        expect_rom({5'b11000, SLOT, 8'h06}, rom[11'h706], 1'b1, "$Cn06 with SmartPort hidden");
        sp_en = 1'b1;

        // ---- expansion ROM, owned since the slot page reads ----
        for (i = 0; i < 2047; i = i + 37)
            expect_rom(16'hC800 + 16'(i), rom[i], 1'b1, "expansion ROM");
        // $CFFF gives it up
        rom_read(16'hCFFF, rb, drv);
        expect_rom(16'hC800, 8'h00, 1'b0, "C800 after CFFF");
        expect_rom({5'b11000, SLOT, 8'h00}, rom[11'h700], 1'b1, "slot page again");
        expect_rom(16'hC801, rom[1], 1'b1, "C801 after re-claim");

        // ---- sizes and unit flags ----
        cpu_write(4'h3, 8'h00);                       // unit 1
        expect_reg(4'h9, 8'hFF, "unit 1 size low, saturated");
        expect_reg(4'hA, 8'hFF, "unit 1 size high, saturated");
        expect_reg(4'hD, SIZE0[7:0],   "unit 1 raw size 7:0");
        expect_reg(4'hE, SIZE0[15:8],  "unit 1 raw size 15:8");
        expect_reg(4'hF, SIZE0[23:16], "unit 1 raw size 23:16");
        expect_reg(4'h1, 8'h22, "unit 1 status: on line, writable, four units");
        cpu_write(4'h3, 8'h80);                       // unit 2
        expect_reg(4'h9, 8'h40, "unit 2 size low");
        expect_reg(4'hA, 8'h06, "unit 2 size high");
        expect_reg(4'hF, 8'h00, "unit 2 raw size 23:16");
        expect_reg(4'h1, 8'h62, "unit 2 status: on line, write-protected");
        cpu_write(4'h3, 8'h01);                       // unit 3
        expect_reg(4'hD, 8'h70, "unit 3 raw size 7:0");
        expect_reg(4'hE, 8'h11, "unit 3 raw size 15:8");
        expect_reg(4'hF, 8'h01, "unit 3 raw size 23:16");
        expect_reg(4'h1, 8'h22, "unit 3 status: on line, writable");
        cpu_write(4'h3, 8'h81);                       // unit 4
        expect_reg(4'h1, 8'h02, "unit 4 status: off line");

        // ---- READ block $054321 of unit 1 ----
        for (i = 0; i < 128; i = i + 1)
            win[i] = {8'(4*i+3), 8'(4*i+2), 8'(4*i+1), 8'(4*i)} ^ 32'h5A5A5A5A;
        cpu_write(4'h2, 8'h01);
        cpu_write(4'h3, 8'h00);
        cpu_write(4'h6, 8'h21);
        cpu_write(4'h7, 8'h43);
        cpu_write(4'hC, 8'h05);
        expect_reg(4'hC, 8'h05, "block bits 23:16 read back");
        cpu_read(4'h0, st);                           // EXECUTE
        i = 0;
        do begin cpu_read(4'h1, st); i = i + 1; end while (st[7] && i < 2000);
        if (st[7] || st[0]) begin $display("FAIL: wide read status %02x", st); errors = errors + 1; end
        if (lba_seen !== 32'h00054321) begin
            $display("FAIL: lba = %08x, expected 00054321", lba_seen); errors = errors + 1;
        end
        for (i = 0; i < 512; i = i + 1) begin
            cpu_read(4'h8, rb);
            if (rb !== (8'(i) ^ 8'h5A)) begin
                if (errors < 8) $display("FAIL: NEXTBYTE %0d = %02x", i, rb);
                errors = errors + 1;
            end
        end

        // ---- READ block $010203 of unit 3: its own volume, unit 1's window ----
        for (i = 0; i < 128; i = i + 1) begin
            win[i]       = {8'(4*i+3), 8'(4*i+2), 8'(4*i+1), 8'(4*i)} ^ 32'hC3C3C3C3;
            win[128 + i] = 32'hDEADBEEF;
        end
        cpu_write(4'h2, 8'h01);
        cpu_write(4'h3, 8'h01);
        cpu_write(4'h6, 8'h03);
        cpu_write(4'h7, 8'h02);
        cpu_write(4'hC, 8'h01);
        cpu_read(4'h0, st);                           // EXECUTE
        i = 0;
        do begin cpu_read(4'h1, st); i = i + 1; end while (st[7] && i < 2000);
        if (st[7] || st[0]) begin $display("FAIL: unit 3 read status %02x", st); errors = errors + 1; end
        if (lba_seen2 !== 32'h00010203 || other_req != 0) begin
            $display("FAIL: unit 3 lba = %08x (expected 00010203), stray requests %0d",
                     lba_seen2, other_req);
            errors = errors + 1;
        end
        for (i = 0; i < 512; i = i + 1) begin
            cpu_read(4'h8, rb);
            if (rb !== (8'(i) ^ 8'hC3)) begin
                if (errors < 8) $display("FAIL: unit 3 NEXTBYTE %0d = %02x", i, rb);
                errors = errors + 1;
            end
        end
        // a READ on unit 4 (nothing mounted) fails at once with NO_DEVICE
        cpu_write(4'h3, 8'h81);
        cpu_read(4'h0, st);
        cpu_read(4'h1, st);
        if (st[7] || !st[0]) begin $display("FAIL: unit 4 read status %02x", st); errors = errors + 1; end
        expect_reg(4'hB, 8'h28, "unit 4 read result");

        $display("HDD SMARTPORT RESULT: %s", errors == 0 ? "PASS" : "FAIL");
        $finish;
    end

endmodule
