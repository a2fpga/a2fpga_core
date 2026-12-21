/*
 * telnetd — remote console/menu mirror on TCP port 23.
 *
 * a2mega ESP32 port of the a2n20v2-Enhanced firmware_host/telnetd.c
 * (usb_osal -> FreeRTOS, fpga_spi -> fpga_link/a2spi, XINPUT_* -> A2PAD_*).
 * The Enhanced-only diagnostics (bus-event FIFO snapshot/scope/trigger,
 * boot timeline) are not ported — that capture fabric does not exist in the
 * a2mega gateware.
 *
 * One client at a time. Two views, toggled by single keys:
 *
 *   'c'  CONSOLE (default): dumps the osd_console backlog, then streams
 *        every new osd_log() line live (the tee is a lock-protected line
 *        ring so logging threads never block on the network).
 *   'm'  MENU: mirrors the FPGA's 40x24 OSD text page (menu, install pages,
 *        whatever is painted) as ANSI, repainted on change, and maps keys
 *        to pad buttons so the whole menu is drivable remotely:
 *          up/down    = D-pad          Enter/a = A (OK)
 *          left/right = D-pad L/R      Backspace/b = B (back)
 *          y = Y (menu<->console view) s/Tab = SELECT (Apple II <-> MCU)
 *   'q'  disconnect.
 *
 * On 1.0a3 this is the PRIMARY console: the USB-C port faces the DP
 *  monitor, so there is no PC serial link while the board is in service.
 */
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#include "freertos/FreeRTOS.h"
#include "freertos/task.h"
#include "freertos/semphr.h"

#include "lwip/sockets.h"
#include "lwip/netif.h"

#include "fpga_screen.h"
#include "fpga_link.h"
#include "a2fpga_spi_service.h"
#include "gs_socket.h"
#include "settings.h"
#include "fpga_jtag.h"
#include "osd_console.h"
#include "menu.h"
#include "ble_hid.h"
#include "usbhost.h"
#include "usbeth.h"
#include "net_uplink.h"
#include "esp_heap_caps.h"
#include "esp_system.h"
#include "esp_core_dump.h"
#include "board_pins.h"
#include "disk.h"
#if A2MEGA_HAS_USBC_PD
#include "usbc_glue.h"
#endif
#if A2MEGA_HAS_DP130
#include "sn75dp130.h"
#endif
#include "a2fpga_regs.h"
#include "telnetd.h"
#include "wedge_watch.h"

extern volatile bool viddbg_request;   /* serviced by loop() in a2fpga_esp32.ino */

#define TELNET_PORT     23
#define TEE_LINES       32
#define TEE_COLS        40

/* ---- console tee ring (written by osd_log from any thread) -------------- */
static char     s_tee[TEE_LINES][TEE_COLS + 1];
static volatile uint32_t s_tee_wr;        /* total lines ever written  */
static uint32_t s_tee_rd;                 /* telnet thread's position  */
static SemaphoreHandle_t s_tee_lock;
static volatile bool s_client_up;

void telnetd_console_tee(const char *line)
{
    if (!s_client_up || !s_tee_lock)
        return;
    xSemaphoreTake(s_tee_lock, portMAX_DELAY);
    snprintf(s_tee[s_tee_wr % TEE_LINES], sizeof(s_tee[0]), "%s", line);
    s_tee_wr++;
    xSemaphoreGive(s_tee_lock);
}

/* ---- helpers ------------------------------------------------------------- */
/* Set when a send errors or times out (SO_SNDTIMEO): the peer vanished
 * without closing (crashed client, port scanner) and its window filled.
 * tn_send goes no-op and session() bails, so the next client can connect. */
static bool s_peer_dead;

static int tn_send(int fd, const void *buf, int len)
{
    const char *p = buf;
    while (len > 0 && !s_peer_dead) {
        int n = lwip_send(fd, p, len, 0);
        if (n <= 0) {
            s_peer_dead = true;
            return -1;
        }
        p += n;
        len -= n;
    }
    return s_peer_dead ? -1 : 0;
}

static void tn_puts(int fd, const char *s)
{
    tn_send(fd, s, (int)strlen(s));
}

static void tn_printf(int fd, const char *fmt, ...)
{
    char buf[200];
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    if (n > 0)
        tn_send(fd, buf, n < (int)sizeof(buf) ? n : (int)sizeof(buf) - 1);
}

/* ---- line mode (':' key): CLI-style register commands over telnet ---------
 * The USB CLI lives in the sketch and prints to Serial; this is the subset
 * the bench needs when the USB-C port is busy being the DP output:
 *   spireg <reg> [val]      raw FPGA register read/write (dec or 0x..)
 *   screen                  the IIgs text page (40/80 col) out of the video shadow, as ASCII
 *   slotcap [clear]         slot-capture counters (window 58) vs the accelerator's posted writes
 *   gs                      decoded GS-socket window (regs 0x5F/0x4F)
 *   gs set <idx> <val>      write one window register
 *   gs arm|listen|off|clear|freeze|run
 *   gs trace                the 64-cycle bus trace (freezes it first)
 *   gs mode <0-3> | gs hold <ms>   bring-up mode / timed hold (gs_socket.h)
 *   gs events | gs evclear  the FPGA bring-up event log (window regs 32-39)
 *   gs accel [on|off|go|fast|slow|delay <ms>|verify <ms>]   the S7 accelerator (gs_socket.h)
 * Empty line or ESC leaves line mode. */
#define GS_REG_SEL   0x5F
#define GS_REG_DATA  0x4F

static uint8_t gs_rd(uint8_t idx)
{
    uint8_t v;
    fpga_link_lock();
    fpga_reg_write(GS_REG_SEL, idx);
    v = fpga_reg_read(GS_REG_DATA);
    fpga_link_unlock();
    return v;
}

static void gs_wr(uint8_t idx, uint8_t val)
{
    fpga_link_lock();
    fpga_reg_write(GS_REG_SEL, idx);
    fpga_reg_write(GS_REG_DATA, val);
    fpga_link_unlock();
}

static const char *gs_mode_name(unsigned m);

static void gs_dump(int fd)
{
    uint8_t r[32];
    fpga_link_lock();
    for (int i = 0; i < 32; i++) {
        fpga_reg_write(GS_REG_SEL, (uint8_t)i);
        r[i] = fpga_reg_read(GS_REG_DATA);
    }
    fpga_link_unlock();
    #define U16(lo) ((unsigned)r[lo] | ((unsigned)r[(lo) + 1] << 8))
    uint32_t cyc = (uint32_t)r[4] | ((uint32_t)r[5] << 8) | ((uint32_t)r[6] << 16) | ((uint32_t)r[7] << 24);
    unsigned per = U16(16), hi = U16(18);
    tn_printf(fd, "CTRL=0x%02X STATUS=0x%02X ph2_alive=%u running=%u enabled=%u be_ok=%u res_n=%u rdy=%u slot_dma_n=%u slot_rdy_n=%u\r\n",
              r[0], r[1], (r[1] >> 7) & 1, (r[1] >> 6) & 1, (r[1] >> 5) & 1, (r[1] >> 4) & 1,
              (r[1] >> 3) & 1, (r[1] >> 2) & 1, (r[1] >> 1) & 1, r[1] & 1);
    if (per) {
        /* sequencer clock 110 MHz: 9.091 ns per clk; counters are per 256 cycles */
        unsigned per_ns10 = (unsigned)((uint64_t)per * 9091 / 256 / 100);   /* 0.1 ns units */
        unsigned hi_ns10  = (unsigned)((uint64_t)hi  * 9091 / 256 / 100);
        unsigned khz = (unsigned)(256000000ULL * 1000 / ((uint64_t)per * 9091));
        tn_printf(fd, "PHI2: %u.%u ns/cycle (%u.%03u MHz), high %u.%u ns (%u%%)\r\n",
                  per_ns10 / 10, per_ns10 % 10, khz / 1000, khz % 1000,
                  hi_ns10 / 10, hi_ns10 % 10, per ? hi * 100 / per : 0);
    }
    tn_printf(fd, "cycles=%lu stalls=%u be_low_clks=%u hold_mismatch=%u hold_samples=%u out_extra=%u hold_tap=%u\r\n",
              (unsigned long)cyc, U16(8), U16(10), U16(12), U16(14), r[2], r[3]);
    tn_printf(fd, "last_addr=%02X:%02X%02X trace: %s%s wptr=%u trig_en=%u\r\n",
              r[22], r[21], r[20], (r[23] & 0x80) ? "FROZEN" : "running",
              (r[23] & 0x40) ? " TRIGGERED" : "", r[23] & 0x3F, (r[0] >> 4) & 1);
    {
        uint8_t st07 = fpga_reg_read(0x07), rst = fpga_reg_read(0x2E);
        tn_printf(fd, "%s | a2: clock %s, reset_n=%u | 0x2E=%02X hold=%u por_done=%u (release=%u assert=%u probe=%u autoarm=%u early=%u) | mode %u %s, timed hold %u ms\r\n",
                  gs_socket_state_str(), (st07 & 0x80) ? "RUNNING" : "STOPPED", (st07 >> 2) & 1, rst,
                  (rst >> 4) & 1, (rst >> 5) & 1, rst & 1, (rst >> 1) & 1, (rst >> 2) & 1, (rst >> 3) & 1, (rst >> 6) & 1,
                  gs_socket_get_mode(), gs_mode_name(gs_socket_get_mode()), gs_socket_get_hold_ms());
        if (gs_socket_get_autotrig()) tn_puts(fd, "autotrig ON\r\n");
        if (gs_socket_get_late_ms()) tn_printf(fd, "mode 2 late arm = %u ms\r\n", gs_socket_get_late_ms());
    }
    if (gs_accel_present()) tn_printf(fd, "%s | mode %02X | setting %s\r\n", gs_accel_state_str(), r[15],
                                      settings()->gs_accel_off ? "OFF" : "ON");
    #undef U16
}

/* S7 accelerator: what is in effect and the counters of the bring-up ladder
 * (boards/a2mega/docs/gs_socket_s7_accel_only_build.md, sections 2 and 3l) */
static void gs_accel_dump(int fd)
{
    if (!gs_accel_present()) {
        tn_printf(fd, "%s (no accelerator gateware seen, or the socket is not armed) | setting %s\r\n",
                  gs_accel_state_str(), settings()->gs_accel_off ? "OFF" : "ON");
        return;
    }
    uint8_t  mode = gs_rd(15);
    uint32_t w6 = gs_accel_word(6), w7 = gs_accel_word(7), w8 = gs_accel_word(8);
    uint32_t w10 = gs_accel_word(10), w12 = gs_accel_word(12), w13 = gs_accel_word(13), w14 = gs_accel_word(14);
    tn_printf(fd, "%s | setting %s | delay %u ms, verify %u ms\r\n", gs_accel_state_str(),
              settings()->gs_accel_off ? "OFF" : "ON", gs_accel_get_delay_ms(), gs_accel_get_verify_ms());
    tn_printf(fd, "mode %02X:%s%s%s%s%s%s%s\r\n", mode,
              (mode & 0x80) ? " rom-image" : " no-rom-image", (mode & 0x40) ? " copying" : "", (mode & 0x20) ? " held" : "",
              (mode & 0x10) ? " FAST" : "", (mode & 0x08) ? " card-memory" : " socket-bytes",
              (mode & 0x04) ? " cxrom" : "", (mode & 0x02) ? " e0e1-copy" : "");
    tn_printf(fd, "rom copies %u sum %04X | verify %u (last %02X:%04X) | e0/e1 copy: %s%s verify %u (last %02X:%04X)\r\n",
              (unsigned)(w8 >> 24), (unsigned)(w8 & 0xFFFF),
              (unsigned)(w6 >> 16), (unsigned)((w7 >> 16) & 0xFF), (unsigned)(w7 & 0xFFFF),
              (w13 & 0x08) ? "built" : "not built", (w13 & 0x04) ? ", whole" : "",
              (unsigned)(w13 >> 16), (unsigned)((w14 >> 16) & 0xFF), (unsigned)(w14 & 0xFFFF));
    tn_printf(fd, "speed rules: %s%s%s | speed register %02X | motor latches: slot 4 %u, 5 %u, 6 %u, 7 %u\r\n",
              gs_accel_get_rules() ? "asked with fast" : "not asked", (w10 & 0x200) ? ", on in the gateware" : "",
              (w10 & 0x100) ? ", PACED BY THEM NOW" : "", (unsigned)((gs_accel_word(9) >> 16) & 0xFF),
              (unsigned)((w10 >> 12) & 1), (unsigned)((w10 >> 13) & 1), (unsigned)((w10 >> 14) & 1), (unsigned)((w10 >> 15) & 1));
    tn_printf(fd, "expansion memory: %s%s%s, %u banks\r\n", (w12 & 0x400) ? "DDR3" : "block RAM",
              (w12 & 0x100) ? ", ready" : ", NOT READY", (w12 & 0x200) ? ", QUEUE OVERFLOWED" : "", (unsigned)(w12 & 0xFF));
}

static void gs_trace(int fd)
{
    uint8_t ctrl = gs_rd(0);
    if (!(ctrl & 0x08)) {
        gs_wr(0, ctrl | 0x08);             /* freeze: the ring stops moving */
        tn_puts(fd, "trace frozen (gs run to release)\r\n");
    }
    uint8_t st = gs_rd(23);
    unsigned wptr = st & 0x3F;
    tn_printf(fd, "%-3s %-9s %-4s %s   (oldest first; wptr=%u%s; OP=opcode fetch dat=data opr=operand int=internal)\r\n",
              "#", "bank:addr", "data", "flags", wptr, (st & 0x40) ? "; TRIGGERED" : "");
    fpga_link_lock();
    for (unsigned n = 0; n < 64; n++) {
        unsigned idx = (wptr + n) & 0x3F;  /* wptr = next write = oldest entry */
        fpga_reg_write(GS_REG_SEL, 23);
        fpga_reg_write(GS_REG_DATA, (uint8_t)idx);
        uint8_t b[5];
        for (int k = 0; k < 5; k++) {
            fpga_reg_write(GS_REG_SEL, (uint8_t)(24 + k));
            b[k] = fpga_reg_read(GS_REG_DATA);
        }
        fpga_link_unlock();
        /* flags: bit0 R/W, bit1 RDY at the fall, bit2 BE ok, bit3 VPA, bit4 VDA */
        const char *kind = (b[4] & 0x18) == 0x18 ? "OP " : (b[4] & 0x10) ? "dat" : (b[4] & 0x08) ? "opr" : "int";
        tn_printf(fd, "%02u  %02X:%02X%02X   %02X   %c %s%s%s\r\n", n, b[2], b[1], b[0], b[3],
                  (b[4] & 1) ? 'R' : 'W', kind, (b[4] & 2) ? "" : " STALL", (b[4] & 4) ? "" : " BE0");
        fpga_link_lock();
    }
    fpga_link_unlock();
}

static const char *gs_mode_name(unsigned m)
{
    static const char *n[] = { "NATURAL (FPGA arms at the machine's release)", "EARLY (armed under our hold, TWGS model)",
                               "TIMED (release socket-off, arm on rise)", "TIMED+ (armed under hold, timed release)",
                               "AUTO (release socket-off, arm late; clock already up at start -> at once, clock later -> after a 300 ms hold)" };
    return m < 5 ? n[m] : "?";
}

/* FPGA bring-up event log (window regs 32-39, hdl/esp32/a2_event_log.sv) */
static void gs_events(int fd)
{
    static const char *name[] = {
        "?", "SLOT /RESET fall", "SLOT /RESET rise", "SOCKET /RES fall", "SOCKET /RES rise",
        "our hold ON", "our hold OFF", "0x2E write", "CTRL write", "POR DONE (machine let go)",
        "clock alive", "clock lost", "release (storage/backstop)", "MCU ready", "core RUNNING",
        "core in reset", "trace trigger", "socket pins OURS", "socket pins released", "probe start", "hardware arm" };
    uint8_t st = gs_rd(32);
    unsigned n = (st & 0x80) ? 128 : (st & 0x7F);
    tn_printf(fd, "%u events%s; t = ms from the first; ctx letters: H our hold, R released, P por_done, A clock alive, L listen, M arm, O pins ours, X core running\r\n",
              n, (st & 0x80) ? " (LOG FULL - gs evclear)" : "");
    uint32_t t0 = 0, tp = 0;
    for (unsigned i = 0; i < n; i++) {
        uint8_t b[6];
        fpga_link_lock();
        fpga_reg_write(GS_REG_SEL, 33);
        fpga_reg_write(GS_REG_DATA, (uint8_t)i);
        for (int k = 0; k < 6; k++) {
            fpga_reg_write(GS_REG_SEL, (uint8_t)(34 + k));
            b[k] = fpga_reg_read(GS_REG_DATA);
        }
        fpga_link_unlock();
        uint32_t t = (uint32_t)b[0] | ((uint32_t)b[1] << 8) | ((uint32_t)b[2] << 16) | ((uint32_t)b[3] << 24);
        if (i == 0) { t0 = t; tp = t; }
        uint32_t dt = t - t0, dp = t - tp;            /* wrap-safe (32-bit ticks at 54 MHz, 79 s) */
        tp = t;
        unsigned code = b[4], d = b[5];
        uint32_t us = dt / 54, dus = dp / 54;
        char ctx[10];
        snprintf(ctx, sizeof(ctx), "%c%c%c%c%c%c%c%c", (d & 0x80) ? 'H' : '.', (d & 0x40) ? 'R' : '.', (d & 0x20) ? 'P' : '.',
                 (d & 0x10) ? 'A' : '.', (d & 0x08) ? 'L' : '.', (d & 0x04) ? 'M' : '.', (d & 0x02) ? 'O' : '.', (d & 0x01) ? 'X' : '.');
        if (code == 7 || code == 8)
            tn_printf(fd, "%3u %9lu.%03lu ms (+%lu.%03lu) %-28s value 0x%02X\r\n", i, (unsigned long)(us / 1000), (unsigned long)(us % 1000),
                      (unsigned long)(dus / 1000), (unsigned long)(dus % 1000), code < 21 ? name[code] : "?", d);
        else
            tn_printf(fd, "%3u %9lu.%03lu ms (+%lu.%03lu) %-28s %s\r\n", i, (unsigned long)(us / 1000), (unsigned long)(us % 1000),
                      (unsigned long)(dus / 1000), (unsigned long)(dus % 1000), code < 21 ? name[code] : "?", ctx);
    }
}

static bool parse_num(const char *t, unsigned *out)
{
    if (!t || !*t) return false;
    char *end;
    unsigned long v = strtoul(t, &end, 0);
    if (*end) return false;
    *out = (unsigned)v;
    return true;
}

static void tn_console_line(void *ctx, const char *line)
{
    int fd = *(int *)ctx;
    tn_puts(fd, line);
    tn_puts(fd, "\r\n");
}


/* ---- slot-capture instrumentation (OSPI window 58/59; apple_bus / apple_memory,
 * 2026-11-29, the GS/OS desktop dashes).  24 bytes: see esp32_ospi_connector.sv.
 * Written to compare with the accelerator's posted-write count (telemetry word 2):
 * a posted bank-01 write the FPI shadows into E1 must show up as one SEL, one E1
 * and one PUSH; a cycle missing from SEL was dropped at the /M2SEL sample (NOSEL,
 * and LATE if /M2SEL was low again when the data was sampled), one in SEL but not
 * in E1 lost its M2B0 (the "last !E1" capture holds it), one in E1 but not in PUSH
 * hit a full shadow FIFO (reg 0x74 counts those too). */
#define SLOTCAP_IDX  58
#define SLOTCAP_LEN  83

static void slotcap_read(uint8_t b[SLOTCAP_LEN])
{
    fpga_link_lock();
    for (int i = 0; i < SLOTCAP_LEN; i++) {
        /* the index goes in through window 59 (all 8 bits; cores from the 2026-11-29 night build), and
         * through 58 as well for the earlier cores of the day (58 takes 0-127; bit 7 there = clear) */
        fpga_reg_write(GS_REG_SEL, SLOTCAP_IDX + 1);
        fpga_reg_write(GS_REG_DATA, (uint8_t)i);
        if (i < 128) { fpga_reg_write(GS_REG_SEL, SLOTCAP_IDX); fpga_reg_write(GS_REG_DATA, (uint8_t)i); }
        fpga_reg_write(GS_REG_SEL, SLOTCAP_IDX);
        b[i] = fpga_reg_read(GS_REG_DATA);
    }
    fpga_link_unlock();
}

static void slotcap_clear(void)
{
    gs_wr(SLOTCAP_IDX, 0x80);
}

#define U24(b, o) ((unsigned long)(b)[o] | ((unsigned long)(b)[(o) + 1] << 8) | ((unsigned long)(b)[(o) + 2] << 16))
#define U16(b, o) ((unsigned)(b)[o] | ((unsigned)(b)[(o) + 1] << 8))

/* The window-58 block (139 bytes, layout in esp32_ospi_connector.sv) as console lines. posted = the
 * accelerator's posted-write count (telemetry word 2), 0xFFFFFFFF to leave it out. */
void slotcap_format_all(const uint8_t b[SLOTCAP_LEN], uint32_t posted, void (*out)(void *ctx, const char *line), void *ctx)
{
    char l[200];
    /* 1: the slot-side buckets */
    if (posted != 0xFFFFFFFFu)
        snprintf(l, sizeof(l), "SLOTCAP WR 2000-9FFF: SEL %lu E1 %lu PUSH %lu NOSEL %lu LATE %lu NOSEL_B1 %lu NOE1_HI %lu | POSTED %lu",
                 U24(b, 0), U24(b, 3), U24(b, 6), U24(b, 9), U24(b, 12), U24(b, 15), U24(b, 18), (unsigned long)posted);
    else
        snprintf(l, sizeof(l), "SLOTCAP WR 2000-9FFF: SEL %lu E1 %lu PUSH %lu NOSEL %lu LATE %lu NOSEL_B1 %lu NOE1_HI %lu",
                 U24(b, 0), U24(b, 3), U24(b, 6), U24(b, 9), U24(b, 12), U24(b, 15), U24(b, 18));
    out(ctx, l);
    /* 2: RW_LATE / ADDR_MOVED, text switches */
    snprintf(l, sizeof(l), "SLOTCAP RW_LATE %lu ADDR_MOVED %lu | TEXT SS %02X", U24(b, 28), U24(b, 31), b[21]);
    out(ctx, l);
    /* 3: the HyperRAM read eye */
    {
        uint32_t map = (uint32_t)b[24] | ((uint32_t)b[25] << 8) | ((uint32_t)b[26] << 16) | ((uint32_t)b[27] << 24);
        int bins = 0, lo = -1, hi = -1;
        for (int i = 0; i < 32; i++) if (map & (1u << i)) { bins++; if (lo < 0) lo = i; hi = i; }
        snprintf(l, sizeof(l), "PSRAM CAL init_done %u cal_ok %u tap %u (0x%02X) map %08lX: %d bins%s arrival %u/%u",
                 (b[22] >> 7) & 1, (b[22] >> 6) & 1, b[23], b[23], (unsigned long)map, bins, bins ? "" : " (NO EYE)",
                 (b[22] >> 1) & 0x0F, b[22] & 1);
        if (bins) { size_t k = strlen(l); snprintf(l + k, sizeof(l) - k, " bins %d-%d", lo, hi); }
        out(ctx, l);
    }
    /* 4: the scoreboard: the socket's writes against the slot cycle as sampled */
    snprintf(l, sizeof(l), "SLOTCAP SCORE SEEN_OK %lu M2SEL_MISSED %lu (EARLY %lu, kept) M2B0_WRONG %lu DATA_WRONG %lu NOT_SEEN %lu ECHO %lu fifo %u first-ok stamp %04X",
             U24(b, 34), U24(b, 37), U24(b, 40), U24(b, 43), U24(b, 46), U24(b, 49), U24(b, 52), b[55] & 0x0F, U16(b, 56));
    out(ctx, l);
    snprintf(l, sizeof(l), "SLOTCAP SEEN_OK by predecessor: park %u sync-read %u sync-write %u posted %u",
             U16(b, 59), U16(b, 61), U16(b, 63), U16(b, 65));
    out(ctx, l);
    /* 5: the fault records */
    static const char *kind[8] = { "?", "M2SEL_MISSED", "M2B0_WRONG", "DATA_WRONG", "NOT_SEEN", "?", "?", "?" };
    static const char *pcls[4] = { "park read", "sync read", "sync write", "posted write" };
    unsigned n = b[58] & 0x0F;
    if (n > 2) n = 2;
    for (unsigned i = 0; i < n; i++) {
        const uint8_t *r = b + 67 + 8 * i;
        if (!(r[3] & 0x80)) break;
        unsigned k = (r[3] >> 4) & 7;
        /* r[7] bits 3/2 (cores from 2026-12-04 21:30): the write was posted / its bank is E0/E1 */
        const char *wk = (r[7] & 0x08) ? "posted" : "sync";
        const char *bk = (r[7] & 0x04) ? ((r[3] & 0x08) ? "E1" : "E0") : ((r[3] & 0x08) ? "01" : "00");
        if ((k == 4 || k == 1) && (r[7] & 0x01))   /* cores from 2026-12-04 22:00: the bus cycle in the write's place (MISSED too from 12-05) */
            snprintf(l, sizeof(l), "SLOTCAP FAULT %u: %s %s %s/%02X%02X=%02X; the bus showed a %s at %02X%02X data %02X: m2sel_n@addr=%u @data=%u m2b0@latch=%u @data=%u; before it: %s bank%u", i, kind[k],
                     wk, bk, r[1], r[0], r[2], (r[7] & 0x02) ? "WRITE" : "READ", r[5], r[4], r[6],
                     (r[7] >> 7) & 1, (r[7] >> 6) & 1, (r[7] >> 5) & 1, (r[7] >> 4) & 1, pcls[(r[3] >> 1) & 3], r[3] & 1);
        else if (k == 4 || k == 1)
            snprintf(l, sizeof(l), "SLOTCAP FAULT %u: %s %s %s/%02X%02X=%02X stamp %04X (no slot cycle at all in its window); before it: %s bank%u", i, kind[k],
                     wk, bk, r[1], r[0], r[2], U16(r, 4), pcls[(r[3] >> 1) & 3], r[3] & 1);
        else
            snprintf(l, sizeof(l), "SLOTCAP FAULT %u: %s %s %s/%02X%02X=%02X stamp %04X; sampled m2sel_n@addr=%u @data=%u m2b0@latch=%u @data=%u data=%02X; before it: %s bank%u", i, kind[k],
                     wk, bk, r[1], r[0], r[2], U16(r, 4),
                     (r[7] >> 7) & 1, (r[7] >> 6) & 1, (r[7] >> 5) & 1, (r[7] >> 4) & 1, r[6], pcls[(r[3] >> 1) & 3], r[3] & 1);
        out(ctx, l);
    }
    if (n == 0) out(ctx, "SLOTCAP FAULT: none since the clear");
}

static void slotcap_osd_line(void *ctx, const char *line) { (void)ctx; osd_log("%s", line); }

/* for viddbg_log() (telnet `z` / CLI viddbg): the block into the console log */
void slotcap_log(void)
{
    uint8_t b[SLOTCAP_LEN];
    if (!fpga_link_ok()) return;
    slotcap_read(b);
    slotcap_format_all(b, gs_accel_word(2), slotcap_osd_line, NULL);
}

static void slotcap_cfg_line(int fd)
{
    uint8_t c = gs_rd(SLOTCAP_IDX + 2);
    if (c & 0x80) tn_printf(fd, "SLOTCAP M2B0 sample: count mode, %u clks into PH1 (~%u ns raw)\r\n", c & 0x3F, (unsigned)((c & 0x3F) * 185 / 10));
    else          tn_printf(fd, "SLOTCAP M2B0 sample: the raw pin at the Q3 fall in PH1 (power-up; window 60 = 0x%02X)\r\n", c);
    tn_printf(fd, "SLOTCAP records take: %s%s\r\n", (c & 0x40) ? "any write" : "posted writes", (c & 0x20) ? ", NOT_SEEN / MISSED faults only" : "");
}

static void slotcap_cmd(int fd, bool clear)
{
    uint8_t b[SLOTCAP_LEN];
    if (clear) { slotcap_clear(); tn_puts(fd, "slot-capture counters cleared\r\n"); }
    slotcap_cfg_line(fd);
    slotcap_read(b);
    slotcap_format_all(b, gs_accel_word(2), tn_console_line, &fd);
}

/* ---- `screen`: the IIgs text page as the card holds it -------------------
 * The text page ($0400-$07FF, or $0800-$0BFF with PAGE2 and not 80STORE) lives
 * in the HyperRAM/DDR3 video shadow's flat region: word = addr >> 1, byte lanes
 * {even main, even aux, odd main, odd aux} (apple_memory.sv write_byte_en), read
 * through the debug reader (regs 0x34-0x3B, GO auto-increments the word).  40
 * columns from the main lane; 80 columns (COL80, window 58 byte 23 bit 4)
 * interleave the aux lane at the even screen columns.  Screen codes are shown
 * as plain ASCII: inverse ($00-$3F) and flashing ($40-$7F) as their uppercase /
 * symbol character, normal ($80-$FF) as ASCII; mousetext comes out as letters. */
/* top.sv SHADOW_WORD_BASE: the apple_memory port's base in the 32-bit-word map the debug
 * reader addresses (the same on the DDR3 and HyperRAM maps; the first firmware read from
 * word 0 and showed the framebuffer, 2026-11-29). The SHR shadow sits at +0x10000 words. */
#define SHADOW_WORD_BASE 0x50000u

static char screen_char(uint8_t code)
{
    unsigned c = code & 0x7F;
    if (code < 0x80) {              /* inverse or flashing: uppercase + symbols only */
        c &= 0x3F;
        if (c < 0x20) c += 0x40;
    } else if (c < 0x20) {
        c += 0x40;                  /* $80-$9F: control codes, shown as @A-Z[\]^_ */
    }
    return (c < 0x20 || c > 0x7E) ? ' ' : (char)c;
}

static bool dbgmem_word(uint32_t *out)       /* GO at the current address, then the word; auto-incs */
{
    uint8_t busy = 1, st = 0, d[4];
    a2spi_reg_write(0x37, 1);
    for (int t = 0; t < 200 && busy; t++)
        a2spi_reg_read_status(0x37, &busy, &st);
    if (busy) return false;
    for (int i = 0; i < 4; i++) a2spi_reg_read_status((uint8_t)(0x38 + i), &d[i], &st);
    *out = (uint32_t)d[0] | ((uint32_t)d[1] << 8) | ((uint32_t)d[2] << 16) | ((uint32_t)d[3] << 24);
    return true;
}

static void screen_cmd(int fd)
{
    uint8_t ss = fpga_reg_read(0x70);            /* {use_vgc,SHRG,LINEAR,STORE80,PAGE2,MIXED,HIRES,TEXT} */
    gs_wr(SLOTCAP_IDX, 21);                      /* window 58 byte 21 = {0,0,ALTCHAR,COL80,STORE80,PAGE2,MIXED,TEXT} */
    uint8_t ts = gs_rd(SLOTCAP_IDX);
    bool col80 = (ts & 0x10) != 0;
    bool page2 = (ss & 0x08) && !(ss & 0x10);    /* PAGE2 selects $0800 only without 80STORE */
    unsigned base = page2 ? 0x0800 : 0x0400;
    tn_printf(fd, "SCREEN %s text page %u (ss %02X: %s%s%s%s%s, text ss %02X)\r\n", col80 ? "80-col" : "40-col", page2 ? 2 : 1, ss,
              (ss & 0x01) ? "TEXT" : "GRAPHICS", (ss & 0x02) ? " MIXED" : "", (ss & 0x04) ? " HIRES" : "",
              (ss & 0x40) ? " SHR" : "", (ss & 0x80) ? " (VGC on)" : "", ts);
    char line[88];
    fpga_link_lock();
    for (int r = 0; r < 24; r++) {
        unsigned a = base + (r & 7) * 0x80 + (r >> 3) * 0x28;
        uint32_t w = SHADOW_WORD_BASE + (a >> 1);     /* flat region: word = address >> 1 */
        a2spi_reg_write(0x34, w & 0xFF);
        a2spi_reg_write(0x35, (w >> 8) & 0xFF);
        a2spi_reg_write(0x36, (w >> 16) & 0x1F);
        int n = 0;
        line[n++] = '|';
        for (int k = 0; k < 20; k++) {
            uint32_t v;
            if (!dbgmem_word(&v)) { fpga_link_unlock(); tn_printf(fd, "screen: debug reader timeout at row %d\r\n", r); return; }
            uint8_t em = v & 0xFF, ea = (v >> 8) & 0xFF, om = (v >> 16) & 0xFF, oa = (v >> 24) & 0xFF;
            if (col80) {
                line[n++] = screen_char(ea); line[n++] = screen_char(em);
                line[n++] = screen_char(oa); line[n++] = screen_char(om);
            } else {
                line[n++] = screen_char(em); line[n++] = screen_char(om);
            }
        }
        line[n++] = '|'; line[n++] = '\r'; line[n++] = '\n'; line[n] = 0;
        tn_send(fd, line, n);
    }
    fpga_link_unlock();
}

static void tn_exec_line(int fd, char *line)
{
    char *tok[6];
    int nt = 0;
    /* `gs type [-p <ms>] <text>`: the text is the rest of the line, spaces and all,
     * so it is taken before the tokenizer cuts the line up */
    if (!strncmp(line, "gs type", 7) && (line[7] == ' ' || line[7] == '\0')) {
        const char *t = line + 7;
        unsigned pause = 0, left = 0;
        while (*t == ' ') t++;
        if (!strncmp(t, "-p ", 3)) {
            char *end;
            pause = (unsigned)strtoul(t + 3, &end, 0);
            t = end;
            while (*t == ' ') t++;
        }
        if (!*t) {
            tn_puts(fd, "usage: gs type [-p <ms>] <text>  - type <text> on the IIgs (accelerator running the CPU)\r\n"
                        "  \\r Return  \\e Esc  \\t Tab  \\b left  \\f right  \\cX Ctrl-X  \\xHH byte  \\\\ backslash\r\n"
                        "  -p <ms>: pause after each Return once the line has been taken\r\n");
            return;
        }
        if (!fpga_link_ok()) { tn_puts(fd, "fpga link not up\r\n"); return; }
        int n = gs_kbd_type(t, pause, &left);
        if (n < 0)
            tn_printf(fd, "gs type: timed out with %u key(s) still queued - is the accelerator running the CPU, and is the program reading the keyboard?\r\n", left);
        else
            tn_printf(fd, "gs type: %d key(s) typed, %u left in the queue\r\n", n, left);
        return;
    }
    for (char *p = strtok(line, " \t"); p && nt < 6; p = strtok(NULL, " \t"))
        tok[nt++] = p;
    if (nt == 0)
        return;
    if (!strcmp(tok[0], "help") || !strcmp(tok[0], "?")) {
        tn_puts(fd, "spireg <reg> [val] | screen | slotcap [clear | m2b0 q3|<n> | rec posted|any|notseen|anyns] | gs | gs set <idx> <val> | gs arm|listen|off|auto|mode <0-3>|hold <ms>|autotrig on|off|clear|freeze|run|trig|untrig | gs trace | gs events|evclear | gs type [-p <ms>] <text> | gs kbd [flush] | ble [pair|cancel|list|connect <n>|forget|radio on|off] | usb [retry on|off | port auto|usb1|video | probe <lba> [read]] | restart | hdd [trace] | net | meminfo | crash | tasks | fusb [reg [val]]\r\n");
        return;
    }
    if (!strcmp(tok[0], "fusb")) {     /* raw FUSB302B register access (bench) */
#if A2MEGA_HAS_USBC_PD
        unsigned reg = 0, val = 0;
        if (nt == 1) { usbc_fusb_dump_log(); return; }
        if (!parse_num(tok[1], &reg) || reg > 0xFF) { tn_puts(fd, "fusb [reg [val]]\r\n"); return; }
        if (nt >= 3) {
            if (!parse_num(tok[2], &val) || val > 0xFF) { tn_puts(fd, "fusb [reg [val]]\r\n"); return; }
            uint8_t b = (uint8_t)val;
            if (usbc_i2c_write(0x22, (uint8_t)reg, &b, 1) != 0) { tn_puts(fd, "fusb: write failed\r\n"); return; }
        }
        uint8_t v = 0;
        if (usbc_i2c_read(0x22, (uint8_t)reg, &v, 1) != 0) { tn_puts(fd, "fusb: read failed\r\n"); return; }
        tn_printf(fd, "fusb[0x%02X] = 0x%02X\r\n", reg, v);
#else
        tn_puts(fd, "fusb: not built for this board rev\r\n");
#endif
        return;
    }
    if (!strcmp(tok[0], "ble")) {      /* no FPGA link needed */
        ble_hid_console(nt, (const char *const *)tok, tn_console_line, &fd);
        return;
    }
    if (!strcmp(tok[0], "usb")) {
        if (nt >= 3 && !strcmp(tok[1], "probe")) {
            uint32_t lba = (uint32_t)strtoul(tok[2], NULL, 0);
            bool allow_write = !(nt >= 4 && !strcmp(tok[3], "read"));
            usbhost_msc_probe(lba, allow_write, tn_console_line, &fd);
            return;
        }
        if (nt >= 3 && !strcmp(tok[1], "retry")) {
            bool all = !strcmp(tok[2], "on") || !strcmp(tok[2], "all");
            tn_console_line(&fd, usbhost_set_hub_retry(all) ? "usb: hub port retry setting saved" : "usb: setting changed, NVS save FAILED");
        }
        if (nt >= 3 && !strcmp(tok[1], "port")) {
            int m = !strcmp(tok[2], "auto") ? 0 : !strcmp(tok[2], "usb1") ? 1 : !strcmp(tok[2], "video") ? 2 : -1;
            tn_console_line(&fd, m < 0 ? "usb port auto|usb1|video" :
                            usbhost_set_port((uint8_t)m) ? "usb: host port saved, applies at the next boot"
                                                          : "usb: not available on this board, or NVS save FAILED");
        }
        usbhost_console(tn_console_line, &fd);
        return;
    }
    if (!strcmp(tok[0], "restart")) {  /* reboot the ESP32, as the USB CLI's `restart` */
        tn_console_line(&fd, "restarting the ESP32 (this session closes; reconnect in ~10 s)");
        vTaskDelay(pdMS_TO_TICKS(200));
        disk_release_storage();           /* close images, detach the stick's FAT */
        vTaskDelay(pdMS_TO_TICKS(100));
        esp_restart();
    }
    if (!strcmp(tok[0], "hdd")) {      /* per-unit HDD state and request counts */
        char b[160];
        if (nt >= 2 && !strcmp(tok[1], "trace")) {   /* last 512 requests */
            for (uint32_t i = 0; disk_hdd_trace_line(i, b, sizeof(b)); i++) {
                tn_console_line(&fd, b);
                if ((i & 15) == 15)
                    vTaskDelay(pdMS_TO_TICKS(10));
            }
            snprintf(b, sizeof(b), "total %lu", (unsigned long)disk_hdd_trace_count());
            tn_console_line(&fd, b);
            return;
        }
        for (int u = 0; u < 4; u++) {
            disk_hdd_stats_line(u, b, sizeof(b));
            tn_console_line(&fd, b);
        }
        snprintf(b, sizeof(b), "answered too late: %lu", (unsigned long)disk_hdd_late_count());
        tn_console_line(&fd, b);
        return;
    }
    if (!strcmp(tok[0], "net")) {
        /* The serial CLI's `net`, reachable while USB1 is the host port. */
        static char b[480];             /* not on the 6 KB telnetd stack */
        snprintf(b, sizeof(b), "Uthernet II uplink: %s", net_uplink_name());
        tn_console_line(&fd, b);
        usbeth_status(b, sizeof(b));
        tn_console_line(&fd, b);
        usbeth_diag(b, sizeof(b));
        if (b[0]) tn_console_line(&fd, b);
        return;
    }
    if (!strcmp(tok[0], "meminfo")) {
        char b[112];
        snprintf(b, sizeof(b), "internal: %u free, %u largest block, %u min ever, %u total",
                 (unsigned)heap_caps_get_free_size(MALLOC_CAP_INTERNAL),
                 (unsigned)heap_caps_get_largest_free_block(MALLOC_CAP_INTERNAL),
                 (unsigned)heap_caps_get_minimum_free_size(MALLOC_CAP_INTERNAL),
                 (unsigned)heap_caps_get_total_size(MALLOC_CAP_INTERNAL));
        tn_console_line(&fd, b);
        snprintf(b, sizeof(b), "psram:    %u free, %u largest block, %u total",
                 (unsigned)heap_caps_get_free_size(MALLOC_CAP_SPIRAM),
                 (unsigned)heap_caps_get_largest_free_block(MALLOC_CAP_SPIRAM),
                 (unsigned)heap_caps_get_total_size(MALLOC_CAP_SPIRAM));
        tn_console_line(&fd, b);
        return;
    }
    if (!strcmp(tok[0], "tasks")) {
        /* Every task's smallest free stack so far, in bytes: the measurement
         * behind any stack-size choice (a stack overflow shows up as a panic
         * in vTaskSwitchContext, `crash` cause 65). */
        UBaseType_t cap = uxTaskGetNumberOfTasks() + 4;
        TaskStatus_t *ts = (TaskStatus_t *)malloc(cap * sizeof(TaskStatus_t));
        if (!ts) { tn_console_line(&fd, "tasks: out of memory"); return; }
        UBaseType_t n = uxTaskGetSystemState(ts, cap, NULL);
        char b[64];
        for (UBaseType_t i = 0; i < n; i++) {
            snprintf(b, sizeof(b), "  %-16s prio %2u  min free stack %5u", ts[i].pcTaskName,
                     (unsigned)ts[i].uxCurrentPriority, (unsigned)ts[i].usStackHighWaterMark);
            tn_console_line(&fd, b);
        }
        free(ts);
        return;
    }
    if (!strcmp(tok[0], "crash")) {
        /* The last panic, from the core dump the IDF keeps in flash: the
         * only crash record readable on the bench (no serial console while
         * USB1 is the host port). Decode the addresses with
         * xtensa-esp32s3-elf-addr2line -pfiaC -e build/a2fpga_esp32.ino.elf */
        esp_core_dump_summary_t *cd = (esp_core_dump_summary_t *)malloc(sizeof(*cd));
        char b[160];
        if (!cd || esp_core_dump_get_summary(cd) != ESP_OK) {
            tn_console_line(&fd, "crash: no core dump stored");
            free(cd);
            return;
        }
        snprintf(b, sizeof(b), "crash: task %.16s pc %08lx cause %lu vaddr %08lx elf %.16s",
                 cd->exc_task, (unsigned long)cd->exc_pc, (unsigned long)cd->ex_info.exc_cause,
                 (unsigned long)cd->ex_info.exc_vaddr, (const char *)cd->app_elf_sha256);
        tn_console_line(&fd, b);
        int n = snprintf(b, sizeof(b), "  bt%s:", cd->exc_bt_info.corrupted ? " (corrupt)" : "");
        for (uint32_t i = 0; i < cd->exc_bt_info.depth && i < 16 && n < (int)sizeof(b) - 10; i++)
            n += snprintf(b + n, sizeof(b) - n, " %08lx", (unsigned long)cd->exc_bt_info.bt[i]);
        tn_console_line(&fd, b);
        n = snprintf(b, sizeof(b), "  a0-a7:");
        for (int i = 0; i < 8; i++) n += snprintf(b + n, sizeof(b) - n, " %08lx", (unsigned long)cd->ex_info.exc_a[i]);
        tn_console_line(&fd, b);
        free(cd);
        return;
    }
    if (!fpga_link_ok()) {
        tn_puts(fd, "fpga link not up\r\n");
        return;
    }
    if (!strcmp(tok[0], "spireg")) {
        unsigned reg, val;
        if (nt < 2 || !parse_num(tok[1], &reg) || reg > 126) {
            tn_puts(fd, "usage: spireg <reg 0..126> [val]\r\n");
        } else if (nt == 2) {
            tn_printf(fd, "reg[0x%02X] -> 0x%02X\r\n", reg, fpga_reg_read((uint8_t)reg));
        } else if (!parse_num(tok[2], &val) || val > 255) {
            tn_puts(fd, "spireg: invalid value\r\n");
        } else {
            fpga_reg_write((uint8_t)reg, (uint8_t)val);
            tn_printf(fd, "reg[0x%02X] <= 0x%02X\r\n", reg, val);
        }
        return;
    }
    if (!strcmp(tok[0], "screen")) {
        screen_cmd(fd);
        return;
    }
    if (!strcmp(tok[0], "slotcap")) {
        unsigned n;
        if (nt >= 3 && !strcmp(tok[1], "m2b0")) {
            if (!strcmp(tok[2], "q3")) gs_wr(SLOTCAP_IDX + 2, 0x00);
            else if (parse_num(tok[2], &n) && n < 64) gs_wr(SLOTCAP_IDX + 2, (uint8_t)(0x80 | n));
            else { tn_puts(fd, "usage: slotcap m2b0 q3 | slotcap m2b0 <0..63>\r\n"); return; }
            slotcap_cfg_line(fd);
            return;
        }
        if (nt >= 3 && !strcmp(tok[1], "rec")) {     /* window 60 bits 6:5: which faults the two records take */
            uint8_t c = gs_rd(SLOTCAP_IDX + 2) & 0x9F;
            if      (!strcmp(tok[2], "posted"))  ;
            else if (!strcmp(tok[2], "any"))     c |= 0x40;
            else if (!strcmp(tok[2], "notseen")) c |= 0x20;
            else if (!strcmp(tok[2], "anyns"))   c |= 0x60;
            else { tn_puts(fd, "usage: slotcap rec posted | any | notseen | anyns\r\n"); return; }
            gs_wr(SLOTCAP_IDX + 2, c);
            slotcap_cfg_line(fd);
            return;
        }
        slotcap_cmd(fd, nt >= 2 && !strcmp(tok[1], "clear"));
        return;
    }
    if (!strcmp(tok[0], "gs")) {
        unsigned idx, val;
        if (nt == 1) {
            gs_dump(fd);
        } else if (!strcmp(tok[1], "set") && nt == 4 && parse_num(tok[2], &idx) && idx < 64 && parse_num(tok[3], &val) && val < 256) {
            if (idx == 0) gs_socket_manual();
            if (idx == 29 || idx == 31) gs_accel_manual();   /* the ladder stops touching the requests */
            gs_wr((uint8_t)idx, (uint8_t)val);
            tn_printf(fd, "gs[%u] <= 0x%02X\r\n", idx, val);
        } else if (!strcmp(tok[1], "arm")) {
            gs_socket_manual();
            gs_wr(0, 0x05); tn_puts(fd, "CTRL=0x05 (arm+listen)\r\n");
        } else if (!strcmp(tok[1], "listen")) {
            gs_socket_manual();
            gs_wr(0, 0x04); tn_puts(fd, "CTRL=0x04 (listen)\r\n");
        } else if (!strcmp(tok[1], "off")) {
            gs_socket_manual();
            gs_wr(0, 0x00); tn_puts(fd, "CTRL=0x00\r\n");
        } else if (!strcmp(tok[1], "clear")) {
            uint8_t c = gs_rd(0); gs_wr(0, c | 0x80); gs_wr(0, c & 0x7F); tn_puts(fd, "counters cleared\r\n");
        } else if (!strcmp(tok[1], "freeze")) {
            gs_wr(0, gs_rd(0) | 0x08); tn_puts(fd, "trace frozen\r\n");
        } else if (!strcmp(tok[1], "run")) {
            gs_wr(0, gs_rd(0) & ~0x08); tn_puts(fd, "trace running\r\n");
        } else if (!strcmp(tok[1], "trig")) {
            /* arm the runaway trigger: clear pulse with trig_en set, freeze off */
            uint8_t c = (gs_rd(0) & ~0x08) | 0x10;
            gs_wr(0, c | 0x80); gs_wr(0, c);
            tn_puts(fd, "trigger armed (opcode fetch from bank 0 < $0800; +32 cycles then freeze)\r\n");
        } else if (!strcmp(tok[1], "untrig")) {
            gs_wr(0, gs_rd(0) & ~0x10); tn_puts(fd, "trigger off\r\n");
        } else if (!strcmp(tok[1], "hold") && nt == 3 && parse_num(tok[2], &val)) {
            gs_socket_set_hold_ms(val); tn_printf(fd, "timed hold = %u ms (modes 2/3)\r\n", val);
        } else if (!strcmp(tok[1], "mode") && nt == 3 && parse_num(tok[2], &val) && val < 5) {
            gs_socket_set_mode(val); tn_printf(fd, "bring-up mode = %u (%s); takes effect at the next machine-off -> clock-up\r\n", val, gs_mode_name(val));
        } else if (!strcmp(tok[1], "late") && nt == 3 && parse_num(tok[2], &val)) {
            gs_socket_set_late_ms(val); tn_printf(fd, "mode 2: arm %u ms after the slot reset reads high\r\n", val);
        } else if (!strcmp(tok[1], "autotrig") && nt == 3) {
            bool on = !strcmp(tok[2], "on") || !strcmp(tok[2], "1");
            gs_socket_set_autotrig(on); tn_printf(fd, "autotrig %s: the /RES-fall trace trigger is armed 20 ms after the socket inputs come on\r\n", on ? "ON" : "OFF");
        } else if (!strcmp(tok[1], "events")) {
            gs_events(fd);
        } else if (!strcmp(tok[1], "evclear")) {
            gs_wr(32, 0x80); tn_puts(fd, "event log cleared\r\n");
        } else if (!strcmp(tok[1], "accel")) {
            if (nt == 2) {
                gs_accel_dump(fd);
            } else if (!strcmp(tok[2], "on") || !strcmp(tok[2], "off")) {
                bool on = !strcmp(tok[2], "on");
                gs_accel_set_enabled(on);
                bool saved = settings_save();
                tn_printf(fd, "accelerator %s at every power-up%s; now: %s\r\n", on ? "ON" : "OFF",
                          saved ? "" : " (NOT SAVED)", gs_accel_state_str());
                if (!on) tn_puts(fd, "(after fast mode has run, off is paced card memory until the machine is switched off)\r\n");
            } else if (!strcmp(tok[2], "go")) {
                gs_accel_go(); tn_puts(fd, "bring-up started (gs accel to watch)\r\n");
            } else if (!strcmp(tok[2], "fast") || !strcmp(tok[2], "slow")) {
                gs_accel_pace(!strcmp(tok[2], "fast")); tn_printf(fd, "%s\r\n", gs_accel_state_str());
            } else if (!strcmp(tok[2], "rules") && nt == 4 && (!strcmp(tok[3], "on") || !strcmp(tok[3], "off"))) {
                gs_accel_set_rules(!strcmp(tok[3], "on"));
                tn_printf(fd, "speed rules %s with fast mode (not saved)\r\n", gs_accel_get_rules() ? "asked" : "not asked");
            } else if (!strcmp(tok[2], "delay") && nt == 4 && parse_num(tok[3], &val)) {
                gs_accel_set_delay_ms(val); tn_printf(fd, "bring-up starts %u ms after /RES is high (not saved)\r\n", val);
            } else if (!strcmp(tok[2], "verify") && nt == 4 && parse_num(tok[3], &val)) {
                gs_accel_set_verify_ms(val); tn_printf(fd, "each verify step lasts %u ms (not saved)\r\n", gs_accel_get_verify_ms());
            } else {
                tn_puts(fd, "usage: gs accel | gs accel on|off | gs accel go | gs accel fast|slow | gs accel rules on|off | gs accel delay <ms> | gs accel verify <ms>\r\n");
            }
        } else if (!strcmp(tok[1], "auto")) {
            gs_socket_resume(); tn_puts(fd, "auto-arm resumed\r\n");
        } else if (!strcmp(tok[1], "trace")) {
            gs_trace(fd);
        } else if (!strcmp(tok[1], "kbd")) {
            if (nt == 3 && !strcmp(tok[2], "flush")) gs_kbd_flush();
            uint8_t st = gs_kbd_status();
            tn_printf(fd, "keyboard queue: %u key(s)%s%s%s\r\n", st & 0x1F, (st & 0x40) ? ", one offered to the core" : "",
                      (st & 0x80) ? ", full" : "", (nt == 3) ? " (after the flush)" : "");
        } else {
            tn_puts(fd, "usage: gs | gs set <idx> <val> | gs arm|listen|off|auto|mode <0-3>|hold <ms>|clear|freeze|run|trig|untrig | gs trace | gs events|evclear | gs accel [on|off|go|fast|slow] | gs type [-p <ms>] <text> | gs kbd [flush]\r\n");
        }
        return;
    }
    tn_printf(fd, "unknown: %s (help)\r\n", tok[0]);
}

/* Render one 40-char row of Apple II screen codes as ANSI. Inverse video
 * is codes $00-$3F ($00-$1F = '@'+c, $20-$3F = c); normal is ASCII+0x80. */
static void render_row(int fd, const uint8_t *row)
{
    char out[40 * 4 + 16];
    int n = 0;
    bool inv = false;
    for (int x = 0; x < 40; x++) {
        uint8_t c = row[x];
        bool want_inv = c < 0x40;
        char ch;
        if (want_inv)
            ch = (c < 0x20) ? (char)('@' + c) : (char)c;
        else
            ch = (char)(c & 0x7F);
        if (ch < 0x20 || ch > 0x7E)
            ch = ' ';
        if (want_inv != inv) {
            n += snprintf(out + n, sizeof(out) - n, want_inv ? "\x1b[7m" : "\x1b[0m");
            inv = want_inv;
        }
        if (n < (int)sizeof(out) - 8)
            out[n++] = ch;
    }
    if (inv)
        n += snprintf(out + n, sizeof(out) - n, "\x1b[0m");
    n += snprintf(out + n, sizeof(out) - n, "\r\n");
    tn_send(fd, out, n);
}

static void render_screen(int fd)
{
    tn_puts(fd, "\x1b[H");                 /* home, no clear: less flicker */
    for (int y = 0; y < FPGA_SCREEN_H; y++)
        render_row(fd, fpga_screen_shadow_row(y));
}

/* Map a received key to a one-tick pad pulse (A2PAD_* bits). Returns 0 if
 * unmapped. st tracks a tiny ESC [ sequence parser for arrows across calls. */
static uint16_t key_to_buttons(uint8_t ch, int *st)
{
    if (*st == 1) {                        /* got ESC */
        *st = (ch == '[') ? 2 : 0;
        return 0;
    }
    if (*st == 2) {                        /* got ESC [ */
        *st = 0;
        switch (ch) {
        case 'A': return A2PAD_U;
        case 'B': return A2PAD_D;
        case 'C': return A2PAD_R;          /* choice next / value +   */
        case 'D': return A2PAD_L;          /* choice prev / value -   */
        }
        return 0;
    }
    switch (ch) {
    case 0x1b: *st = 1; return 0;
    case '\r': case '\n': case 'a': return A2PAD_A;      /* OK    */
    case 0x7f: case 0x08: case 'b': return A2PAD_B;      /* back  */
    case 'y':                       return A2PAD_Y;      /* view  */
    case 's': case '\t':            return A2PAD_SELECT; /* select*/
    }
    return 0;
}

/* ---- session ------------------------------------------------------------- */
static void session(int fd)
{
    s_peer_dead = false;
    /* char-at-a-time: WILL ECHO, WILL SGA, DO SGA */
    static const uint8_t nego[] = { 255, 251, 1, 255, 251, 3, 255, 253, 3 };
    tn_send(fd, nego, sizeof(nego));
    tn_puts(fd, "\r\nA2FPGA " A2_BOARD_NAME " remote console\r\n"
                "keys: c=console m=menu p=pd d=census x=regs z=viddbg e=eq +/-=eqstep l=lanes v=replug f=flip r=retrain g=fpgareload u=fusb t=trace i=i2cscan"
#if A2MEGA_HAS_DP130
                " n=dp130"
#endif
                " :=cmdline q=quit\r\n"
                "menu: up/down move, left/right change, enter/a=ok,\r\n"
                "      esc/backspace/b=back, y=view, s/tab=select\r\n\r\n");

    bool menu_mode = false;
    int esc_st = 0, iac_st = 0;
    bool line_mode = false;                /* ':' command line (tn_exec_line) */
    char line[96];
    int line_len = 0;
    uint32_t last_paint = 0;

    /* start in console mode: replay the on-screen backlog */
    {
        char snap[23][40];
        int n = osd_console_snapshot(snap, 23);
        for (int i = 0; i < n; i++) {
            tn_puts(fd, snap[i]);
            tn_puts(fd, "\r\n");
        }
        xSemaphoreTake(s_tee_lock, portMAX_DELAY);
        s_tee_rd = s_tee_wr;               /* live from here on */
        xSemaphoreGive(s_tee_lock);
    }

    for (;;) {
        if (s_peer_dead)
            return;                        /* send timed out/failed */
        /* input (non-blocking-ish: 50 ms poll via SO_RCVTIMEO) */
        uint8_t ch;
        int r = lwip_recv(fd, &ch, 1, 0);
        if (r == 0)
            return;                        /* closed */
        if (r < 0 && errno != EWOULDBLOCK && errno != EAGAIN)
            return;                        /* reset/keepalive-reaped, not the 50 ms poll */
        if (r != 1 && esc_st == 1) {
            /* lone ESC (no sequence followed within the 50 ms poll): back */
            esc_st = 0;
            if (menu_mode)
                menu_inject(A2PAD_B);
        }
        if (r == 1) {
            if (iac_st == 1) {             /* IAC verb  */
                iac_st = (ch >= 251 && ch <= 254) ? 2 : 0;
                continue;
            }
            if (iac_st == 2) {             /* IAC verb option */
                iac_st = 0;
                continue;
            }
            if (ch == 255) {
                iac_st = 1;
                continue;
            }
            if (line_mode) {
                if (ch == 0x1b) {              /* ESC: leave line mode */
                    line_mode = false;
                    tn_puts(fd, "\r\n");
                } else if (ch == '\r' || ch == '\n') {
                    if (ch == '\n' && line_len == 0 && !line_mode)
                        continue;
                    tn_puts(fd, "\r\n");
                    line[line_len] = 0;
                    if (line_len == 0) {
                        line_mode = false;     /* empty line: back to keys */
                    } else {
                        tn_exec_line(fd, line);
                        line_len = 0;
                        tn_puts(fd, ": ");
                    }
                } else if (ch == 0x7f || ch == 0x08) {
                    if (line_len > 0) { line_len--; tn_puts(fd, "\b \b"); }
                } else if (ch >= 0x20 && ch < 0x7f && line_len < (int)sizeof(line) - 1) {
                    line[line_len++] = (char)ch;
                    tn_send(fd, &ch, 1);
                } else if (ch == 0) {
                    /* telnet CR NUL */
                }
                continue;
            }
            if (esc_st == 0 && ch == ':' && !menu_mode) {
                line_mode = true;
                line_len = 0;
                tn_puts(fd, "\r\n: ");
                continue;
            }
            if (esc_st == 0 && ch == 'q')
                return;
            if (esc_st == 0 && ch == 'c' && menu_mode) {
                menu_mode = false;
                tn_puts(fd, "\x1b[0m\x1b[2J\x1b[H-- console --\r\n");
                xSemaphoreTake(s_tee_lock, portMAX_DELAY);
                s_tee_rd = s_tee_wr;
                xSemaphoreGive(s_tee_lock);
                continue;
            }
            if (esc_st == 0 && ch == 'p' && !menu_mode) {
                /* PD status into the console tee: works with the monitor
                 * on the port, when telnet is the only console. */
#if A2MEGA_HAS_USBC_PD
                usbc_pd_status_log();
#else
                tn_puts(fd, "pd: not built for this board rev\r\n");
#endif
                continue;
            }
            if (esc_st == 0 && ch == 'f' && !menu_mode) {
                /* Flip the mux FLIPSEL convention live: tests whether the
                 * CC-orientation mapping is inverted (AUX crossed + lanes
                 * on unwatched pins) without any reflash. */
#if A2MEGA_HAS_USBC_PD
                usbc_mux_flip_toggle();
#else
                tn_puts(fd, "flip: not built for this board rev\r\n");
#endif
                continue;
            }
            if (esc_st == 0 && ch == 'r' && !menu_mode) {
                /* Restart the FPGA's blind training ladder via HPD pulse. */
#if A2MEGA_HAS_USBC_PD
                usbc_hpd_retrain();
#else
                tn_puts(fd, "retrain: not built for this board rev\r\n");
#endif
                continue;
            }
            if (esc_st == 0 && ch == 't' && !menu_mode) {
                /* PD event trace: did we stop transmitting, or did the
                 * partner never answer? (PD-silent adapter dig.) */
#if A2MEGA_HAS_USBC_PD
                usbc_trace_dump_log();
#else
                tn_puts(fd, "trace: not built for this board rev\r\n");
#endif
                continue;
            }
            if (esc_st == 0 && ch == 'u' && !menu_mode) {
                /* Raw FUSB302B status snapshot (in-slot attach debug). */
#if A2MEGA_HAS_USBC_PD
                usbc_fusb_dump_log();
#else
                tn_puts(fd, "fusb: not built for this board rev\r\n");
#endif
                continue;
            }
            if (esc_st == 0 && ch == 'd' && !menu_mode) {
                /* Adapter lane census: pin-assignment decode of the last
                 * Discover Modes ACK (a2p25 RBR x4 hub qualification). */
#if A2MEGA_HAS_USBC_PD
                usbc_modes_census_log();
#else
                tn_puts(fd, "census: not built for this board rev\r\n");
#endif
                continue;
            }
            if (esc_st == 0 && ch == 'e' && !menu_mode) {
                /* Cycle DP receiver EQ presets on the mux, live. */
#if A2MEGA_HAS_USBC_PD
                usbc_mux_eq_cycle();
#else
                tn_puts(fd, "eq: not built for this board rev\r\n");
#endif
                continue;
            }
            if (esc_st == 0 && ch == 'v' && !menu_mode) {
                /* V2.1: virtual replug (CC-open detach + reattach). */
#if A2MEGA_HAS_USBC_PD
                usbc_virtual_replug();
#else
                tn_puts(fd, "replug: not built for this board rev\r\n");
#endif
                continue;
            }
            if (esc_st == 0 && ch == 'w' && !menu_mode) {
                /* auto-recovery watch: toggle + status (wedge_watch.c) */
                wedge_watch_toggle_cmd();
                continue;
            }
            if (esc_st == 0 && ch == 'l' && !menu_mode) {
                /* M1: toggle unused mux DP2/DP3 inputs (thermal A/B). */
#if A2MEGA_HAS_USBC_PD
                usbc_mux_lanes23_toggle();
#else
                tn_puts(fd, "lanes: not built for this board rev\r\n");
#endif
                continue;
            }
            if (esc_st == 0 && (ch == '+' || ch == '-') && !menu_mode) {
                /* Fine EQ step: all 16 mux settings (1.0..14.4 dB). */
#if A2MEGA_HAS_USBC_PD
                usbc_mux_eq_step(ch == '+' ? 1 : -1);
#else
                tn_puts(fd, "eq: not built for this board rev\r\n");
#endif
                continue;
            }
            if (esc_st == 0 && ch == 'g' && !menu_mode) {
                /* Reconfigure the FPGA from flash (bench boot-draw
                 * re-roll / recovery; ~2-3 s dark). NEVER a consumer
                 * feature — bench tooling only (decision of record). */
                tn_puts(fd, "fpga: reloading from flash\r\n");
                disk_quiesce();          /* no serving off a dead fabric */
                fpga_jtag_init_pins();
                fpga_jtag_reload();
                fpga_jtag_release_pins();
                /* the old fabric is gone by now; the remount itself waits
                 * for the new one to answer (fpga_link_wait_ready) */
                vTaskDelay(pdMS_TO_TICKS(100));
                disk_request_remount();  /* re-register the disks in the new fabric */
                continue;
            }
            if (esc_st == 0 && ch == 'z' && !menu_mode) {
                /* Video/DOC debug block (FPGA regs 0x70-0x78, the CLI's
                 * viddbg) into the console tee — the WiFi-only bench must
                 * not depend on the USB CDC console for these counters.
                 * The OSPI register reads belong to the main task: raise a
                 * flag that loop() services (reading from this task rebooted
                 * the ESP32 and reset the Apple II, 2026-10-14). */
                viddbg_request = true;
                continue;
            }
            if (esc_st == 0 && ch == 'x' && !menu_mode) {
                /* TUSB1046A register dump — the AUX snooper is the only
                 * on-the-wire view of the FPGA's AUX transmissions. */
#if A2MEGA_HAS_USBC_PD
                usbc_mux_dump_log();
#else
                tn_puts(fd, "mux: not built for this board rev\r\n");
#endif
                continue;
            }
            if (esc_st == 0 && ch == 'i' && !menu_mode) {
                /* List responders on the DP I2C bus (mux/PD PHY/DP130). */
#if A2MEGA_HAS_USBC_PD
                usbc_i2c_scan_log();
#else
                tn_puts(fd, "i2c: not built for this board rev\r\n");
#endif
                continue;
            }
            if (esc_st == 0 && ch == 'n' && !menu_mode) {
                /* SN75DP130 raw register dump (auto mode is never touched
                 * from telnet; overrides go through the serial CLI). */
#if A2MEGA_HAS_DP130
                dp130_dump_log(0x00, 0x40);
#else
                tn_puts(fd, "dp130: not on this board rev\r\n");
#endif
                continue;
            }
            if (esc_st == 0 && ch == 'm' && !menu_mode) {
                menu_mode = true;
                last_paint = 0;            /* force full repaint */
                tn_puts(fd, "\x1b[2J");
                /* Force the MENU view specifically: a bare SELECT lands in
                 * whichever MCU view was last active (possibly the console,
                 * where arrows are ignored). */
                menu_request_menu_view();
                continue;
            }
            if (menu_mode) {
                uint16_t b = key_to_buttons(ch, &esc_st);
                if (b)
                    menu_inject(b);
            }
        }

        if (menu_mode) {
            if (!menu_mcu_view_active()) {
                /* B at the root menu (or SELECT) handed the display back
                 * to the Apple II — mirror that instead of showing a
                 * stale frame. */
                menu_mode = false;
                tn_puts(fd, "\x1b[0m\x1b[2J\x1b[H"
                            "-- board returned to Apple II view; "
                            "m to re-enter menu --\r\n");
                xSemaphoreTake(s_tee_lock, portMAX_DELAY);
                s_tee_rd = s_tee_wr;
                xSemaphoreGive(s_tee_lock);
                continue;
            }
            uint32_t gen = fpga_screen_shadow_gen();
            if (gen != last_paint) {
                last_paint = gen;
                render_screen(fd);
            }
        } else {
            /* drain the console tee */
            for (;;) {
                char line[TEE_COLS + 1];
                xSemaphoreTake(s_tee_lock, portMAX_DELAY);
                bool have = s_tee_rd < s_tee_wr;
                if (have) {
                    if (s_tee_wr - s_tee_rd > TEE_LINES)
                        s_tee_rd = s_tee_wr - TEE_LINES;   /* dropped */
                    strcpy(line, s_tee[s_tee_rd % TEE_LINES]);
                    s_tee_rd++;
                }
                xSemaphoreGive(s_tee_lock);
                if (!have)
                    break;
                tn_puts(fd, line);
                tn_puts(fd, "\r\n");
            }
        }
    }
}

static void telnetd_task(void *arg)
{
    (void)arg;
    /* Bind only after lwIP core init has certainly finished (same guard as
     * the BL616 original and ftpd.c: netif_default appearing means the
     * tcpip thread is long past lwip_init). */
    while (netif_default == NULL)
        vTaskDelay(pdMS_TO_TICKS(200));

    int lfd = lwip_socket(AF_INET, SOCK_STREAM, 0);
    if (lfd < 0)
        vTaskDelete(NULL);
    struct sockaddr_in sa;
    memset(&sa, 0, sizeof(sa));
    sa.sin_family = AF_INET;
    sa.sin_port = PP_HTONS(TELNET_PORT);
    sa.sin_addr.s_addr = PP_HTONL(INADDR_ANY);
    int one = 1;
    lwip_setsockopt(lfd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    if (lwip_bind(lfd, (struct sockaddr *)&sa, sizeof(sa)) < 0 ||
        lwip_listen(lfd, 1) < 0) {
        lwip_close(lfd);
        vTaskDelete(NULL);
    }
    osd_log("TELNET: LISTENING ON PORT 23");

    for (;;) {
        int fd = lwip_accept(lfd, NULL, NULL);
        if (fd < 0) {
            vTaskDelay(pdMS_TO_TICKS(500));
            continue;
        }
        struct timeval tv = { .tv_sec = 0, .tv_usec = 50 * 1000 };
        lwip_setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
        /* A peer that vanishes without closing (port scan, killed nc) stops
         * ACKing; once its window fills an untimed send blocks this thread
         * forever and the single-session server is wedged until reboot. */
        struct timeval stv = { .tv_sec = 3, .tv_usec = 0 };
        lwip_setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &stv, sizeof(stv));
        /* Keepalive reaps half-open sessions that go idle (console mode
         * with no log traffic never sends, so SO_SNDTIMEO alone can't). */
        int idle = 10, intvl = 5, cnt = 3;
        lwip_setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &one, sizeof(one));
        lwip_setsockopt(fd, IPPROTO_TCP, TCP_KEEPIDLE, &idle, sizeof(idle));
        lwip_setsockopt(fd, IPPROTO_TCP, TCP_KEEPINTVL, &intvl, sizeof(intvl));
        lwip_setsockopt(fd, IPPROTO_TCP, TCP_KEEPCNT, &cnt, sizeof(cnt));
        s_client_up = true;
        osd_log("TELNET: CLIENT CONNECTED");
        session(fd);
        s_client_up = false;
        lwip_close(fd);
        osd_log("TELNET: CLIENT DISCONNECTED");
    }
}

void telnetd_init(void)
{
    if (s_tee_lock)
        return;                            /* already running */
    s_tee_lock = xSemaphoreCreateMutex();
    /* Same core/priority band as ftpd: below the lwIP tcpip thread. */
    /* 6144 since 2026-12-07: at 4096 the `usb` command (device list + channel
     * table, then lwIP send) overflowed this stack on the a2p25 with four
     * devices attached (`crash`: task telnetd, cause 65). */
    xTaskCreatePinnedToCore(telnetd_task, "telnetd", 6144, NULL, 4, NULL, 1);
}
