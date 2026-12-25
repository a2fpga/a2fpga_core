// a2fpga_regs.h
// Register map and XFER memory spaces of the a2mega esp32_ospi_connector.
// Must match boards/a2mega/hdl/esp32/esp32_ospi_connector.sv — see
// boards/a2mega/docs/ESP32_ENHANCED_PORT.md for the protocol description.
#pragma once

// ---------------------------------------------------------------------------
// System registers (0x00-0x0F)
// ---------------------------------------------------------------------------
#define A2REG_DEVICE_ID0    0x00  // 'A'
#define A2REG_DEVICE_ID1    0x01  // '2'
#define A2REG_DEVICE_ID2    0x02  // 'F'
#define A2REG_DEVICE_ID3    0x03  // 'P'
#define A2REG_PROTO_VER     0x04
#define A2REG_CAPABILITIES  0x05
#define A2CAP_HDD_WIDE      0x04  // HDD bank carries 23-bit block numbers/sizes (SmartPort card)
#define A2CAP_HDD_4UNIT     0x08  // HDD card has four units (see the HDD bank below)
#define A2CAP_HDD_ACK_TAG   0x10  // HDD requests are numbered (see the HDD bank below)
#define A2REG_SCRATCH0      0x06
#define A2REG_STATUS        0x07  // first read also latches "MCU alive" in the FPGA
#define A2REG_SYSTIME0      0x08  // 32-bit LE free-running cycle counter
#define A2REG_SCRATCH1      0x0C
#define A2REG_SCRATCH2      0x0D
#define A2REG_SCRATCH3      0x0E
#define A2REG_SCRATCH4      0x0F

// STATUS bits
#define A2STAT_READY        0x01
#define A2STAT_DDR3_READY   0x02
#define A2STAT_A2_RESET_N   0x04  // 1 = Apple II running (not held in reset)
#define A2STAT_VOL_PENDING  0x08  // floppy track request pending
#define A2STAT_HDD_PENDING  0x10  // HDD block request pending
#define A2STAT_U2_PENDING   0x20  // W5100 doorbell pending
#define A2STAT_PAD_PRESENT  0x40  // USB HID device present

// ---------------------------------------------------------------------------
// Video control (0x10-0x15)
// ---------------------------------------------------------------------------
// 0x10 is the takeover on every core. 0x11-0x15 are the forced modes of the
// video-bank OSD (PSRAM-spine a2mega cores: the Apple II renderer shows the
// page); their reset values are the menu's (text, 40 columns, white on dark
// blue, SHR off) and the firmware leaves them alone. Overlay cores ignore them.
#define A2REG_VIDEO_ENABLE  0x10  // [0] 1 = show the OSD text page (menu/console)
#define A2REG_VIDEO_MODE    0x11  // [0] TEXT [1] MIXED [2] PAGE2 [3] HIRES [4] AN3 [5] STORE80 [6] COL80 [7] ALTCHAR
#define A2REG_TEXT_COLOR    0x12
#define A2REG_BG_COLOR      0x13
#define A2REG_BORDER_COLOR  0x14
#define A2REG_VIDEO_FLAGS   0x15  // [0] MONO [1] MONO_DHIRES [2] SHRG

// ---------------------------------------------------------------------------
// USB HID readback (0x16-0x1B) — fed by the FPGA-fabric usb_hid_host
// ---------------------------------------------------------------------------
#define A2REG_PAD_STATUS    0x16  // [1:0] type (0/1/2/3 = none/kbd/mouse/pad),
                                  // [2] connerr, [7:4] report counter
#define A2REG_PAD_BTNS0     0x17  // bit0..7 = U,D,L,R,A,B,X,Y
#define A2REG_PAD_BTNS1     0x18  // bit0 SELECT, bit1 START, bits4-7 extra
#define A2REG_KEY_MOD       0x19
#define A2REG_KEY_0         0x1A
#define A2REG_KEY_1         0x1B

#define A2PAD_TYPE_NONE     0
#define A2PAD_TYPE_KBD      1
#define A2PAD_TYPE_MOUSE    2
#define A2PAD_TYPE_PAD      3

#define A2PAD_U             0x0001
#define A2PAD_D             0x0002
#define A2PAD_L             0x0004
#define A2PAD_R             0x0008
#define A2PAD_A             0x0010
#define A2PAD_B             0x0020
#define A2PAD_X             0x0040
#define A2PAD_Y             0x0080
#define A2PAD_SELECT        0x0100  // PAD_BTNS1 bit 0 << 8
#define A2PAD_START         0x0200  // PAD_BTNS1 bit 1 << 8

// ---------------------------------------------------------------------------
// ProDOS HDD compact bank (0x26-0x2D) — same layout as a2n20v2-Enhanced
// Reads:  REQ = {wr,rd}, LBA_L/H = requested ProDOS block
// Writes: CTL = {readonly,mounted,ready}, SIZE_L/H = volume size in blocks,
//         ACK = write-any strobe
// With A2CAP_HDD_WIDE (a2mega SmartPort card, volumes past 32 MB) the third
// byte rides on the ACK register, the plain register space being full:
// Reads:  LBA_X = block number bits 23:16
// Writes: SIZE_X = A2HDD_SIZE_X_LOAD | size bits 22:16 (no acknowledge);
//         an ACK write must keep bit 7 clear
// With A2CAP_HDD_4UNIT the card has units 0..3 on the same two channels
// (channel = unit & 1; the card runs one request at a time):
// Reads:  REQ bit 2 (A2HDD_REQ_UPPER) = the request is for unit channel + 2;
//         it is served through the channel's window and acknowledged on the
//         channel's ACK
// Writes: ACK = A2HDD_BANK_SEL | b selects which unit of each channel the
//         CTL and SIZE writes land in (b = 1: units 2 and 3); no
//         acknowledge. Leave it at 0 between mounts.
// With A2CAP_HDD_ACK_TAG requests are numbered, because the card may give up
// on one (time-out, Apple reset) while the MCU is still serving it:
// Reads:  REQ bits 5:3 (A2HDD_REQ_TAG) = number of this request
// Writes: ACK = A2HDD_ACK_FOR(req) completes that request and no other; a
//         plain ACK of 1 completes whatever is pending
// ---------------------------------------------------------------------------
#define A2REG_HDD_REQ(u)    (((u) & 1) ? 0x2A : 0x26)
#define A2REG_HDD_CTL(u)    (((u) & 1) ? 0x2A : 0x26)
#define A2REG_HDD_LBA_L(u)  (((u) & 1) ? 0x2B : 0x27)
#define A2REG_HDD_LBA_H(u)  (((u) & 1) ? 0x2C : 0x28)
#define A2REG_HDD_SIZE_L(u) (((u) & 1) ? 0x2B : 0x27)
#define A2REG_HDD_SIZE_H(u) (((u) & 1) ? 0x2C : 0x28)
#define A2REG_HDD_ACK(u)    (((u) & 1) ? 0x2D : 0x29)
#define A2REG_HDD_LBA_X(u)  A2REG_HDD_ACK(u)
#define A2REG_HDD_SIZE_X(u) A2REG_HDD_ACK(u)
#define A2HDD_SIZE_X_LOAD   0x80
#define A2HDD_BANK_SEL      0x40

#define A2HDD_CTL_READY     0x01
#define A2HDD_CTL_MOUNTED   0x02
#define A2HDD_CTL_READONLY  0x04
#define A2HDD_REQ_RD        0x01
#define A2HDD_REQ_WR        0x02
#define A2HDD_REQ_UPPER     0x04
#define A2HDD_REQ_TAG       0x38
#define A2HDD_ACK_FOR(req)  (uint8_t)(0x21 | (((req) & A2HDD_REQ_TAG) >> 1))

// Apple II reset release: write 1 after mounts are ready
#define A2REG_A2_RST_RELEASE 0x2E

// ---------------------------------------------------------------------------
// Slot configuration (0x30-0x33)
// ---------------------------------------------------------------------------
#define A2REG_SLOT_SELECT   0x30
#define A2REG_SLOT_CARD     0x31
#define A2REG_SLOT_STATUS   0x32
#define A2REG_SLOT_RECONFIG 0x33

// Card IDs (see slots.hex / top.sv parameters)
#define A2CARD_NONE         0
#define A2CARD_SUPERSPRITE  1
#define A2CARD_MOCKINGBOARD 2
#define A2CARD_SUPERSERIAL  3
#define A2CARD_DISK_II      4
#define A2CARD_UTHERNET2    5
#define A2CARD_HDD          6
#define A2CARD_VIDEX        7   // Videx VideoTerm: Apple ][+ SLOT 3 ONLY
#define A2CARD_VIDEX_SLOT   3   //   (videx_card.sv enables it nowhere else)

// ---------------------------------------------------------------------------
// DP link debug readback (0x3C-0x3F, read-only)
// RATE/LANES are the DP sink/converter's OWN DPCD capability bytes, captured
// verbatim by the gateware AUX engine's caps read at every attach — the
// adapter census's second gate (the PD/mux layer cannot see them). Both read
// 0x00 until a DPCD read completes, and clear on HPD-presence loss.
// ---------------------------------------------------------------------------
#define A2REG_DBG_DP_RATE   0x3C  // raw DPCD 0x001 MAX_LINK_RATE
                                  //   (0x06=RBR 0x0A=HBR 0x14=HBR2 0x1E=HBR3)
#define A2REG_DBG_DP_LANES  0x3D  // raw DPCD 0x002: [3:0] MAX_LANE_COUNT,
                                  //   [7] enhanced-framing capable
#define A2REG_DBG_DP_STATUS 0x3E  // {5'b0, wedge_suspect, video_live, link_est}
#define A2REG_DBG_DP_SERDES 0x3F  // SERDES bring-up status byte

#define A2DP_STAT_LINK_EST  0x01
#define A2DP_STAT_VIDEO     0x02
#define A2DP_STAT_WEDGE     0x04

// ---------------------------------------------------------------------------
// Disk II drive volumes (0x40-0x4F drive 0, 0x50-0x5F drive 1)
// ---------------------------------------------------------------------------
#define A2REG_VOL_BASE(d)   ((d) ? 0x50 : 0x40)
#define A2REG_VOL_READY(d)    (A2REG_VOL_BASE(d) + 0x0)
#define A2REG_VOL_ACTIVE(d)   (A2REG_VOL_BASE(d) + 0x1)
#define A2REG_VOL_MOUNTED(d)  (A2REG_VOL_BASE(d) + 0x2)
#define A2REG_VOL_READONLY(d) (A2REG_VOL_BASE(d) + 0x3)
#define A2REG_VOL_SIZE0(d)    (A2REG_VOL_BASE(d) + 0x4)   // 32-bit LE
#define A2REG_VOL_LBA0(d)     (A2REG_VOL_BASE(d) + 0x8)   // 32-bit LE (read)
#define A2REG_VOL_BLK_CNT(d)  (A2REG_VOL_BASE(d) + 0xC)
#define A2REG_VOL_CMD(d)      (A2REG_VOL_BASE(d) + 0xD)   // [0]=rd [1]=wr (read)
#define A2REG_VOL_ACK(d)      (A2REG_VOL_BASE(d) + 0xE)   // write-any strobe

#define A2VOL_CMD_RD        0x01
#define A2VOL_CMD_WR        0x02

// ---------------------------------------------------------------------------
// Uthernet2 (W5100) doorbell
// ---------------------------------------------------------------------------
#define A2REG_U2_DOORBELL   0x7A  // [3:0] per-socket Sn_CR pending; write-1-to-clear

// ---------------------------------------------------------------------------
// XFER memory spaces (reg 0x7F portal)
// ---------------------------------------------------------------------------
#define A2SPACE_TEST        0   // 64B test memory
#define A2SPACE_OSD         1   // 2KB OSD text page, Apple II text page 1 layout:
                                // byte {A, aux} for Apple address $0400 + A (main byte
                                // even, aux byte odd). Write-only from the ESP32 side
#define A2SPACE_VRAM1       2   // unimplemented (reads return 0xFF)
#define A2SPACE_W5100       3   // 32KB W5100 address space (0x0000-0x7FFF)
#define A2SPACE_DISK        4   // 16KB: 2 x 8KB Disk II track windows
#define A2SPACE_HDD         5   // 1KB: 2 x 512B HDD block buffers. Writes must
                                // be sequential and 4-byte aligned (the FPGA
                                // packs bytes into 32-bit words)

// SPACE 4/5 window geometry
#define A2DISK_WINDOW(d)    ((d) ? 0x2000u : 0x0000u)  // 8KB per drive
#define A2DISK_TRACK_BYTES  6656u                       // GCR nibbles per track
#define A2HDD_WINDOW(u)     (((u) & 1) ? 0x200u : 0x000u) // 512B per channel (unit & 1)
#define A2HDD_BLOCK_BYTES   512u

// GS socket (in-socket 65C816, 138B gateware): two-register window.
// Write the index to A2REG_GS_SEL, then read/write A2REG_GS_DATA.
// Index 0 = CTRL {clear, trig-mode, force-slow(diag), trig-en, trace-freeze,
// listen, sweep, arm}; 1 = STATUS {ph2_alive, running, enabled, be_ok, /RES,
// RDY, slot /DMA, slot /RDY}. Full map: docs/gs_socket_65816_scoping.md §8b.
#define A2REG_GS_SEL        0x5F
#define A2REG_GS_DATA       0x4F

// STATUS (0x07) bits used by the socket auto-arm
#define A2ST_A2_ALIVE       0x80   // slot PHI1 running (machine powered)
#define A2ST_A2_RESET_N     0x04   // slot RESET line (1 = out of reset)

// Slot power / machine-state telemetry (window reg 0x2F, a2mega 1.0a5 BUS_PWR_ACTIVE;
// 1.0a3 reads the power bits as 1 through a pull-up on the unconnected ball)
#define A2REG_DBG_POWER     0x2F
#define A2PWR_BUS_PWR       0x01   // slot 5 V present (filtered) — the core's "machine powered"
#define A2PWR_BUS_PWR_RAW   0x02   // the pin, synchronised only
#define A2PWR_A2_ALIVE      0x04   // PHI1 running AND powered
#define A2PWR_A2_RESET_N    0x08   // slot RESET line (1 = running)
#define A2PWR_PRESENT       0x80   // 1 = the gateware has this register
#define A2PWR_RSVD        0x70  // reserved, read 0; set (or 0xFF) = link junk, ignore
#define A2PWR_VALID(v)    ((((v) & (A2PWR_PRESENT | A2PWR_RSVD)) == A2PWR_PRESENT) && (v) != 0xFF)
// A2_RST_RELEASE (0x2E) bits: read back {hold, assert, release}
#define A2RST_RELEASE       0x01   // storage-ready release (sticky in the FPGA)
#define A2RST_ASSERT        0x02   // hold the Apple II in reset while set
#define A2RST_PROBE         0x04   // while holding: probe the line every ms, stay released when it floats high
#define A2RST_AUTOARM       0x08   // on that release, arm the GS socket in hardware (same clock)
#define A2RST_HOLDING       0x10   // read-only: FPGA is asserting the reset
#define A2RST_POR_DONE      0x20   // read-only: the probe saw the machine's reset released (sticky until a new assert)
#define A2RST_ARM_EARLY     0x10   // write: with AUTOARM, arm the GS socket already while we hold (core in reset on a driven bus)
#define A2RST_ARM_EARLY_RD  0x40   // read-back position of ARM_EARLY (bit 4 reads as HOLDING)
// GS window regs 32-39: bring-up event log (hdl/esp32/a2_event_log.sv)
//   32 R {full, count[6:0]}  W 0x80 = clear;  33 R/W read index;  34-37 time[31:0] (54 MHz ticks);
//   38 event code;  39 context {hold,released,por_done,alive,listen,arm,pins_ours,running} or register value
#define A2GS_EVT_STATUS     32
#define A2GS_EVT_IDX        33
#define A2GS_EVT_T0         34
#define A2GS_EVT_CODE       38
#define A2GS_EVT_DATA       39
