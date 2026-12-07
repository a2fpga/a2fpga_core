/* gs_socket.h — auto-arm for the in-socket 65C816 (a2mega 138B gateware)
 *
 * The FPGA never drives the IIgs CPU socket until the arm bit in the GS
 * control register is set (boards/a2mega/docs/gs_socket_65816_scoping.md
 * §8b). This module makes that automatic and safe:
 *
 *   boot -> LISTEN (input shifter only; nothing driven)
 *        -> PHI2 alive AND /RES high for a few samples -> ARM (the core
 *           cold-starts at once; arming while the machine is still in its
 *           power-on reset keeps that reset asserted — bench G31/G32)
 *        -> PHI2 lost for a while (machine off) -> back to LISTEN
 *
 * A card without the ribbon never sees PHI2 (the pin is pulled down), so
 * it never arms; a 60K bitstream has no socket logic and reads the
 * status as 0. The setting gs_socket_off (menu: SETTINGS -> GS SOCKET)
 * disables it entirely; the telnet/CLI `gs` commands take manual control
 * until `gs auto` hands it back.
 */
#ifndef GS_SOCKET_H
#define GS_SOCKET_H

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Call from the disk task loop (~2 ms period). Cheap when idle. */
void gs_socket_poll(void);

/* Setting changed (menu/CLI): re-evaluate immediately. */
void gs_socket_apply(void);

/* Manual control taken via `gs arm|off|listen|set 0 ..`: the state machine
 * stops touching CTRL until gs_socket_resume(). */
void gs_socket_manual(void);
void gs_socket_resume(void);
bool gs_socket_is_manual(void);

/* True once the auto-arm has settled: armed, disabled, manual, or listening
 * long enough (300 ms) to conclude there is no ribbon / no powered socket.
 * The Apple II reset release waits for this so the core is armed BEFORE
 * /RES rises, like the real chip (bench G30: the release beat the arm). */
bool gs_socket_ready(void);

/* One-line state for `gs` / status pages, e.g. "AUTO: ARMED (PHI2 ALIVE)". */
const char *gs_socket_state_str(void);

/* Storage-ready release of the Apple II reset (0x2E.0). disk.c calls this
 * instead of writing the register so an arm sequence in flight keeps its
 * own reset assert (0x2E.1). */
void gs_socket_a2_release(void);

/* Bring-up mode (bench knob `gs mode <n>`; default GS_MODE_DEFAULT in gs_socket.c):
 *   0 NATURAL  hold -> clock -> FPGA probe; FPGA arms at the machine's own release
 *   1 EARLY    hold -> clock -> FPGA arms under our hold (core in reset, bus driven
 *              like a real chip) -> probe -> release at the machine's own end
 *   2 TIMED    hold -> clock -> hold_ms -> release, socket off -> slot reset high -> arm
 *   3 TIMED+   hold -> clock -> arm under our hold -> hold_ms -> release
 *   4 AUTO     (default) clock already running at firmware start -> 2 (release with the
 *              socket off, arm `late` ms after the line reads high, default 20); clock
 *              appears later (card alive before the machine) -> 3 with a 1 s hold
 * Takes effect at the next machine-off -> clock-up sequence. */
void     gs_socket_set_mode(unsigned m);
unsigned gs_socket_get_mode(void);
/* Timed modes: our hold after the clock appears, ms (default 1000). */
void     gs_socket_set_hold_ms(unsigned ms);
unsigned gs_socket_get_hold_ms(void);
/* Bench: arm the bus-trace /RES-fall trigger from inside the sequence, 20 ms after
 * the socket inputs come on (CTRL bits 4+6, TADDR FF:FFFF) so the first REAL /RES
 * fall after the machine's release freezes the ring. */
/* Mode 2 only: arm this long after the slot reset first reads high (0 = at once). */
void     gs_socket_set_late_ms(unsigned ms);
unsigned gs_socket_get_late_ms(void);
void     gs_socket_set_autotrig(bool on);
bool     gs_socket_get_autotrig(void);

/* S7 accelerator bring-up (accelerator-only gateware; it is known by the
 * signature 5A in window register 14). With the setting gs_accel_off clear,
 * every arm is followed by the ladder of
 * boards/a2mega/docs/gs_socket_s7_accel_only_build.md section 3, each step
 * checked before the next:
 *   /RES high for delay ms -> key, ROM copy (image valid) -> card memory at
 *   the machine's pace with verify for verify ms (count must not move) ->
 *   the same with the copy of E0/E1 (its count must not move) -> fast.
 * A verify mismatch stops it on socket bytes (register 29 = 08) and says
 * so. Machine off clears register 29, so the next power-up starts on the
 * machine's own memory. Once fast mode has run, "off" is paced card memory
 * (the machine's banks 00/01 are stale by design), never 00.
 * A hand write of window register 29 or 31 takes manual control until
 * `gs accel go`. */
void gs_accel_set_enabled(bool on);         /* the setting; saved by the caller */
void gs_accel_go(void);                     /* run the ladder now (also leaves manual/failed) */
void gs_accel_pace(bool fast);              /* at run time: fast <-> paced card memory */
void gs_accel_manual(void);
/* With fast mode, ask the gateware to follow the machine's speed rules (paced while
 * the speed register says normal, or a disk drive's motor is on). On by default; not saved. */
void gs_accel_set_rules(bool on);
bool gs_accel_get_rules(void);
void     gs_accel_set_delay_ms(unsigned ms);
unsigned gs_accel_get_delay_ms(void);
void     gs_accel_set_verify_ms(unsigned ms);
unsigned gs_accel_get_verify_ms(void);
bool gs_accel_present(void);                /* accelerator gateware seen since the last machine-off */
const char *gs_accel_state_str(void);
/* One telemetry word of the accelerator (gs_accel.sv tele_word_o), read
 * until two reads agree: the words are not latched. */
uint32_t gs_accel_word(unsigned n);

/* Register-window helpers shared with telnetd (locked). */
uint8_t gs_socket_reg_read(uint8_t idx);
void    gs_socket_reg_write(uint8_t idx, uint8_t val);

/* Keyboard injection (accelerator gateware with gs_kbd_inject, window 56/57):
 * type text on the IIgs as keypresses.  Escapes: \r \n Return, \e Escape,
 * \t Tab, \b left arrow, \f right arrow, \cX Ctrl-X, \xHH, \\.  After each
 * Return the queue must drain before the next line goes in, then line_pause_ms
 * passes.  Returns the keys queued, or -1 when the queue made no room / did not
 * drain in time (the core is not reading the keyboard); *left = keys still queued. */
int     gs_kbd_type(const char *text, unsigned line_pause_ms, unsigned *left);
uint8_t gs_kbd_status(void);      /* {full, offered, 0, count[4:0]} */
void    gs_kbd_flush(void);

#ifdef __cplusplus
}
#endif
#endif
