/*
 * Host tests for the OSD text page writer (fpga_screen.c): the FPGA page it
 * builds through fpga_mem_write must be Apple II text page 1 (main byte of
 * each character at 2 * (address - $0400), aux byte after it), whatever the
 * sequence of clears, strings, single characters, cursor moves, wraps and
 * scrolls. The page is checked against the firmware's own linear mirror
 * (fpga_screen_shadow_row) through the classic row-address table, written
 * out here independently of the firmware's arithmetic.
 */
#include <stdio.h>
#include <string.h>
#include "fpga_screen.h"
#include "fpga_link.h"

static int fails = 0;
#define CHECK(c) do { if (!(c)) { fails++; printf("FAIL %s:%d: %s\n", __FILE__, __LINE__, #c); } } while (0)

/* The connector's 2 KB page, as the XFER writes leave it */
static uint8_t ram[2048];
static int bad_writes = 0, n_xfers = 0, n_bytes = 0;

bool fpga_mem_write(uint8_t space, uint32_t addr, const uint8_t *data, uint16_t len)
{
    n_xfers++;
    n_bytes += len;
    if (space != A2SPACE_OSD || addr + len > sizeof ram || len == 0) { bad_writes++; return false; }
    memcpy(&ram[addr], data, len);
    return true;
}

/* Text page 1 row bases, the Apple II table */
static const unsigned row_base[24] = {
    0x400, 0x480, 0x500, 0x580, 0x600, 0x680, 0x700, 0x780,
    0x428, 0x4A8, 0x528, 0x5A8, 0x628, 0x6A8, 0x728, 0x7A8,
    0x450, 0x4D0, 0x550, 0x5D0, 0x650, 0x6D0, 0x750, 0x7D0 };

/* Every main byte equals the mirror; every other byte (aux, screen holes)
 * stays a blank. Returns the number of wrong bytes. */
static int check_page(void)
{
    static uint8_t want[2048];
    memset(want, 0xA0, sizeof want);
    for (int y = 0; y < 24; y++) {
        const uint8_t *row = fpga_screen_shadow_row(y);
        for (int x = 0; x < 40; x++)
            want[2 * (row_base[y] - 0x400 + x)] = row[x];
    }
    int bad = 0;
    for (int i = 0; i < 2048; i++)
        if (ram[i] != want[i]) {
            if (bad < 3) printf("  page byte %03x: %02x want %02x\n", i, ram[i], want[i]);
            bad++;
        }
    return bad;
}

static void test_basic(void)
{
    memset(ram, 0x00, sizeof ram);
    fpga_screen_clear();
    CHECK(check_page() == 0);
    CHECK(ram[0] == 0xA0 && ram[2047] == 0xA0);           /* whole page written */

    fpga_screen_puts("HELLO, APPLE II");
    CHECK(fpga_screen_shadow_row(0)[0] == ('H' | 0x80));
    CHECK(ram[0] == ('H' | 0x80) && ram[1] == 0xA0 && ram[2] == ('E' | 0x80));
    CHECK(check_page() == 0);

    /* one row in each third and each line of the interleave */
    for (int y = 0; y < 24; y++) {
        char line[41];
        snprintf(line, sizeof line, "ROW %02d", y);
        fpga_screen_goto(34, y);
        fpga_screen_puts(line);
    }
    CHECK(check_page() == 0);
    CHECK(ram[2 * (0x7D0 - 0x400 + 34)] == ('R' | 0x80));  /* row 23, column 34 */

    fpga_screen_goto(39, 8);
    fpga_screen_putchar('Z');
    CHECK(ram[2 * (0x428 - 0x400 + 39)] == ('Z' | 0x80));
    CHECK(check_page() == 0);

    fpga_screen_set_inverse(true);
    fpga_screen_goto(0, 16);
    fpga_screen_puts("INV");
    fpga_screen_set_inverse(false);
    CHECK(ram[2 * (0x450 - 0x400)] == 'I' - 0x40);
    CHECK(check_page() == 0);
}

static void test_wrap_and_scroll(void)
{
    fpga_screen_clear();
    fpga_screen_home();
    /* a 40-character bottom row must not scroll (deferred wrap) */
    fpga_screen_goto(0, 23);
    fpga_screen_puts("0123456789012345678901234567890123456789");
    CHECK(fpga_screen_shadow_row(23)[39] == ('9' | 0x80));
    CHECK(fpga_screen_shadow_row(22)[0] == 0xA0);
    CHECK(check_page() == 0);

    /* long lines and newlines past the bottom: the page scrolls */
    fpga_screen_clear();
    fpga_screen_home();
    for (int i = 0; i < 60; i++) {
        char line[64];
        snprintf(line, sizeof line, "LINE %d %s\n", i, (i % 3) ? "" : "AND A TAIL THAT RUNS PAST THE FORTIETH COLUMN");
        fpga_screen_puts(line);
        if (check_page() != 0) { CHECK(!"page wrong after a scroll"); break; }
    }
    /* the last line written sits on row 22 (row 23 holds the cursor) */
    CHECK(memcmp(fpga_screen_shadow_row(22), "\xCC\xC9\xCE\xC5\xA0\xB5\xB9", 7) == 0);  /* "LINE 59" */
    CHECK(check_page() == 0);
}

/* A menu-style full redraw: clear, then every row, one of them inverse */
static void paint_menu(int cursor)
{
    fpga_screen_begin_frame();
    fpga_screen_clear();
    for (int y = 0; y < 24; y++) {
        char line[41];
        snprintf(line, sizeof line, " MENU ITEM %02d%-27s", y, "");
        fpga_screen_set_inverse(y == cursor);
        fpga_screen_goto(0, y);
        fpga_screen_puts(line);
        fpga_screen_set_inverse(false);
    }
    fpga_screen_end_frame();
}

static void test_frames(void)
{
    paint_menu(3);
    CHECK(check_page() == 0);

    /* nothing reaches the FPGA while a frame is drawn */
    int x0 = n_xfers;
    fpga_screen_begin_frame();
    fpga_screen_clear();
    fpga_screen_puts("PARTIAL");
    CHECK(n_xfers == x0);
    fpga_screen_end_frame();
    CHECK(check_page() == 0);

    /* the same screen again: nothing to send */
    paint_menu(3);
    x0 = n_xfers;
    paint_menu(3);
    CHECK(n_xfers == x0);

    /* a cursor move: two row writes, no clear */
    x0 = n_xfers;
    int b0 = n_bytes;
    paint_menu(4);
    CHECK(n_xfers - x0 == 2);
    CHECK(n_bytes - b0 <= 2 * 80);
    printf("  cursor move: %d XFERs, %d bytes\n", n_xfers - x0, n_bytes - b0);
    CHECK(check_page() == 0);

    /* a console-style repaint after a scroll, inside a frame */
    fpga_screen_begin_frame();
    fpga_screen_clear();
    fpga_screen_home();
    for (int i = 0; i < 30; i++) {
        char line[41];
        snprintf(line, sizeof line, "LOG %d\n", i);
        fpga_screen_puts(line);
    }
    fpga_screen_end_frame();
    CHECK(check_page() == 0);
}

int main(void)
{
    test_basic();
    test_wrap_and_scroll();
    test_frames();
    CHECK(bad_writes == 0);
    printf("fpga_screen: %d XFERs, %s\n", n_xfers, fails ? "FAIL" : "PASS");
    return fails ? 1 : 0;
}
