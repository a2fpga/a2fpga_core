// Extended Octal SPI Connector for ESP32-S3 to FPGA communication
//
// Port of the a2n20v2-Enhanced BL616 co-processor contract to the a2mega's
// Octal SPI link. Provides:
//
// - 127 registers for configuration and status
// - Video control interface (video_control_if) — OSD overlay enable
// - Slot configuration (slotmaker_config_if)
// - Disk II drive volumes (drive_volume_if x2, regs 0x40-0x5F)
// - ProDOS HDD volumes (drive_volume_if x2, compact regs 0x26-0x2D)
// - Apple II reset hold/release policy (a2bus_control_if, reg 0x2E)
// - USB HID gamepad/keyboard readback (regs 0x16-0x1B, fed by the on-FPGA
//   usb_hid_host core so the ESP32 can drive the menu UI)
// - Uthernet2 (W5100) backing-store host link (XFER SPACE 3, doorbell 0x7A)
// - Disk track / HDD block BSRAM buffers (XFER SPACE 4 / 5) exposed to the
//   DiskII / HDD cards over mem_port_if
// - OSD text page (XFER SPACE 1, write-only), laid out as Apple II text
//   page 1, with a read port for its consumer: the Apple II renderer through
//   osd_text_bank_mux (video-bank cores, clk_logic) or the osd_text_overlay
//   renderer (clk_pixel)
// - F18A GPU interface (f18a_gpu_if)
//
// See boards/a2mega/docs/ESP32_OSPI_DESIGN.md and ESP32_ENHANCED_PORT.md for
// the register map and protocol details.
//
module esp32_ospi_connector #(
    // 14-char gateware build stamp (YYYYMMDDHHMMSS), read a digit at a time
    // through reg 0x3F (write the index, read the ASCII digit) — the menu's
    // CORE: line and the same convention as the BL616 connector.
    parameter [8*14-1:0] VERSION_STR = "00000000000000",
    parameter USE_SYNC    = 1,
    parameter USE_CRC     = 0,
    parameter IDLE_TO_CYC = 5_400_000,
    parameter CLOCK_SPEED_HZ = 54_000_000,
    // Bring-up event log behind window regs 32-39 (hdl/esp32/a2_event_log.sv).
    // 128 x 48 bits that Gowin builds as ~5.8k flops + 3.3k LUTs: an
    // instrument for the 138B socket bring-up (PR #34), not something the
    // 60K core or the GW5A-25 a2p25 can carry (the a2p25 failed to place
    // with it, 2026-10-22). 0 = no log; the window reads back zeros.
    parameter EVT_LOG = 0,
    // SPACE 0 "test memory": 64 bytes of flip-flops (~512 FF plus muxes)
    // that only a link bring-up loop ever touched; the ESP32 firmware does
    // not use it (RESOURCE_AUDIT 7.3). 0 = not built; reads return 0xFF
    // like the other unimplemented space.
    parameter TEST_MEM = 1,
    // OSD text page read port: 0 = plain registered read (data one cycle
    // after the address); 1 = the address is registered here first and the
    // read data once more (the BSRAM's own output register), data three
    // cycles after the address. For a consumer that sits far from this RAM
    // at a fast clock and has the cycles to spare (osd_text_overlay at
    // 148.5 MHz).
    parameter OSD_RD_PIPE = 0,
    // ProDOS HDD volumes past 65535 blocks (hdd.sv SMARTPORT = 1): the block
    // number and the volume size grow from 16 to 23 bits (4 GB). The plain
    // register space is full, so the extra byte rides on the ACK register:
    // read = block number bits 23:16; a write with bit 7 set loads size bits
    // 22:16 from bits 6:0 and does not acknowledge. Advertised in CAP0 bit 2.
    // 0 = 16-bit bank as on the a2n20v2-Enhanced (every ACK write acks).
    parameter HDD_WIDE = 0,
    // HDD units: 2, or 4 (a2mega SmartPort card, hdd.sv UNITS = 4). The compact
    // bank has two channels and no free addresses, so units 2 and 3 share the
    // channels of units 0 and 1 (channel = unit bit 0; the card runs one
    // request at a time):
    //   REQ read       bit 2 = the request is for the channel's upper unit
    //   ACK write      acknowledges whichever unit of the channel is asking
    //   ACK write with bit 7 = 0, bit 6 = 1: bit 0 selects which unit of each
    //                  channel the CTL and SIZE writes land in (0 at reset;
    //                  no acknowledge). CAP0 bit 3 advertises all of this.
    parameter HDD_UNITS = 2,
    // Numbered HDD requests (hdd_ack_gate in hdd.sv): REQ read bits 5:3 = the
    // request's number; an ACK write with bits 7:6 = 0 and bit 5 = 1 completes
    // it only if bits 4:2 match, so an acknowledge that comes after the card
    // gave up cannot complete a later request. CAP0 bit 4 advertises it. An
    // ACK write with bit 5 = 0 is not checked.
    parameter HDD_ACK_TAG = 0
)(
    input  wire        clk,
    input  wire        rst_n,

    // Octal SPI physical interface
    input  wire        sclk,
    input  wire [7:0]  data_i,
    output wire [7:0]  data_o,
    output wire        data_oe,

    // A2FPGA control interfaces
    slotmaker_config_if.controller slotmaker_config_if,
    f18a_gpu_if.slave f18a_gpu_if,
    video_control_if.control video_control_if,
    drive_volume_if.volume volumes[2],
    drive_volume_if.volume hdd_volumes[HDD_UNITS],
    a2bus_control_if.control a2bus_control_if,

    // Disk II track window (SPACE 4) and HDD block window (SPACE 5), served
    // from internal BSRAM to the cards' mem_port_if clients
    mem_port_if.controller disk_ram_if,
    mem_port_if.controller hdd_ram_if,

    // System status inputs (clk domain)
    input  wire        ddr3_ready_i,
    input  wire        a2_reset_n_i,
    input  wire        a2_alive_i,         // slot PHI1 running AND (1.0a5) the slot rail present: the machine is powered
    input  wire        bus_pwr_i,          // 1.0a5 BUS_PWR_ACTIVE, filtered level (1.0a3: constant 1)
    input  wire        bus_pwr_raw_i,      // the same pin, synchronised only (telemetry)
    input  wire        gs_res_n_i,         // GS CPU-socket /RES pad, raw (synchronised here; bring-up event log only)
    output wire        hdd_smartport_en_o, // HDD card advertises SmartPort at $Cn07 (HDD0 CTL write bit 7 clears it)
    output wire        storage_settled_o,  // MCU finished its mount pass (0x2E release write), or no MCU came: HDD answers NO_DEVICE instead of NOT_READY

    // USB HID readback (already synchronized into clk domain)
    input  wire [1:0]  pad_typ_i,        // 0 none, 1 kbd, 2 mouse, 3 gamepad
    input  wire        pad_connerr_i,
    input  wire [3:0]  pad_report_cnt_i, // increments on each full report
    input  wire [7:0]  pad_btns0_i,      // {Y,X,B,A,R,L,D,U}
    input  wire [7:0]  pad_btns1_i,      // {extra[3:0],2'b0,START,SELECT}
    input  wire [7:0]  key_mod_i,

    // Video-pipeline debug readback (regs 0x70-0x77). Quasi-static bytes,
    // sampled asynchronously — good enough for CLI inspection, not for
    // control flow.
    input  wire [7:0]  dbg_video_ss_i,      // soft-switch/mux snapshot
    input  wire [7:0]  dbg_c029_cnt_i,      // count of $C029 writes seen
    input  wire [7:0]  dbg_c029_last_i,     // last data written to $C029
    input  wire [7:0]  dbg_vgc_hsync_i,     // vgc_gen missed-hsync (per frame)
    input  wire [7:0]  dbg_shadow_drop_i,   // shadow write FIFO drops (sticky)
    input  wire [7:0]  dbg_fb_flags_i,      // framebuffer live status flags
    input  wire [7:0]  dbg_resp_ovfl_i,     // per-port CDC resp overflow (sticky)
    input  wire [7:0]  dbg_shadow_rd_i,     // apple_memory read FSM snapshot
    input  wire [7:0]  dbg_vgc_starved_i,   // vgc_gen stale-word swaps per frame
    input  wire [7:0]  dbg_usb_line_i,      // {pll_lock,usb_reset,oe_sticky,dm,dp,pc[9:7]}
    input  wire [7:0]  dbg_usb_pc_i,        // UKP rom_addr[7:0] (async sample — fuzzy)
    input  wire [47:0] dbg_usb_desc_i,      // {class,subclass,pid[15:0],vid[15:0]} from enum
    input  wire [7:0]  dbg_usb_flags_i,     // {connerr,x_input,full_speed,connected,start,rdy,stb,busy}
    input  wire [7:0]  dbg_usb_cnt_start_i, // transaction-start counter (wraps)
    input  wire [7:0]  dbg_usb_cnt_rdy_i,   // received-data-packet counter (wraps)
    input  wire [7:0]  dbg_ddr3_retry_i,    // DDR3 calib watchdog retries (saturating)
    input  wire [7:0]  dbg_ddr3_seq_i,      // {3'b0,rst_n,pll_lock,calib,state[1:0]}
    // DP link debug readback (regs 0x3C-0x3F; quasi-static, synced in top)
    input  wire [15:0] dbg_dp_caps_i,       // raw {DPCD 0x001 rate, DPCD 0x002 lanes}
    input  wire [7:0]  dbg_dp_status_i,     // {5'b0, wedge, video_live, link_est}
    input  wire [7:0]  dbg_dp_serdes_i,     // SERDES bring-up status

    // IIgs CPU-socket 65C816 control/telemetry window (regs 0x5F/0x4F;
    // hdl/twgs/gs_socket_ctl.sv).  Quasi-static both ways; the top
    // synchronises them across the socket sequencer clock.
    output wire [7:0]   gs_ctrl_o,          // {clear,0,0,0,0,listen,sweep_en,arm}
    output wire [3:0]   gs_out_extra_o,     // address-delay sweep (extra clks)
    output wire [4:0]   gs_hold_tap_o,      // data-hold sweep tap (clks after the fall)
    output wire [5:0]   gs_trace_idx_o,     // bus-trace read index (window reg 23)
    output wire [23:0]  gs_trig_addr_o,     // trace trigger address (window regs 29-31: lo, hi, bank)
    input  wire [47:0]  gs_trace_i,         // {frozen, triggered, wptr[5:0], trace_data[39:0]} (connector domain)
    input  wire [159:0] gs_tele_i,          // {last_addr[23:0], high[15:0], period[15:0], hold_samples[15:0],
                                            //  hold_mismatch[15:0], be[15:0], stall[15:0], cycle[31:0], status[7:0]}
    // DOC fetch telemetry per frame (a2p25 HyperRAM DOC; read through the
    // indexed window at REG_GS_SEL/REG_GS_DATA, indices 40-45)
    input  wire [15:0] dbg_doc_reqf_i,      // DOC requests per frame
    input  wire [15:0] dbg_doc_missf_i,     // DOC memory reads per frame
    input  wire [15:0] dbg_doc_tof_i,       // DOC late fetches per frame
    input  wire [7:0]  dbg_glu_drops_i,     // GLU sound-RAM write-queue drops (sticky)
    input  wire [7:0]  dbg_doc_fdrop_i,     // DOC fetch requests dropped, FIFO full (sticky)
    input  wire [63:0] dbg_aud_i,           // audio_sample_cdc dbg word (window 48-55)
    output wire [7:0]  aud_ctl_o,           // written through window index 55: bit0 sel_safe, bit1 clear, bits[3:2] Mockingboard gain
    // Keyboard injection for the in-socket accelerator (window indices 56/57;
    // the queue itself is gs_kbd_inject in the top, beside the accelerator):
    // a write of 56 pushes a key byte, a write of 57 with bit 7 set flushes the
    // queue, a read of either returns kbd_stat_i.  Tie kbd_stat_i low without it.
    // Slot-capture instrumentation (apple_bus / apple_memory / slot_capture_check, 2026-11-29):
    // 83 quasi-static bytes read through window index 58 (R = the byte at the index; W = the
    // index 0-127, or 0x80 = clear the counters and captures) and 59 (W = the index, all 8 bits;
    // R = the index). Counters are 24-bit little-endian, read byte by byte (a counting one tears).
    //   0-2 SEL  slot writes $2000-$9FFF with M2SEL at the address sample     3-5 E1   of those, M2B0 | aux
    //   6-8 PUSH of those, into the shadow FIFO     9-11 NOSEL /M2SEL high at the address sample
    //  12-14 LATE of NOSEL, /M2SEL low at the data sample   15-17 NOSEL_B1 of NOSEL, M2B0 = 1 (a count only)
    //  18-20 NOE1_HI M2SEL writes in $6000-$9FFF not E1 (apple_memory DROPS them: a bank-01 write read as E0 lands here)
    //  21 text soft switches {0,0,ALTCHAR,COL80,STORE80,PAGE2,MIXED,TEXT}
    //  22 HyperRAM {init_done, cal_ok, 0, rd_arrival[4:0]}, 23 cal_tap, 24-27 cal_map (the spine cores; 0 elsewhere)
    //  28-30 RW_LATE (a write latched as a read: R/W high at the address sample, low at the data sample)
    //  31-33 ADDR_MOVED (address pins at the data sample != the latched address)
    //  34-54 slot_capture_check, the socket's writes scored against the slot cycle as sampled (clk_gs -> queue ->
    //        the first write cycle with the head's address): 34-36 SEEN_OK, 37-39 M2SEL_MISSED (/M2SEL high at the
    //        address sample), 40-42 M2SEL_LATE (of those, low at the data sample), 43-45 M2B0_WRONG (the latched M2B0
    //        is not the bank bit), 46-48 DATA_WRONG (the pins at the data sample are not the posted byte),
    //        49-51 NOT_SEEN (no write cycle with the address: the next write's cycle or 8 us popped it), 52-54 ECHO
    //        (idle slow cycles repeating the last scored address with /M2SEL high)
    //  55 the queue level  56-57 stamp (PH1 rises) of the first SEEN_OK after a clear (FFFF = none)
    //  58 fault records held (0-2)  59-66 SEEN_OK by the predecessor class, 16 bits each: park, sync read, sync write, posted
    //  67-82 the first 2 faults, 8 bytes each: addr lo, hi, posted data, flags {valid, class[2:0] (1 M2SEL_MISSED,
    //        2 M2B0_WRONG, 3 DATA_WRONG, 4 NOT_SEEN), e1, prev class[1:0], prev bank0}, stamp lo, hi, sampled data,
    //        samples {m2sel_n@addr, m2sel_n@data, m2b0@latch, m2b0@data, 0000} (NOT_SEEN: no samples, 0)
    //  (the raw-pin timeline rows and records 3-4 were cut on 12-03 for placement room: the first instrument cores
    //   pushed the HyperRAM controller across the clock quadrant)
    input  wire [663:0] dbg_slotcap_i,
    output wire         slotcap_clr_o,       // one clk
    // M2B0 sample point (window 60, RW): {count mode, 0, count[5:0]}; power-up 0 = the parameter path (apple_bus)
    output wire [7:0]   slotcap_cfg_o,
    output wire        kbd_push_o,          // one clk: queue reg_wdata (kbd_data_o)
    output wire [7:0]  kbd_data_o,
    output wire        kbd_flush_o,         // one clk
    input  wire [7:0]  kbd_stat_i,          // {full, offered, 0, count[4:0]}
    output reg         ddr3_reinit_tgl_o,   // toggles on REG_DDR3_REINIT write (CDC as toggle)

    // DDR3 debug read window (ddr3_debug_reader on idle port 4)
    output wire [20:0] dbg_mem_addr_o,
    output wire        dbg_mem_go_o,
    input  wire        dbg_mem_busy_i,
    input  wire [31:0] dbg_mem_data_i,
    input  wire [7:0]  key0_i,
    input  wire [7:0]  key1_i,

    // Uthernet2 (W5100) backing store — XFER SPACE 3 (port B of the card)
    output wire        w5100_host_wr,
    output wire [15:0] w5100_host_addr,
    output wire [7:0]  w5100_host_wdata,
    input  wire [7:0]  w5100_host_rdata,
    // For a card whose buffers are in slow memory (Uthernet2 BUF_EXTERNAL):
    // an XFER read of SPACE 3 is about to start at this address (pulse, four
    // byte slots early), and "the read address on w5100_host_addr is a
    // SPACE 3 one" (level). Leave open otherwise.
    output wire        w5100_host_rd_start,
    output wire [15:0] w5100_host_rd_start_addr,
    output wire        w5100_host_rd_sel,
    input  wire [3:0]  w5100_cmd_pending,  // doorbell bits from the card (reg 0x7A)
    output wire [3:0]  w5100_cmd_clr,      // write-1-to-clear (reg 0x7A write)

    // Misc
    output wire [39:0] scratch_o,          // {scratch4..scratch1, scratch0}
    output wire        mcu_ready_o,

    // OSD text page read port (osd_clk domain, quasi-static content)
    input  wire        osd_clk_i,
    input  wire [10:0] osd_addr_i,
    output wire [7:0]  osd_data_o
);

    // =========================================================================
    // Constants
    // =========================================================================
    localparam [7:0] DEVICE_ID0 = "A";
    localparam [7:0] DEVICE_ID1 = "2";
    localparam [7:0] DEVICE_ID2 = "F";
    localparam [7:0] DEVICE_ID3 = "P";
    localparam [7:0] PROTO_VER  = 8'h01;
    wire [7:0] CAP0 = {3'b0, HDD_ACK_TAG[0], HDD_UNITS == 4, HDD_WIDE[0], USE_CRC[0], 1'b1};

    // =========================================================================
    // Register Address Map
    // =========================================================================
    // System registers (0x00-0x0F)
    localparam REG_DEVICE_ID0   = 7'h00;
    localparam REG_DEVICE_ID1   = 7'h01;
    localparam REG_DEVICE_ID2   = 7'h02;
    localparam REG_DEVICE_ID3   = 7'h03;
    localparam REG_PROTO_VER    = 7'h04;
    localparam REG_CAPABILITIES = 7'h05;
    localparam REG_SCRATCH      = 7'h06;
    localparam REG_STATUS       = 7'h07;
    localparam REG_SYSTIME_0    = 7'h08;
    localparam REG_SYSTIME_1    = 7'h09;
    localparam REG_SYSTIME_2    = 7'h0A;
    localparam REG_SYSTIME_3    = 7'h0B;
    localparam REG_SCRATCH1     = 7'h0C;
    localparam REG_SCRATCH2     = 7'h0D;
    localparam REG_SCRATCH3     = 7'h0E;
    localparam REG_SCRATCH4     = 7'h0F;

    // Video control (0x10-0x15)
    localparam REG_VIDEO_ENABLE = 7'h10;
    localparam REG_VIDEO_MODE   = 7'h11;
    localparam REG_TEXT_COLOR   = 7'h12;
    localparam REG_BG_COLOR     = 7'h13;
    localparam REG_BORDER_COLOR = 7'h14;
    localparam REG_VIDEO_FLAGS  = 7'h15;

    // USB HID readback (0x16-0x1B)
    localparam REG_PAD_STATUS   = 7'h16;
    localparam REG_PAD_BTNS0    = 7'h17;
    localparam REG_PAD_BTNS1    = 7'h18;
    localparam REG_KEY_MOD      = 7'h19;
    localparam REG_KEY_0        = 7'h1A;
    localparam REG_KEY_1        = 7'h1B;

    // ProDOS HDD compact bank (0x26-0x2D) + reset release (0x2E) — same
    // addresses as the a2n20v2-Enhanced BL616 map
    localparam REG_HDD0_REQ_CTL = 7'h26;   // R: {number[2:0] (HDD_ACK_TAG), upper unit (HDD_UNITS = 4),wr,rd}  W: {readonly,mounted,ready}; HDD0 only, W bit 7: hide SmartPort ($Cn07 = $3C)
    localparam REG_HDD0_LBA_L   = 7'h27;   // R: lba[7:0]   W: size[7:0]
    localparam REG_HDD0_LBA_H   = 7'h28;   // R: lba[15:8]  W: size[15:8]
    localparam REG_HDD0_ACK     = 7'h29;   // W: ack strobe (write-any). HDD_WIDE: R: lba[23:16]; W bit 7 = 1: size[22:16], no ack
    localparam REG_HDD1_REQ_CTL = 7'h2A;
    localparam REG_HDD1_LBA_L   = 7'h2B;
    localparam REG_HDD1_LBA_H   = 7'h2C;
    localparam REG_HDD1_ACK     = 7'h2D;
    localparam REG_A2_RST_RELEASE = 7'h2E;
    // Slot power / machine-state telemetry (2026-11-27, 1.0a5 BUS_PWR_ACTIVE):
    //   [0] bus_pwr (filtered, what the core acts on)  [1] bus_pwr raw (sync only)
    //   [2] A2 alive (PHI1 running AND power)           [3] A2 /RESET line (1 = running)
    //   [7] 1 = this register exists
    localparam REG_DBG_POWER      = 7'h2F;

    // Slot configuration (0x30-0x3F)
    localparam REG_SLOT_SELECT  = 7'h30;
    localparam REG_SLOT_CARD    = 7'h31;
    localparam REG_SLOT_STATUS  = 7'h32;
    localparam REG_SLOT_RECONFIG= 7'h33;

    // DDR3 debug read window (idle port 4, absolute word addresses)
    localparam REG_DBG_MEM_A0   = 7'h34;  // W/R addr[7:0]
    localparam REG_DBG_MEM_A1   = 7'h35;  // W/R addr[15:8]
    localparam REG_DBG_MEM_A2   = 7'h36;  // W/R addr[20:16]
    localparam REG_DBG_MEM_GO   = 7'h37;  // W: strobe read; R: {7'b0, busy}
    localparam REG_DBG_MEM_D0   = 7'h38;  // R data[7:0]
    localparam REG_DBG_MEM_D1   = 7'h39;  // R data[15:8]
    localparam REG_DBG_MEM_D2   = 7'h3A;  // R data[23:16]
    localparam REG_DBG_MEM_D3   = 7'h3B;  // R data[31:24]; addr auto-incs
                                          // when each read completes

    // Drive 0 (0x40-0x4F)
    localparam REG_VOL0_READY   = 7'h40;
    localparam REG_VOL0_ACTIVE  = 7'h41;
    localparam REG_VOL0_MOUNTED = 7'h42;
    localparam REG_VOL0_READONLY= 7'h43;
    localparam REG_VOL0_SIZE_0  = 7'h44;
    localparam REG_VOL0_SIZE_1  = 7'h45;
    localparam REG_VOL0_SIZE_2  = 7'h46;
    localparam REG_VOL0_SIZE_3  = 7'h47;
    localparam REG_VOL0_LBA_0   = 7'h48;
    localparam REG_VOL0_LBA_1   = 7'h49;
    localparam REG_VOL0_LBA_2   = 7'h4A;
    localparam REG_VOL0_LBA_3   = 7'h4B;
    localparam REG_VOL0_BLK_CNT = 7'h4C;
    localparam REG_VOL0_CMD     = 7'h4D;
    localparam REG_VOL0_ACK     = 7'h4E;

    // Drive 1 (0x50-0x5F)
    localparam REG_VOL1_READY   = 7'h50;
    localparam REG_VOL1_ACTIVE  = 7'h51;
    localparam REG_VOL1_MOUNTED = 7'h52;
    localparam REG_VOL1_READONLY= 7'h53;
    localparam REG_VOL1_SIZE_0  = 7'h54;
    localparam REG_VOL1_SIZE_1  = 7'h55;
    localparam REG_VOL1_SIZE_2  = 7'h56;
    localparam REG_VOL1_SIZE_3  = 7'h57;
    localparam REG_VOL1_LBA_0   = 7'h58;
    localparam REG_VOL1_LBA_1   = 7'h59;
    localparam REG_VOL1_LBA_2   = 7'h5A;
    localparam REG_VOL1_LBA_3   = 7'h5B;
    localparam REG_VOL1_BLK_CNT = 7'h5C;
    localparam REG_VOL1_CMD     = 7'h5D;
    localparam REG_VOL1_ACK     = 7'h5E;

    // F18A GPU (0x60-0x6F)
    localparam REG_GPU_CONTROL  = 7'h60;
    localparam REG_GPU_STATUS   = 7'h61;
    localparam REG_GPU_PC_L     = 7'h62;
    localparam REG_GPU_PC_H     = 7'h63;
    localparam REG_GPU_VADDR_L  = 7'h64;
    localparam REG_GPU_VADDR_H  = 7'h65;
    localparam REG_GPU_VDATA    = 7'h66;
    localparam REG_GPU_PADDR    = 7'h67;
    localparam REG_GPU_PDATA_L  = 7'h68;
    localparam REG_GPU_PDATA_H  = 7'h69;
    localparam REG_GPU_RADDR_L  = 7'h6A;
    localparam REG_GPU_RADDR_H  = 7'h6B;
    localparam REG_GPU_RDATA    = 7'h6C;
    localparam REG_GPU_SCANLINE = 7'h6D;
    localparam REG_GPU_BLANK    = 7'h6E;
    localparam REG_GPU_GSTATUS  = 7'h6F;

    // Uthernet2 (0x7A)
    // Video-pipeline debug readback (read-only)
    localparam REG_DBG_VIDEO_SS   = 7'h70;  // {use_vgc,SHRG,LINEAR,STORE80,PAGE2,MIXED,HIRES,TEXT}
    localparam REG_DBG_C029_CNT   = 7'h71;
    localparam REG_DBG_C029_LAST  = 7'h72;
    localparam REG_DBG_VGC_HSYNC  = 7'h73;
    localparam REG_DBG_SHADOW_DROP= 7'h74;
    localparam REG_DBG_FB_FLAGS   = 7'h75;
    localparam REG_DBG_RESP_OVFL  = 7'h76;  // bit n = DDR3 port n resp-FIFO overflow
    localparam REG_DBG_SHADOW_RD  = 7'h77;  // {vid_req,is_vgc,cache_valid,vgc_req,0,rd_state}
    localparam REG_DBG_VGC_STARVED= 7'h78;  // vgc stale-word swaps per frame
    localparam REG_DBG_USB_LINE   = 7'h79;  // {pll_lock,usb_reset,oe_sticky,dm,dp,pc[9:7]}

    localparam REG_U2_DOORBELL  = 7'h7A;
    localparam REG_DBG_USB_PC   = 7'h7B;    // UKP rom_addr[7:0] (async sample)
    localparam REG_DBG_USB_VID_L = 7'h1C;   // enumeration descriptor scratch
    localparam REG_DBG_USB_VID_H = 7'h1D;
    localparam REG_DBG_USB_PID_L = 7'h1E;
    localparam REG_DBG_USB_PID_H = 7'h1F;
    localparam REG_DBG_USB_CLASS = 7'h7C;   // interface class
    localparam REG_DBG_USB_SUBCL = 7'h7D;   // interface subclass
    // DOC fetch telemetry, latched per video frame in the top (16-bit, L/H):
    localparam REG_DBG_USB_FLAGS = 7'h20;   // {connerr,x_input,fs,connected,start,rdy,stb,busy}
    localparam REG_DBG_USB_TXNS  = 7'h21;   // transaction-start counter
    localparam REG_DBG_USB_DATA  = 7'h22;   // received-data-packet counter
    localparam REG_DBG_DDR3_RETRY= 7'h23;   // calib watchdog retries (0 = clean first shot)
    localparam REG_DBG_DDR3_SEQ  = 7'h24;   // {3'b0,rst_n,pll_lock,calib,state[1:0]}
    localparam REG_DDR3_REINIT   = 7'h25;   // W: any value forces a DDR3 re-init (retry-path test)

    // DP link debug readback (read-only). RATE/LANES = the sink's own DPCD
    // capability bytes captured by the AUX engine each attach — the adapter
    // census's second gate (telnet 'd'); 0x00 = no DPCD read this session.
    localparam REG_DBG_DP_RATE   = 7'h3C;   // raw DPCD 0x001 MAX_LINK_RATE
    localparam REG_DBG_DP_LANES  = 7'h3D;   // raw DPCD 0x002: [3:0] lanes, [7] enh framing
    localparam REG_DBG_DP_STATUS = 7'h3E;   // {5'b0, wedge, video_live, link_established}
    localparam REG_DBG_DP_SERDES = 7'h3F;   // SERDES bring-up status byte

    // IIgs CPU-socket window: write the index to 0x5F, read/write 0x4F.
    //  0 CTRL  (RW) {clear[7], .., listen[2], sweep_en[1], arm[0]}    1 STATUS (RO)
    //  2 OUT_EXTRA (RW) [3:0]   3 HOLD_TAP (RW) [4:0]
    //  4-7 cycle count   8-9 stalls   10-11 BE-low clks   12-13 hold mismatches
    //  14-15 hold samples   16-17 PHI2 period (clks/256 cyc)   18-19 PHI2 high
    //  20-22 last issued address {lo, hi, bank}
    //  32-39 event log   40-47 DOC/GLU telemetry   48-55 audio CDC
    //  56-57 keyboard injection (56 W push a key, 57 W 0x80 flush; R = {full, offered, 0, count})
    localparam REG_GS_DATA = 7'h4F;
    localparam REG_GS_SEL  = 7'h5F;
    // Gateware build stamp: W = digit index 0-13, R = ASCII digit of
    // VERSION_STR (the BL616 keeps its version at 0x3F; here 0x3F is the
    // SERDES status, so the last plain register is used — 0x7F is the
    // extended-transfer opcode).
    localparam REG_CORE_BUILD = 7'h7E;

    // Memory spaces (XFER via reg 0x7F)
    localparam SPACE_TEST  = 3'd0;
    localparam SPACE_OSD   = 3'd1;   // OSD text page (write-only from ESP32)
    localparam SPACE_VRAM1 = 3'd2;
    localparam SPACE_W5100 = 3'd3;
    localparam SPACE_DISK  = 3'd4;   // Disk II track buffers, addr[13]=drive
    localparam SPACE_HDD   = 3'd5;   // HDD block buffers, addr[9]=unit

    // =========================================================================
    // Protocol Processor Interface
    // =========================================================================
    wire        reg_wr_req;
    wire        reg_rd_req;
    wire [6:0]  reg_idx;
    wire [7:0]  reg_wdata;
    reg  [7:0]  reg_rdata;

    wire        mem_wr_en;
    wire [2:0]  mem_space;
    wire [23:0] mem_wr_addr;
    wire [7:0]  mem_wr_data;

    wire        mem_rd_req;
    wire [2:0]  mem_rd_space;
    wire [23:0] mem_rd_addr;
    reg         mem_rd_valid;
    reg  [7:0]  mem_rd_data;

    // =========================================================================
    // Internal Registers
    // =========================================================================

    // System
    reg [7:0] scratch_r;
    reg [5:0] gs_sel_r;    // 0-31: IIgs socket window; 32-39: event log; 40-47: DOC/GLU telemetry; 48-55: audio CDC
    reg [7:0] gs_ctrl_r;
    reg       a2_rst_arm_early_r;  // 0x2E write bit 4 (read bit 6): hardware-arm the socket while we still hold
    reg [6:0] evt_idx_r;           // bring-up event log read index (window reg 33)
    wire [47:0] evt_rd_w;
    wire [6:0]  evt_wptr_w;
    wire        evt_full_w;
    wire evt_clear_w  = reg_wr_req && reg_idx == REG_GS_DATA && gs_sel_r == 6'd32 && reg_wdata[7];
    wire gs_ctrl_wr_w = reg_wr_req && reg_idx == REG_GS_DATA && gs_sel_r == 6'd0;
    // Audio CDC control lives in the window (index 55) rather than a scratch
    // register: the W5100 bridge firmware rewrites scratch1-4 on every poll.
    // Power-up 0x01: mailbox path selected (the raw double flop popped: RESOURCE_AUDIT 8.4, 2026-11-16).
    reg [7:0] aud_ctl_r = 8'h09;   // bit0 mailbox, bits[3:2] = Mockingboard gain select (2 = << 5)
    always @(posedge clk) if (reg_wr_req && reg_idx == REG_GS_DATA && gs_sel_r == 6'd55) aud_ctl_r <= reg_wdata;
    assign aud_ctl_o = aud_ctl_r;
    assign kbd_push_o  = reg_wr_req && reg_idx == REG_GS_DATA && gs_sel_r == 6'd56;
    assign kbd_flush_o = reg_wr_req && reg_idx == REG_GS_DATA && gs_sel_r == 6'd57 && reg_wdata[7];
    assign kbd_data_o  = reg_wdata;
    reg [7:0] slotcap_idx_r;
    wire slotcap_wr_w  = reg_wr_req && reg_idx == REG_GS_DATA && gs_sel_r == 6'd58;
    wire slotcap_wr2_w = reg_wr_req && reg_idx == REG_GS_DATA && gs_sel_r == 6'd59;
    assign slotcap_clr_o = slotcap_wr_w && reg_wdata[7];
    reg [7:0] slotcap_cfg_r;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) slotcap_cfg_r <= 8'h00;
        else if (reg_wr_req && reg_idx == REG_GS_DATA && gs_sel_r == 6'd60) slotcap_cfg_r <= reg_wdata;
    end
    assign slotcap_cfg_o = slotcap_cfg_r;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) slotcap_idx_r <= 8'd0;
        else if (slotcap_wr2_w) slotcap_idx_r <= reg_wdata;
        else if (slotcap_wr_w && !reg_wdata[7]) slotcap_idx_r <= {1'b0, reg_wdata[6:0]};
    end
    // The selected byte is registered: the 24:1 byte mux out of a 192-bit bus sat in the
    // read-data path (clk_logic -0.24 ns on the first build). The bytes are quasi-static
    // and the index is written in an earlier OSPI transaction than the read, so one clock
    // of latency is invisible to the firmware.
    // two stages: the 8-byte group (30:1 of 64 bits), then the byte (8:1); the index is stable long before the read
    reg [63:0] slotcap_grp_r;
    reg [2:0]  slotcap_lo_r;
    reg [7:0]  slotcap_byte_r;
    wire [703:0] dbg_slotcap_pad_w = {40'h0, dbg_slotcap_i};       // 88 bytes = 11 groups
    always @(posedge clk) begin
        slotcap_grp_r  <= (slotcap_idx_r[7:3] < 5'd11) ? dbg_slotcap_pad_w[64*slotcap_idx_r[7:3] +: 64] : 64'h0;
        slotcap_lo_r   <= slotcap_idx_r[2:0];
        slotcap_byte_r <= slotcap_grp_r[8*slotcap_lo_r +: 8];
    end
    wire [7:0] slotcap_byte_w = slotcap_byte_r;
    wire rst_reg_wr_w = reg_wr_req && reg_idx == REG_A2_RST_RELEASE;
    // hardware arm: at the machine's own reset end (por_done), or - ARM_EARLY - already
    // while we hold after storage-ready, so the core sits in reset on a driven bus like
    // a real 65816 and starts on the /RES rise (TransWarp model, scoping §8b, log 09-11)
    wire gs_hw_arm_w = a2_rst_autoarm_r &
                       (a2_por_done_r | (a2_rst_arm_early_r & a2_rst_assert_r & rst_released_r));
    wire a2_rst_assert_set_w = reg_wr_req && reg_idx == REG_A2_RST_RELEASE && reg_wdata[1] && !a2_rst_assert_r;
    reg [3:0] gs_out_extra_r;
    reg [4:0] gs_hold_tap_r;
    reg [5:0] gs_trace_idx_r;
    assign gs_trace_idx_o = gs_trace_idx_r;
    reg [23:0] gs_trig_addr_r;
    assign gs_trig_addr_o = gs_trig_addr_r;
    assign gs_ctrl_o      = gs_ctrl_r | (gs_hw_arm_w ? 8'h05 : 8'h00);   // hardware auto-arm
    assign gs_out_extra_o = gs_out_extra_r;
    assign gs_hold_tap_o  = gs_hold_tap_r;
    reg [7:0] gs_rdata;
    always @* begin
        case (gs_sel_r)
            6'd0:  gs_rdata = gs_ctrl_r | (gs_hw_arm_w ? 8'h05 : 8'h00);
            6'd1:  gs_rdata = gs_tele_i[7:0];
            6'd2:  gs_rdata = {4'b0, gs_out_extra_r};
            6'd3:  gs_rdata = {3'b0, gs_hold_tap_r};
            6'd4:  gs_rdata = gs_tele_i[15:8];
            6'd5:  gs_rdata = gs_tele_i[23:16];
            6'd6:  gs_rdata = gs_tele_i[31:24];
            6'd7:  gs_rdata = gs_tele_i[39:32];
            6'd8:  gs_rdata = gs_tele_i[47:40];
            6'd9:  gs_rdata = gs_tele_i[55:48];
            6'd10: gs_rdata = gs_tele_i[63:56];
            6'd11: gs_rdata = gs_tele_i[71:64];
            6'd12: gs_rdata = gs_tele_i[79:72];
            6'd13: gs_rdata = gs_tele_i[87:80];
            6'd14: gs_rdata = gs_tele_i[95:88];
            6'd15: gs_rdata = gs_tele_i[103:96];
            6'd16: gs_rdata = gs_tele_i[111:104];
            6'd17: gs_rdata = gs_tele_i[119:112];
            6'd18: gs_rdata = gs_tele_i[127:120];
            6'd19: gs_rdata = gs_tele_i[135:128];
            6'd20: gs_rdata = gs_tele_i[143:136];
            6'd21: gs_rdata = gs_tele_i[151:144];
            6'd22: gs_rdata = gs_tele_i[159:152];
            6'd23: gs_rdata = gs_trace_i[47:40];          // {frozen, triggered, wptr}
            6'd24: gs_rdata = gs_trace_i[15:8];           // addr lo   (entry = {flags, bank, addr, data})
            6'd25: gs_rdata = gs_trace_i[23:16];          // addr hi
            6'd26: gs_rdata = gs_trace_i[31:24];          // bank
            6'd27: gs_rdata = gs_trace_i[7:0];            // data at the fall
            6'd28: gs_rdata = gs_trace_i[39:32];          // {0,0,0, VDA, VPA, be_ok, rdy, rw}
            6'd29: gs_rdata = gs_trig_addr_r[7:0];
            6'd30: gs_rdata = gs_trig_addr_r[15:8];
            6'd31: gs_rdata = gs_trig_addr_r[23:16];
            6'd32: gs_rdata = {evt_full_w, evt_wptr_w};     // event log: {full, count}; write 0x80 = clear
            6'd33: gs_rdata = {1'b0, evt_idx_r};            // event log read index
            6'd34: gs_rdata = evt_rd_w[23:16];              // time[7:0]   (clk ticks, 54 MHz)
            6'd35: gs_rdata = evt_rd_w[31:24];              // time[15:8]
            6'd36: gs_rdata = evt_rd_w[39:32];              // time[23:16]
            6'd37: gs_rdata = evt_rd_w[47:40];              // time[31:24]
            6'd38: gs_rdata = evt_rd_w[15:8];               // event code (a2_event_log.sv)
            6'd39: gs_rdata = evt_rd_w[7:0];                // context byte / register value
            // DOC fetch telemetry per frame (a2p25; 2026-10-22 register-map
            // merge: 0x3C-0x3F/0x2F/0x4F/0x5F were already the DP readback
            // and this window on the a2mega side; 32-39 is PR #34's event log)
            6'd40: gs_rdata = dbg_doc_reqf_i[7:0];     // wavetable requests
            6'd41: gs_rdata = dbg_doc_reqf_i[15:8];
            6'd42: gs_rdata = dbg_doc_missf_i[7:0];    // memory reads (cache misses)
            6'd43: gs_rdata = dbg_doc_missf_i[15:8];
            6'd44: gs_rdata = dbg_doc_tof_i[7:0];      // fetches past the slot deadline
            6'd45: gs_rdata = dbg_doc_tof_i[15:8];
            6'd46: gs_rdata = dbg_glu_drops_i;         // GLU write-queue drops (was overlay hex 3)
            6'd47: gs_rdata = dbg_doc_fdrop_i;         // DOC fetch drops (was overlay hex 6)
            // Audio sample CDC (hdl/displayport/audio/audio_sample_cdc.sv), 2026-11-16
            6'd48: gs_rdata = dbg_aud_i[7:0];          // mixed captures on the raw path, lo
            6'd49: gs_rdata = dbg_aud_i[15:8];         //   hi
            6'd50: gs_rdata = dbg_aud_i[23:16];        // mixed captures consumed at a strobe, lo
            6'd51: gs_rdata = dbg_aud_i[31:24];        //   hi
            6'd52: gs_rdata = dbg_aud_i[39:32];        // consumed |delta| > threshold, lo (selected path)
            6'd53: gs_rdata = dbg_aud_i[47:40];        //   hi
            6'd54: gs_rdata = dbg_aud_i[55:48];        // max consumed |delta|, high byte
            6'd55: gs_rdata = {4'b0, aud_ctl_r[3:2], dbg_aud_i[57:56]};   // {0, mb gain, clear, sel_safe}        // {6'b0, clear, sel_safe} as the module sees it; WRITE = control byte
            // keyboard injection (gs_kbd_inject): 56 WRITE = push a key, 57 WRITE 0x80 = flush; both READ = {full, offered, 0, count}
            6'd56, 6'd57: gs_rdata = kbd_stat_i;
            // slot-capture instrumentation (see the port comment): 58 = the selected byte, 59 = the index
            6'd58: gs_rdata = slotcap_byte_w;
            6'd59: gs_rdata = slotcap_idx_r;
            6'd60: gs_rdata = slotcap_cfg_r;        // M2B0 sample point {count mode, 0, count}; WRITE sets it
            default: gs_rdata = 8'h00;
        endcase
    end
    reg [3:0] ver_idx_r;             // REG_CORE_BUILD digit index
    reg [7:0] scratch1_r, scratch2_r, scratch3_r, scratch4_r;
    reg [31:0] sys_time_r;

    // Video control
    reg        video_enable_r;
    reg [7:0]  video_mode_r;      // TEXT,MIXED,PAGE2,HIRES,AN3,STORE80,COL80,ALTCHAR
    reg [3:0]  text_color_r;
    reg [3:0]  bg_color_r;
    reg [3:0]  border_color_r;
    reg [7:0]  video_flags_r;     // MONO,MONO_DHIRES,SHRG

    // Slot configuration
    reg [2:0]  slot_select_r;
    reg [7:0]  slot_card_r;
    reg        slot_wr_r;         // one-shot: latch card_r into slot_select_r
    reg        slot_reconfig_r;   // one-shot: re-run the slotmaker config sweep

    // Disk II drive volumes
    reg        vol_ready_r[2];
    reg        vol_mounted_r[2];
    reg        vol_readonly_r[2];
    reg [31:0] vol_size_r[2];
    reg        vol_ack_r[2];      // one-shot strobe

    // DDR3 debug read window
    reg [20:0] dbg_mem_addr_r;
    reg        dbg_mem_go_r;       // one-shot strobe to ddr3_debug_reader
    reg        dbg_mem_busy_d_r;   // busy edge detect for addr auto-inc
    assign dbg_mem_addr_o = dbg_mem_addr_r;
    assign dbg_mem_go_o   = dbg_mem_go_r;

    // ProDOS HDD volumes
    reg        hdd_ready_r[4];    // entries 2 and 3 used only with HDD_UNITS = 4
    reg        hdd_mounted_r[4];
    reg        hdd_readonly_r[4];
    reg [23:0] hdd_size_r[4];     // bits 23:16 written only with HDD_WIDE
    reg        hdd_ack_r[2];      // one-shot strobe, per channel
    reg        hdd_bank_r;        // CTL/SIZE writes go to units 2 and 3
    wire       hdd_bank_w = (HDD_UNITS == 4) & hdd_bank_r;
    // per-unit request and block number as plain vectors
    logic [3:0]  hdd_rd_w, hdd_wr_w;
    logic [23:0] hdd_lba_w;       // the card drives the same lba on every unit
    reg        hdd_sp_off_r;      // HDD0 CTL bit 7: card hides SmartPort
    assign hdd_smartport_en_o = !hdd_sp_off_r;

    // Apple II reset release
    reg        a2_rst_release_r;
    reg        a2_rst_assert_r;    // 0x2E bit 1: hold the Apple II in reset while set (socket arm sequence)
    reg        a2_rst_probe_r;     // 0x2E bit 2: while holding, let the line go for PROBE_WINDOW every
                                   //   PROBE_PERIOD and sample it: the moment the machine's own
                                   //   power-on reset stops pulling it low, stay released (por_done)
    reg        a2_rst_autoarm_r;   // 0x2E bit 3: on por_done, arm the GS socket in the same clock
    reg        a2_por_done_r;      // read 0x2E bit 5: machine's reset released by the probe

    // W5100 doorbell clear
    reg [3:0]  w5100_cmd_clr_r;

    // F18A GPU
    reg        gpu_trigger_r;
    reg        gpu_pause_r;
    reg [15:0] gpu_load_pc_r;
    reg [13:0] gpu_vaddr_r;
    reg [7:0]  gpu_vdata_r;
    reg        gpu_vwe_r;
    reg [5:0]  gpu_paddr_r;
    reg [11:0] gpu_pdata_r;
    reg        gpu_pwe_r;
    reg [13:0] gpu_raddr_r;
    reg [7:0]  gpu_rdata_r;
    reg        gpu_rwe_r;

    assign scratch_o = {scratch4_r, scratch3_r, scratch2_r, scratch1_r, scratch_r};

    // =========================================================================
    // System timer
    // =========================================================================
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) sys_time_r <= 32'd0;
        else        sys_time_r <= sys_time_r + 32'd1;
    end

    // =========================================================================
    // MCU ready detection — latches on first STATUS register read
    // =========================================================================
    reg mcu_ready_r;
    assign mcu_ready_o = mcu_ready_r;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n)
            mcu_ready_r <= 1'b0;
        else if (reg_rd_req && reg_idx == REG_STATUS)
            mcu_ready_r <= 1'b1;
    end

    // =========================================================================
    // Apple II reset hold/release policy (from bl616_spi_connector)
    // =========================================================================
    // Hold the Apple II in RESET from power-on so the ESP32 can bring up SD
    // storage before the autoboot slot scan runs. Release when:
    //   - the ESP32 writes A2_RST_RELEASE (0x2E) after its mounts complete, or
    //   - no ESP32 shows up on the link within RST_MCU_ALIVE_WAIT, or
    //   - the absolute backstop expires (ESP32 alive but never released).
    localparam RST_MCU_ALIVE_WAIT = CLOCK_SPEED_HZ * 3;   // MCU first link contact
    localparam RST_HOLD_BACKSTOP  = CLOCK_SPEED_HZ * 15;  // never hold forever
    localparam RST_CW = $clog2(RST_HOLD_BACKSTOP + 1);
    reg [RST_CW-1:0]  rst_hold_cnt_r;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n)
            rst_hold_cnt_r <= '0;
        else if (rst_hold_cnt_r < RST_HOLD_BACKSTOP[RST_CW-1:0])
            rst_hold_cnt_r <= rst_hold_cnt_r + 1'b1;
    end
    wire rst_mcu_absent_w = !mcu_ready_r &&
                            (rst_hold_cnt_r >= RST_MCU_ALIVE_WAIT[RST_CW-1:0]);
    // Any release is final: once the hold has dropped (MCU write, no-MCU
    // fallback, or backstop) it must never re-assert — the no-MCU fallback
    // used to un-release when the MCU's first STATUS read arrived later,
    // resetting a machine that had already booted (bench G32).
    reg rst_released_r;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n)
            rst_released_r <= 1'b0;
        else if (a2_rst_release_r || rst_mcu_absent_w ||
                 rst_hold_cnt_r >= RST_HOLD_BACKSTOP[RST_CW-1:0])
            rst_released_r <= 1'b1;
    end
    // The same fact, for the HDD card: once storage bring-up is over an
    // unmounted unit is a genuine "no device"; before that it is "not ready"
    // and the boot ROM waits for it instead of the machine being held in reset.
    assign storage_settled_o = rst_released_r;
    // --- POR probe -----------------------------------------------------------
    // The IIgs (ROM 01 bench, G31-G40) wedges if the socket is driven during
    // its own power-on reset, and again if it comes out of reset with no CPU
    // present for long. So: hold the slot reset from the card, probe the line
    // every ms with a short release, and the first time it floats high keep
    // it released and arm the socket at once (microseconds, not a timer).
    // Only meaningful once the storage-ready release (rst_released_r) is in.
    localparam PROBE_PERIOD = CLOCK_SPEED_HZ / 1000;        // 1 ms
    localparam PROBE_WINDOW = CLOCK_SPEED_HZ / 25000;       // 40 us
    reg [$clog2(PROBE_PERIOD+1)-1:0] probe_cnt_r;
    reg        probe_window_r;
    reg [1:0]  a2_reset_n_s;                                // sync
    wire       probe_active = a2_rst_probe_r & a2_rst_assert_r & rst_released_r & ~a2_por_done_r;
    wire       por_done_set = probe_active & probe_window_r &
                              (probe_cnt_r == PROBE_PERIOD - 1) & a2_reset_n_s[1];
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            probe_cnt_r    <= '0;
            probe_window_r <= 1'b0;
            a2_reset_n_s   <= 2'b00;
            a2_por_done_r  <= 1'b0;
        end else begin
            a2_reset_n_s <= {a2_reset_n_s[0], a2_reset_n_i};
            if (!probe_active) begin
                probe_cnt_r    <= '0;
                probe_window_r <= 1'b0;
            end else begin
                probe_cnt_r    <= (probe_cnt_r == PROBE_PERIOD - 1) ? '0 : probe_cnt_r + 1'b1;
                probe_window_r <= (probe_cnt_r >= PROBE_PERIOD - PROBE_WINDOW - 1) &&
                                  (probe_cnt_r != PROBE_PERIOD - 1);
            end
            if (por_done_set)
                a2_por_done_r <= 1'b1;
            else if (a2_rst_assert_set_w)
                a2_por_done_r <= 1'b0;                      // a new hold starts a new sequence
        end
    end

    assign a2bus_control_if.reset_hold =
        (a2_rst_assert_r & ~probe_window_r & ~a2_por_done_r) | !rst_released_r;
    assign a2bus_control_if.ready = 1'b1;

    // --- bring-up event log (window regs 32-39; hdl/esp32/a2_event_log.sv) ------
    // Timestamped edges of everything that touches the Apple II reset and the
    // GS socket enables, so a bench power-up can be reconstructed after the
    // fact (which lever pulsed /RES, when the core started, when the machine
    // let go). Codes: 1 slot /RESET fall, 2 rise, 3 socket /RES fall, 4 rise,
    // 5 our hold on, 6 off (probe windows excluded), 7 0x2E write (data =
    // value), 8 CTRL write (data = value), 9 por_done, 10 clock alive, 11 clock
    // lost, 12 storage/backstop release, 13 MCU ready, 14 core running, 15 core
    // reset, 16 trace trigger, 17 socket pins ours, 18 pins released, 19 probe
    // start, 20 hardware arm. Data (unless a register value) = context
    // {hold, released, por_done, alive, listen, arm, pins_ours, running}.
    reg [1:0] gs_res_n_s;
    reg a2_reset_n_d, gs_res_n_d, hold_core_d, alive_d, released_d, mcu_ready_d,
        running_d, enabled_d, trigd_d, probe_d, hwarm_d, por_done_d;
    wire hold_core_w = (a2_rst_assert_r & ~a2_por_done_r) | !rst_released_r;   // our hold, probe windows excluded
    wire running_w = gs_tele_i[6];      // socket status bit 6 (top synchronises gs_tele)
    wire enabled_w = gs_tele_i[5];      // socket status bit 5: pins are ours
    wire trigd_w   = gs_trace_i[46];    // trace trigger fired
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            gs_res_n_s <= 2'b11;
            {a2_reset_n_d, gs_res_n_d, hold_core_d, alive_d, released_d, mcu_ready_d,
             running_d, enabled_d, trigd_d, probe_d, hwarm_d, por_done_d} <= 12'b1100_0000_0000;
        end else begin
            gs_res_n_s   <= {gs_res_n_s[0], gs_res_n_i};
            a2_reset_n_d <= a2_reset_n_s[1];
            gs_res_n_d   <= gs_res_n_s[1];
            hold_core_d  <= hold_core_w;
            alive_d      <= a2_alive_f_r;
            released_d   <= rst_released_r;
            mcu_ready_d  <= mcu_ready_r;
            running_d    <= running_w;
            enabled_d    <= enabled_w;
            trigd_d      <= trigd_w;
            probe_d      <= probe_active;
            hwarm_d      <= gs_hw_arm_w;
            por_done_d   <= a2_por_done_r;
        end
    end
    wire [23:0] evt_w = {
        4'b0,
        gs_hw_arm_w & ~hwarm_d,             // 20 hardware arm
        probe_active & ~probe_d,            // 19 probe start
        ~enabled_w & enabled_d,             // 18 socket pins released
        enabled_w & ~enabled_d,             // 17 socket pins ours
        trigd_w & ~trigd_d,                 // 16 trace trigger
        ~running_w & running_d,             // 15 core reset
        running_w & ~running_d,             // 14 core running
        mcu_ready_r & ~mcu_ready_d,         // 13 MCU ready
        rst_released_r & ~released_d,       // 12 storage/backstop release
        ~a2_alive_f_r & alive_d,            // 11 clock lost
        a2_alive_f_r & ~alive_d,            // 10 clock alive
        a2_por_done_r & ~por_done_d,        //  9 por_done
        gs_ctrl_wr_w,                       //  8 CTRL write
        rst_reg_wr_w,                       //  7 0x2E write
        ~hold_core_w & hold_core_d,         //  6 our hold off
        hold_core_w & ~hold_core_d,         //  5 our hold on
        gs_res_n_s[1] & ~gs_res_n_d,        //  4 socket /RES rise
        ~gs_res_n_s[1] & gs_res_n_d,        //  3 socket /RES fall
        a2_reset_n_s[1] & ~a2_reset_n_d,    //  2 slot /RESET rise
        ~a2_reset_n_s[1] & a2_reset_n_d};   //  1 slot /RESET fall
    wire [7:0] evt_ctx_w = {a2bus_control_if.reset_hold, rst_released_r, a2_por_done_r, a2_alive_f_r,
                            gs_ctrl_o[2], gs_ctrl_o[0], enabled_w, running_w};
    generate if (EVT_LOG != 0) begin : gen_evt_log
        a2_event_log #(.DEPTH_LOG2(7)) i_evt_log (
            .clk(clk), .rst_n(rst_n), .clear_i(evt_clear_w), .ev_i(evt_w), .ctx_i(evt_ctx_w),
            .rst_wdata_i(reg_wdata), .ctrl_wdata_i(reg_wdata), .time_i(sys_time_r),
            .rd_idx_i(evt_idx_r), .rd_data_o(evt_rd_w), .wptr_o(evt_wptr_w), .full_o(evt_full_w)
        );
    end else begin : gen_no_evt_log
        assign evt_rd_w   = 48'd0;
        assign evt_wptr_w = 7'd0;
        assign evt_full_w = 1'b0;
    end endgenerate

    // =========================================================================
    // Memory Spaces — using Gowin BSRAM inference pattern
    // =========================================================================

    // Space 0: Test memory (64B, FF-based — kept tiny so it does not spend a
    // BSRAM; the device is close to its BSRAM limit). TEST_MEM=0 drops it.
    reg [7:0] mem0 [0:63];

    // Space 1: OSD text page, Apple II text page 1 layout: byte address
    // {A[9:0], aux} for Apple address $0400 + A, i.e. main and aux bytes of
    // each text address side by side, as the a2n20v2-Enhanced SDRAM page.
    // Kept byte-wide: 2048 x 8 is one SDPB x8 block (an x32 SDP primitive
    // would be split into two by Convert_SDP32_36_to_SDP16_18).
    // Port A: ESP32 XFER writes (write-only — XFER reads of SPACE 1 return
    // 0xFF because port B is dedicated to the page's consumer).
    reg [7:0] osd_vram [0:2047] /* synthesis syn_ramstyle = "block_ram" */;

    // Space 2 (text VRAM bank 1) is unimplemented — reads return 0xFF.

    // =========================================================================
    // Video Control Interface Outputs
    // =========================================================================
    assign video_control_if.enable = video_enable_r;
    assign video_control_if.TEXT_MODE = video_mode_r[0];
    assign video_control_if.MIXED_MODE = video_mode_r[1];
    assign video_control_if.PAGE2 = video_mode_r[2];
    assign video_control_if.HIRES_MODE = video_mode_r[3];
    assign video_control_if.AN3 = video_mode_r[4];
    assign video_control_if.STORE80 = video_mode_r[5];
    assign video_control_if.COL80 = video_mode_r[6];
    assign video_control_if.ALTCHAR = video_mode_r[7];
    assign video_control_if.TEXT_COLOR = text_color_r;
    assign video_control_if.BACKGROUND_COLOR = bg_color_r;
    assign video_control_if.BORDER_COLOR = border_color_r;
    assign video_control_if.MONOCHROME_MODE = video_flags_r[0];
    assign video_control_if.MONOCHROME_DHIRES_MODE = video_flags_r[1];
    assign video_control_if.SHRG_MODE = video_flags_r[2];

    // =========================================================================
    // Slotmaker Interface Outputs
    // =========================================================================
    assign slotmaker_config_if.slot = slot_select_r;
    assign slotmaker_config_if.card_i = slot_card_r;
    assign slotmaker_config_if.wr = slot_wr_r;
    assign slotmaker_config_if.reconfig = slot_reconfig_r;

    // =========================================================================
    // Drive Volume Interface Outputs
    // =========================================================================
    assign volumes[0].ready = vol_ready_r[0];
    assign volumes[0].mounted = vol_mounted_r[0];
    assign volumes[0].readonly = vol_readonly_r[0];
    assign volumes[0].size = vol_size_r[0];
    assign volumes[0].ack = vol_ack_r[0];

    assign volumes[1].ready = vol_ready_r[1];
    assign volumes[1].mounted = vol_mounted_r[1];
    assign volumes[1].readonly = vol_readonly_r[1];
    assign volumes[1].size = vol_size_r[1];
    assign volumes[1].ack = vol_ack_r[1];

    for (genvar gu = 0; gu < 4; gu++) begin : g_hdd_vol
        if (gu < HDD_UNITS) begin : g_have
            assign hdd_volumes[gu].ready    = hdd_ready_r[gu];
            assign hdd_volumes[gu].mounted  = hdd_mounted_r[gu];
            assign hdd_volumes[gu].readonly = hdd_readonly_r[gu];
            assign hdd_volumes[gu].size     = {8'b0, hdd_size_r[gu]};
            assign hdd_volumes[gu].ack      = hdd_ack_r[gu & 1];
            assign hdd_rd_w[gu] = hdd_volumes[gu].rd;
            assign hdd_wr_w[gu] = hdd_volumes[gu].wr;
        end else begin : g_none
            assign hdd_rd_w[gu] = 1'b0;
            assign hdd_wr_w[gu] = 1'b0;
        end
    end
    assign hdd_lba_w = hdd_volumes[0].lba[23:0];

    // =========================================================================
    // F18A GPU Interface Outputs
    // =========================================================================
    assign f18a_gpu_if.running = 1'b0;  // We don't run the GPU, just access its memory
    assign f18a_gpu_if.pause_ack = 1'b1;
    assign f18a_gpu_if.vwe = gpu_vwe_r;
    assign f18a_gpu_if.vaddr = gpu_vaddr_r;
    assign f18a_gpu_if.vdout = gpu_vdata_r;
    assign f18a_gpu_if.pwe = gpu_pwe_r;
    assign f18a_gpu_if.paddr = gpu_paddr_r;
    assign f18a_gpu_if.pdout = gpu_pdata_r;
    assign f18a_gpu_if.rwe = gpu_rwe_r;
    assign f18a_gpu_if.raddr = gpu_raddr_r;
    assign f18a_gpu_if.gstatus = 7'b0;

    // =========================================================================
    // System status byte
    // =========================================================================
    wire vol_pending_w = volumes[0].rd | volumes[0].wr | volumes[1].rd | volumes[1].wr;
    wire hdd_pending_w = (|hdd_rd_w) | (|hdd_wr_w);

    // Numbered HDD requests (parameter HDD_ACK_TAG)
    wire [2:0] hdd_tag_w;
    wire       hdd_ack_ok_w;
    if (HDD_ACK_TAG) begin : g_hdd_tag
        // ack_wr_i is tied high: the register write below is the qualifier
        hdd_ack_gate u_hdd_ack_gate (
            .clk(clk), .rst_n(rst_n),
            .pending_i(hdd_pending_w),
            .ack_wr_i(1'b1), .ack_data_i(reg_wdata),
            .tag_o(hdd_tag_w), .ack_o(hdd_ack_ok_w)
        );
    end else begin : g_no_hdd_tag
        assign hdd_tag_w    = 3'b0;
        assign hdd_ack_ok_w = 1'b1;
    end
    // Apple II alive = slot PHI1 running. sleep_o drops out between edges only
    // if the clock stops for >1 us, so a short filter makes a clean level:
    // alive after ~100 us of clock, dead as soon as sleep is reported.
    reg [12:0] alive_cnt_r;
    reg        a2_alive_f_r;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            alive_cnt_r  <= '0;
            a2_alive_f_r <= 1'b0;
        end else if (!a2_alive_i) begin
            alive_cnt_r  <= '0;
            a2_alive_f_r <= 1'b0;
        end else if (&alive_cnt_r) begin
            a2_alive_f_r <= 1'b1;
        end else begin
            alive_cnt_r  <= alive_cnt_r + 1'b1;
        end
    end

    wire [7:0] status_w = {
        a2_alive_f_r,               // [7] Apple II alive (slot PHI1 running)
        pad_typ_i != 2'd0,          // [6] HID device present
        |w5100_cmd_pending,         // [5] W5100 doorbell pending
        hdd_pending_w,              // [4] HDD request pending
        vol_pending_w,              // [3] floppy request pending
        a2_reset_n_i,               // [2] Apple II RESET line (1 = running)
        ddr3_ready_i,               // [1] DDR3 calibration complete
        1'b1                        // [0] ready
    };

    // =========================================================================
    // Register Read Multiplexer
    // =========================================================================
    always @* begin
        case (reg_idx)
            // System registers
            REG_DEVICE_ID0:   reg_rdata = DEVICE_ID0;
            REG_DEVICE_ID1:   reg_rdata = DEVICE_ID1;
            REG_DEVICE_ID2:   reg_rdata = DEVICE_ID2;
            REG_DEVICE_ID3:   reg_rdata = DEVICE_ID3;
            REG_PROTO_VER:    reg_rdata = PROTO_VER;
            REG_CAPABILITIES: reg_rdata = CAP0;
            REG_SCRATCH:      reg_rdata = scratch_r;
            REG_GS_SEL:       reg_rdata = {2'b0, gs_sel_r};
            REG_GS_DATA:      reg_rdata = gs_rdata;
            REG_CORE_BUILD:   reg_rdata = VERSION_STR[8*(13-ver_idx_r) +: 8];
            REG_STATUS:       reg_rdata = status_w;
            REG_SYSTIME_0:    reg_rdata = sys_time_r[7:0];
            REG_SYSTIME_1:    reg_rdata = sys_time_r[15:8];
            REG_SYSTIME_2:    reg_rdata = sys_time_r[23:16];
            REG_SYSTIME_3:    reg_rdata = sys_time_r[31:24];
            REG_SCRATCH1:     reg_rdata = scratch1_r;
            REG_SCRATCH2:     reg_rdata = scratch2_r;
            REG_SCRATCH3:     reg_rdata = scratch3_r;
            REG_SCRATCH4:     reg_rdata = scratch4_r;

            // Video control
            REG_VIDEO_ENABLE: reg_rdata = {7'b0, video_enable_r};
            REG_VIDEO_MODE:   reg_rdata = video_mode_r;
            REG_TEXT_COLOR:   reg_rdata = {4'b0, text_color_r};
            REG_BG_COLOR:     reg_rdata = {4'b0, bg_color_r};
            REG_BORDER_COLOR: reg_rdata = {4'b0, border_color_r};
            REG_VIDEO_FLAGS:  reg_rdata = video_flags_r;

            // USB HID readback
            REG_PAD_STATUS:   reg_rdata = {pad_report_cnt_i, 1'b0, pad_connerr_i, pad_typ_i};
            REG_PAD_BTNS0:    reg_rdata = pad_btns0_i;
            REG_PAD_BTNS1:    reg_rdata = pad_btns1_i;
            REG_KEY_MOD:      reg_rdata = key_mod_i;
            REG_KEY_0:        reg_rdata = key0_i;
            REG_KEY_1:        reg_rdata = key1_i;

            // DDR3 debug read window
            REG_DBG_MEM_A0:   reg_rdata = dbg_mem_addr_r[7:0];
            REG_DBG_MEM_A1:   reg_rdata = dbg_mem_addr_r[15:8];
            REG_DBG_MEM_A2:   reg_rdata = {3'b0, dbg_mem_addr_r[20:16]};
            REG_DBG_MEM_GO:   reg_rdata = {7'b0, dbg_mem_busy_i};
            REG_DBG_MEM_D0:   reg_rdata = dbg_mem_data_i[7:0];
            REG_DBG_MEM_D1:   reg_rdata = dbg_mem_data_i[15:8];
            REG_DBG_MEM_D2:   reg_rdata = dbg_mem_data_i[23:16];
            REG_DBG_MEM_D3:   reg_rdata = dbg_mem_data_i[31:24];

            // Video-pipeline debug readback
            REG_DBG_VIDEO_SS:   reg_rdata = dbg_video_ss_i;
            REG_DBG_C029_CNT:   reg_rdata = dbg_c029_cnt_i;
            REG_DBG_C029_LAST:  reg_rdata = dbg_c029_last_i;
            REG_DBG_VGC_HSYNC:  reg_rdata = dbg_vgc_hsync_i;
            REG_DBG_SHADOW_DROP:reg_rdata = dbg_shadow_drop_i;
            REG_DBG_FB_FLAGS:   reg_rdata = dbg_fb_flags_i;
            REG_DBG_RESP_OVFL:  reg_rdata = dbg_resp_ovfl_i;
            REG_DBG_SHADOW_RD:  reg_rdata = dbg_shadow_rd_i;
            REG_DBG_VGC_STARVED: reg_rdata = dbg_vgc_starved_i;
            REG_DBG_USB_LINE:   reg_rdata = dbg_usb_line_i;
            REG_DBG_USB_PC:     reg_rdata = dbg_usb_pc_i;
            REG_DBG_USB_VID_L:  reg_rdata = dbg_usb_desc_i[7:0];
            REG_DBG_USB_VID_H:  reg_rdata = dbg_usb_desc_i[15:8];
            REG_DBG_USB_PID_L:  reg_rdata = dbg_usb_desc_i[23:16];
            REG_DBG_USB_PID_H:  reg_rdata = dbg_usb_desc_i[31:24];
            REG_DBG_USB_CLASS:  reg_rdata = dbg_usb_desc_i[39:32];
            REG_DBG_USB_SUBCL:  reg_rdata = dbg_usb_desc_i[47:40];
            REG_DBG_USB_FLAGS:  reg_rdata = dbg_usb_flags_i;
            REG_DBG_USB_TXNS:   reg_rdata = dbg_usb_cnt_start_i;
            REG_DBG_USB_DATA:   reg_rdata = dbg_usb_cnt_rdy_i;
            REG_DBG_DDR3_RETRY: reg_rdata = dbg_ddr3_retry_i;
            REG_DBG_DDR3_SEQ:   reg_rdata = dbg_ddr3_seq_i;

            // DP link debug readback
            REG_DBG_DP_RATE:    reg_rdata = dbg_dp_caps_i[15:8];
            REG_DBG_DP_LANES:   reg_rdata = dbg_dp_caps_i[7:0];
            REG_DBG_DP_STATUS:  reg_rdata = dbg_dp_status_i;
            REG_DBG_DP_SERDES:  reg_rdata = dbg_dp_serdes_i;

            // ProDOS HDD compact bank
REG_HDD0_REQ_CTL: reg_rdata = {2'b0, hdd_tag_w, hdd_rd_w[2] | hdd_wr_w[2],
                                           hdd_wr_w[0] | hdd_wr_w[2], hdd_rd_w[0] | hdd_rd_w[2]};
            REG_HDD0_LBA_L:   reg_rdata = hdd_lba_w[7:0];
            REG_HDD0_LBA_H:   reg_rdata = hdd_lba_w[15:8];
            REG_HDD0_ACK:     reg_rdata = HDD_WIDE ? hdd_lba_w[23:16] : 8'h00;
            REG_HDD1_REQ_CTL: reg_rdata = {2'b0, hdd_tag_w, hdd_rd_w[3] | hdd_wr_w[3],
                                           hdd_wr_w[1] | hdd_wr_w[3], hdd_rd_w[1] | hdd_rd_w[3]};
            REG_HDD1_LBA_L:   reg_rdata = hdd_lba_w[7:0];
            REG_HDD1_LBA_H:   reg_rdata = hdd_lba_w[15:8];
            REG_HDD1_ACK:     reg_rdata = HDD_WIDE ? hdd_lba_w[23:16] : 8'h00;

            REG_DBG_POWER:      reg_rdata = {1'b1, 3'b000, a2_reset_n_i, a2_alive_f_r, bus_pwr_raw_i, bus_pwr_i};
            REG_A2_RST_RELEASE: reg_rdata = {1'b0, a2_rst_arm_early_r, a2_por_done_r, a2bus_control_if.reset_hold, a2_rst_autoarm_r, a2_rst_probe_r, a2_rst_assert_r, a2_rst_release_r};

            // Slot configuration
            REG_SLOT_SELECT:  reg_rdata = {5'b0, slot_select_r};
            REG_SLOT_CARD:    reg_rdata = slot_card_r;
            REG_SLOT_STATUS:  reg_rdata = slotmaker_config_if.card_o;
            REG_SLOT_RECONFIG:reg_rdata = {7'b0, slot_reconfig_r};

            // Drive 0
            REG_VOL0_READY:   reg_rdata = {7'b0, vol_ready_r[0]};
            REG_VOL0_ACTIVE:  reg_rdata = {7'b0, volumes[0].active};
            REG_VOL0_MOUNTED: reg_rdata = {7'b0, vol_mounted_r[0]};
            REG_VOL0_READONLY:reg_rdata = {7'b0, vol_readonly_r[0]};
            REG_VOL0_SIZE_0:  reg_rdata = vol_size_r[0][7:0];
            REG_VOL0_SIZE_1:  reg_rdata = vol_size_r[0][15:8];
            REG_VOL0_SIZE_2:  reg_rdata = vol_size_r[0][23:16];
            REG_VOL0_SIZE_3:  reg_rdata = vol_size_r[0][31:24];
            REG_VOL0_LBA_0:   reg_rdata = volumes[0].lba[7:0];
            REG_VOL0_LBA_1:   reg_rdata = volumes[0].lba[15:8];
            REG_VOL0_LBA_2:   reg_rdata = volumes[0].lba[23:16];
            REG_VOL0_LBA_3:   reg_rdata = volumes[0].lba[31:24];
            REG_VOL0_BLK_CNT: reg_rdata = {2'b0, volumes[0].blk_cnt};
            REG_VOL0_CMD:     reg_rdata = {6'b0, volumes[0].wr, volumes[0].rd};
            REG_VOL0_ACK:     reg_rdata = 8'h00;

            // Drive 1
            REG_VOL1_READY:   reg_rdata = {7'b0, vol_ready_r[1]};
            REG_VOL1_ACTIVE:  reg_rdata = {7'b0, volumes[1].active};
            REG_VOL1_MOUNTED: reg_rdata = {7'b0, vol_mounted_r[1]};
            REG_VOL1_READONLY:reg_rdata = {7'b0, vol_readonly_r[1]};
            REG_VOL1_SIZE_0:  reg_rdata = vol_size_r[1][7:0];
            REG_VOL1_SIZE_1:  reg_rdata = vol_size_r[1][15:8];
            REG_VOL1_SIZE_2:  reg_rdata = vol_size_r[1][23:16];
            REG_VOL1_SIZE_3:  reg_rdata = vol_size_r[1][31:24];
            REG_VOL1_LBA_0:   reg_rdata = volumes[1].lba[7:0];
            REG_VOL1_LBA_1:   reg_rdata = volumes[1].lba[15:8];
            REG_VOL1_LBA_2:   reg_rdata = volumes[1].lba[23:16];
            REG_VOL1_LBA_3:   reg_rdata = volumes[1].lba[31:24];
            REG_VOL1_BLK_CNT: reg_rdata = {2'b0, volumes[1].blk_cnt};
            REG_VOL1_CMD:     reg_rdata = {6'b0, volumes[1].wr, volumes[1].rd};
            REG_VOL1_ACK:     reg_rdata = 8'h00;

            // F18A GPU
            REG_GPU_CONTROL:  reg_rdata = {6'b0, gpu_pause_r, gpu_trigger_r};
            REG_GPU_STATUS:   reg_rdata = {6'b0, f18a_gpu_if.pause_ack, f18a_gpu_if.running};
            REG_GPU_PC_L:     reg_rdata = gpu_load_pc_r[7:0];
            REG_GPU_PC_H:     reg_rdata = gpu_load_pc_r[15:8];
            REG_GPU_VADDR_L:  reg_rdata = gpu_vaddr_r[7:0];
            REG_GPU_VADDR_H:  reg_rdata = {2'b0, gpu_vaddr_r[13:8]};
            REG_GPU_VDATA:    reg_rdata = f18a_gpu_if.vdin;
            REG_GPU_PADDR:    reg_rdata = {2'b0, gpu_paddr_r};
            REG_GPU_PDATA_L:  reg_rdata = gpu_pdata_r[7:0];
            REG_GPU_PDATA_H:  reg_rdata = {4'b0, gpu_pdata_r[11:8]};
            REG_GPU_RADDR_L:  reg_rdata = gpu_raddr_r[7:0];
            REG_GPU_RADDR_H:  reg_rdata = {2'b0, gpu_raddr_r[13:8]};
            REG_GPU_RDATA:    reg_rdata = f18a_gpu_if.rdin;
            REG_GPU_SCANLINE: reg_rdata = f18a_gpu_if.scanline;
            REG_GPU_BLANK:    reg_rdata = {7'b0, f18a_gpu_if.blank};
            REG_GPU_GSTATUS:  reg_rdata = {1'b0, f18a_gpu_if.gstatus};

            // Uthernet2
            REG_U2_DOORBELL:  reg_rdata = {4'b0, w5100_cmd_pending};

            default: reg_rdata = 8'hFF;
        endcase
    end

    // =========================================================================
    // Register Write Logic
    // =========================================================================
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            scratch_r <= 8'h00;
            ver_idx_r <= 4'd0;
            scratch1_r <= 8'h00;
            scratch2_r <= 8'h00;
            scratch3_r <= 8'h00;
            scratch4_r <= 8'h00;
            gs_sel_r <= 6'd0;
            evt_idx_r <= 7'd0;
            gs_trace_idx_r <= 6'd0;
            gs_trig_addr_r <= 24'd0;
            gs_ctrl_r <= 8'h00;
            gs_out_extra_r <= 4'd0;   // issue delay = 1 + this clks after the fall. 0 since 2026-12-05 (the accelerator's fast mode:
                                      // the dashes' fix, A/B/A/B on the board; a native step and gs_socket_ctl clamp it to 1 = the
                                      // issue point of every build before 2026-12-04)
            gs_hold_tap_r <= 5'd0;
            video_enable_r <= 1'b0;
            video_mode_r <= 8'b00010001;  // TEXT_MODE=1, AN3=1
            text_color_r <= 4'd15;
            bg_color_r <= 4'd2;
            border_color_r <= 4'd2;
            video_flags_r <= 8'h00;
            slot_select_r <= 3'd0;
            slot_card_r <= 8'h00;
            slot_wr_r <= 1'b0;
            slot_reconfig_r <= 1'b0;
            vol_ready_r[0] <= 1'b0;
            vol_ready_r[1] <= 1'b0;
            vol_mounted_r[0] <= 1'b0;
            vol_mounted_r[1] <= 1'b0;
            vol_readonly_r[0] <= 1'b0;
            vol_readonly_r[1] <= 1'b0;
            vol_size_r[0] <= 32'h0;
            vol_size_r[1] <= 32'h0;
            vol_ack_r[0] <= 1'b0;
            vol_ack_r[1] <= 1'b0;
            for (int hu = 0; hu < 4; hu++) begin
                hdd_ready_r[hu]    <= 1'b0;
                hdd_mounted_r[hu]  <= 1'b0;
                hdd_readonly_r[hu] <= 1'b0;
                hdd_size_r[hu]     <= 24'h0;
            end
            hdd_sp_off_r  <= 1'b0;
            hdd_bank_r    <= 1'b0;
            hdd_ack_r[0] <= 1'b0;
            hdd_ack_r[1] <= 1'b0;
            a2_rst_release_r <= 1'b0;
            a2_rst_assert_r  <= 1'b0;
            a2_rst_probe_r   <= 1'b0;
            a2_rst_autoarm_r <= 1'b0;
            a2_rst_arm_early_r <= 1'b0;
            w5100_cmd_clr_r <= 4'b0;
            gpu_trigger_r <= 1'b0;
            gpu_pause_r <= 1'b0;
            gpu_load_pc_r <= 16'h0;
            gpu_vaddr_r <= 14'h0;
            gpu_vdata_r <= 8'h0;
            gpu_vwe_r <= 1'b0;
            gpu_paddr_r <= 6'h0;
            gpu_pdata_r <= 12'h0;
            gpu_pwe_r <= 1'b0;
            gpu_raddr_r <= 14'h0;
            gpu_rdata_r <= 8'h0;
            gpu_rwe_r <= 1'b0;
            dbg_mem_addr_r <= 21'h0;
            dbg_mem_go_r <= 1'b0;
            dbg_mem_busy_d_r <= 1'b0;
            ddr3_reinit_tgl_o <= 1'b0;
        end else begin
            // Clear one-shot registers
            slot_wr_r <= 1'b0;
            slot_reconfig_r <= 1'b0;
            dbg_mem_go_r <= 1'b0;

            // DDR3 debug window: auto-increment the address when a read
            // completes (busy falling edge) so streaming needs no re-address
            dbg_mem_busy_d_r <= dbg_mem_busy_i;
            if (dbg_mem_busy_d_r && !dbg_mem_busy_i)
                dbg_mem_addr_r <= dbg_mem_addr_r + 21'd1;
            vol_ack_r[0] <= 1'b0;
            vol_ack_r[1] <= 1'b0;
            hdd_ack_r[0] <= 1'b0;
            hdd_ack_r[1] <= 1'b0;
            w5100_cmd_clr_r <= 4'b0;
            gpu_vwe_r <= 1'b0;
            gpu_pwe_r <= 1'b0;
            gpu_rwe_r <= 1'b0;

            if (reg_wr_req) begin
                case (reg_idx)
                    REG_SCRATCH:      scratch_r <= reg_wdata;
                    REG_CORE_BUILD:   ver_idx_r <= reg_wdata[3:0];
                    REG_DDR3_REINIT:  ddr3_reinit_tgl_o <= ~ddr3_reinit_tgl_o;
                    REG_SCRATCH1:     scratch1_r <= reg_wdata;
                    REG_SCRATCH2:     scratch2_r <= reg_wdata;
                    REG_SCRATCH3:     scratch3_r <= reg_wdata;
                    REG_SCRATCH4:     scratch4_r <= reg_wdata;
                    REG_GS_SEL:       gs_sel_r <= reg_wdata[5:0];
                    REG_GS_DATA: begin
                        case (gs_sel_r)
                            6'd0: gs_ctrl_r      <= reg_wdata;
                            6'd2: gs_out_extra_r <= reg_wdata[3:0];
                            6'd3: gs_hold_tap_r  <= reg_wdata[4:0];
                            6'd23: gs_trace_idx_r <= reg_wdata[5:0];
                            6'd29: gs_trig_addr_r[7:0]   <= reg_wdata;
                            6'd30: gs_trig_addr_r[15:8]  <= reg_wdata;
                            6'd31: gs_trig_addr_r[23:16] <= reg_wdata;
                            6'd33: evt_idx_r <= reg_wdata[6:0];
                            default: ;
                        endcase
                    end

                    REG_VIDEO_ENABLE: video_enable_r <= reg_wdata[0];
                    REG_VIDEO_MODE:   video_mode_r <= reg_wdata;
                    REG_TEXT_COLOR:   text_color_r <= reg_wdata[3:0];
                    REG_BG_COLOR:     bg_color_r <= reg_wdata[3:0];
                    REG_BORDER_COLOR: border_color_r <= reg_wdata[3:0];
                    REG_VIDEO_FLAGS:  video_flags_r <= reg_wdata;

                    // HDD compact bank. hu_* = the unit a channel's CTL/SIZE
                    // writes land in (hdd_bank_r picks units 2 and 3).
                    REG_HDD0_REQ_CTL: begin
                        hdd_ready_r[{hdd_bank_w, 1'b0}]    <= reg_wdata[0];
                        hdd_mounted_r[{hdd_bank_w, 1'b0}]  <= reg_wdata[1];
                        hdd_readonly_r[{hdd_bank_w, 1'b0}] <= reg_wdata[2];
                        if (!hdd_bank_w)
                            hdd_sp_off_r <= reg_wdata[7];
                    end
                    REG_HDD0_LBA_L:   hdd_size_r[{hdd_bank_w, 1'b0}][7:0]  <= reg_wdata;
                    REG_HDD0_LBA_H:   hdd_size_r[{hdd_bank_w, 1'b0}][15:8] <= reg_wdata;
                    REG_HDD0_ACK: begin
                        if (HDD_WIDE && reg_wdata[7])
                            hdd_size_r[{hdd_bank_w, 1'b0}][22:16] <= reg_wdata[6:0];
                        else if (HDD_UNITS == 4 && reg_wdata[6])
                            hdd_bank_r <= reg_wdata[0];
                        else
                            hdd_ack_r[0] <= hdd_ack_ok_w;
                    end
                    REG_HDD1_REQ_CTL: begin
                        hdd_ready_r[{hdd_bank_w, 1'b1}]    <= reg_wdata[0];
                        hdd_mounted_r[{hdd_bank_w, 1'b1}]  <= reg_wdata[1];
                        hdd_readonly_r[{hdd_bank_w, 1'b1}] <= reg_wdata[2];
                    end
                    REG_HDD1_LBA_L:   hdd_size_r[{hdd_bank_w, 1'b1}][7:0]  <= reg_wdata;
                    REG_HDD1_LBA_H:   hdd_size_r[{hdd_bank_w, 1'b1}][15:8] <= reg_wdata;
                    REG_HDD1_ACK: begin
                        if (HDD_WIDE && reg_wdata[7])
                            hdd_size_r[{hdd_bank_w, 1'b1}][22:16] <= reg_wdata[6:0];
                        else if (HDD_UNITS == 4 && reg_wdata[6])
                            hdd_bank_r <= reg_wdata[0];
                        else
                            hdd_ack_r[1] <= hdd_ack_ok_w;
                    end

                    REG_A2_RST_RELEASE: begin
                        a2_rst_release_r <= reg_wdata[0];
                        a2_rst_assert_r  <= reg_wdata[1];
                        a2_rst_probe_r   <= reg_wdata[2];
                        a2_rst_autoarm_r <= reg_wdata[3];
                        a2_rst_arm_early_r <= reg_wdata[4];
                    end

                    REG_SLOT_SELECT:  slot_select_r <= reg_wdata[2:0];
                    REG_SLOT_CARD: begin
                        slot_card_r <= reg_wdata;
                        slot_wr_r <= 1'b1;   // latch into the slot table now
                    end
                    REG_SLOT_RECONFIG:slot_reconfig_r <= reg_wdata[0];

                    REG_DBG_MEM_A0:   dbg_mem_addr_r[7:0]   <= reg_wdata;
                    REG_DBG_MEM_A1:   dbg_mem_addr_r[15:8]  <= reg_wdata;
                    REG_DBG_MEM_A2:   dbg_mem_addr_r[20:16] <= reg_wdata[4:0];
                    REG_DBG_MEM_GO:   dbg_mem_go_r <= 1'b1;

                    REG_VOL0_READY:   vol_ready_r[0] <= reg_wdata[0];
                    REG_VOL0_MOUNTED: vol_mounted_r[0] <= reg_wdata[0];
                    REG_VOL0_READONLY:vol_readonly_r[0] <= reg_wdata[0];
                    REG_VOL0_SIZE_0:  vol_size_r[0][7:0] <= reg_wdata;
                    REG_VOL0_SIZE_1:  vol_size_r[0][15:8] <= reg_wdata;
                    REG_VOL0_SIZE_2:  vol_size_r[0][23:16] <= reg_wdata;
                    REG_VOL0_SIZE_3:  vol_size_r[0][31:24] <= reg_wdata;
                    REG_VOL0_ACK:     vol_ack_r[0] <= 1'b1;   // one-shot strobe

                    REG_VOL1_READY:   vol_ready_r[1] <= reg_wdata[0];
                    REG_VOL1_MOUNTED: vol_mounted_r[1] <= reg_wdata[0];
                    REG_VOL1_READONLY:vol_readonly_r[1] <= reg_wdata[0];
                    REG_VOL1_SIZE_0:  vol_size_r[1][7:0] <= reg_wdata;
                    REG_VOL1_SIZE_1:  vol_size_r[1][15:8] <= reg_wdata;
                    REG_VOL1_SIZE_2:  vol_size_r[1][23:16] <= reg_wdata;
                    REG_VOL1_SIZE_3:  vol_size_r[1][31:24] <= reg_wdata;
                    REG_VOL1_ACK:     vol_ack_r[1] <= 1'b1;   // one-shot strobe

                    REG_U2_DOORBELL:  w5100_cmd_clr_r <= reg_wdata[3:0];

                    REG_GPU_CONTROL: begin
                        gpu_trigger_r <= reg_wdata[0];
                        gpu_pause_r <= reg_wdata[1];
                    end
                    REG_GPU_PC_L:     gpu_load_pc_r[7:0] <= reg_wdata;
                    REG_GPU_PC_H:     gpu_load_pc_r[15:8] <= reg_wdata;
                    REG_GPU_VADDR_L:  gpu_vaddr_r[7:0] <= reg_wdata;
                    REG_GPU_VADDR_H:  gpu_vaddr_r[13:8] <= reg_wdata[5:0];
                    REG_GPU_VDATA: begin
                        gpu_vdata_r <= reg_wdata;
                        gpu_vwe_r <= 1'b1;
                    end
                    REG_GPU_PADDR:    gpu_paddr_r <= reg_wdata[5:0];
                    REG_GPU_PDATA_L:  gpu_pdata_r[7:0] <= reg_wdata;
                    REG_GPU_PDATA_H: begin
                        gpu_pdata_r[11:8] <= reg_wdata[3:0];
                        gpu_pwe_r <= 1'b1;
                    end
                    REG_GPU_RADDR_L:  gpu_raddr_r[7:0] <= reg_wdata;
                    REG_GPU_RADDR_H:  gpu_raddr_r[13:8] <= reg_wdata[5:0];
                    REG_GPU_RDATA: begin
                        gpu_rdata_r <= reg_wdata;
                        gpu_rwe_r <= 1'b1;
                    end

                    default: ;
                endcase
            end
        end
    end

    // =========================================================================
    // W5100 (SPACE 3) host link — the card holds the memory (port B).
    // Registered read on the card side: address presented at T, rdata valid
    // during T+1, sampled by the output mux at the end of T+1 (same latency
    // as the BSRAM spaces).
    // =========================================================================
    assign w5100_host_wr    = mem_wr_en && (mem_space == SPACE_W5100);
    assign w5100_host_wdata = mem_wr_data;
    assign w5100_host_addr  = w5100_host_wr ? mem_wr_addr[15:0] : mem_rd_addr[15:0];
    assign w5100_cmd_clr    = w5100_cmd_clr_r;
    wire        xfer_start_w, xfer_start_rd_w;
    wire [2:0]  xfer_start_space_w;
    wire [15:0] xfer_start_addr_w;
    assign w5100_host_rd_start      = xfer_start_w && xfer_start_rd_w && (xfer_start_space_w == SPACE_W5100);
    assign w5100_host_rd_start_addr = xfer_start_addr_w;
    assign w5100_host_rd_sel        = (mem_rd_space == SPACE_W5100);

    // =========================================================================
    // Disk II track buffers (SPACE 4) — 16KB as 4 byte lanes x 4096 words.
    // Port A: ESP32 XFER byte access. Port B: DiskII card 32-bit access with
    // byte enables (word address, drive select at addr bit 11).
    // NORMAL write mode (q holds during a write): Gowin DPB does not support
    // read-before-write, and neither port needs the read value while writing.
    // =========================================================================
    reg [7:0] disk_esp_q [4];
    reg [7:0] disk_card_q [4];

    // One address per physical port: the ESP32 side muxes its write/read
    // address by direction (XFER is half-duplex, so a write and a read never
    // land in the same cycle). Using separate write/read addresses inside one
    // port would need a third address port and forces the array into LUTs.
    wire disk_esp_wr_w = mem_wr_en && (mem_space == SPACE_DISK);
    wire [11:0] disk_esp_addr_w = disk_esp_wr_w ? mem_wr_addr[13:2] : mem_rd_addr[13:2];

    genvar dl;
    generate
        for (dl = 0; dl < 4; dl = dl + 1) begin : disk_lane
            reg [7:0] lane_mem [0:4095] /* synthesis syn_ramstyle = "block_ram" */;

            always @(posedge clk) begin : port_esp
                if (disk_esp_wr_w && (mem_wr_addr[1:0] == dl[1:0]))
                    lane_mem[disk_esp_addr_w] <= mem_wr_data;
                else
                    disk_esp_q[dl] <= lane_mem[disk_esp_addr_w];
            end

            always @(posedge clk) begin : port_card
                if (disk_ram_if.wr && disk_ram_if.byte_en[dl])
                    lane_mem[disk_ram_if.addr[11:0]] <= disk_ram_if.data[dl*8 +: 8];
                else
                    disk_card_q[dl] <= lane_mem[disk_ram_if.addr[11:0]];
            end
        end
    endgenerate

    assign disk_ram_if.q = {disk_card_q[3], disk_card_q[2], disk_card_q[1], disk_card_q[0]};
    assign disk_ram_if.available = 1'b1;
    reg disk_ram_ready_r;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) disk_ram_ready_r <= 1'b0;
        else        disk_ram_ready_r <= disk_ram_if.rd | disk_ram_if.wr;
    end
    assign disk_ram_if.ready = disk_ram_ready_r;

    // =========================================================================
    // HDD block buffers (SPACE 5) — 1KB as a single 32-bit BSRAM (512 words
    // declared for a natural BSRAM shape; the low 256 = 2 units x 128 words
    // are used). The HDD card is a pure 32-bit port (its byte_en is
    // hardwired to 4'b1111), so no byte lanes are needed. The ESP32's byte
    // writes are accumulated into words — SPACE 5 writes must be sequential
    // and 4-byte aligned, which the 512-byte block streams are.
    // =========================================================================
    reg [31:0] hdd_mem [0:511] /* synthesis syn_ramstyle = "block_ram" */;
    reg [23:0] hdd_acc_r;
    reg [31:0] hdd_esp_q32;
    reg [31:0] hdd_card_q32;

    wire hdd_esp_wr_w = mem_wr_en && (mem_space == SPACE_HDD);
    wire hdd_esp_word_wr_w = hdd_esp_wr_w && (mem_wr_addr[1:0] == 2'd3);
    wire [8:0] hdd_esp_addr_w = hdd_esp_wr_w ? {1'b0, mem_wr_addr[9:2]}
                                             : {1'b0, mem_rd_addr[9:2]};

    always @(posedge clk) begin
        if (hdd_esp_wr_w && mem_wr_addr[1:0] != 2'd3)
            hdd_acc_r[mem_wr_addr[1:0]*8 +: 8] <= mem_wr_data;
    end

    always @(posedge clk) begin : hdd_port_esp
        if (hdd_esp_word_wr_w)
            hdd_mem[hdd_esp_addr_w] <= {mem_wr_data, hdd_acc_r};
        else
            hdd_esp_q32 <= hdd_mem[hdd_esp_addr_w];
    end

    always @(posedge clk) begin : hdd_port_card
        if (hdd_ram_if.wr)
            hdd_mem[{1'b0, hdd_ram_if.addr[7:0]}] <= hdd_ram_if.data;
        else
            hdd_card_q32 <= hdd_mem[{1'b0, hdd_ram_if.addr[7:0]}];
    end

    assign hdd_ram_if.q = hdd_card_q32;
    assign hdd_ram_if.available = 1'b1;
    reg hdd_ram_ready_r;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) hdd_ram_ready_r <= 1'b0;
        else        hdd_ram_ready_r <= hdd_ram_if.rd | hdd_ram_if.wr;
    end
    assign hdd_ram_if.ready = hdd_ram_ready_r;

    // =========================================================================
    // Memory Write Logic — separate always blocks for BRAM inference
    // =========================================================================
    wire mem0_wr_en = mem_wr_en && (mem_space == SPACE_TEST);
    wire osd_wr_en  = mem_wr_en && (mem_space == SPACE_OSD);

    generate if (TEST_MEM) begin : g_mem0_wr
        always @(posedge clk) begin
            if (mem0_wr_en)
                mem0[mem_wr_addr[5:0]] <= mem_wr_data;
        end
    end endgenerate

    // OSD text page port A: ESP32 writes only (reads come back 0xFF; port B
    // belongs to the page's consumer)
    always @(posedge clk) begin
        if (osd_wr_en)
            osd_vram[mem_wr_addr[10:0]] <= mem_wr_data;
    end

    // OSD text page port B: registered read for its consumer
    reg [7:0] osd_rd_r;
    generate if (OSD_RD_PIPE != 0) begin : g_osd_rd_pipe
        (* syn_preserve = 1 *) reg [10:0] osd_addr_q = 11'd0;
        reg [7:0] osd_rd_q = 8'd0;      // maps to the BSRAM output register
        always @(posedge osd_clk_i) begin
            osd_addr_q <= osd_addr_i;
            osd_rd_r   <= osd_vram[osd_addr_q];
            osd_rd_q   <= osd_rd_r;
        end
        assign osd_data_o = osd_rd_q;
    end else begin : g_osd_rd_direct
        always @(posedge osd_clk_i) begin
            osd_rd_r <= osd_vram[osd_addr_i];
        end
        assign osd_data_o = osd_rd_r;
    end endgenerate

    // =========================================================================
    // Memory Read Logic — separate registered reads for BRAM inference
    // =========================================================================
    reg [7:0] mem0_rd_data;
    reg [2:0] mem_rd_space_r;
    reg [1:0] mem_rd_lane_r;

    always @(posedge clk) begin
        mem0_rd_data <= TEST_MEM ? mem0[mem_rd_addr[5:0]] : 8'hFF;
    end

    // Pipeline the request, space and byte lane to match BRAM latency
    reg mem_rd_req_r;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            mem_rd_req_r <= 1'b0;
            mem_rd_space_r <= 3'd0;
            mem_rd_lane_r <= 2'd0;
        end else begin
            mem_rd_req_r <= mem_rd_req;
            mem_rd_space_r <= mem_rd_space;
            mem_rd_lane_r <= mem_rd_addr[1:0];
        end
    end

    // Output mux (after BRAM read latency)
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            mem_rd_valid <= 1'b0;
            mem_rd_data <= 8'hFF;
        end else begin
            mem_rd_valid <= mem_rd_req_r;
            case (mem_rd_space_r)
                SPACE_TEST:  mem_rd_data <= mem0_rd_data;
                SPACE_W5100: mem_rd_data <= w5100_host_rdata;
                SPACE_DISK:  mem_rd_data <= disk_esp_q[mem_rd_lane_r];
                SPACE_HDD:   mem_rd_data <= hdd_esp_q32[mem_rd_lane_r*8 +: 8];
                default:     mem_rd_data <= 8'hFF;
            endcase
        end
    end

    // =========================================================================
    // Protocol Processor Instance
    // =========================================================================
    esp32_ospi_proto_proc #(
        .USE_SYNC(USE_SYNC),
        .USE_CRC(USE_CRC),
        .IDLE_TO_CYC(IDLE_TO_CYC)
    ) proto (
        .clk(clk),
        .rst_n(rst_n),
        .sclk(sclk),
        .data_in(data_i),
        .data_out(data_o),
        .data_oe(data_oe),
        .reg_wr_req(reg_wr_req),
        .reg_rd_req(reg_rd_req),
        .reg_idx(reg_idx),
        .reg_wdata(reg_wdata),
        .reg_rdata(reg_rdata),
        .mem_wr_en(mem_wr_en),
        .mem_space(mem_space),
        .mem_wr_addr(mem_wr_addr),
        .mem_wr_data(mem_wr_data),
        .mem_rd_req(mem_rd_req),
        .mem_rd_space(mem_rd_space),
        .mem_rd_addr(mem_rd_addr),
        .mem_rd_valid(mem_rd_valid),
        .mem_rd_data(mem_rd_data),
        .xfer_start(xfer_start_w),
        .xfer_start_rd(xfer_start_rd_w),
        .xfer_start_space(xfer_start_space_w),
        .xfer_start_addr(xfer_start_addr_w)
    );

endmodule
