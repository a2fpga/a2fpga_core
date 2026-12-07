# a2mega bench helpers (telnet console, 2026-11-29)

Scripts that drive the card's telnet console (port 23, see `boards/a2mega/docs/ESP32_CONSOLE.md`).
They send `:` command lines terminated by `\r` only (a `\n` leaves line mode).

- `telnet_keys.py <host> <secs> key...` - hotkeys, or `:cmd` lines; prints the console output.
- `shadow_dump.py <host> line0 line1 out.bin [main]` - dumps SHR rows (bank E1 $2000+, LINEARIZE layout:
  byte offset o -> HyperRAM word `0x60000 + (o>>3<<2) + 2 + (o&1)`, lane `o[2:1]`) through the debug
  reader (regs 0x34-0x3B, port 6, absolute word addresses); `main` dumps the main hires page instead
  (non-linear layout, word 0 of group `o>>2`, lane `o&3`). ~6 groups of 8 bytes per second.
  Writes made with the linearize bit OFF ($C029 bit 6) are stored in the non-linear layout and show up
  interleaved in a linear dump: run Monitor fills after `C029:C1`.
- `shr_render.py dump.bin line0 out.png` - 640-mode render with the standard palette + per-row odd bytes.
- `console.py <host> [-t secs] cmd...` - line-mode commands in order, replies printed (`screen`, `slotcap`,
  `gs type ...\r`, `spireg ...`); importable (`Console(host).cmd("screen")`). With the 2026-11-29 evening
  firmware/core: `screen` = the IIgs text page as ASCII, `slotcap [clear]` = the slot-capture counters
  (window 58) beside the accelerator's posted-write count - `ESP32_CONSOLE.md`.
- `accel_word.py <host> n [samples]` - accelerator telemetry word n (0 steps, 1 socket cycles, 2 posted
  writes, 9 {shadow, cyareg, sltromsel, statereg}, 13 verify) via regs 0x5F/0x4F; the firmware's poll
  races it, so it takes several samples: drop the ones with an 0xFF byte lane.

Gotchas: `gs set 29/31` (trace trigger address) clobbers the accelerator request -> mode 80 (card memory
off); restore with `gs set 31 165` then `gs set 29 <req>` (0x3B = fast+cardmem+copy+slow+rules).
