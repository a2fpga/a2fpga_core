/*
 * FPGA Screen — OSD text output via XFER writes (a2mega ESP32 port).
 *
 * Port of a2n20v2-Enhanced firmware/fpga_screen.c, with the same page layout:
 *
 *   - The OSD text page (XFER space A2SPACE_OSD, 2 KB in the connector) is
 *     laid out as Apple II text page 1: byte address {A, aux} for Apple
 *     address $0400 + A, A = (y & 7) * $80 + (y >> 3) * $28 + x. The main
 *     byte of each character is at the even address, the aux byte (the extra
 *     column of 80-column text) at the odd one. This is the Enhanced's SDRAM
 *     page (0x020800 + (0x50 * (y >> 3)) + ((y & 7) << 8) + (x << 1)) without
 *     the base. The PSRAM-spine cores and the a2p25 show it through the
 *     Apple II renderer as video bank 1; the DDR3 cores paint it with the
 *     OSD overlay. Firmware and gateware must agree: a core from before
 *     2026-11-30 expects the old linear y*40+x layout.
 *
 *   - The space is write-only from the ESP32 side, so the whole page is
 *     mirrored here (s_page) next to a linear 40x24 copy for the telnet
 *     mirror (s_shadow), and s_sent holds what the FPGA has. A run of
 *     characters in a row is contiguous in the page (every other byte), so it
 *     goes out as one XFER that carries the aux bytes between from the
 *     mirror. The mirror also enables real scrolling: unlike the BL616 v1
 *     (cursor wrapped to the top), a newline past the bottom row scrolls the
 *     page up one line.
 *
 *   - Frames: between fpga_screen_begin_frame() and fpga_screen_end_frame()
 *     drawing (clear, strings, scrolls) changes only the mirror; end_frame
 *     sends, per row, the span that differs from s_sent. A full-screen
 *     redraw (the menu's paint, the console's repaint) therefore never shows
 *     the page blank or half drawn, and a cursor move costs two short row
 *     writes instead of a 2 KB clear plus 24 rows. The video scans the page
 *     continuously: a clear-then-redraw on the FPGA was visible as flicker.
 *
 * Characters are stored as Apple II screen codes: ASCII + 128 for normal
 * text, $00-$3F for inverse (uppercase + symbols only).
 */

#include <string.h>
#include "fpga_screen.h"
#include "fpga_link.h"

#define SCREEN_W  FPGA_SCREEN_W
#define SCREEN_H  FPGA_SCREEN_H
#define OSD_SIZE  (SCREEN_W * SCREEN_H)          /* 960 characters */
#define PAGE_SIZE 2048                           /* text page 1, main + aux */

static uint8_t s_shadow[OSD_SIZE];               /* linear copy, telnet mirror */
static uint8_t s_page[PAGE_SIZE];                /* the page as drawn */
static uint8_t s_sent[PAGE_SIZE];                /* the page as the FPGA has it */
static bool    s_sent_valid = false;             /* s_sent known (after a full write) */
static bool    s_batch = false;                  /* inside begin/end_frame */
static volatile uint32_t s_gen;                  /* bumped on any shadow write
                                                    (telnet mirror repaint cue) */
static int cursor_h = 0;
static int cursor_v = 0;
/* VT100-style deferred wrap: filling the last column arms this flag instead
 * of wrapping immediately; the wrap (and any scroll) happens only when the
 * NEXT printable character arrives. Without this, painting a full 40-char
 * bottom row scrolls the page — the menu painter fills row 23 last, and the
 * eager scroll ate the title bar on every repaint. */
static bool wrap_pending = false;
static bool inverse_mode = false;

/* ASCII -> Apple II screen code. Normal text = ASCII+128; inverse = codes
 * $00-$3F (uppercase + symbols only, so lowercase is folded to uppercase). */
static uint8_t screen_code(uint8_t c)
{
    if (c >= 'a' && c <= 'z')
        c -= 32;
    if (inverse_mode) {
        if (c >= 0x40 && c < 0x60)
            return (uint8_t)(c - 0x40);   /* @A-Z... -> $00-$1F */
        if (c >= 0x20 && c < 0x40)
            return c;                     /* space/digits/symbols -> $20-$3F */
        return 0x20;                      /* out of range: inverse space */
    }
    return (uint8_t)(c + 128);
}

/* Page byte address of the main byte of cell (x, y) */
static uint32_t page_addr(int x, int y)
{
    return (uint32_t)((((y & 7) << 7) + (y >> 3) * SCREEN_W + x) << 1);
}

static void set_cell(int x, int y, uint8_t code)
{
    s_shadow[y * SCREEN_W + x] = code;
    s_page[page_addr(x, y)] = code;
}

/* Send page bytes [addr, addr + len) unless a frame is being drawn */
static void send(uint32_t addr, uint32_t len)
{
    if (s_batch || len == 0)
        return;
    fpga_mem_write(A2SPACE_OSD, addr, &s_page[addr], (uint16_t)len);
    memcpy(&s_sent[addr], &s_page[addr], len);
}

static void write_page(void)
{
    if (s_batch)
        return;
    send(0, PAGE_SIZE);
    s_sent_valid = true;
}

void fpga_screen_begin_frame(void)
{
    s_batch = true;
}

/* The FPGA was reloaded (RECONFIG, JTAG reload, a new bitstream): its OSD
 * page is back at the power-up contents (zeros = inverse '@'), so s_sent no
 * longer describes it. The next frame or clear sends the whole page. Without
 * this the diff in end_frame() never resent the cells that had not changed
 * since: the console's unused last column and bottom row stayed inverse '@'
 * (2026-12-08). */
void fpga_screen_invalidate(void)
{
    s_sent_valid = false;
}

void fpga_screen_end_frame(void)
{
    s_batch = false;
    if (!s_sent_valid) {
        write_page();
        return;
    }
    for (int y = 0; y < SCREEN_H; y++) {
        uint32_t base = page_addr(0, y);
        int first = -1, last = -1;
        for (int i = 0; i < 2 * SCREEN_W; i++)
            if (s_page[base + i] != s_sent[base + i]) {
                if (first < 0) first = i;
                last = i;
            }
        if (first >= 0)
            send(base + (uint32_t)first, (uint32_t)(last - first + 1));
    }
}

void fpga_screen_clear(void)
{
    memset(s_shadow, 0xA0, OSD_SIZE);
    memset(s_page, 0xA0, PAGE_SIZE);
    s_gen++;
    write_page();
    wrap_pending = false;
    cursor_h = 0;
    cursor_v = 0;
}

/* Scroll the page up one line (mirror + full-page repaint). */
static void scroll_up(void)
{
    memmove(s_shadow, s_shadow + SCREEN_W, OSD_SIZE - SCREEN_W);
    memset(s_shadow + OSD_SIZE - SCREEN_W, 0xA0, SCREEN_W);
    for (int y = 0; y < SCREEN_H; y++)
        for (int x = 0; x < SCREEN_W; x++)
            s_page[page_addr(x, y)] = s_shadow[y * SCREEN_W + x];
    s_gen++;
    write_page();
}

static void newline(void)
{
    wrap_pending = false;
    cursor_h = 0;
    cursor_v++;
    if (cursor_v >= SCREEN_H) {
        cursor_v = SCREEN_H - 1;
        scroll_up();
    }
}

/* Flush a run of characters in one row (already placed in the mirror) as
 * one contiguous XFER: main, aux, main, ... ending on the last main byte. */
static void flush_line(int start_h, int start_v, int nchars)
{
    if (nchars > 0)
        send(page_addr(start_h, start_v), (uint32_t)(2 * nchars - 1));
}

void fpga_screen_putchar(uint8_t c)
{
    if (c == '\n') {
        newline();
        return;
    }
    if (c < 32) return;

    if (wrap_pending) newline();

    set_cell(cursor_h, cursor_v, screen_code(c));
    s_gen++;
    send(page_addr(cursor_h, cursor_v), 1);

    cursor_h++;
    if (cursor_h >= SCREEN_W) {
        cursor_h = SCREEN_W - 1;
        wrap_pending = true;
    }
}

void fpga_screen_puts(const char *str)
{
    /* Place characters into the shadow, flushing one contiguous XFER write
     * per screen-line segment. */
    int count = 0;
    int start_h = cursor_h;
    int start_v = cursor_v;

    while (*str) {
        uint8_t c = (uint8_t)*str++;

        if (c == '\n' || c < 32) {
            flush_line(start_h, start_v, count);
            count = 0;
            if (c == '\n') newline();
            start_h = cursor_h;
            start_v = cursor_v;
            continue;
        }

        if (wrap_pending) {
            flush_line(start_h, start_v, count);
            count = 0;
            newline();
            start_h = cursor_h;
            start_v = cursor_v;
        }

        set_cell(cursor_h, cursor_v, screen_code(c));
        s_gen++;
        count++;

        cursor_h++;
        if (cursor_h >= SCREEN_W) {
            flush_line(start_h, start_v, count);
            count = 0;
            cursor_h = SCREEN_W - 1;
            wrap_pending = true;
            start_h = cursor_h;
            start_v = cursor_v;
        }
    }

    flush_line(start_h, start_v, count);
}

void fpga_screen_home(void)
{
    wrap_pending = false;
    cursor_h = 0;
    cursor_v = 0;
}

void fpga_screen_goto(int x, int y)
{
    if (x < 0) x = 0;
    if (x >= SCREEN_W) x = SCREEN_W - 1;
    if (y < 0) y = 0;
    if (y >= SCREEN_H) y = SCREEN_H - 1;
    wrap_pending = false;
    cursor_h = x;
    cursor_v = y;
}

void fpga_screen_set_inverse(bool inverse)
{
    inverse_mode = inverse;
}

/* Read access to the shadow for the telnet menu mirror. Rows may be read
 * while a paint is in flight (torn frame); the mirror repaints on the next
 * generation bump, so this stays lock-free. */
const uint8_t *fpga_screen_shadow_row(int y)
{
    if (y < 0) y = 0;
    if (y >= SCREEN_H) y = SCREEN_H - 1;
    return &s_shadow[(uint32_t)y * SCREEN_W];
}

uint32_t fpga_screen_shadow_gen(void)
{
    return s_gen;
}
